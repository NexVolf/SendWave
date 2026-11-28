package local.edgebar.portal

import android.content.Context
import android.os.Build
import android.os.PowerManager
import android.provider.Settings

/** Honors Reduce Motion, Battery Saver and the system animator duration scale.
 * Springs are retargeted (never restarted); when motion is disabled we snap instead. */
object PortalMotionPolicy {
    data class Policy(
        val animate: Boolean,
        val animatorScale: Float,
        val batterySaver: Boolean,
        val rotationDegreesPerSec: Float
    )

    fun read(context: Context): Policy {
        val resolver = context.contentResolver
        val scale = runCatching {
            Settings.Global.getFloat(resolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f)
        }.getOrDefault(1f)
        val transitionScale = runCatching {
            Settings.Global.getFloat(resolver, Settings.Global.TRANSITION_ANIMATION_SCALE, 1f)
        }.getOrDefault(1f)
        val power = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val batterySaver = power?.isPowerSaveMode == true
        val effectiveScale = minOf(scale, transitionScale)
        val animate = effectiveScale > 0f && !batterySaver && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
        return Policy(
            animate = animate,
            animatorScale = effectiveScale,
            batterySaver = batterySaver,
            rotationDegreesPerSec = if (animate) 96f * effectiveScale.coerceIn(0.25f, 1f) else 0f
        )
    }
}
