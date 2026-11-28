package local.edgebar.portal

import android.os.SystemClock
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Coarse portal lifecycle; every non-idle overlay phase has a hard timeout exit. */
enum class PortalPhase {
    IDLE, ANTICIPATION, DRAGGING, COMMITTING, SUCCESS, TRANSFERRING, CANCELLING
}

data class PortalSessionSnapshot(
    val phase: PortalPhase = PortalPhase.IDLE,
    val dragId: String? = null,
    val lastDragEventAtMs: Long = 0L,
    val phaseStartedAtMs: Long = 0L,
    val terminalAtMs: Long = 0L,
    val transferActive: Boolean = false,
    val transferStartedAtMs: Long = 0L,
    val watchdogRecoveries: Int = 0
)

sealed class PortalSessionEvent {
    data class DragStarted(val dragId: String) : PortalSessionEvent()
    data object DragMoved : PortalSessionEvent()
    data object DragDropped : PortalSessionEvent()
    data object SuccessStarted : PortalSessionEvent()
    data object DragEnded : PortalSessionEvent()
    data object TransferStarted : PortalSessionEvent()
    data object TransferTerminal : PortalSessionEvent()
    data object Cancelled : PortalSessionEvent()
    data class TornDown(val reason: String) : PortalSessionEvent()
    data class DebugForceStuck(val phase: PortalPhase, val ageMs: Long) : PortalSessionEvent()
}

/**
 * Single-threaded state holder. `dispatch()` is executed strictly on the main looper so StateFlow
 * mutations never race; the 1 Hz watchdog reads `.value` and routes timeouts through teardownPortal().
 */
class PortalSessionStateMachine(
    private val clockMs: () -> Long = { SystemClock.uptimeMillis() }
) {
    private val _state = MutableStateFlow(PortalSessionSnapshot())
    val state: StateFlow<PortalSessionSnapshot> = _state.asStateFlow()

    fun value(): PortalSessionSnapshot = _state.value

    fun dispatch(event: PortalSessionEvent, nowMs: Long = clockMs()): PortalSessionSnapshot {
        val previous = _state.value
        val next = when (event) {
            is PortalSessionEvent.DragStarted -> PortalSessionSnapshot(
                phase = PortalPhase.DRAGGING,
                dragId = event.dragId,
                lastDragEventAtMs = nowMs,
                phaseStartedAtMs = nowMs,
                transferActive = previous.transferActive,
                transferStartedAtMs = previous.transferStartedAtMs,
                watchdogRecoveries = previous.watchdogRecoveries
            )
            PortalSessionEvent.DragMoved -> if (previous.phase == PortalPhase.DRAGGING || previous.phase == PortalPhase.ANTICIPATION) {
                previous.copy(phase = PortalPhase.DRAGGING, lastDragEventAtMs = nowMs)
            } else previous
            PortalSessionEvent.DragDropped -> when (previous.phase) {
                PortalPhase.IDLE, PortalPhase.CANCELLING -> previous
                else -> previous.copy(
                    phase = PortalPhase.COMMITTING,
                    phaseStartedAtMs = nowMs,
                    terminalAtMs = nowMs,
                    lastDragEventAtMs = nowMs
                )
            }
            PortalSessionEvent.SuccessStarted -> previous.copy(
                phase = PortalPhase.SUCCESS,
                phaseStartedAtMs = nowMs,
                terminalAtMs = nowMs
            )
            PortalSessionEvent.TransferStarted -> previous.copy(
                transferActive = true,
                transferStartedAtMs = nowMs
            )
            PortalSessionEvent.TransferTerminal -> previous.copy(
                transferActive = false,
                transferStartedAtMs = 0L
            )
            PortalSessionEvent.DragEnded, PortalSessionEvent.Cancelled -> PortalSessionSnapshot(
                transferActive = previous.transferActive,
                transferStartedAtMs = previous.transferStartedAtMs,
                watchdogRecoveries = previous.watchdogRecoveries
            )
            is PortalSessionEvent.TornDown -> PortalSessionSnapshot(
                transferActive = if (event.reason in KEEP_TRANSFER_REASONS) previous.transferActive else false,
                transferStartedAtMs = if (event.reason in KEEP_TRANSFER_REASONS) previous.transferStartedAtMs else 0L,
                watchdogRecoveries = previous.watchdogRecoveries
            )
            is PortalSessionEvent.DebugForceStuck -> PortalSessionSnapshot(
                phase = event.phase,
                dragId = "debug-stuck-drag",
                lastDragEventAtMs = nowMs - event.ageMs,
                phaseStartedAtMs = nowMs - event.ageMs,
                terminalAtMs = nowMs - event.ageMs,
                transferActive = event.phase == PortalPhase.TRANSFERRING,
                transferStartedAtMs = if (event.phase == PortalPhase.TRANSFERRING) nowMs - event.ageMs else 0L,
                watchdogRecoveries = previous.watchdogRecoveries
            )
        }
        if (next != previous && (next.phase != previous.phase || event is PortalSessionEvent.TornDown)) {
            PortalLog.i("state ${previous.phase} -> ${next.phase} via ${event.javaClass.simpleName}")
            PortalDiagnostics.recordState(next.phase.name)
        }
        _state.value = next
        return next
    }

    /**
     * Returns a non-null teardown reason when a phase or background transfer exceeds its hard cap.
     */
    fun timeoutReason(nowMs: Long = clockMs()): String? {
        val s = _state.value
        val overlayTimeout = when (s.phase) {
            PortalPhase.IDLE -> null
            PortalPhase.DRAGGING, PortalPhase.ANTICIPATION ->
                if (nowMs - s.lastDragEventAtMs >= DRAG_STALE_MS) "watchdog:no_drag_events_8s" else null
            PortalPhase.COMMITTING ->
                if (nowMs - s.terminalAtMs >= COMMIT_MAX_MS) "watchdog:commit_overlay_500ms" else null
            PortalPhase.SUCCESS ->
                if (nowMs - s.terminalAtMs >= SUCCESS_MAX_MS) "watchdog:success_stuck_3s" else null
            PortalPhase.TRANSFERRING ->
                if (nowMs - s.phaseStartedAtMs >= TRANSFER_MAX_MS) "watchdog:transfer_exceeded_30s" else null
            PortalPhase.CANCELLING ->
                if (nowMs - s.phaseStartedAtMs >= CANCEL_MAX_MS) "watchdog:cancel_stuck_2s" else null
        }
        if (overlayTimeout != null) return overlayTimeout
        if (s.transferActive && s.transferStartedAtMs > 0L && nowMs - s.transferStartedAtMs >= TRANSFER_MAX_MS) {
            return "watchdog:transfer_exceeded_30s"
        }
        return null
    }

    fun recordWatchdogRecovery() {
        _state.value = _state.value.copy(watchdogRecoveries = _state.value.watchdogRecoveries + 1)
    }

    companion object {
        const val DRAG_STALE_MS = 8_000L
        const val COMMIT_MAX_MS = 500L
        const val SUCCESS_MAX_MS = 3_000L
        const val TRANSFER_MAX_MS = 30_000L
        const val CANCEL_MAX_MS = 2_000L

        private val KEEP_TRANSFER_REASONS = setOf("commit_settled", "drag_ended")
    }
}
