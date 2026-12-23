package dev.linkdrop.linkdrop

import android.app.Activity
import android.content.ClipboardManager
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.widget.Toast
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.security.MessageDigest
import java.util.concurrent.Executors

/**
 * Invisible zero-animation Activity launched from the notification tap or
 * Quick Settings tile. Supports pushing BOTH copied text AND copied images/files
 * from Android's clipboard to paired LinkDrop computers without leaving the current app.
 */
class ClipboardPushActivity : Activity() {
    companion object {
        const val PREFS_NAME = "linkdrop_quick_push"
        const val KEY_DEVICE_ID = "device_id"
        const val KEY_DEVICE_NAME = "device_name"
        const val KEY_TARGETS_JSON = "targets_json"

        private val networkExecutor = Executors.newSingleThreadExecutor()
        private val mainHandler = Handler(Looper.getMainLooper())

        fun pushTextToTargets(appCtx: Context, clipText: String) {
            if (clipText.isEmpty()) {
                showToast(appCtx, "未选中可推送的文字")
                return
            }
            val prefs = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val selfId = prefs.getString(KEY_DEVICE_ID, "") ?: ""
            val selfName = prefs.getString(KEY_DEVICE_NAME, "Android") ?: "Android"
            val targetsRaw = prefs.getString(KEY_TARGETS_JSON, "[]") ?: "[]"

            networkExecutor.execute {
                try {
                    val arr = JSONArray(targetsRaw)
                    if (arr.length() == 0) {
                        showToast(appCtx, "未开启任何电脑的剪贴板「发出」开关")
                        return@execute
                    }
                    val nowMs = System.currentTimeMillis()
                    val shaHex = sha256Hex(clipText)
                    val bodyJson = JSONObject().apply {
                        put("id", "clip-$nowMs-quick")
                        put("originDeviceId", selfId)
                        put("originDeviceName", selfName)
                        put("contentType", "text/plain")
                        put("text", clipText)
                        put("sha256", shaHex)
                        put("timestampMs", nowMs)
                    }.toString()

                    val okNames = mutableListOf<String>()
                    var lastErr: String? = null
                    for (i in 0 until arr.length()) {
                        val item = arr.getJSONObject(i)
                        val targetId = item.optString("id", "")
                        val name = item.optString("name", "设备")
                        val host = item.optString("host", "")
                        val port = item.optInt("port", 53320)
                        val token = item.optString("token", "")
                        val preferHub = item.optBoolean("preferHub", false)
                        val hubHost = item.optString("hubHost", "")
                        val hubPort = item.optInt("hubPort", 53320)
                        val hubToken = item.optString("hubToken", "")
                        val canDirect = host.isNotEmpty() && !isVirtualTunIp(host)
                        val canHub = hubHost.isNotEmpty() && targetId.isNotEmpty()
                        var err: String? = "无可用地址"
                        if (preferHub && canHub) {
                            err = postRelayClipboard(hubHost, hubPort, hubToken, targetId, bodyJson)
                            if (err != null && canDirect) {
                                err = postClipboard(host, port, token, bodyJson)
                            }
                        } else if (canDirect) {
                            err = postClipboard(host, port, token, bodyJson)
                            if (err != null && canHub) {
                                err = postRelayClipboard(hubHost, hubPort, hubToken, targetId, bodyJson)
                            }
                        } else if (canHub) {
                            err = postRelayClipboard(hubHost, hubPort, hubToken, targetId, bodyJson)
                        } else {
                            continue
                        }
                        if (err == null) okNames.add(name) else lastErr = "$name: $err"
                    }

                    if (okNames.isNotEmpty()) {
                        MainActivity.notifyQuickClipboardPushed(clipText, shaHex, nowMs)
                        val preview = if (clipText.length > 18) "${clipText.substring(0, 18)}..." else clipText
                        showToast(appCtx, "已推给 ${okNames.joinToString("、")}: $preview")
                    } else {
                        showToast(appCtx, "推送失败：${lastErr ?: "连接超时"}")
                    }
                } catch (e: Exception) {
                    showToast(appCtx, "推送失败：${e.message}")
                }
            }
        }

        private fun isVirtualTunIp(host: String): Boolean {
            return host.startsWith("127.") ||
                host.startsWith("169.254.") ||
                host.startsWith("198.18.") ||
                host.startsWith("198.19.") ||
                host == "172.19.0.1" ||
                host == "172.19.0.2" ||
                host == "172.18.0.1" ||
                host == "172.18.0.2"
        }

        private fun postClipboard(host: String, port: Int, token: String, bodyJson: String): String? {
            var conn: HttpURLConnection? = null
            return try {
                val url = URL("http://$host:$port/api/v1/clipboard")
                conn = (url.openConnection() as HttpURLConnection).apply {
                    requestMethod = "POST"
                    connectTimeout = 4000
                    readTimeout = 4000
                    doOutput = true
                    setRequestProperty("Content-Type", "application/json; charset=utf-8")
                    if (token.isNotEmpty()) {
                        setRequestProperty("X-LinkDrop-Token", token)
                    }
                }
                OutputStreamWriter(conn.outputStream, Charsets.UTF_8).use { writer ->
                    writer.write(bodyJson)
                    writer.flush()
                }
                val code = conn.responseCode
                if (code in 200..299) null else "HTTP $code"
            } catch (e: Exception) {
                e.message ?: e.javaClass.simpleName
            } finally {
                conn?.disconnect()
            }
        }

        private fun postRelayClipboard(
            hubHost: String,
            hubPort: Int,
            hubToken: String,
            targetId: String,
            bodyJson: String
        ): String? {
            var conn: HttpURLConnection? = null
            return try {
                val url = URL("http://$hubHost:$hubPort/api/v1/relay/clipboard")
                conn = (url.openConnection() as HttpURLConnection).apply {
                    requestMethod = "POST"
                    connectTimeout = 4000
                    readTimeout = 4000
                    doOutput = true
                    setRequestProperty("Content-Type", "application/json; charset=utf-8")
                    setRequestProperty("X-LinkDrop-Target-Id", targetId)
                    if (hubToken.isNotEmpty()) {
                        setRequestProperty("X-LinkDrop-Token", hubToken)
                    }
                }
                OutputStreamWriter(conn.outputStream, Charsets.UTF_8).use { writer ->
                    writer.write(bodyJson)
                    writer.flush()
                }
                val code = conn.responseCode
                if (code in 200..299) null else "Hub HTTP $code"
            } catch (e: Exception) {
                e.message ?: e.javaClass.simpleName
            } finally {
                conn?.disconnect()
            }
        }

        private fun sha256Hex(input: String): String {
            val digest = MessageDigest.getInstance("SHA-256").digest(input.toByteArray(Charsets.UTF_8))
            return digest.joinToString("") { "%02x".format(it) }
        }

        private fun showToast(context: Context, message: String) {
            mainHandler.post {
                Toast.makeText(context, message, Toast.LENGTH_SHORT).show()
            }
        }
    }

