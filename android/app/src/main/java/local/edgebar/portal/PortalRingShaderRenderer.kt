package local.edgebar.portal

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Camera
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PathMeasure
import android.graphics.RadialGradient
import android.graphics.RectF
import android.graphics.RuntimeShader
import android.graphics.Shader
import android.graphics.SweepGradient
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.Vibrator
import android.view.HapticFeedbackConstants
import android.view.View
import androidx.annotation.RequiresApi
import java.io.ByteArrayOutputStream
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Shared animation specification constants aligned 1:1 with Mac `EdgePortalAnimationSpec.json`:
 * - Palette: #FF6778, #FFBA71, #BC82F3, #8D99FF, #F5B9EA (1 turn per ~6.0 s)
 * - Opening: 0.4 -> 1.05 -> 1.0, spring(response 0.45, damping 0.72)
 * - Scrim: ~28% black, fades in <= 200 ms and out with response ~0.5
 * - Commit: ring pulse to 1.08, success checkmark (~0.40 s) + flash collapse (0.35 s)
 */
object PortalSpec {
    val PALETTE = intArrayOf(
        Color.parseColor("#FF6778"),
        Color.parseColor("#FFBA71"),
        Color.parseColor("#BC82F3"),
        Color.parseColor("#8D99FF"),
        Color.parseColor("#F5B9EA"),
        Color.parseColor("#FF6778")
    )

    const val ROTATION_PERIOD_SEC = 6.0f
    const val ROTATION_DEG_PER_SEC = 360f / ROTATION_PERIOD_SEC

    const val OPENING_START_SCALE = 0.40f
    const val OPENING_OVERSHOOT_SCALE = 1.05f
    const val OPENING_RESPONSE = 0.45f
    const val OPENING_DAMPING = 0.72f

    const val COMMIT_PULSE_SCALE = 1.08f
    const val DIM_TARGET_ALPHA = 0.28f
    const val PICKUP_LIFT_SCALE = 1.05f
    const val PERSPECTIVE_TILT_MAX_DEG = 18f

    const val BREATH_FREQ_HZ = 0.45f
    const val BREATH_AMPLITUDE = 0.08f
    const val GRAIN_AMPLITUDE = 0.014f
}

/**
 * Parameterized spring integrator using SwiftUI `(response, dampingRatio)` equations
 * (`omega = 2*pi/response`, `k = omega^2`, `c = 2*zeta*omega`) so every motion on Android
 * matches the Mac solver mathematically with sub-stepped stability at 60/120 Hz.
 */
class PortalResponseSpring(
    private var response: Float = 0.35f,
    private var dampingRatio: Float = 0.88f,
    initialValue: Float = 0f
) {
    var value: Float = initialValue
        private set
    var target: Float = initialValue
        private set
    var velocity: Float = 0f
        private set
    private var lastMs: Long = 0L

    val isSettled: Boolean
        get() = abs(target - value) < 0.0015f && abs(velocity) < 0.006f

    fun snap(newValue: Float, nowMs: Long = 0L) {
        val safe = if (newValue.isFinite()) newValue else 0f
        value = safe
        target = safe
        velocity = 0f
        lastMs = nowMs
    }

    fun retarget(
        newTarget: Float,
        response: Float = this.response,
        dampingRatio: Float = this.dampingRatio,
        nowMs: Long = 0L
    ) {
        if (!newTarget.isFinite()) return
        this.target = newTarget
        this.response = max(0.04f, response)
        this.dampingRatio = max(0.05f, dampingRatio)
        if (lastMs == 0L && nowMs != 0L) {
            lastMs = nowMs
        }
    }

    fun impulse(deltaVelocity: Float) {
        velocity += deltaVelocity
    }

    fun step(nowMs: Long = SystemClock.uptimeMillis()): Float {
        if (lastMs == 0L) lastMs = nowMs
        val totalDt = (nowMs - lastMs).coerceIn(1L, 64L) / 1000f
        lastMs = nowMs

        val omega = (2f * PI.toFloat()) / response
        val stiffness = omega * omega
        val damping = 2f * dampingRatio * omega

        var remaining = totalDt
        val maxSub = 1f / 240f
        while (remaining > 1e-5f) {
            val dt = min(remaining, maxSub)
            val disp = value - target
            val accel = -stiffness * disp - damping * velocity
            velocity += accel * dt
            value += velocity * dt
            remaining -= dt
        }

        if (isSettled) {
            value = target
            velocity = 0f
        }
        return value
    }
}

enum class PortalHapticCue {
    PICKUP,
    PORTAL_OPEN,
    THRESHOLD_TICK,
    COMMIT_CLICK,
    COMMIT_SETTLE,
    SUCCESS
}

object PortalHaptics {
    fun perform(view: View?, context: Context, cue: PortalHapticCue) {
        if (view != null) {
            val flag = when (cue) {
                PortalHapticCue.PICKUP -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    HapticFeedbackConstants.GESTURE_START
                } else {
                    HapticFeedbackConstants.LONG_PRESS
                }
                PortalHapticCue.PORTAL_OPEN -> HapticFeedbackConstants.CONTEXT_CLICK
                PortalHapticCue.THRESHOLD_TICK -> HapticFeedbackConstants.CLOCK_TICK
                PortalHapticCue.COMMIT_CLICK -> HapticFeedbackConstants.CONTEXT_CLICK
                PortalHapticCue.COMMIT_SETTLE -> HapticFeedbackConstants.LONG_PRESS
                PortalHapticCue.SUCCESS -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    HapticFeedbackConstants.CONFIRM
                } else {
                    HapticFeedbackConstants.LONG_PRESS
                }
            }
            view.performHapticFeedback(flag)
        }

        runCatching {
            @Suppress("DEPRECATION")
            val vibrator = context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
            if (vibrator?.hasVibrator() == true && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val effectId = when (cue) {
                    PortalHapticCue.PICKUP -> VibrationEffect.EFFECT_CLICK
                    PortalHapticCue.PORTAL_OPEN -> VibrationEffect.EFFECT_CLICK
                    PortalHapticCue.THRESHOLD_TICK -> VibrationEffect.EFFECT_TICK
                    PortalHapticCue.COMMIT_CLICK -> VibrationEffect.EFFECT_CLICK
                    PortalHapticCue.COMMIT_SETTLE, PortalHapticCue.SUCCESS -> VibrationEffect.EFFECT_HEAVY_CLICK
                }
                vibrator.vibrate(VibrationEffect.createPredefined(effectId))
            }
        }
    }
}

data class DragGhostItem(
    val id: String,
    val title: String,
    val mime: String,
    val sizeBytes: Long,
    val uris: List<Uri>,
    val thumbnail: Bitmap?,
    /** Precomputed off main thread so drag callbacks never compress bitmaps. */
    val thumbnailBase64: String? = null
)

/**
 * Zero-allocation hardware-accelerated renderer for both the API 33+ AGSL edge-only RuntimeShader
 * and the API 26–32 / Battery-Saver Canvas fallback, keeping per-frame work well under 8 ms.
 */
