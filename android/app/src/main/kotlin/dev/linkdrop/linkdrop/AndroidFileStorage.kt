package dev.linkdrop.linkdrop

import android.content.ComponentName
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import java.io.File
import java.io.FileInputStream

/**
 * Shared Android file persistence, MIME resolution, and secure saved-file opener used by
 * [MainActivity], [FileOfferDownloadService], and [OpenSavedFileActivity].
 */
object AndroidFileStorage {
    const val ACTION_OPEN_SAVED_FILE = "dev.linkdrop.linkdrop.ACTION_OPEN_SAVED_FILE"
    const val EXTRA_OPEN_URI = "open_uri"
    const val EXTRA_OPEN_MIME = "open_mime"

    fun sanitizeFileName(raw: String): String {
        var base = raw.replace('\\', '/').substringAfterLast('/').trim()
        base = base.replace(Regex("[\\x00-\\x1f<>:\"/\\\\|?*]"), "_")
        if (base.isEmpty() || base == "." || base == "..") {
            base = "linkdrop_${System.currentTimeMillis()}.bin"
        }
        return base
    }

    fun guessMime(fileName: String): String {
        val ext = fileName.substringAfterLast('.', "").lowercase()
        if (ext.isNotEmpty() && ext.length <= 8) {
            val guessed = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            if (!guessed.isNullOrBlank() && guessed != "application/octet-stream") {
                return guessed
            }
            when (ext) {
                "md", "yaml", "yml", "json", "toml", "log", "ini", "conf",
                "cfg", "sh", "py", "dart", "kt", "java", "c", "cpp", "h",
                "hpp", "js", "ts", "xml", "csv", "txt" -> return "text/plain"
                "apk" -> return "application/vnd.android.package-archive"
                "7z" -> return "application/x-7z-compressed"
                "rar" -> return "application/vnd.rar"
            }
        }
        return "application/octet-stream"
    }

