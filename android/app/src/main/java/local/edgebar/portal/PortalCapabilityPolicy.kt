package local.edgebar.portal

import android.content.Context
import android.os.Build
import android.view.WindowManager

/**
 * Capability gate + 2.0-second >8 ms frame-budget monitor driving automatic downgrade
 * from Mode 2 (Liquid Glass Merge) to Mode 1 (Proximity Bloom).
 */
class PortalFrameBudgetMonitor(
    private val budgetMs: Double = 8.0,
    private val sustainedWindowMs: Long = 2_000L
) {
    private var overrunWindowStartMs: Long = 0L
    var autoDowngradedToBloom: Boolean = false
        private set
    var lastFrameDurationMs: Double = 0.0
        private set

    fun reset() {
        overrunWindowStartMs = 0L
        autoDowngradedToBloom = false
        lastFrameDurationMs = 0.0
    }

    fun recordFrame(frameDurationMs: Double, nowMs: Long): Boolean {
        lastFrameDurationMs = frameDurationMs
        if (frameDurationMs > budgetMs) {
            if (overrunWindowStartMs == 0L) {
                overrunWindowStartMs = nowMs
            } else if (nowMs - overrunWindowStartMs >= sustainedWindowMs) {
                autoDowngradedToBloom = true
            }
        } else {
            overrunWindowStartMs = 0L
        }
        return autoDowngradedToBloom
    }
}

data class PortalCapabilityReport(
    val apiLevel: Int,
    val refreshRateHz: Float,
    val batterySaver: Boolean,
    val supportsAgsl: Boolean,
    val supportsCrossWindowBlur: Boolean,
    val supportsLiquidGlassMerge: Boolean
) {
    fun resolveEffectiveMode(
        requested: PortalAnimMode,
        budgetDowngraded: Boolean = false,
        simulatedOverBudget: Boolean = false
    ): PortalAnimMode {
        if (requested == PortalAnimMode.LIQUID_GLASS_MERGE) {
            if (!supportsLiquidGlassMerge || budgetDowngraded || simulatedOverBudget) {
                return PortalAnimMode.AURORA_ISLAND
            }
        }
        return requested
    }
}

object PortalCapabilityInspector {
    @Suppress("DEPRECATION")
    fun inspect(context: Context, motionPolicy: PortalMotionPolicy.Policy = PortalMotionPolicy.read(context)): PortalCapabilityReport {
        val wm = context.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
        val refreshRateHz = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                context.display?.refreshRate ?: wm?.defaultDisplay?.refreshRate ?: 60f
            } else {
                wm?.defaultDisplay?.refreshRate ?: 60f
            }
        }.getOrDefault(60f)

        val crossBlur = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            runCatching { wm?.isCrossWindowBlurEnabled == true }.getOrDefault(false)
        } else false

        val supportsAgsl = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !motionPolicy.batterySaver
        val supportsLiquid = supportsAgsl && refreshRateHz >= 115f && !motionPolicy.batterySaver && motionPolicy.animate

        return PortalCapabilityReport(
            apiLevel = Build.VERSION.SDK_INT,
            refreshRateHz = refreshRateHz,
            batterySaver = motionPolicy.batterySaver,
            supportsAgsl = supportsAgsl,
            supportsCrossWindowBlur = crossBlur,
            supportsLiquidGlassMerge = supportsLiquid
        )
    }
}

