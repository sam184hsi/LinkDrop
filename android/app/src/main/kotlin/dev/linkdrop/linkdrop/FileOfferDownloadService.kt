package dev.linkdrop.linkdrop

import android.Manifest
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.widget.Toast
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.Proxy
import java.net.URL
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/**
 * Reliable native Android background downloader for File Offer notification "接收" actions.
 *
 * Runs completely independent of Flutter Activity/Isolate lifecycle so tapping "接收" on
 * the notification bar ALWAYS downloads and saves the file even if LinkDrop's UI was closed,
 * killed, or background-frozen by HyperOS/Android, then syncs the completed record back to
 * Flutter's transfer history immediately or on next app open.
 */
class FileOfferDownloadService : Service() {
    companion object {
        const val EXTRA_OFFER_ID = "offer_id"
        const val EXTRA_DOWNLOAD_URL = "download_url"
        const val EXTRA_TOKEN = "token"
        const val EXTRA_FILE_NAME = "file_name"
        const val EXTRA_SENDER_NAME = "sender_name"
        const val EXTRA_FILE_SIZE = "file_size"
        const val EXTRA_MIME_TYPE = "mime_type"
        const val EXTRA_CLIP_KIND = "clip_kind"
        const val EXTRA_SAF_TREE_URI = "saf_tree_uri"

        private const val FGS_NOTIF_ID = 2900
        private const val PREFS_NAME = "linkdrop_native_offer_dl"
        private const val KEY_OFFERS = "saved_offers_json"
        private const val KEY_COMPLETED = "completed_results_json"
        private const val MAX_DOWNLOAD_BYTES = 4L * 1024L * 1024L * 1024L // 4 GB

        private val downloadExecutor = Executors.newFixedThreadPool(2)
        private val mainHandler = Handler(Looper.getMainLooper())
        private val activeJobs = AtomicInteger(0)
        private val resultNotifCounter = AtomicInteger(2920)
        private val prefsLock = Any()
        private val inFlightOffersLock = Any()
        private val inFlightOfferIds = mutableSetOf<String>()

        fun saveOfferMetadata(
            context: Context,
            offerId: String,
            downloadUrl: String,
            token: String,
            fileName: String,
            senderName: String,
            fileSize: Long,
            mimeType: String,
            clipKind: String,
            safTreeUri: String
        ) {
            if (offerId.isBlank() || downloadUrl.isBlank()) return
            synchronized(prefsLock) {
                try {
                    val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    val arr = try {
                        JSONArray(prefs.getString(KEY_OFFERS, "[]") ?: "[]")
                    } catch (_: Exception) {
                        JSONArray()
                    }
                    val next = JSONArray()
                    val now = System.currentTimeMillis()
                    // Keep recent 24 entries within 2 hours
                    for (i in 0 until arr.length()) {
                        val obj = arr.optJSONObject(i) ?: continue
                        if (obj.optString("offerId") == offerId) continue
                        if (now - obj.optLong("savedAtMs", 0L) > 2L * 60L * 60L * 1000L) continue
                        next.put(obj)
                    }
                    while (next.length() >= 24) {
                        next.remove(0)
                    }
                    next.put(JSONObject().apply {
                        put("offerId", offerId)
                        put("downloadUrl", downloadUrl)
                        put("token", token)
                        put("fileName", fileName)
                        put("senderName", senderName)
                        put("fileSize", fileSize)
                        put("mimeType", mimeType)
                        put("clipKind", clipKind)
                        put("safTreeUri", safTreeUri)
                        put("savedAtMs", now)
                    })
                    prefs.edit().putString(KEY_OFFERS, next.toString()).apply()
                } catch (_: Exception) {
                }
            }
        }

        fun lookupSavedOffer(context: Context, offerId: String): JSONObject? {
            if (offerId.isBlank()) return null
            synchronized(prefsLock) {
                try {
                    val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    val arr = JSONArray(prefs.getString(KEY_OFFERS, "[]") ?: "[]")
                    for (i in arr.length() - 1 downTo 0) {
                        val obj = arr.optJSONObject(i) ?: continue
                        if (obj.optString("offerId") == offerId) return obj
                    }
                } catch (_: Exception) {
                }
                return null
            }
        }

        fun removeSavedOffer(context: Context, offerId: String) {
            if (offerId.isBlank()) return
            synchronized(prefsLock) {
                try {
                    val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    val arr = JSONArray(prefs.getString(KEY_OFFERS, "[]") ?: "[]")
                    val next = JSONArray()
                    for (i in 0 until arr.length()) {
                        val obj = arr.optJSONObject(i) ?: continue
                        if (obj.optString("offerId") != offerId) next.put(obj)
                    }
                    prefs.edit().putString(KEY_OFFERS, next.toString()).apply()
                } catch (_: Exception) {
                }
            }
        }

        private fun persistCompletedResult(context: Context, payload: Map<String, Any>) {
            synchronized(prefsLock) {
                try {
                    val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    val arr = try {
                        JSONArray(prefs.getString(KEY_COMPLETED, "[]") ?: "[]")
                    } catch (_: Exception) {
                        JSONArray()
                    }
                    while (arr.length() >= 32) {
                        arr.remove(0)
                    }
                    arr.put(JSONObject(payload))
                    prefs.edit().putString(KEY_COMPLETED, arr.toString()).apply()
                } catch (_: Exception) {
                }
            }
        }

        fun drainCompletedResults(context: Context): List<Map<String, Any>> {
            synchronized(prefsLock) {
                val out = mutableListOf<Map<String, Any>>()
                try {
                    val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    val raw = prefs.getString(KEY_COMPLETED, null) ?: return emptyList()
                    val arr = JSONArray(raw)
                    for (i in 0 until arr.length()) {
                        val obj = arr.optJSONObject(i) ?: continue
                        val map = mutableMapOf<String, Any>()
                        val keys = obj.keys()
                        while (keys.hasNext()) {
                            val k = keys.next()
                            val v = obj.opt(k)
                            if (v != null && v != JSONObject.NULL) {
                                map[k] = v
                            }
                        }
                        if (map.isNotEmpty()) out.add(map)
                    }
                    prefs.edit().remove(KEY_COMPLETED).apply()
                } catch (_: Exception) {
                }
                return out
            }
        }

        fun startDownload(context: Context, intentExtras: Intent) {
            val appCtx = context.applicationContext
            val svcIntent = Intent(appCtx, FileOfferDownloadService::class.java).apply {
                putExtras(intentExtras)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    appCtx.startForegroundService(svcIntent)
                } else {
                    appCtx.startService(svcIntent)
                }
            } catch (_: Exception) {
                // Fallback if Android 15+ FGS start is blocked while in background:
                // still execute reliably on our process background executor!
                val task = extractTask(appCtx, svcIntent)
                if (task != null) {
                    downloadExecutor.execute {
                        executeDownloadTask(appCtx, task, onProgress = null)
                    }
                }
            }
        }

