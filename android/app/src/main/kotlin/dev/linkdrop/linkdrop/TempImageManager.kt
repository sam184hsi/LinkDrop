package dev.linkdrop.linkdrop

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import androidx.core.content.FileProvider
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream

/**
 * Manages temporary received screenshots/images on Android:
 * - Tracks images saved into MediaStore (`Pictures/LinkDrop`) so only LinkDrop's own
 *   temporary screenshots are ever pruned or deleted.
 * - Enforces a user-configurable retention limit (default 10; 0 = unlimited).
 * - Supports marking an image as permanently saved (`keepImage`), which removes it
 *   from the rolling limit queue AND protects it from delete-after-share forever.
 */
object TempImageManager {
    private const val PREFS_NAME = "linkdrop_temp_images"
    private const val KEY_TRACKED_JSON = "tracked_json"
    private const val KEY_KEPT_JSON = "kept_refs_json"
    private const val KEY_MAX_IMAGES = "max_temp_images"
    private const val KEY_DELETE_AFTER_SHARE = "delete_after_share"
    private const val KEY_IMAGE_MUTE_UNTIL_MS = "image_mute_until_ms"
    private const val DEFAULT_MAX_IMAGES = 10

    @Synchronized
    fun getImageMuteUntil(context: Context): Long {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getLong(KEY_IMAGE_MUTE_UNTIL_MS, 0L)
    }

    @Synchronized
    fun setImageMuteUntil(context: Context, untilMs: Long, notifyFlutter: Boolean = true) {
        val appCtx = context.applicationContext
        val normalized = if (untilMs > System.currentTimeMillis()) untilMs else 0L
        appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putLong(KEY_IMAGE_MUTE_UNTIL_MS, normalized)
            .apply()
        if (notifyFlutter) {
            MainActivity.notifyImageMuteChanged(normalized)
        }
    }

    @Synchronized
    fun getMaxImages(context: Context): Int {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getInt(KEY_MAX_IMAGES, DEFAULT_MAX_IMAGES)
    }

    @Synchronized
    fun isDeleteAfterShare(context: Context): Boolean {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getBoolean(KEY_DELETE_AFTER_SHARE, true)
    }

    @Synchronized
    fun savePolicy(context: Context, maxImages: Int, deleteAfterShare: Boolean): Int {
        val appCtx = context.applicationContext
        appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putInt(KEY_MAX_IMAGES, maxImages)
            .putBoolean(KEY_DELETE_AFTER_SHARE, deleteAfterShare)
            .apply()
        return enforceLimitLocked(appCtx, maxImages)
    }

    @Synchronized
    fun getTrackedCount(context: Context): Int {
        return readListLocked(context.applicationContext).size
    }

    @Synchronized
    fun isKept(context: Context, mediaUri: String?, previewPath: String?): Boolean {
        val kept = readKeptLocked(context.applicationContext)
        return (!mediaUri.isNullOrEmpty() && kept.contains(mediaUri)) ||
            (!previewPath.isNullOrEmpty() && kept.contains(previewPath))
    }

