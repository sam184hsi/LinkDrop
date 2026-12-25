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
import android.os.Handler
import android.os.IBinder
import android.os.Looper

/**
 * Lightweight Android Foreground Service that prevents Android / OEM battery managers
 * from freezing LinkDrop's Dart isolate and :53320 listening socket while in background,
 * and keeps a resident "推送剪贴板" quick-action notification pinned in the status bar.
 */
class KeepAliveService : Service() {
    companion object {
        const val CHANNEL_ID = "linkdrop_keepalive"
        const val EVENTS_CHANNEL_ID = "linkdrop_events"
        const val ACTION_REPOST_NOTIFICATION = "dev.linkdrop.linkdrop.ACTION_REPOST_KEEPALIVE"
        private const val RESIDENT_GROUP_KEY = "linkdrop_keepalive_resident"
        private const val LEGACY_IMAGE_POPUP_CHANNEL_ID = "linkdrop_image_popup"
        private const val PREFS_NAME = "linkdrop_keepalive_state"
        private const val KEY_ENABLED = "enabled"
        private const val KEY_SUBTITLE = "subtitle"
        const val NOTIF_ID = 1001
        private const val EXTRA_SUBTITLE = "subtitle"
        private const val DEFAULT_SUBTITLE = "等待电脑发送文件与剪贴板"

        @Volatile
        private var activeInstance: KeepAliveService? = null

        @Volatile
        var isRunning: Boolean = false
            private set

        @Volatile
        private var userRequestedRunning: Boolean = false

        @Volatile
        private var lastSubtitle: String = DEFAULT_SUBTITLE

        fun start(context: Context, subtitle: String = DEFAULT_SUBTITLE) {
            val appCtx = context.applicationContext
            userRequestedRunning = true
            lastSubtitle = subtitle
            saveState(appCtx, enabled = true, subtitle = subtitle)
            val intent = Intent(appCtx, KeepAliveService::class.java).apply {
                putExtra(EXTRA_SUBTITLE, subtitle)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    appCtx.startForegroundService(intent)
                } else {
                    appCtx.startService(intent)
                }
            } catch (_: Exception) {
                // If startForegroundService is temporarily blocked from background,
                // still refresh the resident notification if the service is already live.
                activeInstance?.scheduleRepost(0L)
            }
        }

        fun stop(context: Context) {
            val appCtx = context.applicationContext
            userRequestedRunning = false
            saveState(appCtx, enabled = false, subtitle = lastSubtitle)
            appCtx.stopService(Intent(appCtx, KeepAliveService::class.java))
        }

        fun onNotificationDismissed(context: Context) {
            val appCtx = context.applicationContext
            if (!isEnabled(appCtx)) return
            val inst = activeInstance
            if (inst != null && isRunning) {
                inst.scheduleRepost(250L)
            }
        }

        fun repostIfEnabled(context: Context) {
            val appCtx = context.applicationContext
            if (!isEnabled(appCtx)) return
            val inst = activeInstance
            if (inst != null && isRunning) {
                inst.scheduleRepost(0L)
            } else {
                start(appCtx, loadSubtitle(appCtx))
            }
        }

        private fun saveState(context: Context, enabled: Boolean, subtitle: String) {
            try {
                context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .edit()
                    .putBoolean(KEY_ENABLED, enabled)
                    .putString(KEY_SUBTITLE, subtitle)
                    .apply()
            } catch (_: Exception) {
            }
        }

        private fun isEnabled(context: Context): Boolean {
            if (userRequestedRunning) return true
            return try {
                context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .getBoolean(KEY_ENABLED, false)
            } catch (_: Exception) {
                false
            }
        }

        private fun loadSubtitle(context: Context): String {
            return try {
                context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .getString(KEY_SUBTITLE, null)
                    ?.takeIf { it.isNotBlank() }
                    ?: lastSubtitle
            } catch (_: Exception) {
                lastSubtitle
            }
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
                        description = "常驻状态栏快捷推送剪贴板，保持端口监听"
                        setShowBadge(false)
                        lockscreenVisibility = Notification.VISIBILITY_PUBLIC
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

    private val mainHandler = Handler(Looper.getMainLooper())
    private val repostRunnable = Runnable {
        if (!isRunning || !isEnabled(this)) return@Runnable
        try {
            ensureChannels(this)
            val notification = buildNotification(loadSubtitle(this))
            startForegroundCompat(notification)
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.notify(NOTIF_ID, notification)
        } catch (_: Exception) {
        }
    }

    override fun onCreate() {
        super.onCreate()
        activeInstance = this
        isRunning = true
        ensureChannels(this)
    }

    override fun onDestroy() {
        mainHandler.removeCallbacks(repostRunnable)
        isRunning = false
        if (activeInstance === this) {
            activeInstance = null
        }
        super.onDestroy()
    }

    private fun scheduleRepost(delayMs: Long) {
        mainHandler.removeCallbacks(repostRunnable)
        if (delayMs <= 0L) {
            mainHandler.post(repostRunnable)
        } else {
            mainHandler.postDelayed(repostRunnable, delayMs)
        }
    }

    private fun startForegroundCompat(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                NOTIF_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            )
        } else {
            startForeground(NOTIF_ID, notification)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureChannels(this)
        val subtitle = intent?.getStringExtra(EXTRA_SUBTITLE)
            ?.takeIf { it.isNotBlank() }
            ?: loadSubtitle(this)
        userRequestedRunning = true
        lastSubtitle = subtitle
        saveState(this, enabled = true, subtitle = subtitle)
        val notification = buildNotification(subtitle)
        try {
            startForegroundCompat(notification)
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.notify(NOTIF_ID, notification)
        } catch (_: Exception) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        return START_STICKY
    }

    /**
     * Defensive timeout handler so the service never crashes with RemoteServiceException
     * if a future Android version imposes a quota on the active foreground service type.
     */
    override fun onTimeout(startId: Int, fgsType: Int) {
        try {
            ensureChannels(this)
            val openIntent = Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
            val pi = PendingIntent.getActivity(this, 102, openIntent, piFlags)
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, EVENTS_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this)
            }
            val notif = builder
                .setContentTitle("LinkDrop 后台保活已暂停")
                .setContentText("系统暂停了后台常驻服务，点此打开应用立即恢复监听")
                .setSmallIcon(R.drawable.ic_stat_linkdrop)
                .setAutoCancel(true)
                .setContentIntent(pi)
                .build()
            nm.notify(NOTIF_ID + 1, notif)
        } catch (_: Exception) {
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf(startId)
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

        val deleteIntent = Intent(this, KeepAliveRestoreReceiver::class.java).apply {
            action = ACTION_REPOST_NOTIFICATION
        }
        val deletePendingIntent = PendingIntent.getBroadcast(this, 103, deleteIntent, piFlags)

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
        builder
            .setContentTitle("LinkDrop · 点此一键推送剪贴板")
            .setContentText(subtitle)
            .setSmallIcon(R.drawable.ic_stat_linkdrop)
            .setOngoing(true)
            .setAutoCancel(false)
            .setOnlyAlertOnce(true)
            .setLocalOnly(true)
            .setShowWhen(false)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setGroup(RESIDENT_GROUP_KEY)
            .setContentIntent(pushClipPendingIntent)
            .setDeleteIntent(deletePendingIntent)
            .addAction(pushAction)
            .addAction(openAction)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        val notification = builder.build()
        notification.flags = notification.flags or
            Notification.FLAG_ONGOING_EVENT or
            Notification.FLAG_NO_CLEAR
        return notification
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