        private data class DownloadTask(
            val offerId: String,
            val downloadUrl: String,
            val token: String,
            val fileName: String,
            val senderName: String,
            val fileSize: Long,
            val mimeType: String,
            val clipKind: String,
            val safTreeUri: String
        )

        private fun extractTask(context: Context, intent: Intent?): DownloadTask? {
            if (intent == null) return null
            val offerId = intent.getStringExtra(EXTRA_OFFER_ID) ?: ""
            var downloadUrl = intent.getStringExtra(EXTRA_DOWNLOAD_URL) ?: ""
            var token = intent.getStringExtra(EXTRA_TOKEN) ?: ""
            var fileName = intent.getStringExtra(EXTRA_FILE_NAME) ?: ""
            var senderName = intent.getStringExtra(EXTRA_SENDER_NAME) ?: ""
            var fileSize = intent.getLongExtra(EXTRA_FILE_SIZE, 0L)
            var mimeType = intent.getStringExtra(EXTRA_MIME_TYPE) ?: ""
            var clipKind = intent.getStringExtra(EXTRA_CLIP_KIND) ?: "file"
            var safTreeUri = intent.getStringExtra(EXTRA_SAF_TREE_URI) ?: ""

            if (downloadUrl.isBlank() && offerId.isNotBlank()) {
                val saved = lookupSavedOffer(context, offerId)
                if (saved != null) {
                    downloadUrl = saved.optString("downloadUrl", "")
                    if (token.isBlank()) token = saved.optString("token", "")
                    if (fileName.isBlank()) fileName = saved.optString("fileName", "")
                    if (senderName.isBlank()) senderName = saved.optString("senderName", "")
                    if (fileSize <= 0L) fileSize = saved.optLong("fileSize", 0L)
                    if (mimeType.isBlank()) mimeType = saved.optString("mimeType", "")
                    if (clipKind.isBlank()) clipKind = saved.optString("clipKind", "file")
                    if (safTreeUri.isBlank()) safTreeUri = saved.optString("safTreeUri", "")
                }
            }
            if (downloadUrl.isBlank()) return null
            if (fileName.isBlank()) fileName = "linkdrop_${System.currentTimeMillis()}.bin"
            if (senderName.isBlank()) senderName = "对方"
            if (mimeType.isBlank()) mimeType = AndroidFileStorage.guessMime(fileName)
            return DownloadTask(
                offerId = offerId,
                downloadUrl = downloadUrl,
                token = token,
                fileName = AndroidFileStorage.sanitizeFileName(fileName),
                senderName = senderName,
                fileSize = fileSize,
                mimeType = mimeType,
                clipKind = clipKind,
                safTreeUri = safTreeUri
            )
        }