    /**
     * Promotes a temporary screenshot to permanently kept:
     * - Removes it from the rolling limit queue (exempt from the 10-image limit & clear-temp).
     * - Marks it as kept so delete-after-share will NEVER remove it.
     * - Ensures a copy exists in Android MediaStore Gallery (`Pictures/LinkDrop`).
     */
    @Synchronized
    fun keepImage(
        context: Context,
        mediaUri: String?,
        previewPath: String?,
        fileName: String? = null,
        mimeType: String = "image/png"
    ): String? {
        val appCtx = context.applicationContext
        var finalMediaUri = mediaUri

        // If somehow not yet inserted into MediaStore, persist it into Gallery now.
        if (finalMediaUri.isNullOrEmpty() || !finalMediaUri.startsWith("content://media/")) {
            if (!previewPath.isNullOrEmpty() && File(previewPath).exists() &&
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
            ) {
                try {
                    val src = File(previewPath)
                    val effectiveMime = if (mimeType.startsWith("image/")) mimeType else "image/png"
                    val name = fileName?.takeIf { it.isNotBlank() } ?: src.name
                    val values = ContentValues().apply {
                        put(MediaStore.Images.Media.DISPLAY_NAME, name)
                        put(MediaStore.Images.Media.MIME_TYPE, effectiveMime)
                        put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/LinkDrop")
                        put(MediaStore.Images.Media.IS_PENDING, 1)
                    }
                    val inserted = appCtx.contentResolver.insert(
                        MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                        values
                    )
                    if (inserted != null) {
                        appCtx.contentResolver.openOutputStream(inserted)?.use { out ->
                            FileInputStream(src).use { input ->
                                input.copyTo(out, 64 * 1024)
                                out.flush()
                            }
                        }
                        values.clear()
                        values.put(MediaStore.Images.Media.IS_PENDING, 0)
                        appCtx.contentResolver.update(inserted, values, null, null)
                        finalMediaUri = inserted.toString()
                    }
                } catch (_: Exception) {
                }
            }
        }

        // Remove from rolling temp queue so the N-image cap never deletes it.
        val list = readListLocked(appCtx)
        val keptRefs = mutableListOf<String>()
        val matched = list.filter { item ->
            val u = item.optString("mediaUri")
            val p = item.optString("previewPath")
            (!finalMediaUri.isNullOrEmpty() && u == finalMediaUri) ||
                (!mediaUri.isNullOrEmpty() && u == mediaUri) ||
                (!previewPath.isNullOrEmpty() && p == previewPath)
        }
        for (item in matched) {
            val u = item.optString("mediaUri")
            val p = item.optString("previewPath")
            if (u.isNotEmpty()) keptRefs.add(u)
            if (p.isNotEmpty()) keptRefs.add(p)
        }
        list.removeAll(matched.toSet())
        writeListLocked(appCtx, list)

        if (!finalMediaUri.isNullOrEmpty()) keptRefs.add(finalMediaUri)
        if (!mediaUri.isNullOrEmpty()) keptRefs.add(mediaUri)
        if (!previewPath.isNullOrEmpty()) keptRefs.add(previewPath)

        val keptSet = readKeptLocked(appCtx)
        for (ref in keptRefs) {
            keptSet.remove(ref)
            keptSet.add(ref)
        }
        while (keptSet.size > 500) {
            keptSet.removeAt(0)
        }
        writeKeptLocked(appCtx, keptSet)

        if (keptRefs.isNotEmpty()) {
            MainActivity.notifyTempImageKept(keptRefs.distinct(), finalMediaUri)
        }
        return finalMediaUri
    }

    @Synchronized
    fun recordAndEnforceLimit(
        context: Context,
        mediaUri: String?,
        previewPath: String?,
        fileName: String
    ): Int {
        val appCtx = context.applicationContext
        if (isKept(appCtx, mediaUri, previewPath)) {
            return 0
        }
        val list = readListLocked(appCtx)
        // Deduplicate by mediaUri or previewPath
        list.removeAll { item ->
            (!mediaUri.isNullOrEmpty() && item.optString("mediaUri") == mediaUri) ||
                (!previewPath.isNullOrEmpty() && item.optString("previewPath") == previewPath)
        }
        list.add(
            JSONObject().apply {
                put("mediaUri", mediaUri ?: "")
                put("previewPath", previewPath ?: "")
                put("fileName", fileName)
                put("createdAtMs", System.currentTimeMillis())
            }
        )
        writeListLocked(appCtx, list)
        val limit = getMaxImages(appCtx)
        return enforceLimitLocked(appCtx, limit)
    }

