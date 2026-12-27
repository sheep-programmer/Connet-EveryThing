package dev.cet.cet_app

import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.atomic.AtomicInteger

class RemoteActionGateTest {
    @Test fun timedOutQueuedWorkNeverExecutesLater() {
        val gate = RemoteActionGate { true }
        val action = gate.action()
        val effects = AtomicInteger(0)
        // Worker timeout happens while Android's main queue is stalled.
        action.cancel()
        assertFalse(action.run { effects.incrementAndGet() })
        assertEquals(0, effects.get())
    }
    @Test fun endingTheSessionInvalidatesAlreadyQueuedActions() {
        val gate = RemoteActionGate { true }
        val action = gate.action()
        gate.invalidate()
        assertFalse(action.run { fail("input after release") })
    }
    @Test fun serviceReplacementInvalidatesQueuedInput() {
        var connected = true
        val gate = RemoteActionGate { connected }
        val action = gate.action()
        connected = false
        assertFalse(action.run { fail("input after revocation") })
    }
    @Test fun remainingEventsFromAnOldBatchCannotAcquireFreshAuthorization() {
        val gate = RemoteActionGate { true }
        val batch = gate.currentEpoch()
        gate.invalidate()
        assertFalse(gate.action(batch).run { fail("remaining action after release") })
    }
    @Test fun activeWorkExecutesOnceAndFreshSessionStillWorks() {
        val gate = RemoteActionGate { true }
        val effects = AtomicInteger(0)
        val action = gate.action()
        assertTrue(action.run { effects.incrementAndGet() })
        assertFalse(action.run { effects.incrementAndGet() })
        gate.invalidate()
        assertTrue(gate.action().run { effects.incrementAndGet() })
        assertEquals(2, effects.get())
    }
}