        private fun executeDownloadTask(
            context: Context,
            task: DownloadTask,
            onProgress: ((received: Long, total: Long) -> Unit)?
        ) {
            if (task.offerId.isNotBlank()) {
                val acquired = synchronized(inFlightOffersLock) {
                    inFlightOfferIds.add(task.offerId)
                }
                if (!acquired) return
            }
            val stagingDir = File(context.cacheDir, "native_offer_dl").apply { mkdirs() }
            val tempFile = File(
                stagingDir,
                "dl_${System.currentTimeMillis()}_${task.fileName.hashCode() and 0x7FFFFFFF}.part"
            )
            var conn: HttpURLConnection? = null
            var bytesReceived = 0L
            var totalBytes = task.fileSize
            var errorMsg: String? = null
            var retryable = true
            var savedUriOrPath: String? = null
            var savedLabel = "Download/LinkDrop"

            try {
                val url = URL(task.downloadUrl)
                if (url.protocol != "http" && url.protocol != "https") {
                    retryable = false
                    throw IllegalArgumentException("不支持的下载协议: ${url.protocol}")
                }
                conn = (url.openConnection(Proxy.NO_PROXY) as HttpURLConnection).apply {
                    requestMethod = "GET"
                    instanceFollowRedirects = false
                    connectTimeout = 12000
                    readTimeout = 45000
                    if (task.token.isNotBlank()) {
                        setRequestProperty("X-LinkDrop-Token", task.token)
                    }
                }
                val code = conn.responseCode
                if (code in 300..399) {
                    retryable = false
                    throw IllegalStateException("已拦截未授权重定向 (HTTP $code)")
                }
                if (code == 404) {
                    retryable = false
                    throw IllegalStateException("文件已过期或已被清理 (HTTP 404，请重新发送)")
                }
                if (code == 401 || code == 403) {
                    retryable = false
                    throw IllegalStateException("鉴权失败 (HTTP $code)")
                }
                if (code !in 200..299) {
                    throw IllegalStateException("服务器返回 HTTP $code")
                }

                val headerLen = conn.contentLengthLong
                if (headerLen > 0L) totalBytes = headerLen
                if (totalBytes > MAX_DOWNLOAD_BYTES) {
                    retryable = false
                    throw IllegalStateException("文件超过接收上限")
                }

                var lastReportMs = 0L
                conn.inputStream.use { input ->
                    FileOutputStream(tempFile).use { out ->
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            val n = input.read(buf)
                            if (n < 0) break
                            if (n == 0) continue
                            bytesReceived += n
                            if (bytesReceived > MAX_DOWNLOAD_BYTES) {
                                retryable = false
                                throw IllegalStateException("文件超过接收上限")
                            }
                            out.write(buf, 0, n)
                            val now = System.currentTimeMillis()
                            if (onProgress != null && now - lastReportMs >= 450L) {
                                lastReportMs = now
                                onProgress(bytesReceived, totalBytes)
                            }
                        }
                        out.flush()
                    }
                }

                // Persist into Gallery (images without custom SAF) / SAF / Download/LinkDrop
                val isImage = task.mimeType.lowercase().startsWith("image/")
                val persisted = AndroidFileStorage.persistDownloadedFile(
                    context = context,
                    sourceFile = tempFile,
                    fileName = task.fileName,
                    mimeType = task.mimeType,
                    safTreeUri = task.safTreeUri,
                    isImage = isImage
                )
                savedUriOrPath = persisted.first
                savedLabel = persisted.second
            } catch (e: Exception) {
                errorMsg = e.message ?: e.javaClass.simpleName
            } finally {
                conn?.disconnect()
                try {
                    if (tempFile.exists()) tempFile.delete()
                } catch (_: Exception) {
                }
                if (task.offerId.isNotBlank()) {
                    synchronized(inFlightOffersLock) {
                        inFlightOfferIds.remove(task.offerId)
                    }
                }
            }

