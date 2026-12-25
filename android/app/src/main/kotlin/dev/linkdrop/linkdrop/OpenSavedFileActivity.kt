package dev.linkdrop.linkdrop

import android.app.Activity
import android.os.Bundle
import java.util.concurrent.Executors

/**
 * Non-exported translucent trampoline Activity used solely by LinkDrop's own notification
 * PendingIntents to open a received/saved file in an external viewer.
 *
 * Keeping this component `android:exported="false"` (and validating paths via
 * [AndroidFileStorage.isAllowedSavedFile]) ensures no external app on the device can trick
 * LinkDrop into staging or exposing private application files.
 */
class OpenSavedFileActivity : Activity() {
    companion object {
        private val executor = Executors.newSingleThreadExecutor()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val openUri = intent?.getStringExtra(AndroidFileStorage.EXTRA_OPEN_URI) ?: ""
        val openMime = intent?.getStringExtra(AndroidFileStorage.EXTRA_OPEN_MIME) ?: ""
        if (openUri.isBlank()) {
            finish()
            return
        }
        val appCtx = applicationContext
        executor.execute {
            val resolved = AndroidFileStorage.resolveSavedFileForOpen(appCtx, openUri, openMime)
            runOnUiThread {
                if (!isFinishing && !isDestroyed && resolved != null) {
                    AndroidFileStorage.launchOpenFileIntent(this, resolved.first, resolved.second)
                }
                finish()
            }
        }
    }
}