    @Synchronized
    fun deleteImage(
        context: Context,
        mediaUri: String?,
        previewPath: String?,
        forceManual: Boolean = true
    ): Boolean {
        val appCtx = context.applicationContext
        if (!forceManual && isKept(appCtx, mediaUri, previewPath)) {
            return false
        }
        var deletedAny = false
        val removedRefs = mutableListOf<String>()

        if (!mediaUri.isNullOrEmpty()) {
            removedRefs.add(mediaUri)
            if (mediaUri.startsWith("content://")) {
                try {
                    val rows = appCtx.contentResolver.delete(Uri.parse(mediaUri), null, null)
                    if (rows > 0) deletedAny = true
                } catch (_: Exception) {
                }
            }
        }
        if (!previewPath.isNullOrEmpty()) {
            removedRefs.add(previewPath)
            try {
                val f = File(previewPath)
                if (f.exists() && f.delete()) deletedAny = true
            } catch (_: Exception) {
            }
        }

        val list = readListLocked(appCtx)
        val before = list.size
        val matched = list.filter { item ->
            val u = item.optString("mediaUri")
            val p = item.optString("previewPath")
            (!mediaUri.isNullOrEmpty() && u == mediaUri) ||
                (!previewPath.isNullOrEmpty() && p == previewPath)
        }
        for (item in matched) {
            val u = item.optString("mediaUri")
            val p = item.optString("previewPath")
            if (u.isNotEmpty() && u != mediaUri) {
                removedRefs.add(u)
                if (u.startsWith("content://")) {
                    try {
                        appCtx.contentResolver.delete(Uri.parse(u), null, null)
                    } catch (_: Exception) {
                    }
                }
            }
            if (p.isNotEmpty() && p != previewPath) {
                removedRefs.add(p)
                try {
                    val f = File(p)
                    if (f.exists()) f.delete()
                } catch (_: Exception) {
                }
            }
        }
        list.removeAll(matched.toSet())
        if (list.size != before) {
            writeListLocked(appCtx, list)
            deletedAny = true
        }

        if (removedRefs.isNotEmpty()) {
            MainActivity.notifyTempImagesRemoved(removedRefs.distinct())
        }
        return deletedAny || removedRefs.isNotEmpty()
    }

    @Synchronized
    fun clearAll(context: Context): Int {
        val appCtx = context.applicationContext
        val list = readListLocked(appCtx)
        if (list.isEmpty()) return 0
        val removedRefs = mutableListOf<String>()
        for (item in list) {
            val u = item.optString("mediaUri")
            val p = item.optString("previewPath")
            if (u.isNotEmpty()) {
                removedRefs.add(u)
                if (u.startsWith("content://")) {
                    try {
                        appCtx.contentResolver.delete(Uri.parse(u), null, null)
                    } catch (_: Exception) {
                    }
                }
            }
            if (p.isNotEmpty()) {
                removedRefs.add(p)
                try {
                    val f = File(p)
                    if (f.exists()) f.delete()
                } catch (_: Exception) {
                }
            }
        }
        val count = list.size
        writeListLocked(appCtx, emptyList())
        if (removedRefs.isNotEmpty()) {
            MainActivity.notifyTempImagesRemoved(removedRefs.distinct())
        }
        return count
    }

