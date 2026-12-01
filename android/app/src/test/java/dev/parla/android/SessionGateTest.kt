package dev.parla.android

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
import org.junit.Assert.assertTrue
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
        val entry = WorkerEntry()
        scope.launchGuarded(EmptyCoroutineContext, entry, unstarted = { recording = false }) {
            try { ran = true } finally { recording = false }
        }
        scope.cancel()
        dispatcher.scheduler.advanceUntilIdle()
        assertFalse(ran); assertFalse("the completion already abandoned the entry", entry.enter())
        assertFalse("a later recordNote must not be refused as already recording", recording)
        // A worker that entered ends the note in its own finally; the guard stays out of it.
        var unstarted = 0
        val live = CoroutineScope(SupervisorJob() + dispatcher)
        live.launchGuarded(EmptyCoroutineContext, WorkerEntry(), unstarted = { unstarted++ }) { yield() }
        dispatcher.scheduler.advanceUntilIdle()
        live.cancel()
        dispatcher.scheduler.advanceUntilIdle()
        assertEquals(0, unstarted)
    }

    /** onDestroy clears the note flag only by abandoning the entry; a worker already dispatched may still be about to enter. */
    @Test fun noteTeardownAndWorkerEntryHaveOneOwner() {
        val dispatcher = StandardTestDispatcher()
        // Teardown wins: the worker is dispatched (queued) but has not entered.
        var recording = true
        var ran = false
        val entry = WorkerEntry()
        CoroutineScope(SupervisorJob() + dispatcher).launchGuarded(EmptyCoroutineContext, entry, unstarted = { recording = false }) {
            ran = true; recording = true // a stale worker's side effects, e.g. publishing its note state
        }
        if (entry.abandon()) recording = false
        dispatcher.scheduler.advanceUntilIdle()
        assertFalse("a worker that lost to teardown must not run", ran)
        assertFalse(recording)
        // Worker wins: it entered and is running, so its own finally ends the note and teardown leaves the flag alone.
        recording = true
        val live = WorkerEntry()
        val gate = CompletableDeferred<Unit>()
        CoroutineScope(SupervisorJob() + dispatcher).launchGuarded(EmptyCoroutineContext, live, unstarted = { recording = false }) {
            try { gate.await() } finally { recording = false }
        }
        dispatcher.scheduler.advanceUntilIdle()
        if (live.abandon()) recording = false
        assertTrue("teardown must not clear a note its entered worker still owns", recording)
        gate.complete(Unit)
        dispatcher.scheduler.advanceUntilIdle()
        assertFalse(recording)
    }
}
