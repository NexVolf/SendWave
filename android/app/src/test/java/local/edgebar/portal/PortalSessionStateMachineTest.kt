package local.edgebar.portal

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PortalSessionStateMachineTest {

    @Test
    fun `idle state never triggers watchdog`() {
        var clock = 1_000L
        val sm = PortalSessionStateMachine { clock }
        assertNull(sm.timeoutReason())
        clock += 60_000L
        assertNull(sm.timeoutReason())
    }

    @Test
    fun `dragging without events for 8 seconds triggers watchdog recovery`() {
        var clock = 10_000L
        val sm = PortalSessionStateMachine { clock }
        sm.dispatch(PortalSessionEvent.DragStarted("d1"), nowMs = clock)
        clock += 5_000L
        assertNull(sm.timeoutReason())

        // Drag move refreshes timer
        sm.dispatch(PortalSessionEvent.DragMoved, nowMs = clock)
        clock += 7_999L
        assertNull(sm.timeoutReason())

        // Crossing 8s stale cap fires watchdog and teardown resets cleanly to IDLE
        clock += 1L
        val reason = sm.timeoutReason()
        assertEquals("watchdog:no_drag_events_8s", reason)

        val reset = sm.dispatch(PortalSessionEvent.TornDown(reason!!), nowMs = clock)
        assertEquals(PortalPhase.IDLE, reset.phase)
    }

    @Test
    fun `commit overlay and success state each enforce hard timeout exits`() {
        var clock = 1_000L
        val sm = PortalSessionStateMachine { clock }

        sm.dispatch(PortalSessionEvent.DragStarted("d2"), nowMs = clock)
        sm.dispatch(PortalSessionEvent.DragDropped, nowMs = clock)
        assertEquals(PortalPhase.COMMITTING, sm.value().phase)
        clock += PortalSessionStateMachine.COMMIT_MAX_MS
        assertEquals("watchdog:commit_overlay_500ms", sm.timeoutReason())

        sm.dispatch(PortalSessionEvent.SuccessStarted, nowMs = clock)
        assertEquals(PortalPhase.SUCCESS, sm.value().phase)
        clock += PortalSessionStateMachine.SUCCESS_MAX_MS
        assertEquals("watchdog:success_stuck_3s", sm.timeoutReason())
    }

    @Test
    fun `transfer exceeding 30s triggers watchdog even after overlay closes on commit`() {
        var clock = 1_000L
        val sm = PortalSessionStateMachine { clock }

        sm.dispatch(PortalSessionEvent.DragStarted("d3"), nowMs = clock)
        sm.dispatch(PortalSessionEvent.DragDropped, nowMs = clock)
        sm.dispatch(PortalSessionEvent.TransferStarted, nowMs = clock)
        // Overlay closes cleanly on commit_settled while background upload continues
        val afterOverlayClose = sm.dispatch(PortalSessionEvent.TornDown("commit_settled"), nowMs = clock + 450L)
        assertEquals(PortalPhase.IDLE, afterOverlayClose.phase)
        assertTrue(afterOverlayClose.transferActive)

        clock += PortalSessionStateMachine.TRANSFER_MAX_MS
        assertEquals("watchdog:transfer_exceeded_30s", sm.timeoutReason())
    }

    @Test
    fun `debugForceStuck simulates stuck phases and watchdog detects every one`() {
        val now = 50_000L
        val sm = PortalSessionStateMachine { now }

        for ((phase, age) in listOf(
            PortalPhase.DRAGGING to PortalSessionStateMachine.DRAG_STALE_MS,
            PortalPhase.COMMITTING to PortalSessionStateMachine.COMMIT_MAX_MS,
            PortalPhase.SUCCESS to PortalSessionStateMachine.SUCCESS_MAX_MS,
            PortalPhase.TRANSFERRING to PortalSessionStateMachine.TRANSFER_MAX_MS,
            PortalPhase.CANCELLING to PortalSessionStateMachine.CANCEL_MAX_MS
        )) {
            sm.dispatch(PortalSessionEvent.DebugForceStuck(phase, age), nowMs = now)
            assertNotNull("Expected timeout for $phase", sm.timeoutReason(nowMs = now))
        }
    }

    @Test
    fun `response spring preserves continuity when retargeted mid-flight`() {
        var t = 100L
        val spring = PortalResponseSpring(
            response = PortalSpec.OPENING_RESPONSE,
            dampingRatio = PortalSpec.OPENING_DAMPING,
            initialValue = PortalSpec.OPENING_START_SCALE
        )
        spring.retarget(PortalSpec.OPENING_OVERSHOOT_SCALE)
        repeat(12) {
            t += 8L
            spring.step(t)
        }
        val midPos = spring.value
        val midVel = spring.velocity
        assertTrue(midPos > PortalSpec.OPENING_START_SCALE && midVel > 0f)

        // Interrupt toward 0 without restarting from rest
        spring.retarget(0f, response = 0.30f, dampingRatio = 0.88f)
        assertEquals(midPos, spring.value, 0.0001f)
        assertEquals(midVel, spring.velocity, 0.0001f)
    }
}