    private var handled = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(OVERRIDE_TRANSITION_OPEN, 0, 0)
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }
        mainHandler.postDelayed({
            if (!handled && !isFinishing) {
                readAndPushClipboard()
            }
        }, 450)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && !handled) {
            mainHandler.post {
                if (!handled) {
                    readAndPushClipboard()
                }
            }
        }
    }

    private fun readAndPushClipboard() {
        handled = true
        val appCtx = applicationContext

        var clipUri: Uri? = null
        var clipMime = "application/octet-stream"
        var clipText = ""
        try {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            val clip = cm.primaryClip
            if (clip != null && clip.itemCount > 0) {
                val item = clip.getItemAt(0)
                if (item.uri != null) {
                    clipUri = item.uri
                    clipMime = contentResolver.getType(item.uri)
                        ?: (if (clip.description.mimeTypeCount > 0) clip.description.getMimeType(0) else null)
                        ?: "application/octet-stream"
                } else {
                    clipText = item.coerceToText(this)?.toString() ?: ""
                }
            }
        } catch (_: Exception) {
        }

        // Stage content URI immediately while we still hold the transient URI grant.
        var stagedFile: File? = null
        var stagedName = ""
        if (clipUri != null) {
            try {
                val orig = queryDisplayName(clipUri)
                    ?: if (clipMime.startsWith("image/")) {
                        val ext = if (clipMime.contains("jpeg") || clipMime.contains("jpg")) "jpg" else "png"
                        "android_clip_${System.currentTimeMillis()}.$ext"
                    } else {
                        "android_clip_${System.currentTimeMillis()}.bin"
                    }
                stagedName = orig.replace(Regex("[/\\\\:*?\"<>|\\x00-\\x1f]"), "_")
                val dir = File(cacheDir, "quick_clip_out").apply { if (!exists()) mkdirs() }
                val out = File(dir, "${System.currentTimeMillis()}_$stagedName")
                contentResolver.openInputStream(clipUri)?.use { input ->
                    FileOutputStream(out).use { output ->
                        input.copyTo(output, 64 * 1024)
                    }
                }
                if (out.exists() && out.length() > 0) {
                    stagedFile = out
                }
            } catch (_: Exception) {
            }
        }

        // Immediately close the transparent activity so the user stays in their current app.
        finish()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(OVERRIDE_TRANSITION_CLOSE, 0, 0)
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }

        if (stagedFile == null && clipText.isEmpty()) {
            showToast(appCtx, "手机剪贴板为空（请先复制文字或图片）")
            return
        }

        if (stagedFile == null) {
            pushTextToTargets(appCtx, clipText)
            return
        }

        val prefs = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val selfId = prefs.getString(KEY_DEVICE_ID, "") ?: ""
        val selfName = prefs.getString(KEY_DEVICE_NAME, "Android") ?: "Android"
        val targetsRaw = prefs.getString(KEY_TARGETS_JSON, "[]") ?: "[]"

        networkExecutor.execute {
            try {
                val arr = JSONArray(targetsRaw)
                if (arr.length() == 0) {
                    showToast(appCtx, "未开启任何电脑的剪贴板「发出」开关")
                    try { stagedFile.delete() } catch (_: Exception) {}
                    return@execute
                }

                val clipKind = if (clipMime.startsWith("image/")) "clipboard_image" else "clipboard_file"
                val okNames = mutableListOf<String>()
                var lastErr: String? = null
                for (i in 0 until arr.length()) {
                    val item = arr.getJSONObject(i)
                    val targetId = item.optString("id", "")
                    val name = item.optString("name", "设备")
                    val host = item.optString("host", "")
                    val port = item.optInt("port", 53320)
                    val token = item.optString("token", "")
                    val preferHub = item.optBoolean("preferHub", false)
                    val hubHost = item.optString("hubHost", "")
                    val hubPort = item.optInt("hubPort", 53320)
                    val hubToken = item.optString("hubToken", "")
                    val canDirect = host.isNotEmpty() && !isVirtualTunIp(host)
                    val canHub = hubHost.isNotEmpty() && targetId.isNotEmpty()
                    var err: String? = "无可用地址"
                    if (preferHub && canHub) {
                        err = postRelayFile(
                            hubHost, hubPort, hubToken, targetId,
                            selfId, selfName, stagedFile, stagedName, clipMime, clipKind
                        )
                        if (err != null && canDirect) {
                            err = postFile(
                                host, port, token, selfId, selfName,
                                stagedFile, stagedName, clipMime, clipKind
                            )
                        }
                    } else if (canDirect) {
                        err = postFile(
                            host, port, token, selfId, selfName,
                            stagedFile, stagedName, clipMime, clipKind
                        )
                        if (err != null && canHub) {
                            err = postRelayFile(
                                hubHost, hubPort, hubToken, targetId,
                                selfId, selfName, stagedFile, stagedName, clipMime, clipKind
                            )
                        }
                    } else if (canHub) {
                        err = postRelayFile(
                            hubHost, hubPort, hubToken, targetId,
                            selfId, selfName, stagedFile, stagedName, clipMime, clipKind
                        )
                    } else {
                        continue
                    }
                    if (err == null) okNames.add(name) else lastErr = "$name: $err"
                }
                try { stagedFile.delete() } catch (_: Exception) {}
                if (okNames.isNotEmpty()) {
                    showToast(appCtx, "已推送图片/文件到 ${okNames.joinToString("、")}")
                } else {
                    showToast(appCtx, "推送失败：${lastErr ?: "连接超时"}")
                }
            } catch (e: Exception) {
                showToast(appCtx, "推送失败：${e.message}")
            }
        }
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                val col = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (col >= 0 && c.moveToFirst()) c.getString(col) else null
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun postFile(
        host: String,
        port: Int,
        token: String,
        senderId: String,
        senderName: String,
        file: File,
        fileName: String,
        mimeType: String,
        clipKind: String
    ): String? {
        var conn: HttpURLConnection? = null
        return try {
            val url = URL("http://$host:$port/api/v1/files/upload")
            conn = (url.openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = 5000
                readTimeout = 30000
                doOutput = true
                setFixedLengthStreamingMode(file.length())
                setRequestProperty("Content-Type", "application/octet-stream")
                if (token.isNotEmpty()) setRequestProperty("X-LinkDrop-Token", token)
                setRequestProperty("X-LinkDrop-Sender-Id", senderId)
                setRequestProperty("X-LinkDrop-Sender-Name", URLEncoder.encode(senderName, "UTF-8"))
                setRequestProperty("X-LinkDrop-File-Name", URLEncoder.encode(fileName, "UTF-8"))
                setRequestProperty("X-LinkDrop-File-Size", file.length().toString())
                setRequestProperty("X-LinkDrop-Mime-Type", mimeType)
                setRequestProperty("X-LinkDrop-Clip-Kind", clipKind)
            }
            FileInputStream(file).use { input ->
                conn.outputStream.use { output ->
                    input.copyTo(output, 64 * 1024)
                    output.flush()
                }
            }
            val code = conn.responseCode
            if (code in 200..299) null else "HTTP $code"
        } catch (e: Exception) {
            e.message ?: e.javaClass.simpleName
        } finally {
            conn?.disconnect()
        }
    }

    private fun postRelayFile(
        hubHost: String,
        hubPort: Int,
        hubToken: String,
        targetId: String,
        senderId: String,
        senderName: String,
        file: File,
        fileName: String,
        mimeType: String,
        clipKind: String
    ): String? {
        var conn: HttpURLConnection? = null
        return try {
            val url = URL("http://$hubHost:$hubPort/api/v1/relay/upload")
            conn = (url.openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = 5000
                readTimeout = 30000
                doOutput = true
                setFixedLengthStreamingMode(file.length())
                setRequestProperty("Content-Type", "application/octet-stream")
                if (hubToken.isNotEmpty()) setRequestProperty("X-LinkDrop-Token", hubToken)
                setRequestProperty("X-LinkDrop-Target-Id", targetId)
                setRequestProperty("X-LinkDrop-Sender-Id", senderId)
                setRequestProperty("X-LinkDrop-Sender-Name", URLEncoder.encode(senderName, "UTF-8"))
                setRequestProperty("X-LinkDrop-File-Name", URLEncoder.encode(fileName, "UTF-8"))
                setRequestProperty("X-LinkDrop-File-Size", file.length().toString())
                setRequestProperty("X-LinkDrop-Mime-Type", mimeType)
                setRequestProperty("X-LinkDrop-Clip-Kind", clipKind)
            }
            FileInputStream(file).use { input ->
                conn.outputStream.use { output ->
                    input.copyTo(output, 64 * 1024)
                    output.flush()
                }
            }
            val code = conn.responseCode
            if (code in 200..299) null else "Hub HTTP $code"
        } catch (e: Exception) {
            e.message ?: e.javaClass.simpleName
        } finally {
            conn?.disconnect()
        }
    }
}