            val ok = errorMsg == null && !savedUriOrPath.isNullOrBlank()
            val canRetry = !ok && retryable
            // Keep saved offer metadata on transient failures so the user can retry without
            // asking the sender to resend; only discard once completed or permanently expired.
            if (ok || !canRetry) {
                removeSavedOffer(context, task.offerId)
            } else if (task.offerId.isNotBlank()) {
                saveOfferMetadata(
                    context = context,
                    offerId = task.offerId,
                    downloadUrl = task.downloadUrl,
                    token = task.token,
                    fileName = task.fileName,
                    senderName = task.senderName,
                    fileSize = task.fileSize,
                    mimeType = task.mimeType,
                    clipKind = task.clipKind,
                    safTreeUri = task.safTreeUri
                )
            }

            val payload = mutableMapOf<String, Any>(
                "offerId" to task.offerId,
                "fileName" to task.fileName,
                "senderName" to task.senderName,
                "mimeType" to task.mimeType,
                "clipKind" to task.clipKind,
                "bytesReceived" to bytesReceived,
                "totalBytes" to (if (totalBytes > 0L) totalBytes else bytesReceived),
                "ok" to ok,
                "retryable" to canRetry,
                "timestampMs" to System.currentTimeMillis()
            )
            if (savedUriOrPath != null) payload["savedPath"] = savedUriOrPath
            if (errorMsg != null) payload["error"] = errorMsg

            // Always sync back to Flutter (immediately if alive, else queued in SharedPreferences)
            val dispatchedToLiveFlutter = MainActivity.notifyNativeOfferCompleted(payload)
            if (!dispatchedToLiveFlutter) {
                persistCompletedResult(context, payload)
            }

