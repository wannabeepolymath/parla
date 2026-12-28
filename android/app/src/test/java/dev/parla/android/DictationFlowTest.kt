package dev.parla.android

import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.*
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.Assert.*
import org.junit.Test

class DictationFlowTest {
    @Test fun laterDiskFailureCannotLeaveADurableNoWriteClaim() = runBlocking {
        var durable: HistoryEntry? = null
        var writes = 0
        DictationFlow().run(PendingOperation(), LocalData(Settings(outputMode = "raw")), AppCategory.unknown, false, 0,
            transcribe = { "original" }, key = { error("raw mode needs no key") },
            save = { row, update -> if (!update) { durable = row; true } else false },
            deliver = { _, authorize -> if (authorize()) writes++; "Inserted" }, stage = { _, _ -> })
        assertEquals(1, writes)
        assertTrue(durable!!.note.contains("unconfirmed"))
        assertFalse(durable!!.note.contains("Nothing inserted yet"))
        assertEquals("Inserted", RecoveryVault.current()?.outcome)
        RecoveryVault.clear()
    }
    @Test fun cancelPromisesARecoverableResultOnlyWhenThereIsOne() {
        assertEquals("Canceled before inserting text.", DictationFlow.cancellationMessage(attempted = false, ready = false))
        assertEquals("Canceled before inserting text. Any ready result is available in recovery.", DictationFlow.cancellationMessage(attempted = false, ready = true))
        assertTrue(DictationFlow.cancellationMessage(attempted = true, ready = true).contains("Text may have been inserted"))
    }

    @Test fun productionFlowSavesBeforeDeliveryAndShapesAfterLockedSnippet() = runBlocking {
        val op = PendingOperation(); val events = mutableListOf<String>(); var persisted: HistoryEntry? = null
        val data = LocalData(snippets = listOf(Snippet(trigger = "signature",expansion = "Hello\nWorld")),replacements = listOf(LiteralReplacement("Hello","bad")))
        val result = DictationFlow().run(op,data,AppCategory.chat,false,100,
            transcribe = { events.add("asr"); "signature" },key = { error("locked snippets need no credential") },
            save = { row, existing -> events.add(if(existing) "update" else "save"); persisted = row; true },
            deliver = { text, authorize -> assertEquals("Hello World",persisted?.text); assertEquals("Hello World",text); assertTrue(authorize()); assertFalse(authorize()); events.add("write"); "Inserted" },
            stage = { _,_ -> })
        assertEquals(listOf("asr","save","update","write","update"),events)
        assertEquals("signature",result.raw); assertEquals("Hello World",result.text); assertEquals(PendingOperation.Stage.finished,op.stage)
        RecoveryVault.clear()
    }
    @Test fun productionFlowCancelDuringWriteVerificationKeepsResultOutcomeAndNeverReplays() = runBlocking {
        val op = PendingOperation(); val written = CompletableDeferred<Unit>(); var saved: HistoryEntry? = null; var writes = 0
        val job = launch {
            DictationFlow().run(op,LocalData(Settings(outputMode = "raw")),AppCategory.unknown,false,0,
                transcribe = { "raw 👋 नमस्ते" },key = { error("no key") },save = { row,_ -> saved = row; true },
                deliver = { _,authorize -> if(authorize()) writes++; written.complete(Unit); awaitCancellation() },stage = { _,_ -> })
        }
        written.await(); assertTrue(op.revoke()); job.cancelAndJoin()
        assertEquals(1,writes); assertEquals("raw 👋 नमस्ते",saved?.text)
        assertTrue(saved!!.note.contains("Text may have been inserted"))
        assertEquals(saved!!.text,RecoveryVault.current()?.result)
        assertTrue(RecoveryVault.current()!!.outcome.contains("may have been inserted")); assertFalse(op.authorizeDispatch())
        RecoveryVault.clear()
    }
    @Test fun historySuppressionUsesOnlyBoundedTransientResultAndSaveFailureDoesNotLoseIt() = runBlocking {
        suspend fun run(noHistory: Boolean): HistoryEntry {
            val op = PendingOperation()
            return DictationFlow().run(op,LocalData(Settings(outputMode = "raw",noHistory = noHistory)),AppCategory.unknown,false,0,
                transcribe = { "original" },key = { error("no key") },
                save = { _,_ -> check(!noHistory) { "private history must never reach persistence" }; false },
                deliver = { _,authorize -> assertTrue(authorize()); "Insertion uncertain; check editor" },stage = { _,_ -> })
        }
        val private = run(true); assertEquals(private.text,RecoveryVault.current()?.result)
        val failed = run(false); assertTrue(failed.note.contains("History was not saved")); assertEquals(failed.raw,RecoveryVault.current()?.original)
        RecoveryVault.clear()
    }
    @Test fun historyRowRecordsAppModelAndProcessingLatency() = runBlocking {
        var now = 5_000_000_000L; var saved: HistoryEntry? = null
        DictationFlow(clock = { now }).run(PendingOperation(),LocalData(Settings(outputMode = "raw",localModel = "small.en-q5_1")),AppCategory.unknown,false,9000,
            transcribe = { now += 1_500_000_000L; "text" },key = { error("no key") },save = { row,existing -> if(!existing) saved = row; true },
            deliver = { _,authorize -> authorize(); "Inserted" },stage = { _,_ -> },app = "com.whatsapp")
        assertEquals("com.whatsapp",saved?.app); assertEquals("small.en-q5_1",saved?.model)
        assertEquals(1500L,saved?.latencyMs); assertEquals(9000L,saved?.durationMs)
        RecoveryVault.clear()
    }
    @Test fun revokedRecognitionCannotCleanSaveOrDeliverEvenIfAdapterReturnsLate() = runBlocking {
        val op = PendingOperation(); val calls = AtomicBoolean(false)
        val error = runCatching {
            DictationFlow().run(op,LocalData(),AppCategory.unknown,false,0,
                transcribe = { op.revoke(); "late speech" },key = { calls.set(true); "bad" },
                save = { _,_ -> calls.set(true); true },deliver = { _,_ -> calls.set(true); "bad" },stage = { _,_ -> })
        }.exceptionOrNull()
        assertTrue(error is CancellationException); assertFalse(calls.get()); assertNull(op.prepared)
    }

