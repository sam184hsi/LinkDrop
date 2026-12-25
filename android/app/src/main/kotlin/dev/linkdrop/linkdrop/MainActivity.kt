package dev.linkdrop.linkdrop

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import android.graphics.Rect
import android.graphics.RectF
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.Parcelable
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.widget.RemoteViews
import androidx.core.content.FileProvider
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.lang.ref.WeakReference
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL_NAME = "dev.linkdrop/native"
        private const val SINGLETON_ENGINE_ID = "linkdrop_singleton_engine"
        private const val REQ_PICK_SAF_TREE = 4091
        private const val REQ_PICK_FILES = 4092
        private const val REQ_POST_NOTIF = 4093
        private const val ACTION_OPEN_SAVED_FILE = "dev.linkdrop.linkdrop.ACTION_OPEN_SAVED_FILE"
        private const val EXTRA_OPEN_URI = "open_uri"
        private const val EXTRA_OPEN_MIME = "open_mime"

        @Volatile
        private var activeChannel: MethodChannel? = null
        @Volatile
        private var activeActivityRef: WeakReference<MainActivity>? = null
        @Volatile
        private var pendingInitialShare: Map<String, Any?>? = null
        @Volatile
        private var flutterReadyForShares = false
        private val sharedIoExecutor = Executors.newSingleThreadExecutor()
        private val staticMainHandler = Handler(Looper.getMainLooper())

        @Synchronized
        private fun getOrCreateSingletonEngine(context: Context): FlutterEngine {
            val cache = FlutterEngineCache.getInstance()
            cache.get(SINGLETON_ENGINE_ID)?.let { return it }
            val engine = FlutterEngine(context.applicationContext)
            engine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint.createDefault()
            )
            cache.put(SINGLETON_ENGINE_ID, engine)
            return engine
        }
        private val eventNotifCounter = AtomicInteger(
            (((System.currentTimeMillis() / 1000L) % 20000L).toInt()) + 2000
        )
        private val pendingOfferDecisionsLock = Any()
        private val pendingOfferDecisions = ArrayDeque<Map<String, Any>>()

        private fun enqueueOfferDecision(payload: Map<String, Any>) {
            synchronized(pendingOfferDecisionsLock) {
                pendingOfferDecisions.addLast(payload)
                while (pendingOfferDecisions.size > 32) {
                    pendingOfferDecisions.removeFirst()
                }
            }
        }

        fun drainPendingOfferDecisions(): List<Map<String, Any>> {
            synchronized(pendingOfferDecisionsLock) {
                if (pendingOfferDecisions.isEmpty()) return emptyList()
                val copy = pendingOfferDecisions.toList()
                pendingOfferDecisions.clear()
                return copy
            }
        }

        fun notifyQuickClipboardPushed(text: String, sha256: String, timestampMs: Long) {
            staticMainHandler.post {
                try {
                    activeChannel?.invokeMethod(
                        "onQuickClipboardPushed",
                        mapOf(
                            "text" to text,
                            "sha256" to sha256,
                            "timestampMs" to timestampMs
                        )
                    )
                } catch (_: Exception) {
                }
            }
        }

        fun notifyTempImagesRemoved(refs: List<String>) {
            staticMainHandler.post {
                try {
                    activeChannel?.invokeMethod(
                        "onTempImagesRemoved",
                        mapOf("refs" to refs)
                    )
                } catch (_: Exception) {
                }
            }
        }

        fun notifyTempImageKept(refs: List<String>, mediaUri: String?) {
            staticMainHandler.post {
                try {
                    activeChannel?.invokeMethod(
                        "onTempImageKept",
                        mapOf("refs" to refs, "mediaUri" to mediaUri)
                    )
                } catch (_: Exception) {
                }
            }
        }

        fun notifyImageMuteChanged(untilMs: Long) {
            staticMainHandler.post {
                try {
                    activeChannel?.invokeMethod(
                        "onImageMuteChanged",
                        mapOf("untilMs" to untilMs)
                    )
                } catch (_: Exception) {
                }
            }
        }

        fun notifyFileOfferDecision(
            offerId: String,
            accepted: Boolean,
            fileName: String = "",
            handledNatively: Boolean = false,
            onDispatched: (() -> Unit)? = null
        ) {
            val payload = mapOf<String, Any>(
                "offerId" to offerId,
                "accepted" to accepted,
                "fileName" to fileName,
                "handledNatively" to handledNatively
            )
            staticMainHandler.post {
                val ch = activeChannel
                if (ch == null) {
                    enqueueOfferDecision(payload)
                    onDispatched?.invoke()
                    return@post
                }
                var finished = false
                fun finishOnce() {
                    if (!finished) {
                        finished = true
                        onDispatched?.invoke()
                    }
                }
                try {
                    ch.invokeMethod(
                        "onFileOfferDecision",
                        payload,
                        object : MethodChannel.Result {
                            override fun success(result: Any?) {
                                finishOnce()
                            }

                            override fun error(
                                errorCode: String,
                                errorMessage: String?,
                                errorDetails: Any?
                            ) {
                                enqueueOfferDecision(payload)
                                finishOnce()
                            }

                            override fun notImplemented() {
                                enqueueOfferDecision(payload)
                                finishOnce()
                            }
                        }
                    )
                } catch (_: Exception) {
                    enqueueOfferDecision(payload)
                    finishOnce()
                }
            }
        }

        fun notifyNativeOfferCompleted(payload: Map<String, Any>): Boolean {
            val ch = activeChannel ?: return false
            staticMainHandler.post {
                try {
                    ch.invokeMethod("onNativeOfferCompleted", payload)
                } catch (_: Exception) {
                }
            }
            return true
        }
    }

    private var methodChannel: MethodChannel? = null
    private var pendingSafResult: MethodChannel.Result? = null
    private var pendingPickFilesResult: MethodChannel.Result? = null

    private val ioExecutor get() = sharedIoExecutor
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun provideFlutterEngine(context: Context): FlutterEngine {
        return getOrCreateSingletonEngine(context)
    }

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        val prev = activeActivityRef?.get()
        if (prev != null && prev !== this && !prev.isFinishing) {
            prev.finish()
        }
        activeActivityRef = WeakReference(this)
        super.onCreate(savedInstanceState)
        enableHighRefreshRate()
        KeepAliveService.ensureChannels(this)
        requestNotificationPermissionIfNeeded()
        handleIncomingIntent(intent)
    }

    private fun enableHighRefreshRate() {
        try {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
            val currentDisplay = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                display
            } else {
                @Suppress("DEPRECATION")
                windowManager.defaultDisplay
            } ?: return
            val active = currentDisplay.mode
            val best = currentDisplay.supportedModes
                .filter {
                    it.physicalWidth == active.physicalWidth &&
                        it.physicalHeight == active.physicalHeight
                }
                .maxByOrNull { it.refreshRate } ?: return
            if (best.refreshRate > active.refreshRate + 0.5f) {
                val attrs = window.attributes
                attrs.preferredDisplayModeId = best.modeId
                window.attributes = attrs
            }
        } catch (_: Exception) {
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingIntent(intent)
    }

    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_POST_NOTIF)
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_NAME)
        methodChannel = channel
        activeChannel = channel

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "syncQuickPushConfig" -> {
                    val deviceId = call.argument<String>("deviceId") ?: ""
                    val deviceName = call.argument<String>("deviceName") ?: "Android"
                    val targetsJson = call.argument<String>("targetsJson") ?: "[]"
                    getSharedPreferences(ClipboardPushActivity.PREFS_NAME, Context.MODE_PRIVATE)
                        .edit()
                        .putString(ClipboardPushActivity.KEY_DEVICE_ID, deviceId)
                        .putString(ClipboardPushActivity.KEY_DEVICE_NAME, deviceName)
                        .putString(ClipboardPushActivity.KEY_TARGETS_JSON, targetsJson)
                        .apply()
                    result.success(true)
                }
                "getDeviceModel" -> {
                    val mfg = (Build.MANUFACTURER ?: "").trim()
                    val model = (Build.MODEL ?: "").trim()
                    val name = when {
                        model.isEmpty() -> "Android Phone"
                        mfg.isNotEmpty() && !model.lowercase().startsWith(mfg.lowercase()) ->
                            "${mfg.replaceFirstChar { it.uppercase() }} $model"
                        else -> model
                    }
                    result.success(name)
                }
                "startKeepAlive" -> {
                    val subtitle = call.argument<String>("subtitle") ?: "接收服务运行中 · 端口 53320"
                    try {
                        KeepAliveService.start(this, subtitle)
                        result.success(true)
                    } catch (e: Exception) {
                        result.success(false)
                    }
                }
                "stopKeepAlive" -> {
                    try {
                        KeepAliveService.stop(this)
                    } catch (_: Exception) {
                    }
                    result.success(true)
                }
                "syncImagePolicy" -> {
                    val maxTempImages = call.argument<Int>("maxTempImages") ?: 10
                    val deleteAfterShare = call.argument<Boolean>("deleteAfterShare") ?: true
                    ioExecutor.execute {
                        val pruned = TempImageManager.savePolicy(this, maxTempImages, deleteAfterShare)
                        val remaining = TempImageManager.getTrackedCount(this)
                        mainHandler.post {
                            result.success(mapOf("pruned" to pruned, "trackedCount" to remaining))
                        }
                    }
                }
                "keepTempImageNative" -> {
                    val mediaUri = call.argument<String>("mediaUri")
                    val imagePath = call.argument<String>("imagePath")
                    val fileName = call.argument<String>("fileName")
                    val mimeType = call.argument<String>("mimeType") ?: "image/png"
                    ioExecutor.execute {
                        val savedUri = TempImageManager.keepImage(
                            this,
                            mediaUri = mediaUri,
                            previewPath = imagePath,
                            fileName = fileName,
                            mimeType = mimeType
                        )
                        val remaining = TempImageManager.getTrackedCount(this)
                        mainHandler.post {
                            result.success(
                                mapOf(
                                    "ok" to true,
                                    "mediaUri" to savedUri,
                                    "trackedCount" to remaining
                                )
                            )
                        }
                    }
                }
                "deleteTempImageNative" -> {
                    val mediaUri = call.argument<String>("mediaUri")
                    val imagePath = call.argument<String>("imagePath")
                    ioExecutor.execute {
                        val ok = TempImageManager.deleteImage(this, mediaUri, imagePath)
                        mainHandler.post { result.success(ok) }
                    }
                }
                "clearAllTempImagesNative" -> {
                    ioExecutor.execute {
                        val deleted = TempImageManager.clearAll(this)
                        mainHandler.post { result.success(deleted) }
                    }
                }
                "getTempImageCountNative" -> {
                    ioExecutor.execute {
                        val count = TempImageManager.getTrackedCount(this)
                        mainHandler.post { result.success(count) }
                    }
                }
                "syncImageMuteNative" -> {
                    val untilMs = (call.argument<Number>("untilMs"))?.toLong() ?: 0L
                    TempImageManager.setImageMuteUntil(this, untilMs, notifyFlutter = false)
                    result.success(true)
                }
                "getImageMuteUntilNative" -> {
                    result.success(TempImageManager.getImageMuteUntil(this))
                }
                "notifyFileOfferEvent" -> {
                    val offerId = call.argument<String>("offerId") ?: ""
                    val title = call.argument<String>("title") ?: "电脑文件"
                    val fileName = call.argument<String>("fileName") ?: "文件"
                    val subtitle = call.argument<String>("subtitle") ?: fileName
                    val downloadUrl = call.argument<String>("downloadUrl") ?: ""
                    val token = call.argument<String>("token") ?: ""
                    val senderName = call.argument<String>("senderName") ?: ""
                    val fileSize = (call.argument<Number>("fileSize"))?.toLong() ?: 0L
                    val mimeType = call.argument<String>("mimeType") ?: ""
                    val clipKind = call.argument<String>("clipKind") ?: "file"
                    val safTreeUri = call.argument<String>("safTreeUri") ?: ""
                    val notifId = showFileOfferNotification(
                        offerId = offerId,
                        title = title,
                        fileName = fileName,
                        subtitle = subtitle,
                        downloadUrl = downloadUrl,
                        token = token,
                        senderName = senderName,
                        fileSize = fileSize,
                        mimeType = mimeType,
                        clipKind = clipKind,
                        safTreeUri = safTreeUri
                    )
                    result.success(notifId)
                }
                "consumePendingOfferDecisions" -> {
                    result.success(drainPendingOfferDecisions())
                }
                "consumeNativeOfferResults" -> {
                    result.success(FileOfferDownloadService.drainCompletedResults(this))
                }
                "cancelNotificationNative" -> {
                    val notifId = call.argument<Int>("notifId") ?: -1
                    if (notifId > 0) {
                        try {
                            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                            nm.cancel(notifId)
                        } catch (_: Exception) {
                        }
                    }
                    result.success(true)
                }
                "notifyEvent" -> {
                    val title = call.argument<String>("title") ?: "LinkDrop"
                    val body = call.argument<String>("body") ?: ""
                    val openUri = call.argument<String>("openUri")
                    val mimeType = call.argument<String>("mimeType")
                    showEventNotification(title, body, openUri, mimeType)
                    result.success(true)
                }
                "notifyImageEvent" -> {
                    val title = call.argument<String>("title") ?: "LinkDrop"
                    val body = call.argument<String>("body") ?: ""
                    val imagePath = call.argument<String>("imagePath") ?: ""
                    val shareUriStr = call.argument<String>("shareUri")
                    val mimeType = call.argument<String>("mimeType") ?: "image/png"
                    val fileName = call.argument<String>("fileName") ?: File(imagePath).name
                    val deleteAfterShare = call.argument<Boolean>("deleteAfterShare")
                        ?: TempImageManager.isDeleteAfterShare(this)
                    ioExecutor.execute {
                        if (!shareUriStr.isNullOrEmpty() || imagePath.isNotEmpty()) {
                            TempImageManager.recordAndEnforceLimit(
                                this,
                                shareUriStr,
                                imagePath,
                                fileName
                            )
                        }
                        showImageNotification(
                            title,
                            body,
                            imagePath,
                            shareUriStr,
                            mimeType,
                            deleteAfterShare
                        )
                        mainHandler.post { result.success(true) }
                    }
                }
                "setClipboardNative" -> {
                    val text = call.argument<String>("text") ?: ""
                    try {
                        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                        cm.setPrimaryClip(ClipData.newPlainText("LinkDrop", text))
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                "saveImageToGalleryAndClipboardNative" -> {
                    val sourcePath = call.argument<String>("sourcePath") ?: ""
                    val fileName = call.argument<String>("fileName") ?: "screenshot_${System.currentTimeMillis()}.png"
                    val mimeType = call.argument<String>("mimeType") ?: "image/png"
                    val writeClipboard = call.argument<Boolean>("writeClipboard") ?: true
                    val trackAsTemp = call.argument<Boolean>("trackAsTemp") ?: true
                    if (sourcePath.isEmpty()) {
                        result.success(mapOf("ok" to false, "savedToGallery" to false))
                        return@setMethodCallHandler
                    }
                    ioExecutor.execute {
                        try {
                            val src = File(sourcePath)
                            if (!src.exists()) {
                                mainHandler.post {
                                    result.success(mapOf("ok" to false, "savedToGallery" to false))
                                }
                                return@execute
                            }
                            val mediaUri = saveImageToMediaStore(src, fileName, mimeType)
                            if (mediaUri != null && trackAsTemp) {
                                TempImageManager.recordAndEnforceLimit(
                                    this,
                                    mediaUri.toString(),
                                    null,
                                    fileName
                                )
                            }
                            val clipUri = mediaUri ?: stageForFileProvider(src, "clipboard_images")
                            if (writeClipboard && clipUri != null) {
                                mainHandler.post {
                                    val clipOk = try {
                                        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                                        cm.setPrimaryClip(
                                            ClipData.newUri(contentResolver, "LinkDrop Image", clipUri)
                                        )
                                        true
                                    } catch (_: Exception) {
                                        false
                                    }
                                    result.success(
                                        mapOf(
                                            "ok" to (mediaUri != null || clipOk),
                                            "mediaUri" to mediaUri?.toString(),
                                            "savedToGallery" to (mediaUri != null),
                                            "clipboardOk" to clipOk
                                        )
                                    )
                                }
                            } else {
                                mainHandler.post {
                                    result.success(
                                        mapOf(
                                            "ok" to (mediaUri != null),
                                            "mediaUri" to mediaUri?.toString(),
                                            "savedToGallery" to (mediaUri != null),
                                            "clipboardOk" to false
                                        )
                                    )
                                }
                            }
                        } catch (_: Exception) {
                            mainHandler.post {
                                result.success(mapOf("ok" to false, "savedToGallery" to false))
                            }
                        }
                    }
                }
                "setClipboardImageNative" -> {
                    val sourcePath = call.argument<String>("sourcePath") ?: ""
                    val existingUriStr = call.argument<String>("existingUri")
                    if (existingUriStr != null && existingUriStr.startsWith("content://")) {
                        try {
                            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                            cm.setPrimaryClip(
                                ClipData.newUri(contentResolver, "LinkDrop Image", Uri.parse(existingUriStr))
                            )
                            result.success(true)
                            return@setMethodCallHandler
                        } catch (_: Exception) {
                            // Fall through to FileProvider staging
                        }
                    }
                    if (sourcePath.isEmpty()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    ioExecutor.execute {
                        val contentUri = try {
                            val src = File(sourcePath)
                            if (src.exists()) stageForFileProvider(src, "clipboard_images") else null
                        } catch (_: Exception) {
                            null
                        }
                        if (contentUri == null) {
                            mainHandler.post { result.success(false) }
                            return@execute
                        }
                        mainHandler.post {
                            try {
                                val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                                cm.setPrimaryClip(
                                    ClipData.newUri(contentResolver, "LinkDrop Image", contentUri)
                                )
                                result.success(true)
                            } catch (_: Exception) {
                                result.success(false)
                            }
                        }
                    }
                }
                "shareFileNative" -> {
                    val sourcePath = call.argument<String>("sourcePath")
                    val existingUriStr = call.argument<String>("existingUri")
                    val mimeType = call.argument<String>("mimeType") ?: "*/*"
                    val deleteAfterShare = call.argument<Boolean>("deleteAfterShare") ?: false
                    if (deleteAfterShare && mimeType.startsWith("image/")) {
                        try {
                            val shareIntent = Intent(this, ImageShareActivity::class.java).apply {
                                putExtra(ImageShareActivity.EXTRA_IMAGE_PATH, sourcePath)
                                putExtra(ImageShareActivity.EXTRA_MEDIA_URI, existingUriStr)
                                putExtra(ImageShareActivity.EXTRA_MIME_TYPE, mimeType)
                                putExtra(ImageShareActivity.EXTRA_DELETE_AFTER_SHARE, true)
                                addFlags(Intent.FLAG_ACTIVITY_NO_ANIMATION)
                            }
                            startActivity(shareIntent)
                            result.success(true)
                        } catch (_: Exception) {
                            result.success(false)
                        }
                        return@setMethodCallHandler
                    }
                    ioExecutor.execute {
                        val shareUri: Uri? = when {
                            !existingUriStr.isNullOrEmpty() && existingUriStr.startsWith("content://") ->
                                Uri.parse(existingUriStr)
                            !sourcePath.isNullOrEmpty() && File(sourcePath).exists() ->
                                stageForFileProvider(File(sourcePath), "share_out")
                            else -> null
                        }
                        if (shareUri == null) {
                            mainHandler.post { result.success(false) }
                            return@execute
                        }
                        mainHandler.post {
                            try {
                                val sendIntent = Intent(Intent.ACTION_SEND).apply {
                                    type = if (mimeType.isBlank()) "*/*" else mimeType
                                    putExtra(Intent.EXTRA_STREAM, shareUri)
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                }
                                val chooser = Intent.createChooser(sendIntent, "分享到其他应用").apply {
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                }
                                startActivity(chooser)
                                result.success(true)
                            } catch (_: Exception) {
                                result.success(false)
                            }
                        }
                    }
                }
                "getInitialShare" -> {
                    flutterReadyForShares = true
                    val payload = pendingInitialShare
                    pendingInitialShare = null
                    result.success(payload)
                }
                "pickSafDirectory" -> {
                    if (pendingSafResult != null) {
                        result.error("BUSY", "Another directory picker is already open", null)
                        return@setMethodCallHandler
                    }
                    pendingSafResult = result
                    val pickerIntent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                        addFlags(
                            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                                Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
                        )
                    }
                    @Suppress("DEPRECATION")
                    startActivityForResult(pickerIntent, REQ_PICK_SAF_TREE)
                }
                "saveFileToSaf" -> {
                    val treeUriStr = call.argument<String>("treeUri")
                    val fileName = call.argument<String>("fileName")
                    val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                    val sourcePath = call.argument<String>("sourcePath")
                    if (treeUriStr.isNullOrEmpty() || fileName.isNullOrEmpty() || sourcePath.isNullOrEmpty()) {
                        result.error("INVALID_ARGS", "Missing SAF arguments", null)
                        return@setMethodCallHandler
                    }
                    ioExecutor.execute {
                        try {
                            val savedUri = writeFileToSafTree(
                                Uri.parse(treeUriStr),
                                fileName,
                                mimeType,
                                File(sourcePath)
                            )
                            mainHandler.post { result.success(savedUri) }
                        } catch (e: Exception) {
                            mainHandler.post { result.error("SAF_WRITE_FAILED", e.message, null) }
                        }
                    }
                }
                "pickFilesNative" -> {
                    if (pendingPickFilesResult != null) {
                        result.error("BUSY", "Another file picker is already open", null)
                        return@setMethodCallHandler
                    }
                    pendingPickFilesResult = result
                    val pickIntent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "*/*"
                        putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    @Suppress("DEPRECATION")
                    startActivityForResult(pickIntent, REQ_PICK_FILES)
                }
                "saveFileToDownloadsNative" -> {
                    val sourcePath = call.argument<String>("sourcePath") ?: ""
                    val fileName = call.argument<String>("fileName") ?: "file.bin"
                    val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                    if (sourcePath.isEmpty() || !File(sourcePath).exists()) {
                        result.success(null)
                        return@setMethodCallHandler
                    }
                    ioExecutor.execute {
                        val saved = saveFileToDownloadsMediaStore(File(sourcePath), fileName, mimeType)
                        mainHandler.post { result.success(saved?.toString()) }
                    }
                }
                "openFileNative" -> {
                    val pathOrUri = call.argument<String>("pathOrUri") ?: ""
                    val mimeType = call.argument<String>("mimeType") ?: ""
                    if (pathOrUri.isEmpty()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    openPathOrUriAsync(pathOrUri, mimeType) { ok ->
                        result.success(ok)
                    }
                }
                "deleteSavedFileNative" -> {
                    val pathOrUri = call.argument<String>("pathOrUri") ?: ""
                    val previewPath = call.argument<String>("previewPath")
                    if (pathOrUri.isEmpty() && previewPath.isNullOrEmpty()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    ioExecutor.execute {
                        val ok = deleteSavedFile(pathOrUri, previewPath)
                        mainHandler.post { result.success(ok) }
                    }
                }
                "closeToPreviousApp" -> {
                    moveTaskToBack(true)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun deleteSavedFile(pathOrUri: String, previewPath: String?): Boolean {
        return try {
            if (pathOrUri.startsWith("content://media/") && pathOrUri.contains("/images/")) {
                return TempImageManager.deleteImage(this, pathOrUri, previewPath, forceManual = true)
            }
            var deleted = false
            if (pathOrUri.startsWith("content://")) {
                val uri = Uri.parse(pathOrUri)
                deleted = try {
                    if (DocumentsContract.isDocumentUri(this, uri)) {
                        DocumentsContract.deleteDocument(contentResolver, uri)
                    } else {
                        contentResolver.delete(uri, null, null) > 0
                    }
                } catch (_: Exception) {
                    try {
                        contentResolver.delete(uri, null, null) > 0
                    } catch (_: Exception) {
                        false
                    }
                }
            } else if (pathOrUri.isNotEmpty()) {
                val f = File(pathOrUri)
                deleted = !f.exists() || f.delete()
            }
            if (!previewPath.isNullOrEmpty()) {
                try {
                    val pf = File(previewPath)
                    if (pf.exists()) pf.delete()
                } catch (_: Exception) {
                }
            }
            deleted
        } catch (_: Exception) {
            false
        }
    }

    private fun stageForFileProvider(src: File, subDir: String): Uri? {
        return try {
            val dir = File(cacheDir, subDir).apply {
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
            FileProvider.getUriForFile(this, "$packageName.fileprovider", dest)
        } catch (_: Exception) {
            null
        }
    }

    private fun saveFileToDownloadsMediaStore(
        sourceFile: File,
        fileName: String,
        mimeType: String
    ): Uri? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
        val guessed = resolveMimeType(null, fileName, mimeType)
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
        val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: return null
        return try {
            contentResolver.openOutputStream(uri)?.use { out ->
                FileInputStream(sourceFile).use { input ->
                    input.copyTo(out, 64 * 1024)
                    out.flush()
                }
            } ?: throw IllegalStateException("openOutputStream returned null")
            values.clear()
            values.put(MediaStore.Downloads.IS_PENDING, 0)
            contentResolver.update(uri, values, null, null)
            uri
        } catch (_: Exception) {
            try {
                contentResolver.delete(uri, null, null)
            } catch (_: Exception) {
            }
            null
        }
    }

    private fun resolveMimeType(uri: Uri?, pathOrName: String, hintMime: String): String {
        val cleanHint = hintMime.trim()
        if (cleanHint.isNotEmpty() && cleanHint != "application/octet-stream" && cleanHint != "*/*") {
            return cleanHint
        }
        if (uri != null) {
            try {
                val crType = contentResolver.getType(uri)
                if (!crType.isNullOrBlank() && crType != "application/octet-stream" && crType != "*/*") {
                    return crType
                }
            } catch (_: Exception) {
            }
        }
        val candidateName = when {
            pathOrName.startsWith("content://") && uri != null -> queryDisplayName(uri) ?: ""
            else -> pathOrName
        }
        val ext = candidateName.substringAfterLast('.', "").lowercase()
        if (ext.isNotEmpty() && ext.length <= 8) {
            val mapped = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            if (!mapped.isNullOrBlank() && mapped != "application/octet-stream") {
                return mapped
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
        return if (cleanHint.isNotEmpty()) cleanHint else "*/*"
    }

    private fun openPathOrUriAsync(pathOrUri: String, mimeType: String, onDone: ((Boolean) -> Unit)? = null) {
        ioExecutor.execute {
            val resolvedUri: Uri? = when {
                pathOrUri.startsWith("content://") -> Uri.parse(pathOrUri)
                File(pathOrUri).exists() -> stageForFileProvider(File(pathOrUri), "open_out")
                else -> null
            }
            if (resolvedUri == null) {
                mainHandler.post { onDone?.invoke(false) }
                return@execute
            }
            val resolvedMime = resolveMimeType(resolvedUri, pathOrUri, mimeType)
            mainHandler.post {
                val ok = launchOpenFileIntent(resolvedUri, resolvedMime)
                onDone?.invoke(ok)
            }
        }
    }

    private fun launchOpenFileIntent(uri: Uri, mimeType: String): Boolean {
        val effectiveMime = if (mimeType.isBlank()) "*/*" else mimeType
        val selfComponent = ComponentName(this, MainActivity::class.java)

        fun buildViewIntent(type: String): Intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, type)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }

        fun launchChooser(type: String): Boolean {
            val target = buildViewIntent(type)
            val chooser = Intent.createChooser(target, "选择打开方式").apply {
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    putExtra(Intent.EXTRA_EXCLUDE_COMPONENTS, arrayOf(selfComponent))
                }
            }
            return try {
                startActivity(chooser)
                true
            } catch (_: Exception) {
                false
            }
        }

        val viewIntent = buildViewIntent(effectiveMime)
        // If the user has an explicit external default app for a concrete MIME type,
        // open directly; never route back into LinkDrop itself.
        if (effectiveMime != "*/*" && effectiveMime != "application/octet-stream") {
            val resolved = try {
                packageManager.resolveActivity(viewIntent, PackageManager.MATCH_DEFAULT_ONLY)
            } catch (_: Exception) {
                null
            }
            val resolvedPkg = resolved?.activityInfo?.packageName
            if (!resolvedPkg.isNullOrEmpty() &&
                resolvedPkg != packageName &&
                resolvedPkg != "android"
            ) {
                try {
                    startActivity(viewIntent)
                    return true
                } catch (_: Exception) {
                }
            }
            // Check whether any external app supports this concrete MIME type; if not,
            // widen to "*/*" so the chooser still shows available file viewers.
            val candidates = try {
                packageManager.queryIntentActivities(viewIntent, PackageManager.MATCH_DEFAULT_ONLY)
                    .filter { it.activityInfo?.packageName != packageName }
            } catch (_: Exception) {
                emptyList()
            }
            if (candidates.isNotEmpty() && launchChooser(effectiveMime)) {
                return true
            }
        }
        return launchChooser("*/*")
    }

    private fun saveImageToMediaStore(sourceFile: File, fileName: String, mimeType: String): Uri? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
        val effectiveMime = if (mimeType.startsWith("image/")) mimeType else "image/png"
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, fileName)
            put(MediaStore.Images.Media.MIME_TYPE, effectiveMime)
            put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/LinkDrop")
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val uri = contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
            ?: return null
        return try {
            contentResolver.openOutputStream(uri)?.use { out ->
                FileInputStream(sourceFile).use { input ->
                    input.copyTo(out, 64 * 1024)
                    out.flush()
                }
            } ?: throw IllegalStateException("openOutputStream returned null")
            values.clear()
            values.put(MediaStore.Images.Media.IS_PENDING, 0)
            contentResolver.update(uri, values, null, null)
            uri
        } catch (_: Exception) {
            try {
                contentResolver.delete(uri, null, null)
            } catch (_: Exception) {
            }
            null
        }
    }

    private fun decodeSampledBitmap(path: String, maxDim: Int = 960): Bitmap? {
        return try {
            val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(path, opts)
            if (opts.outWidth <= 0 || opts.outHeight <= 0) return null
            var sample = 1
            while (opts.outWidth / sample > maxDim || opts.outHeight / sample > maxDim) {
                sample *= 2
            }
            val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sample }
            BitmapFactory.decodeFile(path, decodeOpts)
        } catch (_: Exception) {
            null
        }
    }

    private fun createRoundedThumbnail(src: Bitmap, sizePx: Int, radiusPx: Float): Bitmap {
        val output = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(output)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        val rect = RectF(0f, 0f, sizePx.toFloat(), sizePx.toFloat())
        canvas.drawRoundRect(rect, radiusPx, radiusPx, paint)
        paint.xfermode = PorterDuffXfermode(PorterDuff.Mode.SRC_IN)

        val srcW = src.width
        val srcH = src.height
        val cropSize = minOf(srcW, srcH)
        val left = (srcW - cropSize) / 2
        val top = (srcH - cropSize) / 2
        val srcRect = Rect(left, top, left + cropSize, top + cropSize)
        val dstRect = Rect(0, 0, sizePx, sizePx)
        canvas.drawBitmap(src, srcRect, dstRect, paint)
        return output
    }

    private fun createRoundedPreview(src: Bitmap, radiusPx: Float): Bitmap {
        val maxW = 520
        val maxH = 280
        val scale = minOf(maxW.toFloat() / src.width, maxH.toFloat() / src.height, 1f)
        val w = (src.width * scale).toInt().coerceAtLeast(1)
        val h = (src.height * scale).toInt().coerceAtLeast(1)
        val scaled = if (w != src.width || h != src.height) {
            Bitmap.createScaledBitmap(src, w, h, true)
        } else {
            src
        }
        val output = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(output)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        canvas.drawRoundRect(RectF(0f, 0f, w.toFloat(), h.toFloat()), radiusPx, radiusPx, paint)
        paint.xfermode = PorterDuffXfermode(PorterDuff.Mode.SRC_IN)
        canvas.drawBitmap(scaled, 0f, 0f, paint)
        return output
    }

    private fun showImageNotification(
        title: String,
        body: String,
        imagePath: String,
        shareUriStr: String?,
        mimeType: String,
        deleteAfterShare: Boolean
    ) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
            ) {
                return
            }
            KeepAliveService.ensureChannels(this)
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            // Use a dedicated ID and cancel before reposting so each new screenshot pops up
            // cleanly as a fresh floating heads-up banner without piling into an auto-group.
            val notifId = 2100
            nm.cancel(notifId)
            val reqSalt = eventNotifCounter.incrementAndGet()
            val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)

            val openIntent = Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val openPi = PendingIntent.getActivity(this, reqSalt, openIntent, piFlags)

            val shareIntent = Intent(this, ImageShareActivity::class.java).apply {
                putExtra(ImageShareActivity.EXTRA_NOTIF_ID, notifId)
                putExtra(ImageShareActivity.EXTRA_IMAGE_PATH, imagePath)
                putExtra(ImageShareActivity.EXTRA_MEDIA_URI, shareUriStr)
                putExtra(ImageShareActivity.EXTRA_MIME_TYPE, mimeType)
                putExtra(ImageShareActivity.EXTRA_DELETE_AFTER_SHARE, deleteAfterShare)
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_NO_ANIMATION
            }
            val sharePi = PendingIntent.getActivity(this, reqSalt + 10000, shareIntent, piFlags)

            val keepIntent = Intent(this, ImageActionReceiver::class.java).apply {
                action = ImageActionReceiver.ACTION_KEEP_IMAGE
                putExtra(ImageActionReceiver.EXTRA_NOTIF_ID, notifId)
                putExtra(ImageActionReceiver.EXTRA_MEDIA_URI, shareUriStr)
                putExtra(ImageActionReceiver.EXTRA_IMAGE_PATH, imagePath)
                putExtra(ImageActionReceiver.EXTRA_MIME_TYPE, mimeType)
            }
            val keepPi = PendingIntent.getBroadcast(this, reqSalt + 15000, keepIntent, piFlags)

            val deleteIntent = Intent(this, ImageDeleteMuteActivity::class.java).apply {
                putExtra(ImageDeleteMuteActivity.EXTRA_NOTIF_ID, notifId)
                putExtra(ImageDeleteMuteActivity.EXTRA_MEDIA_URI, shareUriStr)
                putExtra(ImageDeleteMuteActivity.EXTRA_IMAGE_PATH, imagePath)
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_NO_ANIMATION
            }
            val deletePi = PendingIntent.getActivity(this, reqSalt + 20000, deleteIntent, piFlags)

            val density = resources.displayMetrics.density
            var roundedThumb: Bitmap? = null
            var roundedPreview: Bitmap? = null
            if (imagePath.isNotEmpty() && File(imagePath).exists()) {
                val decoded = decodeSampledBitmap(imagePath, 560)
                if (decoded != null) {
                    roundedThumb = createRoundedThumbnail(
                        decoded,
                        (44 * density).toInt().coerceAtLeast(88),
                        11 * density
                    )
                    roundedPreview = createRoundedPreview(decoded, 12 * density)
                }
            }

            val compactView = RemoteViews(packageName, R.layout.notification_image_compact).apply {
                setTextViewText(R.id.notif_title, title)
                setTextViewText(R.id.notif_subtitle, body)
                if (roundedThumb != null) {
                    setImageViewBitmap(R.id.notif_thumb, roundedThumb)
                } else {
                    setImageViewResource(R.id.notif_thumb, R.mipmap.ic_launcher)
                }
                setOnClickPendingIntent(R.id.notif_btn_share, sharePi)
                setOnClickPendingIntent(R.id.notif_btn_keep, keepPi)
                setOnClickPendingIntent(R.id.notif_btn_delete, deletePi)
            }

            val expandedView = RemoteViews(packageName, R.layout.notification_image_expanded).apply {
                setTextViewText(R.id.notif_title, title)
                setTextViewText(R.id.notif_subtitle, body)
                if (roundedThumb != null) {
                    setImageViewBitmap(R.id.notif_thumb, roundedThumb)
                } else {
                    setImageViewResource(R.id.notif_thumb, R.mipmap.ic_launcher)
                }
                if (roundedPreview != null) {
                    setImageViewBitmap(R.id.notif_big_image, roundedPreview)
                }
                setOnClickPendingIntent(R.id.notif_btn_share, sharePi)
                setOnClickPendingIntent(R.id.notif_btn_keep, keepPi)
                setOnClickPendingIntent(R.id.notif_btn_delete, deletePi)
            }

            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, KeepAliveService.EVENTS_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this)
                    .setPriority(Notification.PRIORITY_HIGH)
                    .setDefaults(Notification.DEFAULT_ALL)
            }
            builder
                .setContentTitle(title)
                .setContentText(body)
                .setSmallIcon(R.drawable.ic_stat_linkdrop)
                .setAutoCancel(true)
                .setOnlyAlertOnce(false)
                .setGroup("linkdrop_screenshot_popup")
                .setGroupAlertBehavior(Notification.GROUP_ALERT_ALL)
                .setContentIntent(openPi)
                .setCustomContentView(compactView)
                .setCustomBigContentView(expandedView)
                .setCustomHeadsUpContentView(compactView)

            nm.notify(notifId, builder.build())
        } catch (_: Exception) {
            showEventNotification(title, body)
        }
    }

    private fun showFileOfferNotification(
        offerId: String,
        title: String,
        fileName: String,
        subtitle: String,
        downloadUrl: String = "",
        token: String = "",
        senderName: String = "",
        fileSize: Long = 0L,
        mimeType: String = "",
        clipKind: String = "file",
        safTreeUri: String = ""
    ): Int {
        val notifId = eventNotifCounter.incrementAndGet()
        if (offerId.isNotBlank() && downloadUrl.isNotBlank()) {
            FileOfferDownloadService.saveOfferMetadata(
                context = this,
                offerId = offerId,
                downloadUrl = downloadUrl,
                token = token,
                fileName = fileName,
                senderName = senderName,
                fileSize = fileSize,
                mimeType = mimeType,
                clipKind = clipKind,
                safTreeUri = safTreeUri
            )
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
            ) {
                return -1
            }
            KeepAliveService.ensureChannels(this)
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)

            val openIntent = Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val openPi = PendingIntent.getActivity(this, notifId, openIntent, piFlags)

            val acceptIntent = Intent(this, ImageActionReceiver::class.java).apply {
                action = ImageActionReceiver.ACTION_ACCEPT_FILE_OFFER
                data = Uri.parse("linkdrop://file-offer/accept/${Uri.encode(offerId)}/$notifId")
                putExtra(ImageActionReceiver.EXTRA_NOTIF_ID, notifId)
                putExtra(ImageActionReceiver.EXTRA_OFFER_ID, offerId)
                putExtra(ImageActionReceiver.EXTRA_FILE_NAME, fileName)
                if (downloadUrl.isNotBlank()) {
                    putExtra(FileOfferDownloadService.EXTRA_DOWNLOAD_URL, downloadUrl)
                    putExtra(FileOfferDownloadService.EXTRA_TOKEN, token)
                    putExtra(FileOfferDownloadService.EXTRA_SENDER_NAME, senderName)
                    putExtra(FileOfferDownloadService.EXTRA_FILE_SIZE, fileSize)
                    putExtra(FileOfferDownloadService.EXTRA_MIME_TYPE, mimeType)
                    putExtra(FileOfferDownloadService.EXTRA_CLIP_KIND, clipKind)
                    putExtra(FileOfferDownloadService.EXTRA_SAF_TREE_URI, safTreeUri)
                }
            }
            val acceptPi = PendingIntent.getBroadcast(this, notifId + 30000, acceptIntent, piFlags)

            val declineIntent = Intent(this, ImageActionReceiver::class.java).apply {
                action = ImageActionReceiver.ACTION_DECLINE_FILE_OFFER
                data = Uri.parse("linkdrop://file-offer/decline/${Uri.encode(offerId)}/$notifId")
                putExtra(ImageActionReceiver.EXTRA_NOTIF_ID, notifId)
                putExtra(ImageActionReceiver.EXTRA_OFFER_ID, offerId)
                putExtra(ImageActionReceiver.EXTRA_FILE_NAME, fileName)
            }
            val declinePi = PendingIntent.getBroadcast(this, notifId + 40000, declineIntent, piFlags)

            val view = RemoteViews(packageName, R.layout.notification_file_offer).apply {
                setTextViewText(R.id.offer_title, title)
                setTextViewText(R.id.offer_subtitle, subtitle)
                setOnClickPendingIntent(R.id.offer_btn_accept, acceptPi)
                setOnClickPendingIntent(R.id.offer_btn_decline, declinePi)
            }

            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, KeepAliveService.EVENTS_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this)
                    .setPriority(Notification.PRIORITY_HIGH)
                    .setDefaults(Notification.DEFAULT_ALL)
            }
            builder
                .setContentTitle(title)
                .setContentText(subtitle)
                .setSmallIcon(R.drawable.ic_stat_linkdrop)
                .setAutoCancel(false)
                .setOnlyAlertOnce(false)
                .setGroup("linkdrop_file_offer_$notifId")
                .setGroupAlertBehavior(Notification.GROUP_ALERT_ALL)
                .setContentIntent(openPi)
                .setCustomContentView(view)
                .setCustomBigContentView(view)
                .setCustomHeadsUpContentView(view)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                builder
                    .addAction(Notification.Action.Builder(null, "接收", acceptPi).build())
                    .addAction(Notification.Action.Builder(null, "忽略", declinePi).build())
            }

            nm.notify(notifId, builder.build())
        } catch (_: Exception) {
            showEventNotification(title, subtitle)
        }
        return notifId
    }

    private fun showEventNotification(
        title: String,
        body: String,
        openUriStr: String? = null,
        mimeType: String? = null
    ) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
            ) {
                return
            }
            KeepAliveService.ensureChannels(this)
            val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
            val reqCode = eventNotifCounter.incrementAndGet()

            val finalIntent = if (!openUriStr.isNullOrEmpty()) {
                Intent(this, MainActivity::class.java).apply {
                    action = ACTION_OPEN_SAVED_FILE
                    putExtra(EXTRA_OPEN_URI, openUriStr)
                    putExtra(EXTRA_OPEN_MIME, mimeType ?: "")
                    flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                }
            } else {
                Intent(this, MainActivity::class.java).apply {
                    flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                }
            }
            val pi = PendingIntent.getActivity(this, reqCode, finalIntent, piFlags)

            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, KeepAliveService.EVENTS_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this)
            }
            val notif = builder
                .setContentTitle(title)
                .setContentText(body)
                .setStyle(Notification.BigTextStyle().bigText(body))
                .setSmallIcon(R.drawable.ic_stat_linkdrop)
                .setAutoCancel(true)
                .setContentIntent(pi)
                .build()
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.notify(reqCode, notif)
        } catch (_: Exception) {
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_POST_NOTIF &&
            grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        ) {
            KeepAliveService.repostIfEnabled(this)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_PICK_SAF_TREE) {
            val callback = pendingSafResult
            pendingSafResult = null
            if (callback == null) return

            if (resultCode != Activity.RESULT_OK || data?.data == null) {
                callback.success(null)
                return
            }
            val treeUri = data.data!!
            try {
                val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                contentResolver.takePersistableUriPermission(treeUri, flags)
            } catch (_: SecurityException) {
            }
            val displayName = try {
                DocumentsContract.getTreeDocumentId(treeUri)
            } catch (_: Exception) {
                treeUri.lastPathSegment ?: treeUri.toString()
            }
            callback.success(
                mapOf(
                    "treeUri" to treeUri.toString(),
                    "displayName" to displayName
                )
            )
            return
        }
        if (requestCode == REQ_PICK_FILES) {
            val callback = pendingPickFilesResult
            pendingPickFilesResult = null
            if (callback == null) return

            if (resultCode != Activity.RESULT_OK || data == null) {
                callback.success(emptyList<Map<String, Any>>())
                return
            }

            val uris = mutableListOf<Uri>()
            val clipData = data.clipData
            if (clipData != null) {
                for (i in 0 until clipData.itemCount) {
                    val u = clipData.getItemAt(i).uri
                    if (u != null) uris.add(u)
                }
            } else {
                val single = data.data
                if (single != null) uris.add(single)
            }

            if (uris.isEmpty()) {
                callback.success(emptyList<Map<String, Any>>())
                return
            }

            ioExecutor.execute {
                val stagingDir = File(cacheDir, "picked_outgoing").apply {
                    if (exists()) {
                        listFiles()?.forEach { old ->
                            if (System.currentTimeMillis() - old.lastModified() > 3600_000L) {
                                old.delete()
                            }
                        }
                    } else {
                        mkdirs()
                    }
                }
                val staged = mutableListOf<Map<String, Any>>()
                for ((idx, uri) in uris.withIndex()) {
                    try {
                        val info = stageSharedUri(uri, stagingDir, idx)
                        if (info != null) staged.add(info)
                    } catch (_: Exception) {
                    }
                }
                mainHandler.post { callback.success(staged) }
            }
        }
    }

    private fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action ?: return
        if (action == ACTION_OPEN_SAVED_FILE) {
            val openUri = intent.getStringExtra(EXTRA_OPEN_URI) ?: ""
            val openMime = intent.getStringExtra(EXTRA_OPEN_MIME) ?: ""
            intent.action = null
            if (openUri.isNotEmpty()) {
                openPathOrUriAsync(openUri, openMime)
            }
            return
        }
        if (action != Intent.ACTION_SEND &&
            action != Intent.ACTION_SEND_MULTIPLE &&
            action != Intent.ACTION_VIEW
        ) {
            return
        }

        val sharedText = if (action == Intent.ACTION_SEND) {
            intent.getStringExtra(Intent.EXTRA_TEXT)
        } else {
            null
        }
        val uris = mutableListOf<Uri>()
        when (action) {
            Intent.ACTION_SEND -> {
                val singleUri = getParcelableExtraCompat(intent, Intent.EXTRA_STREAM, Uri::class.java)
                if (singleUri != null) uris.add(singleUri)
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                val multi = getParcelableArrayListExtraCompat(intent, Intent.EXTRA_STREAM, Uri::class.java)
                if (multi != null) uris.addAll(multi)
            }
            Intent.ACTION_VIEW -> {
                val viewUri = intent.data
                if (viewUri != null && (viewUri.scheme == "content" || viewUri.scheme == "file")) {
                    uris.add(viewUri)
                }
            }
        }

        if (uris.isEmpty() && sharedText.isNullOrEmpty()) return

        ioExecutor.execute {
            val stagedFiles = mutableListOf<Map<String, Any>>()
            val stagingDir = File(cacheDir, "shared_incoming").apply {
                if (exists()) {
                    listFiles()?.forEach { old ->
                        if (System.currentTimeMillis() - old.lastModified() > 3600_000L) {
                            old.delete()
                        }
                    }
                } else {
                    mkdirs()
                }
            }

            for ((index, uri) in uris.withIndex()) {
                try {
                    val fileInfo = stageSharedUri(uri, stagingDir, index)
                    if (fileInfo != null) stagedFiles.add(fileInfo)
                } catch (_: Exception) {
                }
            }

            val payload = mutableMapOf<String, Any?>()
            if (!sharedText.isNullOrEmpty()) {
                payload["text"] = sharedText
            }
            payload["files"] = stagedFiles

            mainHandler.post {
                if (flutterReadyForShares && methodChannel != null) {
                    methodChannel?.invokeMethod("onShareReceived", payload)
                } else {
                    pendingInitialShare = payload
                }
            }
        }
    }

    private fun stageSharedUri(uri: Uri, stagingDir: File, index: Int): Map<String, Any>? {
        val originalName = queryDisplayName(uri) ?: "shared_${System.currentTimeMillis()}_$index"
        val safeName = originalName.replace(Regex("[/\\\\:*?\"<>|\\x00-\\x1f]"), "_")
        val mimeType = contentResolver.getType(uri) ?: "application/octet-stream"
        val outFile = File(stagingDir, "${System.currentTimeMillis()}_${index}_$safeName")

        contentResolver.openInputStream(uri)?.use { input ->
            FileOutputStream(outFile).use { output ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val read = input.read(buffer)
                    if (read <= 0) break
                    output.write(buffer, 0, read)
                }
                output.flush()
            }
        } ?: return null

        return mapOf(
            "path" to outFile.absolutePath,
            "name" to safeName,
            "size" to outFile.length(),
            "mimeType" to mimeType
        )
    }

    private fun queryDisplayName(uri: Uri): String? {
        if (uri.scheme == "file") {
            return uri.lastPathSegment
        }
        return try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                val col = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (col >= 0 && cursor.moveToFirst()) cursor.getString(col) else null
            }
        } catch (_: Exception) {
            uri.lastPathSegment
        }
    }

    private fun writeFileToSafTree(
        treeUri: Uri,
        fileName: String,
        mimeType: String,
        sourceFile: File
    ): String {
        val parentDocId = DocumentsContract.getTreeDocumentId(treeUri)
        val parentDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentDocId)
        val effectiveMime = if (mimeType.isBlank()) "application/octet-stream" else mimeType
        val createdDocUri = DocumentsContract.createDocument(
            contentResolver,
            parentDocUri,
            effectiveMime,
            fileName
        ) ?: throw IllegalStateException("Failed to create SAF document for $fileName")

        contentResolver.openOutputStream(createdDocUri, "w")?.use { output ->
            FileInputStream(sourceFile).use { input ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val read = input.read(buffer)
                    if (read <= 0) break
                    output.write(buffer, 0, read)
                }
                output.flush()
            }
        } ?: throw IllegalStateException("Unable to open SAF output stream")

        return createdDocUri.toString()
    }

    private fun <T : Parcelable> getParcelableExtraCompat(intent: Intent, key: String, clazz: Class<T>): T? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(key, clazz)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(key)
        }
    }

    private fun <T : Parcelable> getParcelableArrayListExtraCompat(
        intent: Intent,
        key: String,
        clazz: Class<T>
    ): ArrayList<T>? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableArrayListExtra(key, clazz)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableArrayListExtra(key)
        }
    }

    override fun onDestroy() {
        // Keep the singleton FlutterEngine, activeChannel, and sharedIoExecutor alive
        // so KeepAlive background WebSocket transfers/offers continue working seamlessly
        // when the UI Activity is closed or replaced by HyperOS floating/share windows.
        if (activeActivityRef?.get() === this) {
            activeActivityRef = null
        }
        super.onDestroy()
    }
}
