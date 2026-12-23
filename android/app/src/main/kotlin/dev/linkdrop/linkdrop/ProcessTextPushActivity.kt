package dev.linkdrop.linkdrop

import android.app.Activity
import android.content.Intent
import android.os.Build
import android.os.Bundle

/**
 * Handles Android's official ACTION_PROCESS_TEXT menu ("推给电脑") in the native
 * text selection toolbar across any app, pushing selected text straight to paired
 * computers without needing background clipboard access or leaving the current app.
 */
class ProcessTextPushActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(OVERRIDE_TRANSITION_OPEN, 0, 0)
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }

        val text = intent?.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString() ?: ""
        finish()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(OVERRIDE_TRANSITION_CLOSE, 0, 0)
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }

        if (text.isNotEmpty()) {
            ClipboardPushActivity.pushTextToTargets(applicationContext, text)
        }
    }
}
