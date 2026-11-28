package local.edgebar.portal

import android.content.Context
import android.content.Intent
import android.graphics.Canvas
import android.graphics.PixelFormat
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.view.DragAndDropPermissions
import android.view.DragEvent
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.Toast
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Coordinates the SYSTEM_ALERT_WINDOW overlay with strict freeze-prevention guarantees:
 *
 * - An idle 8 dp center-edge trigger sliver stays registered so Android's WMS delivers
 *   ACTION_DRAG_STARTED to global drags without obscuring app UI.
 * - Full-screen expanded params use FLAG_NOT_TOUCHABLE | FLAG_NOT_FOCUSABLE for in-app drags,
 *   and are touchable during external Path A drags ONLY until ACTION_DROP / ACTION_DRAG_ENDED /
 *   cancel / watchdog.
 * - Every exit path converges on idempotent `teardownPortal(reason)` backed by a 1 Hz watchdog.
 */
class DragPortalOverlayManager(
    private val context: Context,
    private val connectionManager: PortalConnectionManager
) {
    private val windowManager = context.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private val mainHandler = Handler(Looper.getMainLooper())
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val session = PortalSessionStateMachine()
    private val isTearingDown = AtomicBoolean(false)
    private val destroyed = AtomicBoolean(false)

    val uiState: StateFlow<PortalSessionSnapshot> = session.state

    private var watchdogJob: Job? = null
    private var transferJob: Job? = null
    private var removeWindowJob: Job? = null
    private var dragPermissions: DragAndDropPermissions? = null

    private var edge: PortalEdge = connectionManager.preferredEdge.value
    private var isConnected: Boolean = connectionManager.connectionState.value is ConnectionState.Connected
    private var overlayView: PortalOverlayView? = null
    private var attached = false
    private var windowTouchable = false
    private var isCommitAnimating = false

    val isAttached: Boolean
        get() = attached

    init {
        activeInstance = this
        startWatchdog()
        PortalLog.i("overlay manager initialized")
    }

    private fun dispatch(event: PortalSessionEvent) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            session.dispatch(event)
        } else {
            mainHandler.post { session.dispatch(event) }
        }
    }

    private fun startWatchdog() {
        watchdogJob?.cancel()
        watchdogJob = scope.launch {
            while (isActive) {
                delay(1_000L)
                val reason = session.timeoutReason(SystemClock.uptimeMillis())
                if (reason != null) {
                    PortalLog.w("watchdog fired: $reason (phase=${session.value().phase})")
                    teardownPortal(reason)
                }
            }
        }
    }

    /** Idempotent teardown callable from any thread and every error/exit path. */
    fun teardownPortal(reason: String) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            performTeardown(reason)
        } else {
            mainHandler.post { performTeardown(reason) }
        }
    }

    /** Synchronous teardown used inside the uncaught-exception handler before process termination. */
    fun teardownPortalSync(reason: String) {
        runCatching { performTeardown(reason) }
            .onFailure { PortalLog.e("sync teardown failed", it) }
    }

    private fun performTeardown(reason: String) {
        if (!isTearingDown.compareAndSet(false, true)) {
            PortalLog.d("teardown coalesced ($reason)")
            return
        }
        try {
            PortalLog.i("teardown start reason=$reason attached=$attached touchable=$windowTouchable")
            PortalDiagnostics.recordTeardown(reason)
            session.dispatch(PortalSessionEvent.TornDown(reason))
            if (reason.startsWith("watchdog:")) {
                session.recordWatchdogRecovery()
                PortalDiagnostics.recordWatchdog(reason)
            }

            removeWindowJob?.cancel()
            removeWindowJob = null
            isCommitAnimating = false

            val keepTransfer = reason in setOf("commit_settled", "drag_ended")
            if (!keepTransfer) {
                transferJob?.cancel()
                transferJob = null
                session.dispatch(PortalSessionEvent.TransferTerminal)
                releaseDragPermissionsNow()
            }

            // Force non-touchable + alpha 0 synchronously before detaching window.
            setWindowTouchableNow(false)
            overlayView?.alpha = 0f
            overlayView?.resetVisuals()
            detachOverlay()

            val shouldReattachStandby = !destroyed.get() &&
                !reason.startsWith("trim_memory") &&
                reason != "destroy" &&
                reason != "uncaught_exception" &&
                reason != "overlay_permission_revoked" &&
                Settings.canDrawOverlays(context)
            if (shouldReattachStandby) {
                attachStandbyStrip()
            }
            PortalLog.i("teardown done reason=$reason")
        } finally {
            isTearingDown.set(false)
        }
    }

    fun syncAttachment() {
        mainHandler.post {
            if (destroyed.get()) return@post
            val allowed = Settings.canDrawOverlays(context)
            if (allowed && !attached) {
                attachStandbyStrip()
            } else if (!allowed && attached) {
                teardownPortal("overlay_permission_revoked")
            }
        }
    }

    fun updateEdge(newEdge: PortalEdge) {
        edge = newEdge
        mainHandler.post {
            val view = overlayView ?: return@post
            view.currentEdge = newEdge
            if (attached && !view.isDragExpanded) {
                runCatching {
                    windowManager.updateViewLayout(view, buildStandbyParams(newEdge))
                }.onFailure { PortalLog.w("updateViewLayout(edge) failed: ${it.message}") }
                view.invalidate()
            }
        }
    }

    fun updateConnected(connected: Boolean) {
        isConnected = connected
        mainHandler.post {
            overlayView?.isConnected = connected
            overlayView?.invalidate()
        }
    }

    private fun releaseDragPermissionsNow() {
        val perms = dragPermissions
        dragPermissions = null
        runCatching { perms?.release() }
            .onFailure { PortalLog.w("DragAndDropPermissions.release failed: ${it.message}") }
        overlayView?.releaseDragPermissions()
    }

    fun onCancel(reason: String) = teardownPortal(reason)

    fun debugForceStuck(phase: PortalPhase, ageMs: Long) {
        dispatch(PortalSessionEvent.DebugForceStuck(phase, ageMs))
        if (phase == PortalPhase.DRAGGING || phase == PortalPhase.COMMITTING) {
            mainHandler.post {
                if (!attached) attachStandbyStrip()
                overlayView?.apply {
                    expandToFullScreen(touchable = true)
                    alpha = 1f
                }
            }
        }
    }

    // MARK: - Path B In-App Custom Pointer Drag Bridge

    fun beginInAppDrag(item: DragGhostItem, rawX: Float, rawY: Float) {
        if (!attached) attachStandbyStrip()
        val view = overlayView ?: return
        dispatch(PortalSessionEvent.DragStarted(item.id))
        // Path B keeps the window FLAG_NOT_TOUCHABLE | FLAG_NOT_FOCUSABLE 100% of the time.
        view.beginInAppDrag(item, rawX, rawY)
    }

    fun moveInAppDrag(rawX: Float, rawY: Float) {
        dispatch(PortalSessionEvent.DragMoved)
        overlayView?.moveInAppDrag(rawX, rawY)
    }

    fun endInAppDrag(dropped: Boolean) {
        overlayView?.endInAppDrag(dropped)
    }

    fun showRemoteReceivePortal(
        active: Boolean,
        edge: PortalEdge,
        normalizedY: Float,
        progress: Float,
        mode: PortalAnimMode,
        senderName: String,
        fileCount: Int
    ) {
        mainHandler.post {
            if (destroyed.get()) return@post
            if (!attached) attachStandbyStrip()
            val view = overlayView ?: return@post
            view.updateRemoteReceivePortal(active, edge, normalizedY, progress, mode, senderName, fileCount)
        }
    }

    fun destroy() {
        destroyed.set(true)
        if (activeInstance === this) activeInstance = null
        teardownPortal("destroy")
        watchdogJob?.cancel()
        transferJob?.cancel()
        scope.cancel()
    }

    private fun setWindowTouchableNow(touchable: Boolean) {
        val view = overlayView ?: return
        if (windowTouchable == touchable) return
        val params = if (view.isDragExpanded) {
            buildExpandedParams(touchable = touchable, blurPx = view.currentBlurPx())
        } else {
            buildStandbyParams(edge)
        }
        runCatching {
            windowManager.updateViewLayout(view, params)
            windowTouchable = touchable
            PortalLog.i("window flags touchable=$touchable expanded=${view.isDragExpanded}")
        }.onFailure { PortalLog.w("setWindowTouchable failed: ${it.message}") }
    }

    private fun attachStandbyStrip() {
        if (attached || destroyed.get() || !Settings.canDrawOverlays(context)) return
        val view = PortalOverlayView(context).apply {
            currentEdge = edge
            isConnected = this@DragPortalOverlayManager.isConnected
        }
        val params = buildStandbyParams(edge)
        runCatching {
            windowManager.addView(view, params)
            overlayView = view
            attached = true
            windowTouchable = false
            PortalLog.i("standby edge strip attached (edge=${edge.wireValue})")
        }.onFailure { PortalLog.e("standby window add failed", it) }
    }

    private fun detachOverlay() {
        val view = overlayView ?: return
        runCatching {
            windowManager.removeViewImmediate(view)
            PortalLog.i("window removed immediately")
        }.onFailure {
            if (it is IllegalArgumentException) {
                PortalLog.w("window already removed: ${it.message}")
            } else {
                PortalLog.e("window removal failed", it)
            }
        }
        overlayView = null
        attached = false
        windowTouchable = false
    }

    private fun displaySize(): Pair<Int, Int> {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val bounds = windowManager.currentWindowMetrics.bounds
            bounds.width() to bounds.height()
        } else {
            val dm = context.resources.displayMetrics
            dm.widthPixels to dm.heightPixels
        }
    }

    private fun buildStandbyParams(edge: PortalEdge): WindowManager.LayoutParams {
        val density = context.resources.displayMetrics.density
        val (screenW, screenH) = displaySize()
        // Ultra-slim 8 dp center-edge sliver (never full-screen) so global DragEvents fire without blocking UI.
        val thickness = (8f * density).toInt()
        val spanW = (screenW * 0.50f).toInt().coerceAtLeast((150f * density).toInt())
        val spanH = (screenH * 0.50f).toInt().coerceAtLeast((180f * density).toInt())

        val width = if (edge == PortalEdge.TOP) spanW else thickness
        val height = if (edge == PortalEdge.TOP) thickness else spanH
        val gravity = when (edge) {
            PortalEdge.LEFT -> Gravity.START or Gravity.CENTER_VERTICAL
            PortalEdge.RIGHT -> Gravity.END or Gravity.CENTER_VERTICAL
            PortalEdge.TOP -> Gravity.TOP or Gravity.CENTER_HORIZONTAL
        }

        return WindowManager.LayoutParams(
            width,
            height,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT
        ).apply {
            this.gravity = gravity
            x = 0
            y = 0
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
    }

    private fun buildExpandedParams(touchable: Boolean, blurPx: Int = 0): WindowManager.LayoutParams {
        var flags = WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
            WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
        if (!touchable) {
            flags = flags or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
        }
        val useHardwareBlur = blurPx > 0 &&
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            runCatching { windowManager.isCrossWindowBlurEnabled }.getOrDefault(false)
        if (useHardwareBlur) {
            flags = flags or WindowManager.LayoutParams.FLAG_BLUR_BEHIND
        }
        return WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            flags,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = 0
            y = 0
            if (useHardwareBlur && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                blurBehindRadius = blurPx
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
    }

    private inner class PortalOverlayView(ctx: Context) : View(ctx) {
        var currentEdge: PortalEdge = PortalEdge.RIGHT
        var isConnected: Boolean = false
        var isDragExpanded: Boolean = false
            private set

        private val density = resources.displayMetrics.density
        private var motionPolicy = PortalMotionPolicy.read(context)
        private val renderer = PortalRingShaderRenderer()

        private var inAppSession = false
        private var isActiveDrag = false
        private var isReceivePortal = false
        private var activeDragId: String? = null
        private var ghostItem: DragGhostItem? = null
        private var activeAnimMode: PortalAnimMode = PortalAnimMode.AURORA_ISLAND
        private var activeDeviceLabel: String = "Mac"
        private var activeFileCount: Int = 1

        private var targetPointerX: Float = -1f
        private var targetPointerY: Float = -1f
        private var normalizedAnchor: Float = 0.5f
        private var portalProgress: Float = 0f
        private var crossedThreshold: Boolean = false
        private var openedEmitted: Boolean = false
        private var phaseStartMs: Long = SystemClock.uptimeMillis()
        private var lastBlurAppliedPx: Int = 0
        private var frameCounter: Int = 0
        private var fpsWindowStartMs: Long = 0L

        // All motion driven solely by retargetable springs (no linear/ease tweens).
        private val dimSpring = PortalResponseSpring(response = 0.17f, dampingRatio = 0.96f)
        private val ringSpring = PortalResponseSpring(
            response = PortalSpec.OPENING_RESPONSE,
            dampingRatio = PortalSpec.OPENING_DAMPING
        )
        private val glowSpring = PortalResponseSpring(response = 0.24f, dampingRatio = 0.92f)
        private val anticipationSpring = PortalResponseSpring(response = 0.14f, dampingRatio = 0.82f)
        private val cardScaleSpring = PortalResponseSpring(response = 0.22f, dampingRatio = 0.68f, initialValue = 1f)
        private val ghostXSpring = PortalResponseSpring(response = 0.08f, dampingRatio = 1.0f)
        private val ghostYSpring = PortalResponseSpring(response = 0.08f, dampingRatio = 1.0f)
        private val commitSpring = PortalResponseSpring(response = 0.30f, dampingRatio = 0.82f)
        private val flashSpring = PortalResponseSpring(response = 0.14f, dampingRatio = 0.80f)
        private val checkmarkSpring = PortalResponseSpring(response = 0.24f, dampingRatio = 0.88f)

        private var ringPeakHandled = false
        private var commitPeakHandled = false
        private var commitSettledRunnable: Runnable? = null
        private var pendingResetRunnable: Runnable? = null

        var dragPermissions: DragAndDropPermissions? = null

        init {
            setWillNotDraw(false)
            visibility = VISIBLE
            alpha = 1f
            isClickable = true
            setOnClickListener {
                if (!isDragExpanded) {
                    val launch = Intent(context, MainActivity::class.java).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                        putExtra(MainActivity.EXTRA_OPEN_TAB, MainActivity.TAB_GALLERY)
                    }
                    runCatching { context.startActivity(launch) }
                }
            }
            setOnDragListener { _, event -> handleSystemDragEvent(event) }
        }

        fun currentBlurPx(): Int = lastBlurAppliedPx

        fun releaseDragPermissions() {
            runCatching { dragPermissions?.release() }
                .onFailure { PortalLog.w("DragAndDropPermissions.release failed: ${it.message}") }
            dragPermissions = null
        }

        fun resetVisuals() {
            commitSettledRunnable?.let { removeCallbacks(it) }
            commitSettledRunnable = null
            pendingResetRunnable?.let { removeCallbacks(it) }
            pendingResetRunnable = null
            clearAnimation()

            inAppSession = false
            isActiveDrag = false
            isReceivePortal = false
            ghostItem = null
            activeDragId = null
            activeFileCount = 1
            crossedThreshold = false
            openedEmitted = false
            ringPeakHandled = false
            commitPeakHandled = false
            isDragExpanded = false
            portalProgress = 0f
            lastBlurAppliedPx = 0

            dimSpring.snap(0f)
            ringSpring.snap(0f)
            glowSpring.snap(0f)
            anticipationSpring.snap(0f)
            cardScaleSpring.snap(1f)
            commitSpring.snap(0f)
            flashSpring.snap(0f)
            checkmarkSpring.snap(0f)
            invalidate()
        }

        fun expandToFullScreen(touchable: Boolean) {
            if (!attached) return
            isDragExpanded = true
            windowTouchable = touchable
            val blurPx = if (motionPolicy.animate && !motionPolicy.batterySaver) {
                (20f * density).toInt()
            } else 0
            lastBlurAppliedPx = blurPx
            runCatching {
                windowManager.updateViewLayout(this, buildExpandedParams(touchable, blurPx))
            }.onFailure { PortalLog.w("expand updateViewLayout failed: ${it.message}") }
        }

        override fun dispatchTouchEvent(event: MotionEvent): Boolean {
            // During a real OS drag-and-drop (Path A), InputDispatcher owns pointer capture and never
            // delivers MotionEvents here. Receiving one while expanded proves ACTION_DRAG_ENDED was lost.
            if (isDragExpanded && !inAppSession) {
                PortalLog.w("unexpected MotionEvent(${event.actionMasked}) while expanded -> orphan_touch_escape")
                teardownPortal("orphan_touch_escape")
                return false
            }
            return super.dispatchTouchEvent(event)
        }

        fun beginInAppDrag(item: DragGhostItem, rawX: Float, rawY: Float) {
            motionPolicy = PortalMotionPolicy.read(context)
            inAppSession = true
            isActiveDrag = true
            isReceivePortal = false
            isCommitAnimating = false
            activeAnimMode = connectionManager.mesh.effectiveMode.value
            val selectedIds = connectionManager.mesh.selectedTargetIds.value
            val peers = connectionManager.mesh.trustedPeers.value
            activeDeviceLabel = when {
                selectedIds.size > 1 -> "${selectedIds.size} devices"
                selectedIds.size == 1 -> peers.firstOrNull { it.deviceId == selectedIds.first() }?.name ?: "Peer"
                else -> "Mac"
            }
            activeFileCount = maxOf(1, item.uris.size)
            crossedThreshold = false
            openedEmitted = false
            ringPeakHandled = false
            commitPeakHandled = false
            activeDragId = item.id
            ghostItem = item
            phaseStartMs = SystemClock.uptimeMillis()

            // Path B NEVER enables window touch interception -> freeze-proof by construction.
            expandToFullScreen(touchable = false)
            alpha = 1f
            val loc = IntArray(2)
            getLocationOnScreen(loc)
            targetPointerX = rawX - loc[0]
            targetPointerY = rawY - loc[1]
            ghostXSpring.snap(targetPointerX)
            ghostYSpring.snap(targetPointerY)

            triggerPickupAndAnticipation(item)
            updateProximityMetrics()
            connectionManager.beginLiveDrag(
                dragId = item.id,
                name = item.title,
                size = item.sizeBytes,
                mime = item.mime,
                thumbnailBase64 = item.thumbnailBase64,
                edge = currentEdge,
                normalizedY = normalizedAnchor.toDouble()
            )
            postInvalidateOnAnimation()
        }

        fun moveInAppDrag(rawX: Float, rawY: Float) {
            if (!inAppSession || !isActiveDrag) return
            val loc = IntArray(2)
            getLocationOnScreen(loc)
            targetPointerX = rawX - loc[0]
            targetPointerY = rawY - loc[1]
            if (motionPolicy.animate) {
                ghostXSpring.retarget(targetPointerX, response = 0.075f, dampingRatio = 1.0f)
                ghostYSpring.retarget(targetPointerY, response = 0.075f, dampingRatio = 1.0f)
            } else {
                ghostXSpring.snap(targetPointerX)
                ghostYSpring.snap(targetPointerY)
            }
            updateProximityMetrics()

            activeDragId?.let { id ->
                connectionManager.sendLiveDragMove(id, portalProgress.toDouble(), normalizedAnchor.toDouble())
            }
            postInvalidateOnAnimation()
        }

        fun endInAppDrag(dropped: Boolean) {
            if (!inAppSession) return
            val item = ghostItem
            val dragId = activeDragId
            val shouldCommit = dropped && (portalProgress >= 0.58f || crossedThreshold)

            if (shouldCommit && item != null && dragId != null && item.uris.isNotEmpty()) {
                isActiveDrag = false
                inAppSession = false
                val selected = connectionManager.mesh.selectedTargetIds.value
                val primaryId = connectionManager.currentConfig().deviceId
                val extraTargets = selected.filter { it != primaryId }
                triggerCommitSequence(dragId) {
                    launchFileTransfer(dragId, item.uris)
                    if (extraTargets.isNotEmpty()) {
                        connectionManager.mesh.sendToTargets(item.uris, extraTargets, currentEdge)
                    }
                }
            } else {
                isActiveDrag = false
                inAppSession = false
                if (dragId != null) connectionManager.cancelLiveDrag(dragId)
                triggerCancelCollapse("in_app_cancel")
            }
        }

        private fun triggerPickupAndAnticipation(item: DragGhostItem) {
            if (motionPolicy.animate) {
                dimSpring.retarget(PortalSpec.DIM_TARGET_ALPHA, response = 0.16f, dampingRatio = 0.96f)
                cardScaleSpring.snap(0.94f) // micro squash -> lift overshoot -> 1.05
                cardScaleSpring.retarget(PortalSpec.PICKUP_LIFT_SCALE, response = 0.22f, dampingRatio = 0.62f)
                anticipationSpring.retarget(1.0f, response = 0.14f, dampingRatio = 0.80f)
                glowSpring.retarget(0.65f, response = 0.18f, dampingRatio = 0.90f)
                ringSpring.snap(0.08f)
                ringSpring.retarget(0.24f, response = 0.15f, dampingRatio = 0.82f)
            } else {
                dimSpring.snap(PortalSpec.DIM_TARGET_ALPHA)
                cardScaleSpring.snap(PortalSpec.PICKUP_LIFT_SCALE)
                anticipationSpring.snap(0.5f)
                glowSpring.snap(0.8f)
                ringSpring.snap(1.0f)
            }
            PortalHaptics.perform(this, context, PortalHapticCue.PICKUP)
        }

        private fun triggerCommitSequence(dragId: String, onBeginTransfer: () -> Unit) {
            // Revoke touchability immediately on drop — transfer runs in notification while visual collapses <= 460 ms.
            isCommitAnimating = true
            setWindowTouchableNow(false)
            dispatch(PortalSessionEvent.DragDropped)
            PortalHaptics.perform(this, context, PortalHapticCue.COMMIT_CLICK)

            commitPeakHandled = false
            commitSpring.snap(0f)
            commitSpring.retarget(1f, response = 0.24f, dampingRatio = 0.86f)
            if (motionPolicy.animate) {
                ringSpring.retarget(PortalSpec.COMMIT_PULSE_SCALE, response = 0.20f, dampingRatio = 0.58f)
                cardScaleSpring.retarget(1.09f, response = 0.18f, dampingRatio = 0.60f)
            }

            // Transition smoothly to checkmark + soft flash (~40ms after commit click) and close <= 470 ms.
            commitSettledRunnable?.let { removeCallbacks(it) }
            commitSettledRunnable = Runnable {
                PortalHaptics.perform(this@PortalOverlayView, context, PortalHapticCue.COMMIT_SETTLE)
                dispatch(PortalSessionEvent.SuccessStarted)
                checkmarkSpring.snap(0f)
                checkmarkSpring.retarget(1f, response = 0.22f, dampingRatio = 0.88f)
                flashSpring.snap(0f)
                flashSpring.retarget(if (motionPolicy.animate) 1f else 0.2f, response = 0.12f, dampingRatio = 0.82f)
                ringSpring.retarget(0f, response = 0.26f, dampingRatio = 0.88f)
                glowSpring.retarget(0f, response = 0.28f, dampingRatio = 0.90f)
                dimSpring.retarget(0f, response = 0.34f, dampingRatio = 0.94f)
                PortalHaptics.perform(this@PortalOverlayView, context, PortalHapticCue.SUCCESS)
                postInvalidateOnAnimation()
            }
            postDelayed(commitSettledRunnable, 110L)

            removeWindowJob?.cancel()
            removeWindowJob = scope.launch {
                delay(460L)
                teardownPortal("commit_settled")
            }
            onBeginTransfer()
            postInvalidateOnAnimation()
        }

        private fun triggerCancelCollapse(reason: String) {
            setWindowTouchableNow(false)
            if (!motionPolicy.animate) {
                teardownPortal(reason)
                return
            }
            dimSpring.retarget(0f, response = 0.48f, dampingRatio = 0.94f)
            ringSpring.retarget(0f, response = 0.30f, dampingRatio = 0.88f)
            glowSpring.retarget(0f, response = 0.28f, dampingRatio = 0.92f)
            anticipationSpring.retarget(0f, response = 0.16f, dampingRatio = 0.95f)
            cardScaleSpring.retarget(0.30f, response = 0.28f, dampingRatio = 0.90f)

            removeWindowJob?.cancel()
            removeWindowJob = scope.launch {
                delay(320L)
                teardownPortal(reason)
            }
            postInvalidateOnAnimation()
        }

        private fun launchFileTransfer(dragId: String, uris: List<Uri>) {
            transferJob?.cancel()
            transferJob = scope.launch {
                dispatch(PortalSessionEvent.TransferStarted)
                val res = runCatching {
                    withTimeout(PortalSessionStateMachine.TRANSFER_MAX_MS) {
                        connectionManager.completeLiveDragDrop(context, dragId, uris)
                    }
                }.getOrElse { t ->
                    connectionManager.cancelLiveDrag(dragId)
                    Result.failure(
                        if (t is SecurityException) {
                            IllegalStateException("Source app blocked overlay URI access. Use Portal Gallery or Share → Send to Mac.")
                        } else t
                    )
                }
                dispatch(PortalSessionEvent.TransferTerminal)
                releaseDragPermissionsNow()
                if (res.isFailure) {
                    PortalLog.e("transfer failed dragId=$dragId: ${res.exceptionOrNull()?.message}")
                    withContext(Dispatchers.Main) {
                        Toast.makeText(
                            context,
                            res.exceptionOrNull()?.message ?: "Transfer failed",
                            Toast.LENGTH_LONG
                        ).show()
                    }
                } else {
                    PortalLog.i("transfer complete dragId=$dragId")
                }
            }
        }

        private fun mimesOf(event: DragEvent): List<String> {
            val desc = event.clipDescription ?: return emptyList()
            return (0 until desc.mimeTypeCount).map { desc.getMimeType(it) }
        }

        private fun acceptsMime(event: DragEvent): Boolean {
            val desc = event.clipDescription ?: return false
            if (desc.hasMimeType("*/*")) return true
            if (desc.hasMimeType("image/*") || desc.hasMimeType("video/*")) return true
            return mimesOf(event).any {
                it == "*/*" || it.startsWith("image/") || it.startsWith("video/") || it.contains("pdf")
            }
        }

        private fun handleSystemDragEvent(event: DragEvent): Boolean {
            if (inAppSession) return false

            val mimes = mimesOf(event)
            when (event.action) {
                DragEvent.ACTION_DRAG_STARTED -> {
                    motionPolicy = PortalMotionPolicy.read(context)
                    val desc = event.clipDescription
                    val label = desc?.label?.toString()
                    val ignored = when {
                        desc == null -> "no_clip_description"
                        !acceptsMime(event) -> "unsupported_mime:${mimes.joinToString(",")}"
                        else -> null
                    }
                    PortalLog.i(
                        "ACTION_DRAG_STARTED mimes=${mimes.joinToString("|").ifEmpty { "<none>" }} " +
                            "label=$label sourcePackage=unavailable(api)${ignored?.let { " ignored=$it" } ?: ""}"
                    )
                    PortalDiagnostics.recordDrag("ACTION_DRAG_STARTED", mimes, label, ignored)
                    if (ignored != null) return false

                    expandToFullScreen(touchable = true)
                    alpha = 1f
                    isActiveDrag = true
                    isCommitAnimating = false
                    crossedThreshold = false
                    openedEmitted = false
                    ringPeakHandled = false
                    commitPeakHandled = false
                    phaseStartMs = SystemClock.uptimeMillis()

                    val dragId = UUID.randomUUID().toString()
                    activeDragId = dragId
                    dispatch(PortalSessionEvent.DragStarted(dragId))

                    val mime = mimes.firstOrNull() ?: "*/*"
                    val name = label?.takeIf { it.isNotBlank() } ?: defaultNameForMime(mime)
                    val item = DragGhostItem(dragId, name, mime, 0L, emptyList(), null)
                    ghostItem = item

                    val (screenW, screenH) = displaySize()
                    targetPointerX = if (width > 64f * density && event.x > 0f) event.x else screenW * 0.5f
                    targetPointerY = if (height > 64f * density && event.y > 0f) event.y else screenH * 0.5f
                    ghostXSpring.snap(targetPointerX)
                    ghostYSpring.snap(targetPointerY)

                    triggerPickupAndAnticipation(item)
                    updateProximityMetrics()
                    connectionManager.beginLiveDrag(
                        dragId = dragId,
                        name = name,
                        size = 0L,
                        mime = mime,
                        thumbnailBase64 = null,
                        edge = currentEdge,
                        normalizedY = normalizedAnchor.toDouble()
                    )
                    postInvalidateOnAnimation()
                    return true
                }

                DragEvent.ACTION_DRAG_ENTERED, DragEvent.ACTION_DRAG_LOCATION -> {
                    if (!isActiveDrag) return false
                    targetPointerX = event.x
                    targetPointerY = event.y
                    if (motionPolicy.animate) {
                        ghostXSpring.retarget(targetPointerX, response = 0.075f, dampingRatio = 1.0f)
                        ghostYSpring.retarget(targetPointerY, response = 0.075f, dampingRatio = 1.0f)
                    } else {
                        ghostXSpring.snap(targetPointerX)
                        ghostYSpring.snap(targetPointerY)
                    }
                    updateProximityMetrics()
                    dispatch(PortalSessionEvent.DragMoved)
                    activeDragId?.let { id ->
                        connectionManager.sendLiveDragMove(id, portalProgress.toDouble(), normalizedAnchor.toDouble())
                    }
                    postInvalidateOnAnimation()
                    return true
                }

                DragEvent.ACTION_DROP -> {
                    PortalDiagnostics.recordDrag("ACTION_DROP", mimes, event.clipDescription?.label?.toString(), null)
                    if (!isActiveDrag) return false
                    targetPointerX = event.x
                    targetPointerY = event.y
                    ghostXSpring.snap(targetPointerX)
                    ghostYSpring.snap(targetPointerY)
                    updateProximityMetrics()

                    // Activity reference is only non-null if our own Activity is resumed foreground (e.g. split screen).
                    val activity = PortalActivityTracker.current()
                    if (activity != null) {
                        runCatching<DragAndDropPermissions?> { activity.requestDragAndDropPermissions(event) }
                            .onSuccess { perms -> dragPermissions = perms }
                            .onFailure { err -> PortalLog.w("requestDragAndDropPermissions failed: ${err.message}") }
                    } else {
                        PortalLog.w("ACTION_DROP without foreground Activity: relying on source DRAG_FLAG_GLOBAL_URI_READ")
                    }

                    val dragId = activeDragId
                    val uris = extractUris(event.clipData)
                    val dropAccepted = (portalProgress >= 0.58f || crossedThreshold) && uris.isNotEmpty()

                    if (dropAccepted && dragId != null) {
                        isActiveDrag = false
                        triggerCommitSequence(dragId) {
                            launchFileTransfer(dragId, uris)
                        }
                        return true
                    } else {
                        isActiveDrag = false
                        val reason = if (uris.isEmpty()) "drop_no_uris" else "drop_outside_portal"
                        PortalLog.w("drop rejected: $reason progress=${"%.2f".format(portalProgress)}")
                        if (dragId != null) connectionManager.cancelLiveDrag(dragId)
                        triggerCancelCollapse(reason)
                        return false
                    }
                }

                DragEvent.ACTION_DRAG_ENDED -> {
                    PortalLog.i("ACTION_DRAG_ENDED result=${event.result} commitAnim=$isCommitAnimating wasActive=$isActiveDrag")
                    PortalDiagnostics.recordDrag("ACTION_DRAG_ENDED", mimes, event.clipDescription?.label?.toString(), null)
                    if (isCommitAnimating && event.result) {
                        // Touchability is already disabled; let the 460 ms commit checkmark/collapse finish cleanly.
                        setWindowTouchableNow(false)
                        return true
                    }
                    if (isActiveDrag && !event.result) {
                        activeDragId?.let { connectionManager.cancelLiveDrag(it) }
                    }
                    isActiveDrag = false
                    teardownPortal("drag_ended")
                    return true
                }
            }
            return false
        }

        private fun updateProximityMetrics() {
            val w = max(1f, width.toFloat())
            val h = max(1f, height.toFloat())
            val (screenW, screenH) = if (w > 64f * density && h > 64f * density) w to h else {
                val pair = displaySize()
                max(1f, pair.first.toFloat()) to max(1f, pair.second.toFloat())
            }

            val approachBandPx = max(180f * density, min(screenW, screenH) * 0.44f)
            val distToEdge = when (currentEdge) {
                PortalEdge.LEFT -> targetPointerX.coerceAtLeast(0f)
                PortalEdge.RIGHT -> (screenW - targetPointerX).coerceAtLeast(0f)
                PortalEdge.TOP -> targetPointerY.coerceAtLeast(0f)
            }

            portalProgress = (1f - (distToEdge / approachBandPx)).coerceIn(0f, 1f)
            normalizedAnchor = when (currentEdge) {
                PortalEdge.LEFT, PortalEdge.RIGHT -> (targetPointerY / screenH).coerceIn(0.08f, 0.92f)
                PortalEdge.TOP -> (targetPointerX / screenW).coerceIn(0.08f, 0.92f)
            }

            if (!openedEmitted && portalProgress >= 0.16f) {
                openedEmitted = true
                ringPeakHandled = false
                if (motionPolicy.animate) {
                    ringSpring.snap(max(ringSpring.value, PortalSpec.OPENING_START_SCALE))
                    ringSpring.retarget(
                        PortalSpec.OPENING_OVERSHOOT_SCALE,
                        response = PortalSpec.OPENING_RESPONSE,
                        dampingRatio = PortalSpec.OPENING_DAMPING
                    )
                    glowSpring.retarget(1f, response = PortalSpec.OPENING_RESPONSE, dampingRatio = 0.88f)
                    anticipationSpring.retarget(0f, response = 0.16f, dampingRatio = 0.92f)
                } else {
                    ringSpring.snap(1f)
                    glowSpring.snap(1f)
                    anticipationSpring.snap(0f)
                }
                PortalHaptics.perform(this, context, PortalHapticCue.PORTAL_OPEN)
            }

            if (!crossedThreshold && portalProgress >= 0.68f) {
                crossedThreshold = true
                PortalHaptics.perform(this, context, PortalHapticCue.THRESHOLD_TICK)
            } else if (crossedThreshold && portalProgress < 0.54f) {
                crossedThreshold = false
            }
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            if (!attached || !isAttachedToWindow) return
            val drawStartNs = System.nanoTime()
            val w = width.toFloat()
            val h = height.toFloat()
            if (w <= 1f || h <= 1f || !isAttachedToWindow) return

            val nowMs = SystemClock.uptimeMillis()
            if (!isDragExpanded) {
                renderer.drawIdleStrip(canvas, w, h, density, currentEdge, isConnected)
                return
            }

            // Step springs synchronously with vsync
            val dim = dimSpring.step(nowMs)
            val ring = ringSpring.step(nowMs)
            val glow = glowSpring.step(nowMs)
            val anticipation = anticipationSpring.step(nowMs)
            val cScale = cardScaleSpring.step(nowMs)
            val gx = ghostXSpring.step(nowMs)
            val gy = ghostYSpring.step(nowMs)
            val commitP = commitSpring.step(nowMs)
            val flash = flashSpring.step(nowMs)
            val checkP = checkmarkSpring.step(nowMs)

            // Retarget opening overshoot 1.05 -> 1.0 smoothly without restarting spring
            if (openedEmitted && !isCommitAnimating && !ringPeakHandled && ring >= PortalSpec.OPENING_OVERSHOOT_SCALE - 0.015f) {
                ringPeakHandled = true
                ringSpring.retarget(1.0f, response = PortalSpec.OPENING_RESPONSE, dampingRatio = PortalSpec.OPENING_DAMPING)
            }
            if (isCommitAnimating && !commitPeakHandled && ring >= PortalSpec.COMMIT_PULSE_SCALE - 0.02f) {
                commitPeakHandled = true
                ringSpring.retarget(1.0f, response = 0.28f, dampingRatio = 0.80f)
                cardScaleSpring.retarget(1.0f, response = 0.28f, dampingRatio = 0.80f)
            }
            if (isCommitAnimating && flash >= 0.85f) {
                flashSpring.retarget(0f, response = 0.28f, dampingRatio = 0.92f)
            }

            val elapsedSec = (nowMs - phaseStartMs) / 1000f
            val gradAngle = elapsedSec * ((2f * PI.toFloat()) / PortalSpec.ROTATION_PERIOD_SEC) *
                (if (motionPolicy.animate) motionPolicy.animatorScale.coerceIn(0.25f, 1f) else 0f)
            val specAngle = elapsedSec * 1.65f

            renderer.drawActivePortal(
                canvas = canvas,
                width = w,
                height = h,
                density = density,
                edge = currentEdge,
                dimFraction = dim,
                ringScale = ring,
                glowAlpha = glow,
                anticipationAmount = anticipation,
                portalProgress = portalProgress,
                commitProgress = commitP,
                successFlash = flash,
                checkmarkProgress = checkP,
                normalizedAnchor = normalizedAnchor,
                ghostX = gx,
                ghostY = gy,
                cardScale = cScale,
                gradientAngleRad = gradAngle,
                specularAngleRad = specAngle,
                motionPolicy = motionPolicy,
                ghostItem = ghostItem,
                inDropZone = crossedThreshold || portalProgress >= 0.62f,
                animMode = activeAnimMode,
                deviceLabel = activeDeviceLabel,
                fileCount = activeFileCount,
                incomingDirection = isReceivePortal
            )

            val drawDurationMs = (System.nanoTime() - drawStartNs) / 1_000_000.0
            connectionManager.mesh.recordRenderFrameDuration(drawDurationMs, nowMs)
            activeAnimMode = connectionManager.mesh.effectiveMode.value

            // Telemetry FPS tracking
            if (fpsWindowStartMs == 0L) fpsWindowStartMs = nowMs
            frameCounter++
            if (nowMs - fpsWindowStartMs >= 1_000L) {
                fpsWindowStartMs = nowMs
                frameCounter = 0
            }

            val settledIdle = !isActiveDrag && !inAppSession && !isCommitAnimating &&
                dimSpring.isSettled && dim <= 0.004f && ring <= 0.004f
            if (settledIdle) {
                // Stop infinite animations immediately when idle and detach full-screen window.
                if (pendingResetRunnable == null) {
                    pendingResetRunnable = Runnable {
                        pendingResetRunnable = null
                        teardownPortal("idle_settled")
                    }
                    post(pendingResetRunnable)
                }
                return
            }

            val needsNextFrame = isActiveDrag || isCommitAnimating ||
                !dimSpring.isSettled || !ringSpring.isSettled || !glowSpring.isSettled ||
                !anticipationSpring.isSettled || !cardScaleSpring.isSettled ||
                !ghostXSpring.isSettled || !ghostYSpring.isSettled ||
                !commitSpring.isSettled || !flashSpring.isSettled || !checkmarkSpring.isSettled ||
                dim > 0.005f || ring > 0.005f
            if (needsNextFrame) {
                postInvalidateOnAnimation()
            }
        }

        fun updateRemoteReceivePortal(
            active: Boolean,
            remoteEdge: PortalEdge,
            yNorm: Float,
            progress: Float,
            mode: PortalAnimMode,
            senderName: String,
            fileCount: Int
        ) {
            if (!active) {
                if (isReceivePortal) {
                    isReceivePortal = false
                    triggerCancelCollapse("remote_receive_done")
                }
                return
            }
            motionPolicy = PortalMotionPolicy.read(context)
            currentEdge = remoteEdge
            activeAnimMode = mode
            activeDeviceLabel = senderName.ifBlank { "Sender" }
            activeFileCount = maxOf(1, fileCount)
            isReceivePortal = true
            isActiveDrag = false
            normalizedAnchor = yNorm.coerceIn(0.08f, 0.92f)
            portalProgress = progress.coerceIn(0f, 1f)
            if (!isDragExpanded) {
                expandToFullScreen(touchable = false) // Strictly non-touchable during incoming receive
                alpha = 1f
                phaseStartMs = SystemClock.uptimeMillis()
                dimSpring.retarget(PortalSpec.DIM_TARGET_ALPHA * 0.7f, response = 0.22f, dampingRatio = 0.94f)
                ringSpring.retarget(1f, response = PortalSpec.OPENING_RESPONSE, dampingRatio = PortalSpec.OPENING_DAMPING)
                glowSpring.retarget(1f, response = 0.22f, dampingRatio = 0.9f)
                PortalHaptics.perform(this, context, PortalHapticCue.PORTAL_OPEN)
            }
            postInvalidateOnAnimation()
        }

        private fun extractUris(clipData: android.content.ClipData?): List<Uri> {
            if (clipData == null) return emptyList()
            val list = ArrayList<Uri>(clipData.itemCount)
            for (i in 0 until clipData.itemCount) {
                clipData.getItemAt(i).uri?.let { list.add(it) }
            }
            return list
        }

        private fun defaultNameForMime(mime: String): String = when {
            mime.startsWith("image/") -> "Dragged Image"
            mime.startsWith("video/") -> "Dragged Video"
            mime.contains("pdf") -> "Dragged Document.pdf"
            else -> "Dragged File"
        }
    }

    companion object {
        @Volatile
        var activeInstance: DragPortalOverlayManager? = null
            private set
    }
}
