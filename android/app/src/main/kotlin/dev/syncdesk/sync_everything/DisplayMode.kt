package dev.syncdesk.sync_everything

import android.annotation.TargetApi
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.os.Build
import android.view.View
import android.view.ViewGroup
import android.view.Window
import android.view.WindowInsets
import androidx.core.view.WindowCompat

/** All display hints belong to this window. Do not alter brightness or system settings. */
@Suppress("DEPRECATION")
internal class DisplayMode(private val window: Window) {
    private val icons get() = WindowCompat.getInsetsController(window, window.decorView)
    private var restoreBars: (() -> Unit)? = null
    private var background: View? = null
    private var originalRate: Float? = null
    private var target = 0f

    fun update(eink: Boolean, powerSave: Boolean) {
        target = when {
            eink -> 30f
            powerSave -> 60f
            else -> 0f
        }
        // Vendor-specific displays sometimes reject overrides. The Flutter
        // monochrome theme and network pacing are independent of these hints.
        runCatching { applyRate() }
        runCatching {
            if (eink) {
                if (restoreBars == null) restoreBars = captureBars()
                applyBars()
            } else {
                background?.let { (it.parent as? ViewGroup)?.removeView(it) }
                background = null
                restoreBars?.invoke()
                restoreBars = null
            }
        }
    }

    fun restoreAfterFocus() {
        if (target != 0f) runCatching { applyRate() }
        if (restoreBars != null) runCatching { applyBars() }
    }

    private fun applyRate() {
        val attrs = window.attributes
        val rate = if (target == 0f) {
            originalRate ?: return
        } else {
            if (attrs.preferredDisplayModeId != 0) return
            val screen = window.decorView.display ?: return
            if (originalRate == null) originalRate = attrs.preferredRefreshRate
            val ceiling = originalRate?.takeIf { it > 0f } ?: Float.MAX_VALUE
            if (Build.VERSION.SDK_INT >= 34) minOf(target, ceiling)
            else {
                // Older Android versions require an advertised refresh rate.
                // Exclude modes that would also change the panel resolution.
                val mode = screen.mode
                screen.supportedModes.filter {
                    it.physicalWidth == mode.physicalWidth && it.physicalHeight == mode.physicalHeight
                }.map { it.refreshRate }
                    .filter { it in 29f..60.5f && it <= ceiling }
                    .minByOrNull { kotlin.math.abs(it - target) } ?: return
            }
        }
        if (attrs.preferredRefreshRate != rate) {
            attrs.preferredRefreshRate = rate
            window.attributes = attrs
        }
        if (target == 0f) originalRate = null
    }

    private fun captureBars(): () -> Unit {
        val status = icons.isAppearanceLightStatusBars
        val nav = icons.isAppearanceLightNavigationBars
        val statusColor = if (Build.VERSION.SDK_INT < 35) window.statusBarColor else null
        val navColor = if (Build.VERSION.SDK_INT < 35) window.navigationBarColor else null
        val navContrast = Build.VERSION.SDK_INT >= 29 && window.isNavigationBarContrastEnforced
        return {
            icons.isAppearanceLightStatusBars = status
            icons.isAppearanceLightNavigationBars = nav
            if (Build.VERSION.SDK_INT >= 29) window.isNavigationBarContrastEnforced = navContrast
            if (statusColor != null) window.statusBarColor = statusColor
            if (navColor != null) window.navigationBarColor = navColor
        }
    }

    private fun applyBars() {
        icons.isAppearanceLightStatusBars = true
        if (Build.VERSION.SDK_INT >= 26) icons.isAppearanceLightNavigationBars = true
        if (Build.VERSION.SDK_INT >= 29) window.isNavigationBarContrastEnforced = false
        if (Build.VERSION.SDK_INT >= 35) {
            // Edge-to-edge is enforced. Draw behind the currently visible bars
            // without changing the Flutter view's layout or consuming its insets.
            if (background == null) {
                val bars = WhiteBars(window.context)
                window.addContentView(bars, ViewGroup.LayoutParams(-1, -1))
                background = bars
                bars.requestApplyInsets()
            }
        } else {
            window.statusBarColor = Color.WHITE
            // Before API 26 the navigation icons remain white.
            window.navigationBarColor = if (Build.VERSION.SDK_INT >= 26) Color.WHITE else Color.BLACK
        }
    }

    @TargetApi(35)
    private class WhiteBars(context: Context) : View(context) {
        private val white = Paint().apply { color = Color.WHITE }

        init {
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }

        override fun onApplyWindowInsets(insets: WindowInsets): WindowInsets {
            invalidate()
            return insets
        }

        override fun onDraw(canvas: Canvas) {
            val bars = rootWindowInsets?.getInsets(
                WindowInsets.Type.statusBars() or WindowInsets.Type.navigationBars()
            ) ?: return
            val w = width.toFloat()
            val h = height.toFloat()
            canvas.drawRect(0f, 0f, w, bars.top.toFloat(), white)
            canvas.drawRect(0f, h - bars.bottom, w, h, white)
            canvas.drawRect(0f, 0f, bars.left.toFloat(), h, white)
            canvas.drawRect(w - bars.right, 0f, w, h, white)
        }
    }
}

