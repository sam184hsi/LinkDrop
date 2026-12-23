package dev.linkdrop.linkdrop

import android.app.Activity
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.Toast
import java.util.concurrent.Executors

/**
 * Translucent zero-animation Activity launched when tapping the right-side Share Arrow
 * on the screenshot popup notification (or the in-app Share button).
 *
 * Stages a safe FileProvider copy and opens Android's system Share Sheet with a
 * chosen-component IntentSender callback so that if "分享后自动删除" is enabled,
 * the Gallery entry is automatically cleaned up the instant a target app is selected
 * (and kept intact if the user cancels the share sheet).
 */
class ImageShareActivity : Activity() {
    companion object {
        const val EXTRA_NOTIF_ID = "notif_id"
        const val EXTRA_IMAGE_PATH = "image_path"
        const val EXTRA_MEDIA_URI = "media_uri"
        const val EXTRA_MIME_TYPE = "mime_type"
        const val EXTRA_DELETE_AFTER_SHARE = "delete_after_share"

        private val executor = Executors.newSingleThreadExecutor()
        private val mainHandler = Handler(Looper.getMainLooper())
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(OVERRIDE_TRANSITION_OPEN, 0, 0)
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }

        val notifId = intent.getIntExtra(EXTRA_NOTIF_ID, -1)
        val imagePath = intent.getStringExtra(EXTRA_IMAGE_PATH)
        val mediaUri = intent.getStringExtra(EXTRA_MEDIA_URI)
        val mimeType = intent.getStringExtra(EXTRA_MIME_TYPE) ?: "image/png"
        val deleteAfterShare = intent.getBooleanExtra(
            EXTRA_DELETE_AFTER_SHARE,
            TempImageManager.isDeleteAfterShare(this)
        )

        if (notifId > 0) {
            try {
                val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                nm.cancel(notifId)
            } catch (_: Exception) {
            }
        }

        val appCtx = applicationContext
        executor.execute {
            val shareUri = TempImageManager.stageForShare(appCtx, imagePath, mediaUri, mimeType)
            mainHandler.post {
                if (shareUri == null) {
                    Toast.makeText(appCtx, "截图已不存在，无法分享", Toast.LENGTH_SHORT).show()
                    finishSilently()
                    return@post
                }
                try {
                    val sendIntent = Intent(Intent.ACTION_SEND).apply {
                        type = if (mimeType.isBlank()) "image/*" else mimeType
                        putExtra(Intent.EXTRA_STREAM, shareUri)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    val chooser = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP_MR1) {
                        val chosenIntent = Intent(this, ImageActionReceiver::class.java).apply {
                            action = ImageActionReceiver.ACTION_SHARE_CHOSEN
                            putExtra(ImageActionReceiver.EXTRA_NOTIF_ID, notifId)
                            putExtra(ImageActionReceiver.EXTRA_MEDIA_URI, mediaUri)
                            putExtra(ImageActionReceiver.EXTRA_IMAGE_PATH, imagePath)
                            putExtra(ImageActionReceiver.EXTRA_DELETE_AFTER_SHARE, deleteAfterShare)
                        }
                        val mutability = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                            PendingIntent.FLAG_MUTABLE
                        } else {
                            0
                        }
                        val chosenPi = PendingIntent.getBroadcast(
                            this,
                            (System.currentTimeMillis() and 0x7FFFFFFF).toInt(),
                            chosenIntent,
                            PendingIntent.FLAG_UPDATE_CURRENT or mutability
                        )
                        Intent.createChooser(sendIntent, "分享截图", chosenPi.intentSender)
                    } else {
                        Intent.createChooser(sendIntent, "分享截图")
                    }
                    chooser.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    startActivity(chooser)
                } catch (_: Exception) {
                    Toast.makeText(appCtx, "无法打开分享菜单", Toast.LENGTH_SHORT).show()
                } finally {
                    finishSilently()
                }
            }
        }
    }

    private fun finishSilently() {
        finish()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(OVERRIDE_TRANSITION_CLOSE, 0, 0)
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }
    }
}
