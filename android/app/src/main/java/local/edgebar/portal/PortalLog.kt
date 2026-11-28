package local.edgebar.portal

import android.app.Activity
import android.util.Log
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import java.lang.ref.WeakReference

/** Structured logging for `adb logcat -s SendWave`. Every state change, window add/remove,
 * teardown reason and drag event is routed through here. */
object PortalLog {
    private const val TAG = "SendWave"

    private inline fun safeLog(block: () -> Unit) {
        try {
            block()
        } catch (_: RuntimeException) {
            // Unit tests run on JVM without android.util.Log mocked.
        }
    }

    fun v(message: String) = safeLog { Log.v(TAG, message) }
    fun d(message: String) = safeLog { Log.d(TAG, message) }
    fun i(message: String) = safeLog { Log.i(TAG, message) }
    fun w(message: String) = safeLog { Log.w(TAG, message) }
    fun e(message: String, throwable: Throwable? = null) = safeLog {
        if (throwable != null) Log.e(TAG, message, throwable) else Log.e(TAG, message)
    }
}

data class PortalDiagnosticEvent(
    val atMs: Long,
    val kind: String,
    val detail: String
)

data class PortalDiagnosticsSnapshot(
    val state: String = "IDLE",
    val lastDragAction: String = "none",
    val lastDragAtMs: Long = 0L,
    val lastSourceHint: String = "unavailable — Android DragEvent exposes no source UID/package API",
    val lastMimeTypes: List<String> = emptyList(),
    val lastIgnoredReason: String? = null,
    val lastTeardownReason: String = "none",
    val teardownCount: Int = 0,
    val watchdogRecoveries: Int = 0,
    val events: List<PortalDiagnosticEvent> = emptyList()
)

/** Small ring-buffer diagnostic state consumed by the in-app Diagnostics tab. */
object PortalDiagnostics {
    private const val MAX_EVENTS = 40
    private val _ui = MutableStateFlow(PortalDiagnosticsSnapshot())
    val ui: StateFlow<PortalDiagnosticsSnapshot> = _ui.asStateFlow()

    private fun append(kind: String, detail: String) {
        val now = System.currentTimeMillis()
        _ui.update { cur ->
            cur.copy(events = (cur.events + PortalDiagnosticEvent(now, kind, detail)).takeLast(MAX_EVENTS))
        }
    }

    fun recordDrag(action: String, mimeTypes: List<String>, label: String?, ignoredReason: String?) {
        val now = System.currentTimeMillis()
        val detail = buildString {
            append(action)
            append(" mime=").append(mimeTypes.joinToString("|").ifEmpty { "<none>" })
            append(" label=").append(label ?: "<none>")
            if (ignoredReason != null) append(" ignored=").append(ignoredReason)
        }
        _ui.update { cur ->
            cur.copy(
                lastDragAction = action,
                lastDragAtMs = now,
                lastMimeTypes = mimeTypes,
                lastIgnoredReason = ignoredReason,
                events = (cur.events + PortalDiagnosticEvent(now, "DRAG", detail)).takeLast(MAX_EVENTS)
            )
        }
    }

    fun recordState(state: String) {
        val now = System.currentTimeMillis()
        _ui.update { cur ->
            if (cur.state == state) cur else {
                cur.copy(
                    state = state,
                    events = (cur.events + PortalDiagnosticEvent(now, "STATE", state)).takeLast(MAX_EVENTS)
                )
            }
        }
    }

    fun recordTeardown(reason: String) {
        val now = System.currentTimeMillis()
        _ui.update { cur ->
            cur.copy(
                lastTeardownReason = reason,
                teardownCount = cur.teardownCount + 1,
                events = (cur.events + PortalDiagnosticEvent(now, "TEARDOWN", reason)).takeLast(MAX_EVENTS)
            )
        }
    }

    fun recordWatchdog(reason: String) {
        val now = System.currentTimeMillis()
        _ui.update { cur ->
            cur.copy(
                watchdogRecoveries = cur.watchdogRecoveries + 1,
                events = (cur.events + PortalDiagnosticEvent(now, "WATCHDOG", reason)).takeLast(MAX_EVENTS)
            )
        }
    }

    fun recordNote(kind: String, detail: String) = append(kind, detail)
}

/** Best-effort handle on our own foreground Activity, used only to request DragAndDropPermissions.
 * Never used to launch UI or steal focus. */
object PortalActivityTracker {
    @Volatile
    private var activityRef: WeakReference<Activity>? = null

    fun onResume(activity: Activity) { activityRef = WeakReference(activity) }
    fun onPause(activity: Activity) {
        if (activityRef?.get() === activity) activityRef = null
    }
    fun current(): Activity? = activityRef?.get()
}