    private val lostNote = "Not inserted: the text field changed. Text kept in parla."

    private suspend fun checkFieldLoss(
        settings: Settings = Settings(outputMode = "raw"), expected: String = "meet me at noon", saveFails: Boolean = false,
    ) {
        val op = PendingOperation()
        val lease = InsertionLease {}
        val attempts = mutableListOf<HistoryEntry>()
        var checks = 0
        var deliveries = 0
        var status: String? = null
        try {
            val result = DictationFlow().run(op, LocalData(settings), AppCategory.unknown, false, 1000,
                transcribe = { lease.invalidate(); "meet me at noon" }, key = { "" },
                save = { row, update ->
                    assertEquals(attempts.isNotEmpty(), update)
                    attempts += row
                    !saveFails
                },
                deliver = { _, authorize -> deliveries++; assertTrue(authorize()); DictationFlow.INSERTED },
                stage = { stage, message -> if (stage == PendingOperation.Stage.finished) status = message },
                fieldLost = { checks++; assertTrue("save before checking the field", attempts.isNotEmpty()); !lease.valid })
            val kept = if (saveFails) PendingHistory.value.value.single { it.id == result.id } else attempts.last()
            assertEquals(result.id, attempts.first().id)
            assertEquals("meet me at noon", kept.raw)
            assertEquals(expected, kept.text)
            if (saveFails) assertEquals(lostNote, kept.note)
            assertEquals("deliver calls after field loss", 0, deliveries)
            assertFalse(op.writeIssued)
            assertEquals(1, checks)
            if (!saveFails) {
                assertEquals(lostNote, result.note)
                assertEquals(result, kept)
                assertEquals(lostNote, status)
            }
        } finally {
            attempts.firstOrNull()?.let { PendingHistory.discard(it.id) }
            RecoveryVault.clear()
        }
    }

    @Test fun fieldLostDuringTranscriptionSavesWithoutDelivery() = runBlocking {
        checkFieldLoss()
    }