            // Show clear completion or failure notification (with one-tap Retry on transient failure)
            if (ok) {
                showResultNotification(
                    context = context,
                    title = "已接收文件",
                    body = "${task.fileName} · 已保存到 $savedLabel",
                    openUriStr = savedUriOrPath,
                    mimeType = task.mimeType,
                    retryTask = null
                )
                mainHandler.post {
                    Toast.makeText(context, "已保存 ${task.fileName}", Toast.LENGTH_SHORT).show()
                }
            } else {
                showResultNotification(
                    context = context,
                    title = "接收文件失败",
                    body = "${task.fileName}：${errorMsg ?: "下载失败"}",
                    openUriStr = null,
                    mimeType = null,
                    retryTask = if (canRetry) task else null
                )
                mainHandler.post {
                    Toast.makeText(
                        context,
                        "接收失败：${errorMsg ?: "下载失败"}",
                        Toast.LENGTH_LONG
                    ).show()
                }
            }
        }

        private fun showResultNotification(
            context: Context,
            title: String,
            body: String,
            openUriStr: String?,
            mimeType: String?,
            retryTask: DownloadTask? = null
        ) {
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                    context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
                ) {
                    return
                }
                KeepAliveService.ensureChannels(context)
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                val notifId = resultNotifCounter.incrementAndGet()
                val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or
                    (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)

                val tapIntent = if (!openUriStr.isNullOrBlank()) {
                    AndroidFileStorage.createOpenSavedFileIntent(context, openUriStr, mimeType)
                } else {
                    Intent(context, MainActivity::class.java).apply {
                        flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                            Intent.FLAG_ACTIVITY_SINGLE_TOP or
                            Intent.FLAG_ACTIVITY_CLEAR_TOP
                    }
                }
                val pi = PendingIntent.getActivity(context, notifId, tapIntent, piFlags)

                val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    Notification.Builder(context, KeepAliveService.EVENTS_CHANNEL_ID)
                } else {
                    @Suppress("DEPRECATION")
                    Notification.Builder(context).setPriority(Notification.PRIORITY_HIGH)
                }
                builder
                    .setContentTitle(title)
                    .setContentText(body)
                    .setStyle(Notification.BigTextStyle().bigText(body))
                    .setSmallIcon(R.drawable.ic_stat_linkdrop)
                    .setAutoCancel(true)
                    .setContentIntent(pi)

                if (retryTask != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    val retryIntent = Intent(context, ImageActionReceiver::class.java).apply {
                        action = ImageActionReceiver.ACTION_ACCEPT_FILE_OFFER
                        data = Uri.parse(
                            "linkdrop://file-offer/retry/${Uri.encode(retryTask.offerId)}/$notifId"
                        )
                        putExtra(ImageActionReceiver.EXTRA_NOTIF_ID, notifId)
                        putExtra(ImageActionReceiver.EXTRA_OFFER_ID, retryTask.offerId)
                        putExtra(ImageActionReceiver.EXTRA_FILE_NAME, retryTask.fileName)
                        putExtra(EXTRA_DOWNLOAD_URL, retryTask.downloadUrl)
                        putExtra(EXTRA_TOKEN, retryTask.token)
                        putExtra(EXTRA_SENDER_NAME, retryTask.senderName)
                        putExtra(EXTRA_FILE_SIZE, retryTask.fileSize)
                        putExtra(EXTRA_MIME_TYPE, retryTask.mimeType)
                        putExtra(EXTRA_CLIP_KIND, retryTask.clipKind)
                        putExtra(EXTRA_SAF_TREE_URI, retryTask.safTreeUri)
                    }
                    val retryPi = PendingIntent.getBroadcast(
                        context,
                        notifId + 50000,
                        retryIntent,
                        piFlags
                    )
                    val declineIntent = Intent(context, ImageActionReceiver::class.java).apply {
                        action = ImageActionReceiver.ACTION_DECLINE_FILE_OFFER
                        data = Uri.parse(
                            "linkdrop://file-offer/decline/${Uri.encode(retryTask.offerId)}/$notifId"
                        )
                        putExtra(ImageActionReceiver.EXTRA_NOTIF_ID, notifId)
                        putExtra(ImageActionReceiver.EXTRA_OFFER_ID, retryTask.offerId)
                        putExtra(ImageActionReceiver.EXTRA_FILE_NAME, retryTask.fileName)
                    }
                    val declinePi = PendingIntent.getBroadcast(
                        context,
                        notifId + 60000,
                        declineIntent,
                        piFlags
                    )
                    builder
                        .addAction(Notification.Action.Builder(null, "重试", retryPi).build())
                        .addAction(Notification.Action.Builder(null, "忽略", declinePi).build())
                }
                nm.notify(notifId, builder.build())
            } catch (_: Exception) {
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        KeepAliveService.ensureChannels(this)
        val task = extractTask(this, intent)
        if (task == null) {
            stopSelf(startId)
            return START_NOT_STICKY
        }

        val initialNotif = buildProgressNotification(task.fileName, 0, true)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                startForeground(
                    FGS_NOTIF_ID,
                    initialNotif,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
                )
            } else {
                startForeground(FGS_NOTIF_ID, initialNotif)
            }
        } catch (_: Exception) {
            // Even if FGS start fails, still proceed on executor without crashing
        }

        activeJobs.incrementAndGet()
        downloadExecutor.execute {
            try {
                executeDownloadTask(this, task) { received, total ->
                    val pct = if (total > 0L) ((received * 100L) / total).toInt().coerceIn(0, 100) else 0
                    try {
                        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                        nm.notify(
                            FGS_NOTIF_ID,
                            buildProgressNotification(task.fileName, pct, total <= 0L)
                        )
                    } catch (_: Exception) {
                    }
                }
            } finally {
                if (activeJobs.decrementAndGet() <= 0) {
                    mainHandler.post {
                        if (activeJobs.get() <= 0) {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                                stopForeground(STOP_FOREGROUND_REMOVE)
                            } else {
                                @Suppress("DEPRECATION")
                                stopForeground(true)
                            }
                            stopSelf()
                        }
                    }
                }
            }
        }
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf(startId)
    }

    private fun buildProgressNotification(
        fileName: String,
        percent: Int,
        indeterminate: Boolean
    ): Notification {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, KeepAliveService.CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val subtitle = if (indeterminate) {
            "正在后台接收 $fileName..."
        } else {
            "正在后台接收 $fileName ($percent%)"
        }
        return builder
            .setContentTitle("LinkDrop 正在接收文件")
            .setContentText(subtitle)
            .setSmallIcon(R.drawable.ic_stat_linkdrop)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setProgress(100, percent, indeterminate)
            .build()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
