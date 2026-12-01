package dev.parla.android

import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.EmptyCoroutineContext
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

class SessionGateTest {
    /** Device F5: Finish (stopping = true), then cancel by switching apps. The gate must reopen once cleanup ends. */
    @Test fun canceledSessionReopensItsGateAfterNonCancellableCleanup() = runBlocking {
        var stopping = true
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val session = launch {
            try { awaitCancellation() } finally {
                finishSession({ entered.complete(Unit); release.await() }) { stopping = false }
            }
        }
        yield()
        session.cancel()
        // Cleanup is in flight and cannot return yet, so the canceled caller is suspended in withContext.
        entered.await()
        release.complete(Unit)
        session.join()
        assertFalse("a canceled session must not leave the service refusing every tap", stopping)
    }

    /** startNote sets the note flag, then launches its worker; HIDE or onDestroy can cancel the scope before the worker runs. */
    @Test fun noteWorkerCancelledBeforeEntryStillEndsTheNote() {
        val dispatcher = StandardTestDispatcher()
        var recording = true
        var ran = false
        val scope = CoroutineScope(SupervisorJob() + dispatcher)
        val entered = AtomicBoolean(false)
        scope.launchGuarded(EmptyCoroutineContext, entered, unstarted = { recording = false }) {
            try { ran = true } finally { recording = false }
        }
        scope.cancel()
        dispatcher.scheduler.advanceUntilIdle()
        assertFalse(ran); assertFalse(entered.get())
        assertFalse("a later recordNote must not be refused as already recording", recording)
        // A worker that entered ends the note in its own finally; the guard stays out of it.
        var unstarted = 0
        val live = CoroutineScope(SupervisorJob() + dispatcher)
        live.launchGuarded(EmptyCoroutineContext, AtomicBoolean(false), unstarted = { unstarted++ }) { yield() }
        dispatcher.scheduler.advanceUntilIdle()
        live.cancel()
        dispatcher.scheduler.advanceUntilIdle()
        assertEquals(0, unstarted)
    }
}
