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
    @Test fun fieldLossKeepsOrdinaryDictationWithConsent() {
        assertTrue("ordinary dictation should finish", keepsSpeech(command = false, privateEditor = false, consent = true))
    }

    @Test fun fieldLossDiscardsACommand() {
        assertFalse(keepsSpeech(command = true, privateEditor = false, consent = true))
    }

    @Test fun fieldLossDiscardsSpeechFromAPrivateEditor() {
        assertFalse(keepsSpeech(command = false, privateEditor = true, consent = true))
    }

    @Test fun fieldLossDiscardsSpeechWithoutConsent() {
        assertFalse(keepsSpeech(command = false, privateEditor = false, consent = false))
    }

    @Test fun fieldLossCallbackCannotConsumeTheLeaseItIsFinishing() {
        lateinit var captured: InsertionLease
        var called = false
        captured = InsertionLease {
            called = true
            assertFalse(captured.valid)
            assertFalse(captured.consume())
        }
        captured.invalidate()
        assertTrue(called)
    }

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
        authorizeWrite: () -> Boolean = operation::authorizeDispatch, writeFailure: Exception? = null,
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
            consume = { current ->
                assertEquals(editor, current)
                calls += "consume"
                if (!lease.consume()) return false
            },
            eligible = { calls += "eligible"; connection.takeIf { eligible } },
            probe = { target ->
                assertSame(connection, target)
                calls += "probe"
                duringProbe()
                live
            },
            authorize = { calls += "authorize"; if (!authorizeWrite()) return false },
            commit = { target, text ->
                assertSame(connection, target)
                calls += "commit($text)"
                if (writeFailure != null) throw writeFailure
            },
            setText = { current, text ->
                assertEquals(editor, current)
                calls += "setText($text)"
                if (writeFailure != null) throw writeFailure
                if (!accepted) return false
            },
            verify = { current, text, committed ->
                assertEquals(editor, current)
                assertEquals(InsertionText("friend", "Hello friend"), text)
                calls += if (committed) "verifyCommit" else "verifySetText"
                confirmed
            },
        )
    }

    private fun assertNoDispatch() {
        assertEquals(emptyList<String>(), writes)
        assertFalse(operation.writeIssued)
        assertFalse("authorize" in calls)
        assertFalse("consume" in calls)
    }

    @Test fun staleSessionUsesSetTextAndNeverCommits() = runTest {
        assertTrue(insert(live = false) { editor = editor.copy(maxTextLength = 12) })
        assertEquals(listOf("refresh", "eligible", "probe", "refresh", "validate", "consume", "authorize",
            "setText(Hello friend)", "verifySetText"), calls)
    }

    @Test fun liveSessionHonorsATighterLengthLimitAfterTheProbe() = runTest {
        assertFalse(insert { editor = editor.copy(maxTextLength = 11) })
        assertNoDispatch()
        assertEquals(listOf("refresh", "eligible", "probe", "refresh", "validate"), calls)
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
        assertEquals(listOf("refresh", "eligible", "probe", "refresh"), calls)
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
        assertEquals(listOf("refresh"), calls)
    }

    @Test fun keyboardPasswordBlocksSetTextWhenTheConnectionTypeDoesNotMatch() = runTest {
        for (type in listOf(0x81, 0x91, 0xe1, 0x12)) {
            editor = InsertionPolicy.resolveInputType(captured, captured.packageName, type)
            assertFalse(insert(eligible = false))
            assertNoDispatch()
            assertEquals(listOf("refresh"), calls)
            calls.clear()
        }
    }

    @Test fun keyboardPasswordDuringProbeBlocksBothCommitAndSetText() = runTest {
        for (live in listOf(true, false)) {
            for (type in listOf(0x81, 0x91, 0xe1, 0x12)) {
                editor = captured
                assertFalse(insert(live = live) {
                    editor = InsertionPolicy.resolveInputType(captured, captured.packageName, type)
                })
                assertNoDispatch()
                assertEquals(listOf("refresh", "eligible", "probe", "refresh"), calls)
                calls.clear()
            }
        }
    }

    @Test fun revocationStopsTheWriteEvenWhenTheProbeReturnsNormally() = runTest {
        assertFalse(insert { operation.revoke() })
        assertFalse(operation.writeIssued)
        assertEquals(listOf("refresh", "eligible", "probe", "refresh", "validate", "consume", "authorize"), calls)
    }

    @Test fun authorizationExceptionStopsBeforeDispatch() = runTest {
        val failure = IllegalStateException("Authorization unavailable")
        assertSame(failure, runCatching { insert(authorizeWrite = { throw failure }) }.exceptionOrNull())
        assertTrue(writes.isEmpty())
        assertEquals("authorize", calls.last())
    }

    @Test fun liveSessionCommitsOnceAndNeverSetsText() = runTest {
        assertTrue(insert { editor = editor.copy(maxTextLength = 12) })
        assertEquals(listOf("refresh", "eligible", "probe", "refresh", "validate", "consume", "authorize",
            "commit(friend)", "verifyCommit"), calls)
    }

    @Test fun unconfirmedCommitNeverTriggersASecondWrite() = runTest {
        assertFalse(insert(confirmed = false))
        assertEquals(listOf("commit(friend)"), writes)
        assertEquals("verifyCommit", calls.last())
    }

    @Test fun ineligibleConnectionSkipsTheProbeAndSetsText() = runTest {
        assertTrue(insert(eligible = false))
        assertEquals(listOf("refresh", "eligible", "validate", "consume", "authorize",
            "setText(Hello friend)", "verifySetText"), calls)
    }

    @Test fun unconfirmedStaleSessionWriteNeverRetriesOrCommits() = runTest {
        assertFalse(insert(live = false, confirmed = false) { editor = editor.copy(maxTextLength = 12) })
        assertEquals(listOf("refresh", "eligible", "probe", "refresh", "validate", "consume", "authorize",
            "setText(Hello friend)", "verifySetText"), calls)
    }

    @Test fun unconfirmedWriteWithoutAConnectionNeverRetries() = runTest {
        assertFalse(insert(eligible = false, confirmed = false))
        assertEquals(listOf("refresh", "eligible", "validate", "consume", "authorize",
            "setText(Hello friend)", "verifySetText"), calls)
    }

    @Test fun rejectedStaleSessionWriteStopsWithoutCommittingOrVerifying() = runTest {
        assertFalse(insert(live = false, accepted = false))
        assertEquals(listOf("setText(Hello friend)"), writes)
        assertEquals("setText(Hello friend)", calls.last())
    }

    @Test fun commitExceptionNeverFallsBackToSetText() = runTest {
        val failure = IllegalStateException("Connection lost")
        assertSame(failure, runCatching { insert(writeFailure = failure) }.exceptionOrNull())
        assertEquals(listOf("refresh", "eligible", "probe", "refresh", "validate", "consume", "authorize",
            "commit(friend)"), calls)
    }

    @Test fun setTextExceptionNeverRetriesCommitsOrVerifies() = runTest {
        val failure = IllegalStateException("Node disconnected")
        assertSame(failure, runCatching { insert(live = false, writeFailure = failure) }.exceptionOrNull())
        assertEquals(listOf("setText(Hello friend)"), writes)
        assertEquals("setText(Hello friend)", calls.last())
    }

    @Test fun rejectedSetTextIsNotFollowedByACommit() = runTest {
        assertFalse(insert(eligible = false, accepted = false))
        assertEquals(listOf("setText(Hello friend)"), writes)
        assertEquals("setText(Hello friend)", calls.last())
    }
}