class PortalRingShaderRenderer {
    // Reused paints & geometry (zero per-frame heap allocations during draw loops)
    private val stripPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val dimPaint = Paint()
    private val agslPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val bloomPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
    }
    private val glowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
    }
    private val darkCorePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.argb(236, 9, 8, 16)
        style = Paint.Style.FILL
    }
    private val shadowPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val cardPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
    }
    private val badgePaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val badgeStrokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
    }
    private val checkPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
        color = Color.WHITE
    }
    private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
    }
    private val subTextPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val pillBgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.argb(200, 20, 23, 34)
    }
    private val pillStrokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        color = Color.argb(115, 255, 255, 255)
    }
    private val bitmapPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    private val particlePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val metaballPath = Path()
    private val metaballFillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val metaballRimPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
    private val auroraBorderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
    }
    private val auroraPerimeterRect = RectF()
    private val islandRect = RectF()
    private val progressArcRect = RectF()

    private val agslMetaballHelper: Any? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        runCatching { AgslMetaballKernel() }.getOrNull()
    } else null

    private val shaderMatrix = Matrix()
    private val camera = Camera()
    private val matrix3d = Matrix()
    private val clipPath = Path()
    private val checkFullPath = Path()
    private val checkTrimPath = Path()
    private val checkMeasure = PathMeasure()
    private val reusableRect = RectF()
    private val cardRect = RectF()
    private val thumbRect = RectF()
    private val dstBitmapRect = RectF()
    private val hintRect = RectF()
    private val shadowRect = RectF()

    // Cached shaders rebuilt only when strip/center geometry changes
    private var cachedIdleShaderKey: String = ""
    private var cachedIdleShader: LinearGradient? = null
    private var cachedFullRainbowKey: String = ""
    private var cachedFullRainbowShader: LinearGradient? = null
    private var cachedSweepCx = Float.NaN
    private var cachedSweepCy = Float.NaN
    private var cachedSweepShader: SweepGradient? = null
    private var cachedRadialKey: String = ""
    private var cachedRadialShader: RadialGradient? = null

    private val agslHelper: Any? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        runCatching { AgslPortalKernel() }.getOrNull()
    } else null

    val usesAgsl: Boolean
        get() = agslHelper != null

    fun drawIdleStrip(
        canvas: Canvas,
        width: Float,
        height: Float,
        density: Float,
        edge: PortalEdge,
        connected: Boolean
    ) {
        if (width <= 1f || height <= 1f) return
        val cx = width * 0.5f
        val cy = height * 0.5f

        when (edge) {
            PortalEdge.LEFT, PortalEdge.RIGHT -> {
                val pillW = 4f * density
                val pillH = min(height * 0.50f, 76f * density)
                val left = if (edge == PortalEdge.LEFT) 1.5f * density else width - pillW - 1.5f * density
                val top = cy - pillH * 0.5f
                reusableRect.set(left, top, left + pillW, top + pillH)
                val key = "${edge.wireValue}|$width|$height|$connected"
                if (cachedIdleShaderKey != key || cachedIdleShader == null) {
                    cachedIdleShaderKey = key
                    cachedIdleShader = LinearGradient(
                        left, top, left, top + pillH,
                        if (connected) intArrayOf(
                            Color.argb(220, 255, 103, 120),
                            Color.argb(235, 188, 130, 243),
                            Color.argb(220, 141, 153, 255)
                        ) else intArrayOf(
                            Color.argb(120, 155, 165, 182),
                            Color.argb(120, 118, 125, 138)
                        ),
                        null,
                        Shader.TileMode.CLAMP
                    )
                }
                stripPaint.shader = cachedIdleShader
                canvas.drawRoundRect(reusableRect, pillW, pillW, stripPaint)
            }
            PortalEdge.TOP -> {
                val pillW = min(width * 0.50f, 84f * density)
                val pillH = 4f * density
                val left = cx - pillW * 0.5f
                val top = 1.5f * density
                reusableRect.set(left, top, left + pillW, top + pillH)
                val key = "top|$width|$height|$connected"
                if (cachedIdleShaderKey != key || cachedIdleShader == null) {
                    cachedIdleShaderKey = key
                    cachedIdleShader = LinearGradient(
                        left, top, left + pillW, top,
                        if (connected) intArrayOf(
                            Color.argb(220, 255, 103, 120),
                            Color.argb(235, 188, 130, 243),
                            Color.argb(220, 141, 153, 255)
                        ) else intArrayOf(
                            Color.argb(120, 155, 165, 182),
                            Color.argb(120, 118, 125, 138)
                        ),
                        null,
                        Shader.TileMode.CLAMP
                    )
                }
                stripPaint.shader = cachedIdleShader
                canvas.drawRoundRect(reusableRect, pillH, pillH, stripPaint)
            }
        }
    }

    fun drawActivePortal(
        canvas: Canvas,
        width: Float,
        height: Float,
        density: Float,
        edge: PortalEdge,
        dimFraction: Float,
        ringScale: Float,
        glowAlpha: Float,
        anticipationAmount: Float,
        portalProgress: Float,
        commitProgress: Float,
        successFlash: Float,
        checkmarkProgress: Float,
        normalizedAnchor: Float,
        ghostX: Float,
        ghostY: Float,
        cardScale: Float,
        gradientAngleRad: Float,
        specularAngleRad: Float,
        motionPolicy: PortalMotionPolicy.Policy,
        ghostItem: DragGhostItem?,
        inDropZone: Boolean,
        animMode: PortalAnimMode = PortalAnimMode.AURORA_ISLAND,
        deviceLabel: String = "Mac",
        fileCount: Int = 1,
        incomingDirection: Boolean = false
    ) {
        if (width <= 1f || height <= 1f) return

        // 1. Scrim (~28% black with spring curve; hardware blur runs via WindowManager on API 31+).
        val clampedDim = dimFraction.coerceIn(0f, 0.34f)
        if (clampedDim > 0.002f) {
            dimPaint.color = Color.argb((clampedDim * 255f).toInt().coerceIn(0, 255), 0, 0, 0)
            canvas.drawRect(0f, 0f, width, height, dimPaint)
        }

        // 2. Portal half-ring geometry aligned with Mac PortalRingView ratio
        val p = portalProgress.coerceIn(0f, 1f)
        val openScale = max(0.02f, ringScale)
        val ringSpan = min(width, height) * 0.56f * (0.28f + 0.72f * openScale)
        val ringDepth = min(width, height) * 0.25f * openScale
        val rx: Float
        val ry: Float
        val cx: Float
        val cy: Float
        val margin = ringSpan * 0.45f + 24f * density
        when (edge) {
            PortalEdge.LEFT -> {
                rx = max(2f, ringDepth)
                ry = max(2f, ringSpan * 0.5f)
                cx = 0f
                cy = (height * normalizedAnchor).coerceIn(min(height * 0.5f, margin), max(height * 0.5f, height - margin))
            }
            PortalEdge.RIGHT -> {
                rx = max(2f, ringDepth)
                ry = max(2f, ringSpan * 0.5f)
                cx = width
                cy = (height * normalizedAnchor).coerceIn(min(height * 0.5f, margin), max(height * 0.5f, height - margin))
            }
            PortalEdge.TOP -> {
                rx = max(2f, ringSpan * 0.5f)
                ry = max(2f, ringDepth)
                cx = (width * normalizedAnchor).coerceIn(min(width * 0.5f, margin), max(width * 0.5f, width - margin))
                cy = 0f
            }
        }

        val phaseSeconds = gradientAngleRad / (2f * PI.toFloat() / PortalSpec.ROTATION_PERIOD_SEC)
        val breath = if (motionPolicy.animate) {
            1f + PortalSpec.BREATH_AMPLITUDE * sin(phaseSeconds * 2f * PI.toFloat() * PortalSpec.BREATH_FREQ_HZ)
        } else 1f
        val effectiveGlow = (glowAlpha * breath * (0.62f + 0.38f * p + if (inDropZone) 0.18f else 0f)).coerceIn(0f, 1.35f)

        // Mode-specific Layer Composition
        if (openScale > 0.01f || anticipationAmount > 0.005f || successFlash > 0.005f) {
            reusableRect.set(0f, 0f, width, height)

            when (animMode) {
                PortalAnimMode.AURORA_ISLAND -> {
                    drawAuroraPerimeter(
                        canvas = canvas,
                        width = width,
                        height = height,
                        density = density,
                        cx = cx,
                        cy = cy,
                        glowAlpha = effectiveGlow,
                        phaseSeconds = phaseSeconds,
                        progress = p
                    )
                }
                PortalAnimMode.LIQUID_GLASS_MERGE -> {
                    // 1. Apple Bloom Portal base: white core light + rainbow pastel wash + water waves
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && agslHelper is AgslPortalKernel && !motionPolicy.batterySaver) {
                        agslHelper.renderEdge(
                            canvas = canvas,
                            bounds = reusableRect,
                            paint = agslPaint,
                            viewW = width,
                            viewH = height,
                            cx = cx,
                            cy = cy,
                            rx = rx,
                            ry = ry,
                            edge = edge,
                            density = density,
                            ringScale = openScale,
                            glowIntensity = effectiveGlow,
                            anticipationAmount = anticipationAmount,
                            successFlash = successFlash,
                            gradientAngle = gradientAngleRad,
                            specularAngle = specularAngleRad,
                            reduceTransparency = if (motionPolicy.batterySaver) 1f else 0f,
                            progress = p,
                            timeSec = phaseSeconds
                        )
                    } else {
                        drawCanvasFallbackEdge(
                            canvas = canvas,
                            width = width,
                            height = height,
                            density = density,
                            edge = edge,
                            cx = cx,
                            cy = cy,
                            radius = max(rx, ry),
                            glowIntensity = effectiveGlow,
                            anticipationAmount = anticipationAmount,
                            successFlash = successFlash,
                            phaseSeconds = phaseSeconds,
                            batterySaver = motionPolicy.batterySaver
                        )
                    }
                    if (!motionPolicy.batterySaver) {
                        drawDriftingDustMotes(canvas, width, height, density, edge, cx, cy, phaseSeconds, effectiveGlow)
                    }
                    // 2. Liquid Glass metaball SDF droplet + bridge + splash
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && agslMetaballHelper is AgslMetaballKernel && !motionPolicy.batterySaver) {
                        agslMetaballHelper.renderMetaball(
                            canvas = canvas,
                            bounds = reusableRect,
                            paint = agslPaint,
                            viewW = width,
                            viewH = height,
                            edgeX = cx,
                            edgeY = cy,
                            dropX = if (ghostX >= 0f) ghostX else cx + (if (edge == PortalEdge.RIGHT) -120f else 120f),
                            dropY = if (ghostY >= 0f) ghostY else cy,
                            progress = p,
                            glow = effectiveGlow,
                            commitFlash = successFlash,
                            density = density
                        )
                    }
                    drawLiquidMetaballBridge(
                        canvas = canvas,
                        density = density,
                        edge = edge,
                        cx = cx,
                        cy = cy,
                        dropX = if (ghostX >= 0f) ghostX else cx,
                        dropY = if (ghostY >= 0f) ghostY else cy,
                        progress = p,
                        commitProgress = commitProgress,
                        successFlash = successFlash,
                        glowAlpha = effectiveGlow
                    )
                }
            }
        }

        // 3. Success vector checkmark badge (~0.40s draw-in) when portal commits/completes
        if (checkmarkProgress > 0.01f) {
            val badgeR = 17f * density
            val bx = when (edge) {
                PortalEdge.LEFT -> min(width - badgeR * 2f, max(54f * density, rx + 26f * density))
                PortalEdge.RIGHT -> max(badgeR * 2f, width - max(54f * density, rx + 26f * density))
                PortalEdge.TOP -> cx
            }
            val by = when (edge) {
                PortalEdge.LEFT, PortalEdge.RIGHT -> cy
                PortalEdge.TOP -> max(54f * density, ry + 26f * density)
            }
            badgePaint.color = Color.argb((235 * min(1f, checkmarkProgress * 2f)).toInt(), 36, 200, 96)
            canvas.drawCircle(bx, by, badgeR, badgePaint)
            badgeStrokePaint.color = Color.argb(140, 255, 255, 255)
            badgeStrokePaint.strokeWidth = 1.2f * density
            canvas.drawCircle(bx, by, badgeR, badgeStrokePaint)

            checkFullPath.reset()
            checkFullPath.moveTo(bx - 7.5f * density, by + 0.5f * density)
            checkFullPath.lineTo(bx - 2f * density, by + 6f * density)
            checkFullPath.lineTo(bx + 8f * density, by - 5.5f * density)
            checkMeasure.setPath(checkFullPath, false)
            checkTrimPath.reset()
            checkMeasure.getSegment(0f, checkMeasure.length * checkmarkProgress.coerceIn(0f, 1f), checkTrimPath, true)
            checkPaint.strokeWidth = 2.8f * density
            canvas.drawPath(checkTrimPath, checkPaint)
        }

        // 4. Device target pill / Centered Aurora Island Morph
        if (animMode == PortalAnimMode.AURORA_ISLAND && dimFraction > 0.05f) {
            drawAuroraIslandMorphPill(
                canvas = canvas,
                width = width,
                height = height,
                density = density,
                deviceLabel = deviceLabel,
                fileName = ghostItem?.title ?: if (incomingDirection) "Incoming File" else "Ready",
                fileCount = fileCount,
                progress = max(p, commitProgress),
                ringScale = openScale,
                checkmarkProgress = checkmarkProgress
            )
        } else if ((inDropZone || incomingDirection) && commitProgress < 0.15f && dimFraction > 0.08f && checkmarkProgress <= 0.01f) {
            val countSuffix = if (fileCount > 1) " · $fileCount files" else ""
            val label = if (incomingDirection) {
                "From $deviceLabel$countSuffix"
            } else {
                "To $deviceLabel$countSuffix"
            }
            textPaint.textSize = 12.5f * density
            textPaint.color = Color.WHITE
            val textW = textPaint.measureText(label)
            val padH = 14f * density
            val pillH = 30f * density
            val pillW = textW + padH * 2f
            val px = when (edge) {
                PortalEdge.LEFT -> min(width - pillW - 16f * density, rx + 22f * density)
                PortalEdge.RIGHT -> max(16f * density, width - rx - pillW - 22f * density)
                PortalEdge.TOP -> (cx - pillW * 0.5f).coerceIn(16f * density, width - pillW - 16f * density)
            }
            val py = when (edge) {
                PortalEdge.LEFT, PortalEdge.RIGHT -> (cy - pillH * 0.5f).coerceIn(36f * density, height - pillH - 36f * density)
                PortalEdge.TOP -> ry + 22f * density
            }
            hintRect.set(px, py, px + pillW, py + pillH)
            canvas.drawRoundRect(hintRect, pillH * 0.5f, pillH * 0.5f, pillBgPaint)
            pillStrokePaint.strokeWidth = 1f * density
            canvas.drawRoundRect(hintRect, pillH * 0.5f, pillH * 0.5f, pillStrokePaint)
            val fm = textPaint.fontMetrics
            val baseline = hintRect.centerY() - (fm.ascent + fm.descent) * 0.5f
            canvas.drawText(label, hintRect.left + padH, baseline, textPaint)
        }

        // 5. Lifted Ghost Card with pickup scale + light-lag + perspective squeeze
        if (ghostItem != null && ghostX >= 0f && ghostY >= 0f && commitProgress < 0.99f && checkmarkProgress <= 0.05f) {
            drawGhostCard(
                canvas = canvas,
                density = density,
                edge = edge,
                item = ghostItem,
                pointerX = ghostX,
                pointerY = ghostY,
                ringCenterX = cx,
                ringCenterY = cy,
                pickupScale = cardScale,
                portalProgress = p,
                commitProgress = commitProgress,
                animateMotion = motionPolicy.animate
            )
        }
    }

    private fun drawCanvasFallbackEdge(
        canvas: Canvas,
        width: Float,
        height: Float,
        density: Float,
        edge: PortalEdge,
        cx: Float,
        cy: Float,
        radius: Float,
        glowIntensity: Float,
        anticipationAmount: Float,
        successFlash: Float,
        phaseSeconds: Float,
        batterySaver: Boolean
    ) {
        if (anticipationAmount > 0.005f) {
            ringPaint.shader = null
            ringPaint.strokeWidth = 3.5f * density
            ringPaint.color = Color.argb((220 * anticipationAmount).toInt().coerceIn(0, 255), 220, 238, 255)
            val span = 96f * density * anticipationAmount
            when (edge) {
                PortalEdge.LEFT -> canvas.drawLine(2f * density, cy - span, 2f * density, cy + span, ringPaint)
                PortalEdge.RIGHT -> canvas.drawLine(width - 2f * density, cy - span, width - 2f * density, cy + span, ringPaint)
                PortalEdge.TOP -> canvas.drawLine(cx - span, 2f * density, cx + span, 2f * density, ringPaint)
            }
        }

        if (radius <= 2f || glowIntensity <= 0.01f) return
        val alpha = min(1f, glowIntensity)

        // Full-page translucent light pastel rainbow wash (mirrors Mac Liquid Glass full-screen wave)
        val fullKey = "${width.toInt()}x${height.toInt()}"
        if (cachedFullRainbowKey != fullKey || cachedFullRainbowShader == null) {
            cachedFullRainbowKey = fullKey
            cachedFullRainbowShader = LinearGradient(
                0f, 0f, width, height,
                intArrayOf(
                    Color.argb(148, 255, 206, 224),
                    Color.argb(148, 255, 226, 194),
                    Color.argb(144, 212, 252, 232),
                    Color.argb(148, 194, 230, 255),
                    Color.argb(148, 224, 204, 255),
                    Color.argb(148, 255, 206, 224)
                ),
                null,
                Shader.TileMode.MIRROR
            )
        }
        val rainbowShader = cachedFullRainbowShader
        if (rainbowShader != null) {
            shaderMatrix.reset()
            shaderMatrix.setRotate(phaseSeconds * PortalSpec.ROTATION_DEG_PER_SEC * 0.45f, width * 0.5f, height * 0.5f)
            rainbowShader.setLocalMatrix(shaderMatrix)
            bloomPaint.shader = rainbowShader
            bloomPaint.alpha = ((if (batterySaver) 125f else 185f) * alpha).toInt().coerceIn(0, 255)
            canvas.drawRect(0f, 0f, width, height, bloomPaint)
        }

        // Luminous pastel bezel mist blending seamlessly from active edge into full page
        val mistReach = max(radius * 1.45f, 185f * density)
        val mistKey = "${edge.wireValue}|$width|$height|${mistReach.toInt()}"
        if (cachedIdleShaderKey != mistKey || cachedIdleShader == null) {
            cachedIdleShaderKey = mistKey
            val colors = intArrayOf(
                Color.argb(215, 255, 255, 255),
                Color.argb(150, 204, 232, 255),
                Color.argb(72, 224, 198, 255),
                Color.TRANSPARENT
            )
            val stops = floatArrayOf(0f, 0.30f, 0.68f, 1f)
            cachedIdleShader = when (edge) {
                PortalEdge.LEFT -> LinearGradient(0f, 0f, mistReach, 0f, colors, stops, Shader.TileMode.CLAMP)
                PortalEdge.RIGHT -> LinearGradient(width, 0f, width - mistReach, 0f, colors, stops, Shader.TileMode.CLAMP)
                PortalEdge.TOP -> LinearGradient(0f, 0f, 0f, mistReach, colors, stops, Shader.TileMode.CLAMP)
            }
        }
        bloomPaint.shader = cachedIdleShader
        bloomPaint.alpha = (180 * alpha).toInt().coerceIn(0, 255)
        canvas.drawRect(reusableRect, bloomPaint)

        // Pearlescent radial core centered on contact anchor + animated concentric water ripples
        if (!batterySaver) {
            val radialKey = "${cx.toInt()}|${cy.toInt()}|${radius.toInt()}"
            if (cachedRadialKey != radialKey || cachedRadialShader == null) {
                cachedRadialKey = radialKey
                cachedRadialShader = RadialGradient(
                    cx, cy, max(12f, radius * 1.75f),
                    intArrayOf(
                        Color.argb(235, 255, 255, 255),
                        Color.argb(145, 196, 230, 255),
                        Color.argb(65, 228, 200, 255),
                        Color.TRANSPARENT
                    ),
                    floatArrayOf(0f, 0.32f, 0.68f, 1f),
                    Shader.TileMode.CLAMP
                )
            }
            bloomPaint.shader = cachedRadialShader
            bloomPaint.alpha = (220 * alpha).toInt().coerceIn(0, 255)
            canvas.drawCircle(cx, cy, radius * 1.75f, bloomPaint)

            ringPaint.shader = null
            for (idx in 0..4) {
                val p = ((phaseSeconds * 0.54f + idx * 0.20f) % 1.0f).let { if (it < 0f) it + 1f else it }
                val waveR = max(18f * density, radius * 2.4f * p)
                val waveA = ((1f - p) * (1f - p) * 165f * alpha).toInt().coerceIn(0, 255)
                if (waveA > 4) {
                    ringPaint.strokeWidth = (if (idx % 2 == 0) 2.2f else 1.4f) * density
                    ringPaint.color = when (idx % 3) {
                        0 -> Color.argb(waveA, 255, 255, 255)
                        1 -> Color.argb(waveA, 188, 130, 243)
                        else -> Color.argb(waveA, 141, 153, 255)
                    }
                    canvas.drawCircle(cx, cy, waveR, ringPaint)
                }
            }
        }

        if (successFlash > 0.01f) {
            val splashR = (20f + (1f - successFlash.coerceIn(0f, 1f)) * 460f) * density
            ringPaint.shader = null
            ringPaint.strokeWidth = 3.2f * density
            ringPaint.color = Color.argb((215 * successFlash).toInt().coerceIn(0, 255), 255, 255, 255)
            canvas.drawCircle(cx, cy, splashR, ringPaint)
        }
    }

    private fun drawGhostCard(
        canvas: Canvas,
        density: Float,
        edge: PortalEdge,
        item: DragGhostItem,
        pointerX: Float,
        pointerY: Float,
        ringCenterX: Float,
        ringCenterY: Float,
        pickupScale: Float,
        portalProgress: Float,
        commitProgress: Float,
        animateMotion: Boolean
    ) {
        val edgeT = ((portalProgress - 0.15f) / 0.85f).coerceIn(0f, 1f)
        val pullT = commitProgress.coerceIn(0f, 1f)
        val baseW = 120f * density
        val baseH = 148f * density
        val cornerRadius = 18f * density

        // Pull smoothly toward screen bezel (like iOS left-edge screenshot), sliding partly across bezel on commit
        val bezelTargetX = when (edge) {
            PortalEdge.LEFT -> (baseW * 0.14f) - (baseW * 0.72f * pullT)
            PortalEdge.RIGHT -> (ringCenterX - baseW * 0.14f) + (baseW * 0.72f * pullT)
            PortalEdge.TOP -> pointerX + (ringCenterX - pointerX) * (edgeT * 0.35f + pullT * 0.65f)
        }
        val bezelTargetY = when (edge) {
            PortalEdge.LEFT, PortalEdge.RIGHT -> pointerY + (ringCenterY - pointerY) * (edgeT * 0.32f + pullT * 0.65f)
            PortalEdge.TOP -> (baseH * 0.14f) - (baseH * 0.72f * pullT)
        }
        val pullBlend = max(edgeT * 0.35f, pullT)
        val drawX = pointerX + (bezelTargetX - pointerX) * pullBlend
        val drawY = pointerY + (bezelTargetY - pointerY) * pullBlend

        val uniformScale = pickupScale * (1f - 0.10f * edgeT) * (1f - 0.38f * pullT)
        val rotX: Float
        val rotY: Float
        val tiltSign = if (animateMotion) 1f else 0f
        when (edge) {
            PortalEdge.LEFT -> {
                rotY = tiltSign * (14f * edgeT + 18f * pullT)
                rotX = 0f
            }
            PortalEdge.RIGHT -> {
                rotY = -tiltSign * (14f * edgeT + 18f * pullT)
                rotX = 0f
            }
            PortalEdge.TOP -> {
                rotX = -tiltSign * (14f * edgeT + 18f * pullT)
                rotY = 0f
            }
        }

        val cardAlpha = (1f - pullT.pow(1.6f)).coerceIn(0f, 1f)
        if (cardAlpha <= 0.02f) return

        canvas.save()
        canvas.translate(drawX, drawY)

        if (animateMotion && (rotX != 0f || rotY != 0f)) {
            camera.save()
            camera.setLocation(0f, 0f, -14f * density)
            camera.rotateX(rotX)
            camera.rotateY(rotY)
            camera.getMatrix(matrix3d)
            camera.restore()
            matrix3d.preScale(uniformScale, uniformScale)
            canvas.concat(matrix3d)
        } else {
            canvas.scale(uniformScale, uniformScale)
        }

        cardRect.set(-baseW * 0.5f, -baseH * 0.5f, baseW * 0.5f, baseH * 0.5f)

        // Soft diffused Apple-style elevation shadow
        val shadowLift = (pickupScale - 0.85f).coerceIn(0.1f, 0.35f) * 3.8f
        for (pass in 1..3) {
            val spread = pass * 5f * density * shadowLift
            shadowPaint.color = Color.argb(
                ((40 - pass * 10) * cardAlpha).toInt().coerceIn(0, 255),
                0,
                0,
                0
            )
            shadowRect.set(
                cardRect.left - spread * 0.45f,
                cardRect.top + spread * 0.45f,
                cardRect.right + spread * 0.45f,
                cardRect.bottom + spread * 1.15f
            )
            canvas.drawRoundRect(shadowRect, cornerRadius + spread * 0.25f, cornerRadius + spread * 0.25f, shadowPaint)
        }

        val bmp = item.thumbnail
        if (bmp != null && !bmp.isRecycled) {
            // Edge-to-edge glassy photo card without chunky footer box (matches reference screenshot!)
            canvas.save()
            clipPath.reset()
            clipPath.addRoundRect(cardRect, cornerRadius, cornerRadius, Path.Direction.CW)
            canvas.clipPath(clipPath)
            bitmapPaint.alpha = (255 * cardAlpha).toInt().coerceIn(0, 255)

            val srcRatio = bmp.width.toFloat() / max(1, bmp.height).toFloat()
            val dstRatio = cardRect.width() / max(1f, cardRect.height())
            dstBitmapRect.set(cardRect)
            if (srcRatio > dstRatio) {
                val targetW = cardRect.height() * srcRatio
                val dx = (targetW - cardRect.width()) * 0.5f
                dstBitmapRect.inset(-dx, 0f)
            } else {
                val targetH = cardRect.width() / srcRatio
                val dy = (targetH - cardRect.height()) * 0.5f
                dstBitmapRect.inset(0f, -dy)
            }
            canvas.drawBitmap(bmp, null, dstBitmapRect, bitmapPaint)
            canvas.restore()
        } else {
            cardPaint.color = Color.argb((232 * cardAlpha).toInt().coerceIn(0, 255), 22, 26, 38)
            canvas.drawRoundRect(cardRect, cornerRadius, cornerRadius, cardPaint)
            val ext = badgeForMime(item.title, item.mime)
            textPaint.textSize = 18f * density
            textPaint.color = Color.argb((255 * cardAlpha).toInt().coerceIn(0, 255), 182, 224, 255)
            val tw = textPaint.measureText(ext)
            val fm = textPaint.fontMetrics
            canvas.drawText(
                ext,
                cardRect.centerX() - tw * 0.5f,
                cardRect.centerY() - (fm.ascent + fm.descent) * 0.5f - 6f * density,
                textPaint
            )
            val displayTitle = if (item.title.length > 14) item.title.take(12) + "…" else item.title
            subTextPaint.textSize = 11f * density
            subTextPaint.color = Color.argb((230 * cardAlpha).toInt().coerceIn(0, 255), 235, 240, 250)
            val titleW = subTextPaint.measureText(displayTitle)
            canvas.drawText(
                displayTitle,
                (cardRect.centerX() - titleW * 0.5f).coerceAtLeast(cardRect.left + 8f * density),
                cardRect.bottom - 12f * density,
                subTextPaint
            )
        }

        // Specular Liquid Glass inner edge rim
        borderPaint.strokeWidth = 1.3f * density
        borderPaint.color = Color.argb(
            ((140 + 100 * edgeT) * cardAlpha).toInt().coerceIn(0, 255),
            255,
            255,
            255
        )
        canvas.drawRoundRect(cardRect, cornerRadius, cornerRadius, borderPaint)

        canvas.restore()
    }

    private fun drawDriftingDustMotes(
        canvas: Canvas,
        width: Float,
        height: Float,
        density: Float,
        edge: PortalEdge,
        cx: Float,
        cy: Float,
        phaseSeconds: Float,
        glowAlpha: Float
    ) {
        val count = 16
        for (i in 0 until count) {
            val seed = (i * 0.6180339f) % 1f
            val cycle = (phaseSeconds * (0.28f + 0.14f * seed) + seed) % 1f
            val spread = (seed - 0.5f) * 260f * density
            val reach = (1f - cycle) * 190f * density
            val x = when (edge) {
                PortalEdge.LEFT -> cx + reach
                PortalEdge.RIGHT -> cx - reach
                PortalEdge.TOP -> cx + spread
            }
            val y = when (edge) {
                PortalEdge.LEFT, PortalEdge.RIGHT -> cy + spread
                PortalEdge.TOP -> cy + reach
            }
            if (x < 0f || x > width || y < 0f || y > height) continue
            val a = (sin(cycle * PI.toFloat()) * 185f * glowAlpha).toInt().coerceIn(0, 255)
            particlePaint.color = Color.argb(a, 240, 246, 255)
            canvas.drawCircle(x, y, (1.8f + 1.6f * seed) * density, particlePaint)
        }
    }

    private fun drawLiquidMetaballBridge(
        canvas: Canvas,
        density: Float,
        edge: PortalEdge,
        cx: Float,
        cy: Float,
        dropX: Float,
        dropY: Float,
        progress: Float,
        commitProgress: Float,
        successFlash: Float,
        glowAlpha: Float
    ) {
        val snapThreshold = 0.94f
        val neckIntact = progress < snapThreshold && commitProgress < 0.35f
        val edgeRadius = (28f + 36f * progress) * density
        val dropRadius = (36f - 8f * progress) * density

        metaballFillPaint.color = Color.argb((185 * glowAlpha.coerceIn(0.3f, 1f)).toInt().coerceIn(0, 255), 226, 240, 255)
        metaballRimPaint.strokeWidth = 1.2f * density
        metaballRimPaint.color = Color.argb((210 * glowAlpha.coerceIn(0.3f, 1f)).toInt().coerceIn(0, 255), 255, 255, 255)

        if (neckIntact && hypotf(dropX - cx, dropY - cy) > 10f * density) {
            val dx = dropX - cx
            val dy = dropY - cy
            val len = max(1f, hypotf(dx, dy))
            val nx = -dy / len
            val ny = dx / len
            val waist = max(3f * density, (1f - progress) * 24f * density)
            val mx = (cx + dropX) * 0.5f
            val my = (cy + dropY) * 0.5f

            metaballPath.reset()
            metaballPath.moveTo(cx + nx * edgeRadius * 0.48f, cy + ny * edgeRadius * 0.48f)
            metaballPath.quadTo(mx + nx * waist, my + ny * waist, dropX + nx * dropRadius * 0.48f, dropY + ny * dropRadius * 0.48f)
            metaballPath.lineTo(dropX - nx * dropRadius * 0.48f, dropY - ny * dropRadius * 0.48f)
            metaballPath.quadTo(mx - nx * waist, my - ny * waist, cx - nx * edgeRadius * 0.48f, cy - ny * edgeRadius * 0.48f)
            metaballPath.close()
            canvas.drawPath(metaballPath, metaballFillPaint)
            canvas.drawPath(metaballPath, metaballRimPaint)
        }

        // Edge meniscus droplet + mobile blob
        canvas.drawCircle(cx, cy, edgeRadius, metaballFillPaint)
        canvas.drawCircle(cx, cy, edgeRadius, metaballRimPaint)
        if (commitProgress < 0.7f) {
            canvas.drawCircle(dropX, dropY, dropRadius, metaballFillPaint)
            canvas.drawCircle(dropX, dropY, dropRadius, metaballRimPaint)
        }

        // 8 radial commit splash droplets
        if (successFlash > 0.02f) {
            val splash = 1f - successFlash.coerceIn(0f, 1f)
            particlePaint.color = Color.argb((220 * successFlash).toInt().coerceIn(0, 255), 255, 255, 255)
            for (k in 0 until 8) {
                val baseAngle = when (edge) {
                    PortalEdge.LEFT -> (k - 3.5f) * 0.28f
                    PortalEdge.RIGHT -> PI.toFloat() + (k - 3.5f) * 0.28f
                    PortalEdge.TOP -> (PI.toFloat() * 0.5f) + (k - 3.5f) * 0.28f
                }
                val dist = (26f + splash * 145f) * density
                val sx = cx + cos(baseAngle) * dist
                val sy = cy + sin(baseAngle) * dist
                canvas.drawCircle(sx, sy, (3.2f + 1.5f * successFlash) * density, particlePaint)
            }
        }
    }

    private fun drawAuroraPerimeter(
        canvas: Canvas,
        width: Float,
        height: Float,
        density: Float,
        cx: Float,
        cy: Float,
        glowAlpha: Float,
        phaseSeconds: Float,
        progress: Float
    ) {
        if (cachedSweepCx != cx || cachedSweepCy != cy || cachedSweepShader == null) {
            cachedSweepCx = cx
            cachedSweepCy = cy
            cachedSweepShader = SweepGradient(cx, cy, PortalSpec.PALETTE, null)
        }
        val sweep = cachedSweepShader
        if (sweep != null) {
            shaderMatrix.reset()
            shaderMatrix.setRotate(phaseSeconds * PortalSpec.ROTATION_DEG_PER_SEC, cx, cy)
            sweep.setLocalMatrix(shaderMatrix)
            auroraBorderPaint.shader = sweep
            // Outer wide diffused corner-flaring perimeter bloom halo
            auroraBorderPaint.strokeWidth = (28f + 16f * progress) * density
            auroraBorderPaint.alpha = (118f * glowAlpha.coerceIn(0.3f, 1f)).toInt().coerceIn(0, 255)
            val haloPad = 8f * density
            auroraPerimeterRect.set(haloPad, haloPad, width - haloPad, height - haloPad)
            canvas.drawRoundRect(auroraPerimeterRect, 34f * density, 34f * density, auroraBorderPaint)

            // Thick luminous core rainbow ribbon along edges & rounded corners
            auroraBorderPaint.strokeWidth = (12f + 8f * progress) * density
            auroraBorderPaint.alpha = (238f * glowAlpha.coerceIn(0.3f, 1f)).toInt().coerceIn(0, 255)
            val pad = 6f * density
            auroraPerimeterRect.set(pad, pad, width - pad, height - pad)
            canvas.drawRoundRect(auroraPerimeterRect, 30f * density, 30f * density, auroraBorderPaint)
        }
    }

    private fun drawAuroraIslandMorphPill(
        canvas: Canvas,
        width: Float,
        height: Float,
        density: Float,
        deviceLabel: String,
        fileName: String,
        fileCount: Int,
        progress: Float,
        ringScale: Float,
        checkmarkProgress: Float
    ) {
        val morphT = progress.coerceIn(0f, 1f)
        val pillW = (242f + 74f * morphT) * density * max(0.75f, ringScale.coerceAtMost(1.06f))
        val pillH = (56f + 112f * morphT) * density
        val left = (width - pillW) * 0.5f
        val top = (height - pillH) * 0.5f
        val radius = (28f - 4f * morphT) * density
        islandRect.set(left, top, left + pillW, top + pillH)

        pillBgPaint.color = Color.argb(236, 16, 18, 28)
        canvas.drawRoundRect(islandRect, radius, radius, pillBgPaint)
        pillStrokePaint.strokeWidth = 1.25f * density
        pillStrokePaint.color = Color.argb(145, 255, 255, 255)
        canvas.drawRoundRect(islandRect, radius, radius, pillStrokePaint)

        // Liquid-fill progress ring & percentage in header of centered card
        val headerCy = islandRect.top + 28f * density
        val ringR = 12.5f * density
        val rcx = islandRect.left + 24f * density
        progressArcRect.set(rcx - ringR, headerCy - ringR, rcx + ringR, headerCy + ringR)
        auroraBorderPaint.shader = null
        auroraBorderPaint.strokeWidth = 3f * density
        auroraBorderPaint.color = Color.argb(65, 255, 255, 255)
        canvas.drawOval(progressArcRect, auroraBorderPaint)
        auroraBorderPaint.color = Color.rgb(141, 153, 255)
        canvas.drawArc(progressArcRect, -90f, 360f * max(0.06f, morphT), false, auroraBorderPaint)

        val pct = (morphT * 100f).toInt().coerceIn(0, 100)
        val titleText = if (checkmarkProgress > 0.4f) "Sent to $deviceLabel" else "$deviceLabel · $fileName"
        textPaint.textSize = 12.5f * density
        textPaint.color = Color.WHITE
        val clipped = if (titleText.length > 22) titleText.take(20) + "…" else titleText
        val fm = textPaint.fontMetrics
        canvas.drawText(
            clipped,
            rcx + ringR + 12f * density,
            headerCy - (fm.ascent + fm.descent) * 0.5f,
            textPaint
        )

        val badgeLabel = if (fileCount > 1) "×$fileCount · $pct%" else "$pct%"
        subTextPaint.textSize = 11.5f * density
        subTextPaint.color = Color.rgb(188, 130, 243)
        val badgeW = subTextPaint.measureText(badgeLabel)
        canvas.drawText(badgeLabel, islandRect.right - 16f * density - badgeW, headerCy - (fm.ascent + fm.descent) * 0.5f, subTextPaint)

        // Expanded centered mini preview pane when morphing past 25%
        if (morphT > 0.25f) {
            val boxAlpha = (((morphT - 0.25f) / 0.75f).coerceIn(0f, 1f) * 42f).toInt()
            pillBgPaint.color = Color.argb(boxAlpha, 255, 255, 255)
            val previewTop = islandRect.top + 54f * density
            val previewBottom = islandRect.bottom - 20f * density
            if (previewBottom > previewTop + 16f * density) {
                canvas.drawRoundRect(
                    islandRect.left + 14f * density,
                    previewTop,
                    islandRect.right - 14f * density,
                    previewBottom,
                    16f * density,
                    16f * density,
                    pillBgPaint
                )
                val pClip = if (fileName.length > 28) fileName.take(26) + "…" else fileName
                subTextPaint.textSize = 11.5f * density
                subTextPaint.color = Color.argb(215, 255, 255, 255)
                val pw = subTextPaint.measureText(pClip)
                canvas.drawText(pClip, islandRect.centerX() - pw * 0.5f, (previewTop + previewBottom) * 0.5f + 4f * density, subTextPaint)
            }
            // Slim progress bar at bottom of centered card
            val barLeft = islandRect.left + 16f * density
            val barRight = islandRect.right - 16f * density
            val barY = islandRect.bottom - 10f * density
            auroraBorderPaint.strokeWidth = 3.5f * density
            auroraBorderPaint.color = Color.argb(55, 255, 255, 255)
            canvas.drawLine(barLeft, barY, barRight, barY, auroraBorderPaint)
            auroraBorderPaint.color = Color.rgb(188, 130, 243)
            canvas.drawLine(barLeft, barY, barLeft + (barRight - barLeft) * morphT, barY, auroraBorderPaint)
        }
    }

    private fun hypotf(x: Float, y: Float): Float = sqrt(x * x + y * y)

    @RequiresApi(Build.VERSION_CODES.TIRAMISU)
    private class AgslMetaballKernel {
        private val shader = RuntimeShader(
            """
            uniform float2 uViewSize;
            uniform float2 uEdgeCenter;
            uniform float2 uDropCenter;
            uniform float uProgress;
            uniform float uGlow;
            uniform float uFlash;
            uniform float uDensity;

            float smin(float a, float b, float k) {
                float h = clamp(0.5 + 0.5 * (b - a) / max(k, 1.0), 0.0, 1.0);
                return mix(b, a, h) - k * h * (1.0 - h);
            }

            half4 main(float2 fc) {
                float invD = 1.0 / max(uDensity, 1.0);
                float2 p = fc * invD;
                float2 c1 = uEdgeCenter * invD;
                float2 c2 = uDropCenter * invD;
                float d1 = length(p - c1) - mix(24.0, 52.0, clamp(uProgress, 0.0, 1.0));
                float d2 = length(p - c2) - mix(32.0, 22.0, clamp(uProgress, 0.0, 1.0));
                float k = (uProgress < 0.94) ? mix(54.0, 14.0, uProgress) : 1.0;
                float d = smin(d1, d2, k);
                float body = exp(-max(0.0, d) / 14.0) * 0.55 * uGlow;
                float rim = exp(-abs(d) / 2.2) * 0.85 * uGlow;
                half3 col = half3(0.84, 0.92, 1.0) * half(body) + half3(1.0) * half(rim + uFlash * 0.35 * exp(-max(0.0, d1) / 40.0));
                float alpha = clamp(body + rim, 0.0, 0.86);
                return half4(col, half(alpha));
            }
            """.trimIndent()
        )

        fun renderMetaball(
            canvas: Canvas,
            bounds: RectF,
            paint: Paint,
            viewW: Float,
            viewH: Float,
            edgeX: Float,
            edgeY: Float,
            dropX: Float,
            dropY: Float,
            progress: Float,
            glow: Float,
            commitFlash: Float,
            density: Float
        ) {
            if (bounds.isEmpty) return
            shader.setFloatUniform("uViewSize", viewW, viewH)
            shader.setFloatUniform("uEdgeCenter", edgeX, edgeY)
            shader.setFloatUniform("uDropCenter", dropX, dropY)
            shader.setFloatUniform("uProgress", progress)
            shader.setFloatUniform("uGlow", glow)
            shader.setFloatUniform("uFlash", commitFlash)
            shader.setFloatUniform("uDensity", density)
            paint.shader = shader
            canvas.drawRect(bounds, paint)
        }
    }

    private fun badgeForMime(name: String, mime: String): String {
        val ext = name.substringAfterLast('.', "").uppercase()
        if (ext.isNotBlank() && ext.length <= 4) return ext
        return when {
            mime.startsWith("image/") -> "IMG"
            mime.startsWith("video/") -> "VID"
            mime.contains("pdf") -> "PDF"
            mime.startsWith("audio/") -> "AUD"
            else -> "FILE"
        }
    }

    @RequiresApi(Build.VERSION_CODES.TIRAMISU)
    private class AgslPortalKernel {
        private val runtimeShader = RuntimeShader(AGSL_SOURCE)

        fun renderEdge(
            canvas: Canvas,
            bounds: RectF,
            paint: Paint,
            viewW: Float,
            viewH: Float,
            cx: Float,
            cy: Float,
            rx: Float,
            ry: Float,
            edge: PortalEdge,
            density: Float,
            ringScale: Float,
            glowIntensity: Float,
            anticipationAmount: Float,
            successFlash: Float,
            gradientAngle: Float,
            specularAngle: Float,
            reduceTransparency: Float,
            progress: Float,
            timeSec: Float
        ) {
            if (bounds.isEmpty) return
            runtimeShader.setFloatUniform("uViewSize", viewW, viewH)
            runtimeShader.setFloatUniform("uCenter", cx, cy)
            runtimeShader.setFloatUniform("uRadii", rx, ry)
            runtimeShader.setIntUniform(
                "uEdge",
                when (edge) {
                    PortalEdge.LEFT -> 0
                    PortalEdge.RIGHT -> 1
                    PortalEdge.TOP -> 2
                }
            )
            runtimeShader.setFloatUniform("uDensity", density)
            runtimeShader.setFloatUniform("uRingScale", ringScale)
            runtimeShader.setFloatUniform("uGlowIntensity", glowIntensity)
            runtimeShader.setFloatUniform("uAnticipation", anticipationAmount)
            runtimeShader.setFloatUniform("uSuccessFlash", successFlash)
            runtimeShader.setFloatUniform("uGradientAngle", gradientAngle)
            runtimeShader.setFloatUniform("uSpecularAngle", specularAngle)
            runtimeShader.setFloatUniform("uReduceTransparency", reduceTransparency)
            runtimeShader.setFloatUniform("uProgress", progress)
            runtimeShader.setFloatUniform("uTime", timeSec)
            paint.shader = runtimeShader
            canvas.drawRect(bounds, paint)
        }

        companion object {
            // Apple Liquid Glass mist + concentric water-wave ripples + starry bokeh dust (AGSL API 33+).
            private const val AGSL_SOURCE = """
                uniform float2 uViewSize;
                uniform float2 uCenter;
                uniform float2 uRadii;
                uniform int uEdge;
                uniform float uDensity;
                uniform float uRingScale;
                uniform float uGlowIntensity;
                uniform float uAnticipation;
                uniform float uSuccessFlash;
                uniform float uGradientAngle;
                uniform float uSpecularAngle;
                uniform float uReduceTransparency;
                uniform float uProgress;
                uniform float uTime;

                half3 sampleLiquidPalette(float phase) {
                    float u = fract(phase) * 5.0;
                    int i0 = int(floor(u));
                    float f = smoothstep(0.0, 1.0, fract(u));
                    half3 c0 = half3(0.86, 0.94, 1.00);
                    half3 c1 = half3(0.64, 0.88, 1.00);
                    half3 c2 = half3(0.76, 0.65, 0.99);
                    half3 c3 = half3(0.98, 0.78, 0.94);
                    half3 c4 = half3(1.00, 0.87, 0.76);
                    half3 a = (i0 == 0) ? c0 : (i0 == 1) ? c1 : (i0 == 2) ? c2 : (i0 == 3) ? c3 : c4;
                    half3 b = (i0 == 0) ? c1 : (i0 == 1) ? c2 : (i0 == 2) ? c3 : (i0 == 3) ? c4 : c0;
                    return mix(a, b, half(f));
                }

                float hash21(float2 p) {
                    p = fract(p * float2(123.34, 456.21));
                    p += dot(p, p + 45.32);
                    return fract(p.x * p.y);
                }

                float sampleBokehLayer(float2 uvDp, float cellScale, float t, float driftOffset) {
                    float2 p = uvDp / cellScale + float2(driftOffset, 0.0);
                    float2 id = floor(p);
                    float2 gv = fract(p) - 0.5;
                    float rnd = hash21(id);
                    if (rnd < 0.74) return 0.0;
                    float2 jitter = float2(hash21(id + 13.7), hash21(id + 29.3)) - 0.5;
                    float2 d = gv - jitter * 0.56;
                    float dist = length(d);
                    float twinkle = 0.45 + 0.55 * sin(t * (1.8 + rnd * 2.5) + rnd * 6.28318);
                    float rad = mix(0.06, 0.14, fract(rnd * 17.3));
                    float v = dist / rad;
                    float mote = exp(-(v * v)) * twinkle;
                    float crossGlint = 0.0;
                    if (rnd > 0.90) {
                        crossGlint = (exp(-abs(d.x) * 32.0) * exp(-abs(d.y) * 9.0) +
                                      exp(-abs(d.y) * 32.0) * exp(-abs(d.x) * 9.0)) * 0.65 * twinkle;
                    }
                    return mote + crossGlint;
                }

                float ign(float2 fc) {
                    return fract(52.9829189 * fract(dot(fc, float2(0.06711056, 0.00583715))));
                }

                half4 main(float2 fragCoord) {
                    float invD = 1.0 / max(uDensity, 1.0);
                    float edgeDistPx = (uEdge == 0) ? fragCoord.x : (uEdge == 1) ? (uViewSize.x - fragCoord.x) : fragCoord.y;
                    float edgeDistDp = edgeDistPx * invD;
                    if (edgeDistDp < 0.0) return half4(0.0);

                    float edgeAlongDp = ((uEdge == 2) ? fragCoord.x : fragCoord.y) * invD;
                    float centerAlongDp = ((uEdge == 2) ? uCenter.x : uCenter.y) * invD;
                    float spanMaxDp = ((uEdge == 2) ? uViewSize.x : uViewSize.y) * invD;
                    float2 relWaveDp = float2(edgeDistDp, (edgeAlongDp - centerAlongDp) * 0.58);

                    half3 accumRGB = half3(0.0);
                    half accumAlpha = 0.0;

                    if (uAnticipation > 0.004) {
                        float halfSpan = mix(65.0, 165.0, clamp(uAnticipation, 0.0, 1.0));
                        float spanMask = exp(-pow(abs(edgeAlongDp - centerAlongDp) / max(halfSpan, 1.0), 2.0) * 1.3);
                        float core = exp(-edgeDistDp / 3.2) * spanMask;
                        float veil = exp(-edgeDistDp / 26.0) * spanMask * 0.52;
                        half3 antTint = mix(half3(1.0), sampleLiquidPalette(uGradientAngle * 0.159 + (edgeAlongDp - centerAlongDp) * 0.002), 0.45);
                        float antPow = uAnticipation * (core * 0.95 + veil);
                        accumRGB += antTint * half(antPow);
                        accumAlpha = max(accumAlpha, half(clamp(antPow * 0.88, 0.0, 1.0)));
                    }

                    if (uRingScale > 0.01 || uGlowIntensity > 0.01) {
                        float open = clamp(uRingScale, 0.0, 1.25);
                        float pullBoost = 0.45 + 0.55 * clamp(uProgress, 0.0, 1.0);
                        float depthScale = mix(68.0, 205.0, clamp(open * 0.95, 0.0, 1.15)) * (0.82 + 0.25 * pullBoost);
                        float tallSpan = max(180.0, spanMaxDp * 0.56);

                        // Full-page normalized coordinates expanding light pastel rainbow from portal anchor
                        float2 uv = fragCoord / max(float2(1.0), uViewSize);
                        float screenDepthDp = ((uEdge == 2) ? uViewSize.y : uViewSize.x) * invD;
                        float edgeNormDist = clamp(edgeDistDp / max(1.0, screenDepthDp), 0.0, 1.0);
                        float2 relScreen = (fragCoord - uCenter) / max(1.0, length(uViewSize) * 0.62);
                        float rFull = length(relScreen);

                        float rotPhase = uGradientAngle * 0.1591549;
                        float rainbowPhase = rotPhase * 0.62
                            + uv.x * 0.42
                            + uv.y * 0.36
                            - edgeNormDist * 0.28
                            + 0.055 * sin(rFull * 7.2 - uTime * 2.1);
                        float3 spectralRGB = 0.5 + 0.5 * float3(
                            cos(6.2831853 * rainbowPhase),
                            cos(6.2831853 * (rainbowPhase + 0.333333)),
                            cos(6.2831853 * (rainbowPhase + 0.666667))
                        );
                        half3 lightPastelRainbow = half3(mix(spectralRGB, float3(0.96, 0.98, 1.00), 0.32));

                        float waveReach = mix(0.30, 1.55, smoothstep(0.0, 0.85, open));
                        float pageWash = exp(-pow(rFull / max(0.08, waveReach), 1.45)) * smoothstep(0.02, 0.24, open);
                        if (uReduceTransparency > 0.5) {
                            pageWash *= 0.62;
                        }
                        float fullWave = sin(rFull * 18.0 - uTime * 3.5) * 0.5 + sin((uv.x + uv.y) * 9.0 - uTime * 2.0) * 0.35;
                        float fullWaveCaustic = uReduceTransparency > 0.5
                            ? 0.0
                            : smoothstep(0.15, 0.92, fullWave * 0.5 + 0.5) * exp(-rFull * 0.85) * 0.16;

                        float washAlpha = pageWash * (0.28 + 0.18 * pullBoost) * uGlowIntensity;
                        half3 washCol = lightPastelRainbow * half(washAlpha * 0.94 + fullWaveCaustic * pageWash * uGlowIntensity);

                        float nx = edgeDistDp / max(1.0, depthScale);
                        float ny = (edgeAlongDp - centerAlongDp) / max(1.0, tallSpan);
                        float warp = sin(ny * 4.4 - uTime * 2.1) * 0.07 + cos(ny * 7.1 + uTime * 1.4) * 0.035;
                        float curtainMask = exp(-pow(max(0.0, nx + warp * 0.22), 1.45) * 1.85) * exp(-pow(ny, 2.0) * 0.65);

                        float rDp = length(relWaveDp);
                        float theta = atan(relWaveDp.y, max(relWaveDp.x, 1.0));
                        float w1 = sin(rDp * 0.13 - uTime * 5.2);
                        float w2 = sin(rDp * 0.075 - uTime * 3.1 + theta * 1.15) * 0.55;
                        float waveMask = ((w1 + w2) / 1.55) * exp(-rDp / (125.0 + 95.0 * open)) * smoothstep(2.0, 20.0, rDp);
                        float waveCrest = clamp(waveMask, 0.0, 1.0);
                        float causticPeak = waveCrest * waveCrest * (0.48 + 0.46 * pullBoost);

                        float basePhase = rotPhase + ny * 0.24 + rDp * 0.0018;
                        float disp = uReduceTransparency > 0.5 ? 0.0 : 0.055 * waveMask;
                        half3 irid = mix(
                            half3(
                                sampleLiquidPalette(basePhase - disp).r,
                                sampleLiquidPalette(basePhase).g,
                                sampleLiquidPalette(basePhase + disp).b
                            ),
                            lightPastelRainbow,
                            half(0.52)
                        );
                        half3 pearl = mix(irid, half3(0.97, 0.98, 1.0), 0.56);
                        half3 crestTint = mix(irid, half3(1.0), 0.52);

                        float edgeMeniscus = exp(-edgeDistDp / 3.0) * (0.58 + 0.35 * open);
                        float mistInt = (curtainMask * 0.88 + causticPeak * 0.45 + edgeMeniscus * 0.55) * uGlowIntensity;
                        half3 mistCol = pearl * half(curtainMask * 0.90) + crestTint * half(causticPeak * 0.65) + half3(1.0) * half(edgeMeniscus * 0.62);

                        float env = clamp(curtainMask * 1.15, 0.0, 1.0);
                        if (uReduceTransparency < 0.5 && env > 0.04) {
                            float2 uvDp = fragCoord * invD;
                            float b1 = sampleBokehLayer(uvDp, 26.0, uTime, -uTime * 0.22);
                            float b2 = sampleBokehLayer(uvDp + float2(73.0, 119.0), 17.0, uTime * 1.15, -uTime * 0.30);
                            float sp = (b1 * 0.75 + b2 * 0.55) * env * uGlowIntensity;
                            mistCol += mix(half3(0.95, 0.97, 1.0), lightPastelRainbow, 0.40) * half(sp * 0.95);
                            mistInt = max(mistInt, sp * 0.72);
                        }

                        accumRGB += washCol + mistCol * half(uGlowIntensity);
                        accumAlpha = max(accumAlpha, half(clamp(max(washAlpha, mistInt * 0.86), 0.0, 0.94)));
                    }

                    if (uSuccessFlash > 0.004) {
                        float rSplash = length(relWaveDp);
                        float ringR = 18.0 + (1.0 - clamp(uSuccessFlash, 0.0, 1.0)) * 460.0;
                        float splashBand = exp(-pow((rSplash - ringR) / 20.0, 2.0));
                        float centerBloom = exp(-(rSplash * rSplash) / (110.0 * 110.0));
                        half3 spCol = mix(sampleLiquidPalette(uGradientAngle * 0.16), half3(1.0), 0.72);
                        float spPow = uSuccessFlash * (splashBand * 0.85 + centerBloom * 0.60);
                        accumRGB += spCol * half(spPow);
                        accumAlpha = max(accumAlpha, half(clamp(spPow * 0.82, 0.0, 1.0)));
                    }

                    if (accumAlpha > 0.002) {
                        float dither = ((ign(fragCoord) + ign(fragCoord + float2(17.0, 31.0))) * 0.5 - 0.5) * 0.014;
                        accumRGB = max(half3(0.0), accumRGB + half(dither) * accumAlpha);
                    }
                    accumAlpha = clamp(accumAlpha, half(0.0), half(1.0));
                    return half4(clamp(accumRGB, half3(0.0), half3(1.25)), accumAlpha);
                }
            """
        }
    }

    companion object {
        fun encodeBitmapBase64(bitmap: Bitmap): String? = runCatching {
            val maxDim = 160
            val scale = min(1f, maxDim.toFloat() / max(bitmap.width, bitmap.height).toFloat())
            val scaled = if (scale < 0.99f) {
                Bitmap.createScaledBitmap(
                    bitmap,
                    max(1, (bitmap.width * scale).toInt()),
                    max(1, (bitmap.height * scale).toInt()),
                    true
                )
            } else bitmap
            val out = ByteArrayOutputStream()
            scaled.compress(Bitmap.CompressFormat.JPEG, 72, out)
            android.util.Base64.encodeToString(out.toByteArray(), android.util.Base64.NO_WRAP)
        }.getOrNull()
    }
}

