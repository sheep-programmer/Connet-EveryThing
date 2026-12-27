package dev.cet.cet_app

import org.junit.Assert.*
import org.junit.Test

class HostRuntimeStateTest {
    private val failed = HostLifecycleState("failed", "native_failed", "startup failed")

    @Test fun failedHostCanRetryAfterPermissionsRecover() {
        assertFalse(failed.canStart(false, true))
        assertTrue(failed.canStart(true, true))
        val retry = failed.starting()
        assertEquals("starting", retry.state)
        assertNull(retry.errorCode)
        assertNull(retry.errorMessage)
        assertFalse(retry.canStart(true, true))
        assertTrue(retry.canStop)
    }

    @Test fun failedHostCanStopEvenWhilePermissionIsMissing() {
        assertTrue(failed.canStop)
        assertFalse(failed.canStart(true, false))
    }

    @Test fun explicitStopClearsFailureAndPermitsFreshStart() {
        val stopped = failed.afterStop()
        assertEquals("stopped", stopped.state)
        assertNull(stopped.errorCode)
        assertNull(stopped.errorMessage)
        assertTrue(stopped.canStart(true, true))
    }

    @Test fun serviceDestructionPreservesFailureUntilExplicitStop() {
        // RustQuicHostService marks startup failures, calls stopSelf(), and
        // then calls markDestroyed() from onDestroy before the next UI poll.
        val destroyed = failed.afterDestroyed()
        assertEquals("failed", destroyed.state)
        assertEquals("native_failed", destroyed.errorCode)
        assertEquals("startup failed", destroyed.errorMessage)
        assertEquals(destroyed, destroyed.afterDestroyed())
        assertTrue(destroyed.canStart(true, true))
        assertTrue(destroyed.canStop)
        val stopped = destroyed.afterStop().afterDestroyed()
        assertEquals("stopped", stopped.state)
        assertNull(stopped.errorCode)
        assertNull(stopped.errorMessage)
    }

    @Test fun normalDestructionPermitsFreshStartWithoutStaleDiagnostics() {
        for (state in listOf("starting", "running", "stopping", "stopped")) {
            val destroyed = HostLifecycleState(state).afterDestroyed()
            assertEquals("stopped", destroyed.state)
            assertNull(destroyed.errorCode)
            assertNull(destroyed.errorMessage)
            assertTrue(destroyed.canStart(true, true))
        }
    }

    @Test fun activeAndBlockedStatesRetainStartGuards() {
        for (state in listOf("starting", "running", "stopping")) {
            assertFalse(HostLifecycleState(state).canStart(true, true))
        }
        assertFalse(HostLifecycleState().canStart(false, true))
        assertFalse(HostLifecycleState().canStart(true, false))
        assertTrue(HostLifecycleState("running").canStop)
        assertFalse(HostLifecycleState().canStop)
    }
}