    fun queryDisplayName(context: Context, uri: Uri): String? {
        if (uri.scheme == "file") {
            return uri.lastPathSegment
        }
        return try {
            context.contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null
            )?.use { cursor ->
                val col = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (col >= 0 && cursor.moveToFirst()) cursor.getString(col) else null
            }
        } catch (_: Exception) {
            uri.lastPathSegment
        }
    }

    fun resolveMimeType(
        context: Context,
        uri: Uri?,
        pathOrName: String,
        hintMime: String
    ): String {
        val cleanHint = hintMime.trim()
        if (cleanHint.isNotEmpty() && cleanHint != "application/octet-stream" && cleanHint != "*/*") {
            return cleanHint
        }
        if (uri != null) {
            try {
                val crType = context.contentResolver.getType(uri)
                if (!crType.isNullOrBlank() && crType != "application/octet-stream" && crType != "*/*") {
                    return crType
                }
            } catch (_: Exception) {
            }
        }
        val candidateName = when {
            pathOrName.startsWith("content://") && uri != null -> queryDisplayName(context, uri) ?: ""
            else -> pathOrName
        }
        val guessed = guessMime(candidateName)
        if (guessed != "application/octet-stream") {
            return guessed
        }
        return if (cleanHint.isNotEmpty()) cleanHint else "*/*"
    }

    fun saveImageToMediaStore(
        context: Context,
        sourceFile: File,
        fileName: String,
        mimeType: String
    ): Uri? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
        val effectiveMime = if (mimeType.lowercase().startsWith("image/")) mimeType else "image/png"
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, fileName)
            put(MediaStore.Images.Media.MIME_TYPE, effectiveMime)
            put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/LinkDrop")
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val uri = context.contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
            ?: return null
        return try {
            context.contentResolver.openOutputStream(uri)?.use { out ->
                FileInputStream(sourceFile).use { input ->
                    input.copyTo(out, 64 * 1024)
                    out.flush()
                }
            } ?: throw IllegalStateException("openOutputStream returned null")
            values.clear()
            values.put(MediaStore.Images.Media.IS_PENDING, 0)
            context.contentResolver.update(uri, values, null, null)
            uri
        } catch (_: Exception) {
            try {
                context.contentResolver.delete(uri, null, null)
            } catch (_: Exception) {
            }
            null
        }
    }

    fun saveFileToDownloadsMediaStore(
        context: Context,
        sourceFile: File,
        fileName: String,
        mimeType: String
    ): Uri? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
        val guessed = resolveMimeType(context, null, fileName, mimeType)
        val effectiveMime = if (guessed.isBlank() || guessed == "*/*") {
            "application/octet-stream"
        } else {
            guessed
        }
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, fileName)
            put(MediaStore.Downloads.MIME_TYPE, effectiveMime)
            put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/LinkDrop")
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = context.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: return null
        return try {
            context.contentResolver.openOutputStream(uri)?.use { out ->
                FileInputStream(sourceFile).use { input ->
                    input.copyTo(out, 64 * 1024)
                    out.flush()
                }
            } ?: throw IllegalStateException("Downloads output stream null")
            values.clear()
            values.put(MediaStore.Downloads.IS_PENDING, 0)
            context.contentResolver.update(uri, values, null, null)
            uri
        } catch (_: Exception) {
            try {
                context.contentResolver.delete(uri, null, null)
            } catch (_: Exception) {
            }
            null
        }
    }

    fun writeFileToSafTree(
        context: Context,
        treeUri: Uri,
        fileName: String,
        mimeType: String,
        sourceFile: File
    ): String {
        val parentDocId = DocumentsContract.getTreeDocumentId(treeUri)
        val parentDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentDocId)
        val effectiveMime = if (mimeType.isBlank() || mimeType == "*/*") {
            guessMime(fileName)
        } else {
            mimeType
        }
        val createdDocUri = DocumentsContract.createDocument(
            context.contentResolver,
            parentDocUri,
            effectiveMime,
            fileName
        ) ?: throw IllegalStateException("Failed to create SAF document for $fileName")

        context.contentResolver.openOutputStream(createdDocUri, "w")?.use { output ->
            FileInputStream(sourceFile).use { input ->
                input.copyTo(output, 64 * 1024)
                output.flush()
            }
        } ?: throw IllegalStateException("Unable to open SAF output stream")

        return createdDocUri.toString()
    }

    /**
     * Persists a downloaded file to Gallery (images without custom SAF), custom SAF folder,
     * public Download/LinkDrop (Android 10+), or app external Downloads fallback.
     * Returns `(savedUriOrPath, humanReadableLocation)`.
     */
    fun persistDownloadedFile(
        context: Context,
        sourceFile: File,
        fileName: String,
        mimeType: String,
        safTreeUri: String,
        isImage: Boolean
    ): Pair<String, String> {
        val effectiveMime = if (mimeType.isBlank() || mimeType == "*/*") {
            guessMime(fileName)
        } else {
            mimeType
        }

        // 1. Images without custom SAF directory -> Pictures/LinkDrop Gallery
        if (isImage && safTreeUri.isBlank() && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val savedImg = saveImageToMediaStore(context, sourceFile, fileName, effectiveMime)
            if (savedImg != null) {
                return savedImg.toString() to "相册 Pictures/LinkDrop"
            }
        }

        // 2. Custom SAF directory if user selected one
        if (safTreeUri.isNotBlank()) {
            try {
                val created = writeFileToSafTree(
                    context = context,
                    treeUri = Uri.parse(safTreeUri),
                    fileName = fileName,
                    mimeType = effectiveMime,
                    sourceFile = sourceFile
                )
                return created to "自定义目录"
            } catch (_: Exception) {
                // Fall through to MediaStore Downloads if SAF permission lapsed
            }
        }

        // 3. Public Download/LinkDrop via MediaStore.Downloads (Android 10+)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val savedDl = saveFileToDownloadsMediaStore(context, sourceFile, fileName, effectiveMime)
            if (savedDl != null) {
                return savedDl.toString() to "Download/LinkDrop"
            }
        }

        // 4. App external Downloads fallback (Android < 10)
        val fallbackDir = File(
            context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: context.filesDir,
            "LinkDrop"
        ).apply { mkdirs() }
        var dest = File(fallbackDir, fileName)
        var idx = 1
        val stem = fileName.substringBeforeLast('.', fileName)
        val ext = if (fileName.contains('.')) ".${fileName.substringAfterLast('.')}" else ""
        while (dest.exists() && idx < 1000) {
            dest = File(fallbackDir, "$stem ($idx)$ext")
            idx++
        }
        sourceFile.copyTo(dest, overwrite = true)
        return dest.absolutePath to "LinkDrop"
    }

    fun stageForFileProvider(context: Context, src: File, subDir: String): Uri? {
        return try {
            val dir = File(context.cacheDir, subDir).apply {
                if (!exists()) mkdirs()
                listFiles()?.forEach { old ->
                    if (System.currentTimeMillis() - old.lastModified() > 86400_000L) {
                        old.delete()
                    }
                }
            }
            val safeName = src.name.replace(Regex("[/\\\\:*?\"<>|\\x00-\\x1f]"), "_")
            val dest = File(dir, "${System.currentTimeMillis()}_$safeName")
            src.copyTo(dest, overwrite = true)
            FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", dest)
        } catch (_: Exception) {
            null
        }
    }

    private fun isInsideDir(candidate: File, allowedDir: File?): Boolean {
        if (allowedDir == null) return false
        return try {
            val cPath = candidate.canonicalPath
            val dPath = allowedDir.canonicalPath
            cPath == dPath || cPath.startsWith(dPath + File.separator)
        } catch (_: Exception) {
            false
        }
    }

    /**
     * Strict allowlist for local file paths that LinkDrop is permitted to stage and open
     * with an external viewer. Prevents exposing private app data such as shared_prefs,
     * databases, tokens, or arbitrary files under /data/user/0/<pkg>/.
     */
    fun isAllowedSavedFile(context: Context, file: File): Boolean {
        val canon = try {
            file.canonicalFile
        } catch (_: Exception) {
            return false
        }
        if (!canon.exists() || !canon.isFile) return false

        val allowedRoots = buildList {
            context.getExternalFilesDir(null)?.let { add(it) }
            add(File(context.filesDir, "LinkDrop"))
            add(File(context.getDir("flutter", Context.MODE_PRIVATE), "LinkDrop"))
            add(File(context.cacheDir, "linkdrop_img_previews"))
            add(File(context.cacheDir, "LinkDrop"))
            @Suppress("DEPRECATION")
            Environment.getExternalStorageDirectory()?.let { add(it) }
        }
        return allowedRoots.any { isInsideDir(canon, it) }
    }

    fun isAllowedContentUri(context: Context, uri: Uri): Boolean {
        if (uri.scheme != "content") return false
        val authority = uri.authority ?: return false
        // Never allow re-exporting LinkDrop's own internal FileProvider URIs
        if (authority == "${context.packageName}.fileprovider") return false
        return true
    }

    /**
     * Builds an internal Intent targeting the non-exported [OpenSavedFileActivity] trampoline
     * so only LinkDrop's own PendingIntents can trigger opening a saved file.
     */
    fun createOpenSavedFileIntent(
        context: Context,
        openUriStr: String,
        mimeType: String?
    ): Intent {
        return Intent(context, OpenSavedFileActivity::class.java).apply {
            action = ACTION_OPEN_SAVED_FILE
            putExtra(EXTRA_OPEN_URI, openUriStr)
            putExtra(EXTRA_OPEN_MIME, mimeType ?: "")
            flags = Intent.FLAG_ACTIVITY_NEW_TASK
        }
    }

    /**
     * Resolves and validates a saved file path or content URI off the main thread.
     * Returns `(resolvedUri, resolvedMimeType)` or `null` if rejected/missing.
     */
    fun resolveSavedFileForOpen(
        context: Context,
        pathOrUri: String,
        mimeType: String
    ): Pair<Uri, String>? {
        if (pathOrUri.isBlank()) return null
        val resolvedUri: Uri = when {
            pathOrUri.startsWith("content://") -> {
                val parsed = Uri.parse(pathOrUri)
                if (!isAllowedContentUri(context, parsed)) return null
                parsed
            }
            else -> {
                val f = File(pathOrUri)
                if (!isAllowedSavedFile(context, f)) return null
                stageForFileProvider(context, f, "open_out") ?: return null
            }
        }
        val resolvedMime = resolveMimeType(context, resolvedUri, pathOrUri, mimeType)
        return resolvedUri to resolvedMime
    }

    fun launchOpenFileIntent(context: Context, uri: Uri, mimeType: String): Boolean {
        val effectiveMime = if (mimeType.isBlank()) "*/*" else mimeType
        val excluded = arrayOf(
            ComponentName(context, MainActivity::class.java),
            ComponentName(context, OpenSavedFileActivity::class.java)
        )

        fun buildViewIntent(type: String): Intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, type)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }

        fun launchChooser(type: String): Boolean {
            val target = buildViewIntent(type)
            val chooser = Intent.createChooser(target, "选择打开方式").apply {
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    putExtra(Intent.EXTRA_EXCLUDE_COMPONENTS, excluded)
                }
            }
            return try {
                context.startActivity(chooser)
                true
            } catch (_: Exception) {
                false
            }
        }

        val viewIntent = buildViewIntent(effectiveMime)
        if (effectiveMime != "*/*" && effectiveMime != "application/octet-stream") {
            val resolved = try {
                context.packageManager.resolveActivity(viewIntent, PackageManager.MATCH_DEFAULT_ONLY)
            } catch (_: Exception) {
                null
            }
            val resolvedPkg = resolved?.activityInfo?.packageName
            if (!resolvedPkg.isNullOrEmpty() &&
                resolvedPkg != context.packageName &&
                resolvedPkg != "android"
            ) {
                try {
                    context.startActivity(viewIntent)
                    return true
                } catch (_: Exception) {
                }
            }
            val candidates = try {
                context.packageManager.queryIntentActivities(viewIntent, PackageManager.MATCH_DEFAULT_ONLY)
                    .filter { it.activityInfo?.packageName != context.packageName }
            } catch (_: Exception) {
                emptyList()
            }
            if (candidates.isNotEmpty() && launchChooser(effectiveMime)) {
                return true
            }
        }
        return launchChooser("*/*")
    }
}
