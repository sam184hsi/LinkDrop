package dev.linkdrop.linkdrop

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.widget.Toast
import java.util.concurrent.Executors

/**
 * Handles background actions for temporary screenshot notifications:
 * 1) ACTION_KEEP_IMAGE   — triggered by the Save icon button on the popup banner:
 *    marks the photo as permanently saved (exempt from 10-image limit & delete-after-share).
 * 2) ACTION_DELETE_IMAGE — triggered by the Delete icon button on the popup banner.
 * 3) ACTION_SHARE_CHOSEN — triggered by Android's Share Sheet IntentSender only after the user
 *    actually picks a target app (e.g., WeChat), deleting unkept temporary Gallery photos.
 */
class ImageActionReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_KEEP_IMAGE = "dev.linkdrop.linkdrop.ACTION_KEEP_IMAGE"
        const val ACTION_DELETE_IMAGE = "dev.linkdrop.linkdrop.ACTION_DELETE_IMAGE"
        const val ACTION_SHARE_CHOSEN = "dev.linkdrop.linkdrop.ACTION_SHARE_CHOSEN"
        const val ACTION_ACCEPT_FILE_OFFER = "dev.linkdrop.linkdrop.ACTION_ACCEPT_FILE_OFFER"
        const val ACTION_DECLINE_FILE_OFFER = "dev.linkdrop.linkdrop.ACTION_DECLINE_FILE_OFFER"

        const val EXTRA_NOTIF_ID = "notif_id"
        const val EXTRA_MEDIA_URI = "media_uri"
        const val EXTRA_IMAGE_PATH = "image_path"
        const val EXTRA_MIME_TYPE = "mime_type"
        const val EXTRA_DELETE_AFTER_SHARE = "delete_after_share"
        const val EXTRA_OFFER_ID = "offer_id"
        const val EXTRA_FILE_NAME = "file_name"

        private val executor = Executors.newSingleThreadExecutor()
        private val mainHandler = Handler(Looper.getMainLooper())
    }

    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        val appCtx = context.applicationContext
        val notifId = intent.getIntExtra(EXTRA_NOTIF_ID, -1)
        val mediaUri = intent.getStringExtra(EXTRA_MEDIA_URI)
        val imagePath = intent.getStringExtra(EXTRA_IMAGE_PATH)
        val mimeType = intent.getStringExtra(EXTRA_MIME_TYPE) ?: "image/png"

        if (notifId > 0) {
            try {
                val nm = appCtx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                nm.cancel(notifId)
            } catch (_: Exception) {
            }
        }

        when (action) {
            ACTION_KEEP_IMAGE -> {
                val pending = goAsync()
                executor.execute {
                    try {
                        TempImageManager.keepImage(
                            appCtx,
                            mediaUri = mediaUri,
                            previewPath = imagePath,
                            mimeType = mimeType
                        )
                        mainHandler.post {
                            Toast.makeText(
                                appCtx,
                                "已永久保存到相册（不受上限与分享删除影响）",
                                Toast.LENGTH_SHORT
                            ).show()
                        }
                    } finally {
                        pending.finish()
                    }
                }
            }
            ACTION_DELETE_IMAGE -> {
                val pending = goAsync()
                executor.execute {
                    try {
                        TempImageManager.deleteImage(
                            appCtx,
                            mediaUri = mediaUri,
                            previewPath = imagePath,
                            forceManual = true
                        )
                        mainHandler.post {
                            Toast.makeText(appCtx, "已删除临时截图", Toast.LENGTH_SHORT).show()
                        }
                    } finally {
                        pending.finish()
                    }
                }
            }
            ACTION_SHARE_CHOSEN -> {
                val shouldDelete = intent.getBooleanExtra(
                    EXTRA_DELETE_AFTER_SHARE,
                    TempImageManager.isDeleteAfterShare(appCtx)
                )
                if (!shouldDelete) return
                val pending = goAsync()
                executor.execute {
                    try {
                        val deleted = TempImageManager.deleteImage(
                            appCtx,
                            mediaUri = mediaUri,
                            previewPath = imagePath,
                            forceManual = false
                        )
                        if (deleted) {
                            mainHandler.post {
                                Toast.makeText(
                                    appCtx,
                                    "已分享并自动清理相册中的临时截图",
                                    Toast.LENGTH_SHORT
                                ).show()
                            }
                        }
                    } finally {
                        pending.finish()
                    }
                }
            }
            ACTION_ACCEPT_FILE_OFFER -> {
                val offerId = intent.getStringExtra(EXTRA_OFFER_ID) ?: return
                val fileName = intent.getStringExtra(EXTRA_FILE_NAME) ?: "文件"
                val downloadUrl = intent.getStringExtra(FileOfferDownloadService.EXTRA_DOWNLOAD_URL)
                val saved = if (downloadUrl.isNullOrBlank()) {
                    FileOfferDownloadService.lookupSavedOffer(appCtx, offerId)
                } else {
                    null
                }
                if (!downloadUrl.isNullOrBlank() || saved != null) {
                    // Reliable native background download: works even if Flutter Activity/process
                    // was killed, frozen, or rebuilt!
                    FileOfferDownloadService.startDownload(appCtx, intent)
                    // Notify live Flutter (if running) to clear the pending offer banner cleanly.
                    MainActivity.notifyFileOfferDecision(
                        offerId = offerId,
                        accepted = true,
                        fileName = fileName,
                        handledNatively = true
                    )
                    mainHandler.post {
                        Toast.makeText(appCtx, "正在后台接收 $fileName...", Toast.LENGTH_SHORT).show()
                    }
                } else {
                    val pending = goAsync()
                    MainActivity.notifyFileOfferDecision(
                        offerId = offerId,
                        accepted = true,
                        fileName = fileName,
                        handledNatively = false
                    ) {
                        try {
                            pending.finish()
                        } catch (_: Exception) {
                        }
                    }
                    mainHandler.post {
                        Toast.makeText(appCtx, "正在接收 $fileName...", Toast.LENGTH_SHORT).show()
                    }
                }
            }
            ACTION_DECLINE_FILE_OFFER -> {
                val offerId = intent.getStringExtra(EXTRA_OFFER_ID) ?: return
                val fileName = intent.getStringExtra(EXTRA_FILE_NAME) ?: "文件"
                FileOfferDownloadService.removeSavedOffer(appCtx, offerId)
                val pending = goAsync()
                MainActivity.notifyFileOfferDecision(
                    offerId = offerId,
                    accepted = false,
                    fileName = fileName,
                    handledNatively = false
                ) {
                    try {
                        pending.finish()
                    } catch (_: Exception) {
                    }
                }
                mainHandler.post {
                    Toast.makeText(appCtx, "已忽略 $fileName", Toast.LENGTH_SHORT).show()
                }
            }
        }
    }
}