    @Test fun fieldLostWithCleanupSavesCleanedTextWithoutDelivery() = runBlocking {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("""{"choices":[{"finish_reason":"stop","message":{"content":"Meet me at noon."}}]}"""))
            checkFieldLoss(compatible(server.url("/v1").toString()), expected = "Meet me at noon.")
        }
    }

    @Test fun fieldLostWithFailedSaveKeepsTheOutcomeForRetry() = runBlocking {
        checkFieldLoss(saveFails = true)
    }

    @Test fun validFieldInsertsOnceAndReportsSuccess() = runBlocking {
        val op = PendingOperation()
        val lease = InsertionLease { fail("our write must not cancel the session") }
        var writes = 0
        var status: String? = null
        try {
            val result = DictationFlow().run(op, LocalData(Settings(outputMode = "raw")), AppCategory.unknown, false, 1000,
                transcribe = { "meet me at noon" }, key = { error("raw mode needs no key") }, save = { _, _ -> true },
                deliver = { text, authorize ->
                    assertTrue(lease.consume()); assertTrue(authorize())
                    assertEquals("meet me at noon", text); writes++
                    DictationFlow.INSERTED
                },
                stage = { stage, message -> if (stage == PendingOperation.Stage.finished) status = message },
                fieldLost = { !lease.valid })
            assertEquals(1, writes)
            assertEquals("Text inserted.", result.note)
            assertEquals("Text inserted.", status)
        } finally { RecoveryVault.clear() }
    }

    @Test fun fieldLossWithHistoryOffNeverSavesOrQueuesARetry() = runBlocking {
        val op = PendingOperation()
        try {
            val result = DictationFlow().run(op, LocalData(Settings(outputMode = "raw", noHistory = true)), AppCategory.unknown, false, 1000,
                transcribe = { "meet me at noon" }, key = { error("raw mode needs no key") },
                save = { _, _ -> error("history is off") }, deliver = { _, _ -> "Field unavailable" },
                stage = { _, _ -> }, fieldLost = { true })
            assertFalse(PendingHistory.value.value.any { it.id == result.id })
        } finally {
            op.prepared?.let { PendingHistory.discard(it.id) }
            RecoveryVault.clear()
        }
    }

    @Test fun cancelDuringRecordingBlocksEvenALateStartOfTranscription() = runBlocking {
        val op = PendingOperation()
        op.advance(PendingOperation.Stage.recording)
        op.revoke()
        val error = runCatching {
            DictationFlow().run(op, LocalData(), AppCategory.unknown, false, 1000,
                transcribe = { error("recording was canceled") }, key = { error("no cleanup") },
                save = { _, _ -> error("no history") }, deliver = { _, _ -> error("no delivery") }, stage = { _, _ -> })
        }.exceptionOrNull()
        assertTrue(error is CancellationException)
        assertNull(op.prepared)
    }

    @Test fun cancelAfterFieldLossDuringTranscriptionSavesNothing() = runBlocking {
        val op = PendingOperation()
        val lease = InsertionLease {}
        val work = launch(start = CoroutineStart.UNDISPATCHED) {
            DictationFlow().run(op, LocalData(), AppCategory.unknown, false, 1000,
                transcribe = { lease.invalidate(); awaitCancellation() }, key = { error("no cleanup") },
                save = { _, _ -> error("no history") }, deliver = { _, _ -> error("no delivery") },
                stage = { _, _ -> }, fieldLost = { !lease.valid })
        }
        assertFalse(lease.valid)
        assertEquals(PendingOperation.Stage.recognizing, op.stage)
        op.revoke()
        work.cancelAndJoin()
        assertTrue(work.isCancelled)
        assertNull(op.prepared)
    }

    private suspend fun checkFinalFieldRead(noHistory: Boolean, loseField: Boolean) {
        val op = PendingOperation()
        val lease = InsertionLease {}
        val data = LocalData(Settings(outputMode = "raw", noHistory = noHistory))
        val saves = mutableListOf<HistoryEntry>()
        var checks = 0
        var writes = 0
        var status: String? = null
        try {
            val result = DictationFlow().run(op, data, AppCategory.unknown, false, 1000,
                transcribe = { "meet me at noon" }, key = { error("raw mode needs no key") },
                save = { row, update ->
                    assertFalse(noHistory)
                    assertEquals(saves.isNotEmpty(), update)
                    saves += row
                    if (loseField && !update) lease.invalidate()
                    true
                },
                deliver = { text, authorize ->
                    assertEquals(1, checks)
                    assertTrue(lease.consume())
                    assertTrue(authorize())
                    assertEquals("meet me at noon", text)
                    writes++
                    DictationFlow.INSERTED
                },
                stage = { stage, message ->
                    if (noHistory && loseField && stage == PendingOperation.Stage.ready) lease.invalidate()
                    if (stage == PendingOperation.Stage.finished) status = message
                },
                fieldLost = { checks++; !lease.valid })
            val expected = if (loseField) lostNote else "Text inserted."
            assertEquals(1, checks)
            assertEquals(if (loseField) 0 else 1, writes)
            assertEquals(!loseField, op.writeIssued)
            assertEquals(expected, result.note)
            assertEquals(expected, status)
            val recovery = checkNotNull(RecoveryVault.current())
            assertEquals(op.id, recovery.operationID)
            assertEquals("meet me at noon", recovery.result)
            assertEquals(expected, recovery.outcome)
            if (!noHistory) {
                assertEquals(if (loseField) 2 else 3, saves.size)
                assertTrue(saves.all { it.id == result.id })
                assertEquals(result, saves.last())
            }
        } finally { RecoveryVault.clear() }
    }

    @Test fun fieldLostDuringFirstSaveUpdatesTheSameRowOnce() = runBlocking {
        checkFinalFieldRead(noHistory = false, loseField = true)
    }

    @Test fun validFieldAfterFirstSaveInsertsOnce() = runBlocking {
        checkFinalFieldRead(noHistory = false, loseField = false)
    }

    @Test fun fieldLossWithHistoryOffLeavesACopyableResultAndNoWrite() = runBlocking {
        checkFinalFieldRead(noHistory = true, loseField = true)
    }

    @Test fun validFieldWithHistoryOffInsertsOnce() = runBlocking {
        checkFinalFieldRead(noHistory = true, loseField = false)
    }

    @Test fun lostTextTooLongForTheCardWithHistoryOffIsNotCalledKept() = runBlocking {
        val words = "नमस्ते ".repeat(1800).trim() // both copies together exceed the card's 64 KiB
        try {
            val result = DictationFlow().run(PendingOperation(), LocalData(Settings(outputMode = "raw", noHistory = true)),
                AppCategory.unknown, false, 600000, transcribe = { words }, key = { "" },
                save = { _, _ -> error("history is off") }, deliver = { _, _ -> error("field lost") },
                stage = { _, _ -> }, fieldLost = { true })
            assertNull(RecoveryVault.current())
            assertTrue(result.note, result.note.startsWith("Not inserted: the text field changed."))
            assertFalse(result.note, result.note.contains("Text kept in parla."))
        } finally { RecoveryVault.clear() }
    }
}
