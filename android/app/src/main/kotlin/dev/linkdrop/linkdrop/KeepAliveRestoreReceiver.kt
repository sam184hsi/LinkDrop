package dev.linkdrop.linkdrop

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Android 14+ (API 34+) allows users to swipe away or Clear-All non-system
 * foreground service notifications even when FLAG_NO_CLEAR + setOngoing(true)
 * are set. When LinkDrop's resident KeepAlive notification is dismissed while
 * KeepAliveService is intentionally running, this receiver immediately re-posts
 * it so the quick "推送剪贴板" status-bar entry stays permanently available.
 */
class KeepAliveRestoreReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != KeepAliveService.ACTION_REPOST_NOTIFICATION) return
        KeepAliveService.onNotificationDismissed(context.applicationContext)
    }
}
