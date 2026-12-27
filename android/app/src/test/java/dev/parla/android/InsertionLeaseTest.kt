package dev.parla.android

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class InsertionLeaseTest {
    @Test fun editorInvalidationCancelsPendingWorkBeforeItCanProduceAResult() = runTest {
        val provider = CompletableDeferred<String>()
        var result: String? = null
        var stopped = false
        val work = launch(start = CoroutineStart.UNDISPATCHED) {
            try { result = provider.await() } finally { stopped = true }
        }
        var cancellations = 0
        val lease = InsertionLease { cancellations++; work.cancel() }
        lease.invalidate()
        lease.invalidate()
        provider.complete("must not be inserted")
        runCurrent()
        assertTrue(work.isCancelled)
        assertTrue(stopped)
        assertNull(result)
        assertEquals(1, cancellations)
        assertFalse(lease.consume())
    }

    @Test fun consumingBeforeAWriteIgnoresItsOwnEditorCallbacksAndCannotWriteTwice() {
        var cancelled = false
        val lease = InsertionLease { cancelled = true }
        assertTrue(lease.consume())
        lease.invalidate() // Synchronous or queued callbacks caused by our insertion.
        assertFalse(cancelled)
        assertFalse(lease.consume())
    }

    @Test fun releasingASessionDoesNotCancelAnyLaterWork() {
        var cancellations = 0
        val old = InsertionLease { cancellations++ }
        old.release()
        old.invalidate()
        val next = InsertionLease { cancellations++ }
        assertFalse(old.consume())
        assertTrue(next.consume())
        assertEquals(0, cancellations)
    }

    private val captured = EditorSnapshot("dev.test", 4, "editor", "1", "EditText", "Hello world", 6, 11,
        editable = true, enabled = true, focused = true, visible = true, inputType = 1, password = false)
    private var editor = captured
    private val lease = InsertionLease {}
    private val operation = PendingOperation()
    private val connection = Any()
    private val calls = mutableListOf<String>()
    private val writes get() = calls.filter { it.startsWith("commit(") || it.startsWith("setText(") }

    private suspend fun insert(
        eligible: Boolean = true, live: Boolean = true, accepted: Boolean = true, confirmed: Boolean = true,
        duringProbe: suspend () -> Unit = {},
    ): Boolean {
        return writeOnce(
            refresh = {
                calls += "refresh"
                if (!lease.valid || InsertionPolicy.sensitive(editor)) return false
                editor
            },
            validate = { current ->
                calls += "validate"
                if (!InsertionPolicy.allows(captured, current, true, lease.valid)) return false
                InsertionText("friend", InsertionPolicy.replacement(current, "friend") ?: return false)
            },
            consume = { calls += "consume"; if (!lease.consume()) return false },
            eligible = { calls += "eligible"; connection.takeIf { eligible } },
            probe = { target ->
                assertSame(connection, target)
                calls += "probe"
                duringProbe()
                live
            },
            authorize = { calls += "authorize"; if (!operation.authorizeDispatch()) return false },
            commit = { target, text -> assertSame(connection, target); calls += "commit($text)" },
            setText = { _, text -> calls += "setText($text)"; if (!accepted) return false },
            verify = { _, _, committed -> calls += if (committed) "verifyCommit" else "verifySetText"; confirmed },
        )
    }

    private fun assertNoDispatch() {
        assertEquals(emptyList<String>(), writes)
        assertFalse(operation.writeIssued)
        assertFalse("authorize" in calls)
        assertFalse("consume" in calls)
    }

    @Test fun staleSessionUsesSetTextAndNeverCommits() = runTest {
        assertTrue(insert(live = false))
        assertEquals(listOf("setText(Hello friend)"), writes)
        assertEquals(listOf("refresh", "probe", "refresh", "validate", "consume", "authorize",
            "setText(Hello friend)", "verifySetText"), calls - "eligible")
    }

    @Test fun editorChangedDuringProbeGetsNoWrite() = runTest {
        val inserted = insert(live = false) { editor = editor.copy(text = "Hello there") }
        assertNoDispatch()
        assertFalse(inserted)
        assertTrue(calls.indexOf("probe") in 0 until calls.indexOf("validate"))
    }

    @Test fun leaseInvalidatedDuringProbeGetsNoWrite() = runTest {
        val inserted = insert { lease.invalidate() }
        assertNoDispatch()
        assertFalse(inserted)
        assertTrue("probe" in calls)
        assertFalse(lease.valid)
    }

    @Test fun fieldTurnedSensitiveDuringProbeGetsNoWrite() = runTest {
        val inserted = insert { editor = editor.copy(dataSensitive = true) }
        assertNoDispatch()
        assertFalse(inserted)
        assertEquals(listOf("refresh", "probe", "refresh"), calls - "eligible")
    }

    @Test fun cancelDuringProbeWritesNothingAndLeavesTheOperationUnissued() = runTest {
        val work = launch(start = CoroutineStart.UNDISPATCHED) { insert { awaitCancellation() } }
        operation.revoke()
        work.cancelAndJoin()
        assertNoDispatch()
        assertTrue(work.isCancelled)
        assertTrue("probe" in calls)
    }

    @Test fun sensitiveFieldIsNeverProbedOrWritten() = runTest {
        editor = editor.copy(password = true)
        assertFalse(insert())
        assertNoDispatch()
        assertEquals(listOf("refresh"), calls - "eligible")
    }

    @Test fun liveSessionCommitsOnceAndNeverSetsText() = runTest {
        assertTrue(insert())
        assertEquals(listOf("commit(friend)"), writes)
        assertEquals(listOf("consume", "authorize", "commit(friend)", "verifyCommit"), calls.filterNot {
            it == "eligible" || it == "probe" || it == "refresh" || it == "validate"
        })
    }

    @Test fun unconfirmedCommitNeverTriggersASecondWrite() = runTest {
        assertFalse(insert(confirmed = false))
        assertEquals(listOf("commit(friend)"), writes)
        assertEquals("verifyCommit", calls.last())
    }

    @Test fun ineligibleConnectionSkipsTheProbeAndSetsText() = runTest {
        assertTrue(insert(eligible = false))
        assertFalse("probe" in calls)
        assertEquals(listOf("setText(Hello friend)"), writes)
        assertEquals("verifySetText", calls.last())
    }

    @Test fun rejectedSetTextIsNotFollowedByACommit() = runTest {
        assertFalse(insert(eligible = false, accepted = false))
        assertEquals(listOf("setText(Hello friend)"), writes)
        assertEquals("setText(Hello friend)", calls.last())
    }
}
