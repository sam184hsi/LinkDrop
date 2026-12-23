package dev.linkdrop.linkdrop

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * Lightweight Android Foreground Service that prevents Android / OEM battery managers
 * from freezing LinkDrop's Dart isolate and :53320 listening socket while in background.
 */
class KeepAliveService : Service() {
    companion object {
        const val CHANNEL_ID = "linkdrop_keepalive"
        const val EVENTS_CHANNEL_ID = "linkdrop_events"
        private const val LEGACY_IMAGE_POPUP_CHANNEL_ID = "linkdrop_image_popup"
        const val NOTIF_ID = 1001
        private const val EXTRA_SUBTITLE = "subtitle"

        fun start(context: Context, subtitle: String = "等待电脑发送文件与剪贴板") {
            val intent = Intent(context, KeepAliveService::class.java).apply {
                putExtra(EXTRA_SUBTITLE, subtitle)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, KeepAliveService::class.java))
        }

        fun ensureChannels(context: Context) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                if (nm.getNotificationChannel(CHANNEL_ID) == null) {
                    val keepAliveChannel = NotificationChannel(
                        CHANNEL_ID,
                        "LinkDrop 后台接收服务",
                        NotificationManager.IMPORTANCE_LOW
                    ).apply {
                        description = "保持端口监听，避免切后台后电脑发送超时"
                        setShowBadge(false)
                    }
                    nm.createNotificationChannel(keepAliveChannel)
                }
                if (nm.getNotificationChannel(EVENTS_CHANNEL_ID) == null) {
                    val eventsChannel = NotificationChannel(
                        EVENTS_CHANNEL_ID,
                        "LinkDrop 接收提醒",
                        NotificationManager.IMPORTANCE_HIGH
                    ).apply {
                        description = "收到来自电脑的截图、文件或剪贴板时顶部弹窗提醒"
                        enableVibration(true)
                        vibrationPattern = longArrayOf(0, 20)
                    }
                    nm.createNotificationChannel(eventsChannel)
                }
                // Clean up silent legacy channel that prevented HyperOS heads-up floating banners.
                if (nm.getNotificationChannel(LEGACY_IMAGE_POPUP_CHANNEL_ID) != null) {
                    nm.deleteNotificationChannel(LEGACY_IMAGE_POPUP_CHANNEL_ID)
                }
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        ensureChannels(this)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureChannels(this)
        val subtitle = intent?.getStringExtra(EXTRA_SUBTITLE) ?: "接收服务运行中 · 端口 53320"
        val notification = buildNotification(subtitle)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                NOTIF_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            )
        } else {
            startForeground(NOTIF_ID, notification)
        }
        return START_STICKY
    }

    private fun buildNotification(subtitle: String): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
        val pendingIntent = PendingIntent.getActivity(this, 0, openIntent, piFlags)

        val pushClipIntent = Intent(this, ClipboardPushActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_CLEAR_TOP or
                Intent.FLAG_ACTIVITY_NO_ANIMATION
        }
        val pushClipPendingIntent = PendingIntent.getActivity(this, 101, pushClipIntent, piFlags)

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val pushAction = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Notification.Action.Builder(
                null,
                "推送剪贴板",
                pushClipPendingIntent
            ).build()
        } else {
            @Suppress("DEPRECATION")
            Notification.Action(
                android.R.drawable.ic_menu_send,
                "推送剪贴板",
                pushClipPendingIntent
            )
        }
        val openAction = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Notification.Action.Builder(
                null,
                "打开主界面",
                pendingIntent
            ).build()
        } else {
            @Suppress("DEPRECATION")
            Notification.Action(
                android.R.drawable.ic_menu_view,
                "打开主界面",
                pendingIntent
            )
        }
        return builder
            .setContentTitle("LinkDrop · 点此一键推送剪贴板")
            .setContentText(subtitle)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setOngoing(true)
            .setContentIntent(pushClipPendingIntent)
            .addAction(pushAction)
            .addAction(openAction)
            .build()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
