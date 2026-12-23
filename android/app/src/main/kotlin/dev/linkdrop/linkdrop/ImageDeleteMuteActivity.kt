package dev.linkdrop.linkdrop

import android.app.Activity
import android.app.NotificationManager
import android.content.Context
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import java.util.concurrent.Executors

/**
 * Translucent floating bottom card launched when tapping the Delete button on the
 * screenshot popup notification:
 * 1) Immediately cancels the notification & deletes that temporary screenshot.
 * 2) Offers one-tap mute durations (10 min / 30 min / 60 min / 1 day) to pause
 *    receiving PC screenshots, or tap outside / "仅删除，继续接收" (or auto-dismiss after 8s).
 */
class ImageDeleteMuteActivity : Activity() {
    companion object {
        const val EXTRA_NOTIF_ID = "notif_id"
        const val EXTRA_MEDIA_URI = "media_uri"
        const val EXTRA_IMAGE_PATH = "image_path"

        private val executor = Executors.newSingleThreadExecutor()
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val autoDismiss = Runnable {
        if (!isFinishing) finishSilently()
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
        val mediaUri = intent.getStringExtra(EXTRA_MEDIA_URI)
        val imagePath = intent.getStringExtra(EXTRA_IMAGE_PATH)

        if (notifId > 0) {
            try {
                val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                nm.cancel(notifId)
            } catch (_: Exception) {
            }
        }

        // Delete the temporary screenshot immediately off the main thread.
        val appCtx = applicationContext
        executor.execute {
            TempImageManager.deleteImage(
                appCtx,
                mediaUri = mediaUri,
                previewPath = imagePath,
                forceManual = true
            )
        }

        setContentView(buildFloatingCard())
        mainHandler.postDelayed(autoDismiss, 8500L)
    }

    private fun dp(v: Int): Int =
        TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            v.toFloat(),
            resources.displayMetrics
        ).toInt()

    private fun buildFloatingCard(): View {
        val isDark = (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES

        val cardBgColor = if (isDark) Color.parseColor("#F01C1C22") else Color.parseColor("#F5FFFFFF")
        val borderColor = if (isDark) Color.parseColor("#24FFFFFF") else Color.parseColor("#18000000")
        val titleColor = if (isDark) Color.parseColor("#F4F4F6") else Color.parseColor("#141417")
        val subColor = if (isDark) Color.parseColor("#9A9AA4") else Color.parseColor("#6B6B75")
        val pillBgColor = if (isDark) Color.parseColor("#18FFFFFF") else Color.parseColor("#0D000000")
        val pillTextColor = if (isDark) Color.parseColor("#F2F2F5") else Color.parseColor("#1C1C21")
        val accentTextColor = if (isDark) Color.parseColor("#60A5FA") else Color.parseColor("#2563EB")

        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.parseColor("#44000000"))
            setOnClickListener { finishSilently() }
        }

        val cardBg = GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = dp(24).toFloat()
            setColor(cardBgColor)
            setStroke(dp(1), borderColor)
        }

        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = cardBg
            setPadding(dp(18), dp(18), dp(18), dp(14))
            isClickable = true
            elevation = dp(12).toFloat()
        }

        val titleTv = TextView(this).apply {
            text = "已删除临时截图"
            setTextColor(titleColor)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            setTypeface(null, Typeface.BOLD)
        }
        val subTv = TextView(this).apply {
            text = "是否暂时暂停接收电脑截图？（可随时在 LinkDrop 中取消）"
            setTextColor(subColor)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            setPadding(0, dp(4), 0, dp(14))
        }
        card.addView(titleTv)
        card.addView(subTv)

        val row = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        val options = listOf(
            "10 分钟" to 10L * 60L * 1000L,
            "30 分钟" to 30L * 60L * 1000L,
            "60 分钟" to 60L * 60L * 1000L,
            "一天" to 24L * 60L * 60L * 1000L
        )
        for ((index, pair) in options.withIndex()) {
            val (label, durationMs) = pair
            val pillBg = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = dp(14).toFloat()
                setColor(pillBgColor)
                setStroke(dp(1), borderColor)
            }
            val btn = TextView(this).apply {
                text = label
                gravity = Gravity.CENTER
                setTextColor(pillTextColor)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
                setTypeface(null, Typeface.BOLD)
                background = pillBg
                setPadding(dp(4), dp(11), dp(4), dp(11))
                setOnClickListener {
                    mainHandler.removeCallbacks(autoDismiss)
                    val untilMs = System.currentTimeMillis() + durationMs
                    TempImageManager.setImageMuteUntil(applicationContext, untilMs)
                    Toast.makeText(
                        applicationContext,
                        "${label}内不再接收电脑截图（可在 LinkDrop 中取消）",
                        Toast.LENGTH_SHORT
                    ).show()
                    finishSilently()
                }
            }
            val lp = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                if (index > 0) marginStart = dp(8)
            }
            row.addView(btn, lp)
        }
        card.addView(row)

        val cancelTv = TextView(this).apply {
            text = "仅删除，继续接收截图"
            gravity = Gravity.CENTER
            setTextColor(accentTextColor)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.5f)
            setTypeface(null, Typeface.BOLD)
            setPadding(0, dp(14), 0, dp(4))
            setOnClickListener { finishSilently() }
        }
        card.addView(cancelTv)

        val cardLp = FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
            Gravity.BOTTOM
        ).apply {
            setMargins(dp(14), dp(14), dp(14), dp(26))
        }
        root.addView(card, cardLp)
        return root
    }

    override fun onDestroy() {
        mainHandler.removeCallbacks(autoDismiss)
        super.onDestroy()
    }

    private fun finishSilently() {
        mainHandler.removeCallbacks(autoDismiss)
        finish()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(OVERRIDE_TRANSITION_CLOSE, 0, 0)
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }
    }
}