    /**
     * Stages a shareable copy into cacheDir/share_out/ and returns a FileProvider URI.
     * Keeping a temporary FileProvider copy ensures WeChat/QQ finishes reading the image
     * cleanly even if the MediaStore Gallery entry is deleted immediately after share pick.
     */
    fun stageForShare(
        context: Context,
        sourcePath: String?,
        mediaUri: String?,
        mimeType: String
    ): Uri? {
        val appCtx = context.applicationContext
        return try {
            val dir = File(appCtx.cacheDir, "share_out").apply {
                if (!exists()) mkdirs()
                // Clean up stale share files older than 5 minutes (never active shares).
                val now = System.currentTimeMillis()
                listFiles()?.forEach { old ->
                    if (now - old.lastModified() > 5 * 60 * 1000L) {
                        old.delete()
                    }
                }
            }
            val ext = when {
                mimeType.contains("jpeg") || mimeType.contains("jpg") -> "jpg"
                mimeType.contains("webp") -> "webp"
                mimeType.contains("png") -> "png"
                else -> {
                    val fromPath = sourcePath?.substringAfterLast('.', "")
                    if (!fromPath.isNullOrEmpty() && fromPath.length <= 5) fromPath else "bin"
                }
            }
            val baseName = if (!sourcePath.isNullOrEmpty()) {
                File(sourcePath).name.replace(Regex("[/\\\\:*?\"<>|\\x00-\\x1f]"), "_")
            } else {
                "share_${System.currentTimeMillis()}.$ext"
            }
            val dest = File(dir, "${System.currentTimeMillis()}_$baseName")

            var copied = false
            if (!sourcePath.isNullOrEmpty()) {
                val src = File(sourcePath)
                if (src.exists() && src.length() > 0) {
                    src.copyTo(dest, overwrite = true)
                    copied = true
                }
            }
            if (!copied && !mediaUri.isNullOrEmpty() && mediaUri.startsWith("content://")) {
                appCtx.contentResolver.openInputStream(Uri.parse(mediaUri))?.use { input ->
                    FileOutputStream(dest).use { output ->
                        input.copyTo(output, 64 * 1024)
                        output.flush()
                    }
                }
                copied = dest.exists() && dest.length() > 0
            }
            if (!copied) return null

            FileProvider.getUriForFile(appCtx, "${appCtx.packageName}.fileprovider", dest)
        } catch (_: Exception) {
            null
        }
    }

    private fun enforceLimitLocked(appCtx: Context, maxImages: Int): Int {
        if (maxImages <= 0) return 0
        val list = readListLocked(appCtx)
        if (list.size <= maxImages) return 0
        val excess = list.size - maxImages
        val toRemove = list.subList(0, excess).toList()
        val remaining = list.subList(excess, list.size).toList()
        val removedRefs = mutableListOf<String>()

        for (item in toRemove) {
            val u = item.optString("mediaUri")
            val p = item.optString("previewPath")
            if (u.isNotEmpty()) {
                removedRefs.add(u)
                if (u.startsWith("content://")) {
                    try {
                        appCtx.contentResolver.delete(Uri.parse(u), null, null)
                    } catch (_: Exception) {
                    }
                }
            }
            if (p.isNotEmpty()) {
                removedRefs.add(p)
                try {
                    val f = File(p)
                    if (f.exists()) f.delete()
                } catch (_: Exception) {
                }
            }
        }
        writeListLocked(appCtx, remaining)
        if (removedRefs.isNotEmpty()) {
            MainActivity.notifyTempImagesRemoved(removedRefs.distinct())
        }
        return toRemove.size
    }

    private fun readListLocked(appCtx: Context): MutableList<JSONObject> {
        val raw = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getString(KEY_TRACKED_JSON, "[]") ?: "[]"
        val out = mutableListOf<JSONObject>()
        try {
            val arr = JSONArray(raw)
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i)
                if (obj != null) out.add(obj)
            }
        } catch (_: Exception) {
        }
        return out
    }

    private fun writeListLocked(appCtx: Context, list: List<JSONObject>) {
        val arr = JSONArray()
        for (obj in list) arr.put(obj)
        appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_TRACKED_JSON, arr.toString())
            .apply()
    }

    private fun readKeptLocked(appCtx: Context): MutableList<String> {
        val raw = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getString(KEY_KEPT_JSON, "[]") ?: "[]"
        val out = mutableListOf<String>()
        try {
            val arr = JSONArray(raw)
            for (i in 0 until arr.length()) {
                val s = arr.optString(i)
                if (s.isNotEmpty()) out.add(s)
            }
        } catch (_: Exception) {
        }
        return out
    }

    private fun writeKeptLocked(appCtx: Context, list: List<String>) {
        val arr = JSONArray()
        for (s in list) arr.put(s)
        appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_KEPT_JSON, arr.toString())
            .apply()
    }
}
