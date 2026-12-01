package dev.parla.android

import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.util.Collections
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.*
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class NoteProcessorTest {
    @get:Rule val temporary = TemporaryFolder()
    private val notes by lazy { NoteStore(File(temporary.root, "notes")) }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    @After fun cancel() = scope.cancel()

    private val long = "We agreed to move the launch to Friday if legal approves the copy and the pricing page is ready. ".repeat(3)
    private val reply = """{"kind":"meeting","title":"Launch","sections":[{"id":"decisions","items":[{"type":"point","text":"Launch moves to Friday","lines":[1]}]}]}"""

    /** Chunk i holds one second of the value 1000 * i, so a recognizer can tell which chunk it was given. */
    private fun stoppedNote(chunks: List<Int>, silent: Set<Int> = emptySet(), state: String = NoteCapture.STOPPED, gaps: List<NoteGap> = emptyList()): UUID {
        val id = notes.begin("off", null)
        val listed = chunks.map { i ->
            notes.writeChunk(id, i, ShortArray(16_000) { if (i in silent) 0.toShort() else (1_000 * i).toShort() }, 16_000)
            NoteChunk(i, (i - 1) * 1_000L, 16_000)
        }
        notes.writeCapture(id, NoteCapture(state, listed, gaps))
        notes.update(id) { it.copy(status = NoteStatus.saved, durationMs = chunks.size * 1_000L) }
        return id
    }
    private fun index(samples: FloatArray) = Math.round(samples[0] * 32_768 / 1_000f)
    private fun processor(recognize: suspend (FloatArray) -> TimedTranscript? = { TimedTranscript("chunk ${index(it)}", it.size, null) },
                          route: () -> String = { "off" }, writer: () -> Pair<NoteModel, String> = { error("no provider in this test") },
                          recording: () -> Boolean = { false }, mayTranscribe: () -> Boolean = { true }, onIdle: () -> Unit = {}, scope: CoroutineScope = this.scope) =
        NoteProcessor(lazyOf(notes), scope, recognize, route, writer, recording, mayTranscribe, onIdle, now = { 7 })
    private fun writerOf(model: NoteModel, name: String = "m"): () -> Pair<NoteModel, String> = { Pair(model, name) }
    private fun transcript(id: UUID) = NoteTranscript.decode(notes.readTranscript(id)!!.toString(Charsets.UTF_8))

    @Test fun chunksTranscribedInOrder() = runBlocking {
        val id = stoppedNote(listOf(1, 2, 3))
        val order = Collections.synchronizedList(mutableListOf<Int>())
        val p = processor({ s -> val i = index(s); order += i; TimedTranscript("chunk $i", s.size, listOf(Cue(" chunk $i", 10, 50))) })
        p.kick(id); p.drain()
        assertEquals(listOf(1, 2, 3), order)
        assertTrue(notes.readCapture(id)!!.chunks.all { it.transcribed && it.heard != null })
        val t = transcript(id)
        assertEquals(listOf("chunk 1", "chunk 2", "chunk 3"), t.lines.map { it.text })
        assertEquals(listOf(100L, 1_100L, 2_100L), t.lines.map { it.start })
        assertEquals(listOf("00001.wav", "00002.wav", "00003.wav"), t.lines.map { it.audio })
        assertFalse(t.approximate) // phone chunk times come from the manifest's clock
        assertEquals(emptyList<String>(), t.speakers)
        assertEquals(NoteStatus.ready, notes.load(id).status)
        assertFalse(p.busy)
    }

    @Test fun pausesWhenThermalSevere() = runBlocking {
        val id = stoppedNote(listOf(1, 2))
        var cool = false; val calls = AtomicInteger()
        val p = processor({ calls.incrementAndGet(); TimedTranscript("hi", it.size, null) }, mayTranscribe = { cool })
        p.kick(id); p.drain()
        assertEquals(0, calls.get()); assertNull(notes.readTranscript(id))
        assertNotEquals(NoteStatus.ready, notes.load(id).status)
        assertFalse("A paused processor ends its run, so the service can leave the foreground", p.busy)
        cool = true; p.kick(); p.drain()
        assertEquals(2, calls.get()); assertEquals(NoteStatus.ready, notes.load(id).status)
    }

    @Test fun resumesUntranscribedChunksAfterRestart() = runBlocking {
        val id = stoppedNote(listOf(1, 2), state = NoteCapture.INTERRUPTED, gaps = listOf(NoteGap(2_000, null)))
        assertTrue(notes.markTranscribed(id, 1, NoteHeard("said before the restart", null)))
        notes.update(id) { it.copy(status = NoteStatus.transcribing) }
        val seen = Collections.synchronizedList(mutableListOf<Int>())
        val p = processor({ seen += index(it); TimedTranscript("chunk ${index(it)}", it.size, null) })
        p.resume(); p.drain()
        assertEquals(listOf(2), seen)
        val t = transcript(id)
        assertEquals(listOf("said before the restart", "chunk 2"), t.lines.map { it.text })
        assertEquals(listOf(0L to 1_000L, 1_000L to 2_000L), t.lines.map { it.start to it.end }) // rule 2: one line spans the chunk
        assertEquals(listOf(NoteTranscript.Gap(0, 2_000, null)), t.gaps) // the capture's own gaps are measured gaps
        assertEquals(NoteStatus.ready, notes.load(id).status)
    }

    @Test fun routeOffProducesTranscriptOnlyEvenWithAKey() = runBlocking {
        val id = stoppedNote(listOf(1))
        val p = processor({ TimedTranscript(long, it.size, null) }, route = { "off" }, writer = { fail("route off must never reach the provider"); error("") })
        p.kick(id); p.drain()
        assertEquals(NoteStatus.ready, notes.load(id).status); assertEquals("off", notes.load(id).route)
        assertNull(notes.readNotes(id)); assertEquals(1, transcript(id).lines.size)
    }

    @Test fun providerFailureKeepsTranscriptAndMarksFailed() = runBlocking {
        val id = stoppedNote(listOf(1))
        val p = processor({ TimedTranscript(long, it.size, null) }, route = { "provider" },
            writer = writerOf({ _, _ -> throw ApiFailure("The provider didn't accept your API key.", ApiFailure.Kind.invalidKey) }))
        p.kick(id); p.drain()
        val record = notes.load(id)
        assertEquals(NoteStatus.failed, record.status); assertEquals("notes", record.failedStep)
        assertEquals("Notes couldn't be written.", record.failure)
        assertEquals(1, transcript(id).lines.size); assertNull(notes.readNotes(id))
        // An unusable provider (no key) fails the same way, with the same fixed text.
        val second = stoppedNote(listOf(1))
        processor({ TimedTranscript(long, it.size, null) }, route = { "provider" }, writer = { throw ApiFailure("Save an API key for sk-test-123.") })
            .apply { kick(second); drain() }
        assertEquals("Notes couldn't be written.", notes.load(second).failure)
    }

    @Test fun providerSuccessWritesNotesAndAdoptsKindAndTitle() = runBlocking {
        val id = stoppedNote(listOf(1))
        val calls = AtomicInteger()
        val p = processor({ TimedTranscript(long, it.size, null) }, route = { "provider" }, writer = writerOf({ _, _ -> calls.incrementAndGet(); reply }, "model-x"))
        p.kick(id); p.drain()
        val record = notes.load(id); val doc = NoteDocument.decode(notes.readNotes(id)!!.toString(Charsets.UTF_8))
        assertEquals(NoteStatus.ready, record.status); assertEquals("meeting", record.kind); assertEquals("Launch", record.title)
        assertEquals("provider", record.route); assertEquals("model-x", doc.model); assertEquals(1, calls.get())
    }

    @Test fun failedChunkBecomesGapAndOtherChunksContinue() = runBlocking {
        val id = stoppedNote(listOf(1, 2))
        processor({ if (index(it) == 1) error("native failed") else TimedTranscript("chunk 2", it.size, null) }).apply { kick(id); drain() }
        val t = transcript(id)
        assertEquals(listOf("chunk 2"), t.lines.map { it.text }); assertEquals(listOf(NoteTranscript.Gap(0, 0, 1_000)), t.gaps)
        assertEquals(NoteStatus.ready, notes.load(id).status)
        val all = stoppedNote(listOf(1, 2))
        processor({ error("native failed") }).apply { kick(all); drain() }
        assertEquals(NoteStatus.failed, notes.load(all).status); assertEquals("transcript", notes.load(all).failedStep)
        assertEquals("This recording couldn't be transcribed.", notes.load(all).failure)
    }

    @Test fun writingNoteResumesFromItsSavedTranscript() = runBlocking {
        val id = stoppedNote(listOf(1)) // never transcribed again: the saved transcript is the source
        val saved = NoteTranscript.build(listOf(NoteTranscript.Chunk("00001.wav", 0, 0, 1_000, long, null, false)), emptyList(), emptyList(), false)
        notes.writeTranscript(id, saved.encode().toByteArray()); notes.update(id) { it.copy(status = NoteStatus.writing) }
        val p = processor({ fail("a writing note is not transcribed again"); null }, route = { "provider" }, writer = writerOf({ _, _ -> reply }))
        p.resume(); p.drain()
        assertEquals(NoteStatus.ready, notes.load(id).status); assertNotNull(notes.readNotes(id))
    }

    @Test fun aNewRecordingCancelsTheModelCallAndTheNoteResumesWritingAfterIt() = runBlocking {
        val id = stoppedNote(listOf(1))
        val started = CompletableDeferred<Unit>(); val recording = AtomicBoolean(false); val calls = AtomicInteger()
        val p = processor({ TimedTranscript(long, it.size, null) }, route = { "provider" }, recording = recording::get,
            writer = writerOf({ _, _ -> if (calls.incrementAndGet() == 1) { started.complete(Unit); awaitCancellation() } else reply }))
        p.kick(id); withTimeout(5_000) { started.await() }
        recording.set(true); p.cancelWrite(); p.drain()
        assertEquals(NoteStatus.writing, notes.load(id).status); assertNull(notes.readNotes(id))
        p.kick(); p.drain()
        assertEquals("No model call while a note records", 1, calls.get())
        recording.set(false); p.kick(); p.drain()
        assertEquals(NoteStatus.ready, notes.load(id).status); assertEquals(2, calls.get())
    }

    @Test fun aRecordingThatStartsWhileThePublishWaitsForTheStoreLockGetsNoNotes() = runBlocking {
        val id = stoppedNote(listOf(1))
        val recording = AtomicBoolean(false); val returned = CountDownLatch(1); val held = CountDownLatch(1); val release = CountDownLatch(1)
        val holder = Thread { synchronized(notes) { held.countDown(); release.await(10, TimeUnit.SECONDS) } }
        lateinit var p: NoteProcessor
        p = processor({ TimedTranscript(long, it.size, null) }, route = { "provider" }, recording = recording::get, writer = writerOf({ _, _ ->
            if (returned.count > 0L) { holder.start(); held.await(); returned.countDown() } // the store is busy as the reply arrives
            reply
        }))
        try {
            p.kick(id)
            assertTrue(withContext(Dispatchers.IO) { returned.await(5, TimeUnit.SECONDS) })
            delay(500) // the worker has passed its last check and waits for the store lock
            recording.set(true); p.cancelWrite() // ParlaService.startNote's order: the flag, then the cancel
        } finally { release.countDown() }
        p.drain(); holder.join()
        assertEquals(NoteStatus.writing, notes.load(id).status); assertNull("No notes are published once a recording started", notes.readNotes(id))
        recording.set(false); p.kick(); p.drain()
        assertEquals(NoteStatus.ready, notes.load(id).status); assertNotNull(notes.readNotes(id))
    }

    @Test fun regenerateKeepsPreviousNotesAndSavesTheChosenKind() = runBlocking {
        val id = stoppedNote(listOf(1))
        val p = processor({ TimedTranscript(long, it.size, null) }, route = { "provider" }, writer = writerOf({ _, _ -> reply }))
        p.kick(id); p.drain()
        val first = notes.readNotes(id)!!
        p.regenerate(id, "meeting")
        assertEquals("meeting", notes.load(id).kindChosen)
        assertTrue(notes.restorePreviousNotes(id)); assertArrayEquals(first, notes.readNotes(id))
        val failing = processor(route = { "provider" }, writer = { throw ApiFailure("sk-test-123 rejected") })
        val shown = notes.readNotes(id)
        val error = runCatching { failing.regenerate(id, null) }.exceptionOrNull()!!
        assertEquals("Notes couldn't be written.", error.message)
        assertArrayEquals("a failed switch keeps the notes", shown, notes.readNotes(id))
        assertNull("and the choice (Auto), for its Retry", notes.load(id).kindChosen)
    }

    @Test fun removeCancelsAKindSwitchAndWaitsForItsModelCall() = runBlocking {
        val id = stoppedNote(listOf(1))
        val firstCall = AtomicBoolean(true); val inCall = CountDownLatch(1); val release = CountDownLatch(1)
        val p = processor({ TimedTranscript(long, it.size, null) }, route = { "provider" }, writer = writerOf({ _, _ ->
            if (!firstCall.getAndSet(false)) { inCall.countDown(); release.await() } // a blocking call that ignores cancellation
            reply
        }))
        p.kick(id); p.drain()
        val switch = scope.async { p.regenerate(id, "lecture") }
        assertTrue(inCall.await(5, TimeUnit.SECONDS))
        assertEquals(setOf(id), p.regenerating.value)
        assertEquals("one switch per note at a time", "Notes can't be written for this recording right now.",
            runCatching { p.regenerate(id, "journal") }.exceptionOrNull()?.message)
        val removal = scope.async { p.remove(id) }
        delay(300)
        assertFalse("the note stays until the switch has finished", removal.isCompleted)
        assertNotNull(notes.load(id))
        release.countDown()
        removal.await()
        assertTrue("the switch was cancelled", runCatching { switch.await() }.exceptionOrNull() is CancellationException)
        assertTrue("then the note is gone", runCatching { notes.load(id) }.isFailure)
        assertEquals(emptySet<UUID>(), p.regenerating.value)
    }

    // --- S2 expiry protects work in progress, not a queue ---

    private fun expiring(id: UUID) = notes.update(id) { it.copy(audioKept = false, audioExpires = 1) } // Keep off, date passed

    @Test fun anIdleQueuedNotePastItsDateExpires() = runBlocking {
        val paused = processor(mayTranscribe = { false }) // hot phone: the notes stay queued with no worker on them
        for (status in listOf(NoteStatus.saved, NoteStatus.transcribing, NoteStatus.writing)) {
            val id = stoppedNote(listOf(1, 2))
            notes.update(id) { it.copy(status = status) }; expiring(id)
            if (status != NoteStatus.writing) { paused.kick(id); paused.drain(); assertEquals(NoteStatus.transcribing, notes.load(id).status) }
            assertEquals(emptySet<UUID>(), paused.working.value)
            notes.list()
            assertEquals(status.name, emptyList<String>(), notes.audioChunks(id))
            assertNull(status.name, notes.load(id).audioExpires)
        }
    }

    @Test fun anActivelyProcessedNoteDoesNotExpire() = runBlocking {
        val id = stoppedNote(listOf(1, 2)); expiring(id)
        val inCall = CountDownLatch(1); val release = CountDownLatch(1)
        val p = processor({ if (index(it) == 1) { inCall.countDown(); release.await(10, TimeUnit.SECONDS) }; TimedTranscript("chunk ${index(it)}", it.size, null) })
        try {
            p.kick(id)
            assertTrue(withContext(Dispatchers.IO) { inCall.await(5, TimeUnit.SECONDS) })
            assertEquals(setOf(id), p.working.value)
            notes.list()
            assertEquals("the worker's note keeps its audio", listOf("00001.wav", "00002.wav"), notes.audioChunks(id))
        } finally { release.countDown() }
        p.drain()
        assertEquals(listOf("chunk 1", "chunk 2"), transcript(id).lines.map { it.text })
        assertEquals(emptySet<UUID>(), p.working.value)
        notes.list()
        assertEquals("once the work ends it expires", emptyList<String>(), notes.audioChunks(id))
    }

    @Test fun processingAfterExpiryFinishesTheNote() = runBlocking {
        val id = stoppedNote(listOf(1, 2), state = NoteCapture.INTERRUPTED)
        assertTrue(notes.markTranscribed(id, 1, NoteHeard("said before it expired", null)))
        notes.update(id) { it.copy(status = NoteStatus.transcribing) }; expiring(id)
        notes.list()
        assertEquals(emptyList<String>(), notes.audioChunks(id))
        val p = processor({ fail("no audio is left to transcribe"); null })
        p.resume(); p.drain()
        assertEquals(NoteStatus.ready, notes.load(id).status)
        val t = transcript(id)
        assertEquals(listOf("said before it expired"), t.lines.map { it.text })
        assertEquals("the chunk with no audio is a lost gap", listOf(NoteTranscript.Gap(0, 1_000, 2_000)), t.gaps)
        assertFalse(p.busy)
    }

    // --- One claim per note: Retry's work and a kind switch ---

    @Test fun retryAndAKindSwitchRacingOnOneNotePublishOnce() = runBlocking {
        val id = stoppedNote(listOf(1))
        val calls = AtomicInteger(); val inCall = CountDownLatch(1); val release = CountDownLatch(1); val idles = AtomicInteger()
        val p = processor({ TimedTranscript(long, it.size, null) }, route = { "provider" }, onIdle = { idles.incrementAndGet() }, writer = writerOf({ _, _ ->
            when (calls.incrementAndGet()) {
                1, 2 -> throw ApiFailure("down") // both tries fail: failed notes, so Retry and a kind switch are both offered
                3 -> { inCall.countDown(); release.await(10, TimeUnit.SECONDS) }
            }
            reply
        }))
        p.kick(id); p.drain()
        assertEquals(NoteStatus.failed, notes.load(id).status)
        val switch = scope.async { p.regenerate(id, "meeting") }
        try {
            assertTrue(withContext(Dispatchers.IO) { inCall.await(5, TimeUnit.SECONDS) })
            assertEquals("Retry waits while the switch's model call runs", NotesModel.WAIT, p.retry(id)); p.drain()
            assertEquals(NoteStatus.failed, notes.load(id).status)
            assertEquals("the worker never had the note", 3, calls.get())
            assertTrue("a running switch keeps the service in the foreground", p.busy)
            idles.set(0)
        } finally { release.countDown() }
        switch.await()
        withTimeout(5_000) { while (p.busy || idles.get() == 0) delay(10) } // the switch's end reports idle
        p.drain()
        assertEquals("only one of them called the model and published", 3, calls.get())
        assertFalse(notes.hasPreviousNotes(id))
        assertEquals(NoteStatus.ready, notes.load(id).status); assertEquals("meeting", notes.load(id).kindChosen)
    }

    @Test fun aChunkRetryDuringAKindSwitchWaitsAndChangesNothingThenRunsAfterIt() = runBlocking {
        val id = stoppedNote(listOf(1, 2))
        val firstTry = AtomicBoolean(true); val calls = AtomicInteger(); val inCall = CountDownLatch(1); val release = CountDownLatch(1)
        val p = processor({ if (index(it) == 2 && firstTry.getAndSet(false)) error("lost"); TimedTranscript(if (index(it) == 1) long else "chunk 2", it.size, null) },
            route = { "provider" }, writer = writerOf({ _, _ -> if (calls.incrementAndGet() == 2) { inCall.countDown(); release.await(10, TimeUnit.SECONDS) }; reply }))
        p.kick(id); p.drain()
        assertEquals(NoteStatus.ready, notes.load(id).status)
        assertEquals("chunk 2 is a gap with its audio still here", listOf(NoteTranscript.Gap(0, 1_000, 2_000)), transcript(id).gaps)
        val capture = notes.readCapture(id); val record = notes.load(id)
        val switch = scope.async { p.regenerate(id, "meeting") }
        try {
            assertTrue(withContext(Dispatchers.IO) { inCall.await(5, TimeUnit.SECONDS) })
            assertEquals(NotesModel.WAIT, p.retry(id))
            assertEquals("nothing changed", capture, notes.readCapture(id)); assertEquals(record.copy(kindChosen = "meeting"), notes.load(id))
        } finally { release.countDown() }
        switch.await(); p.drain()
        assertEquals(NoteStatus.ready, notes.load(id).status)
        assertNull("after the switch, Retry runs", p.retry(id)); p.drain()
        assertEquals("chunk 2 was transcribed again", "chunk 2", transcript(id).lines.last().text)
        assertEquals(emptyList<NoteTranscript.Gap>(), transcript(id).gaps)
        assertEquals(NoteStatus.ready, notes.load(id).status)
    }

    @Test fun aKindSwitchWaitsWhileTheWorkerHasTheNote() = runBlocking {
        val id = stoppedNote(listOf(1))
        val inCall = CountDownLatch(1); val release = CountDownLatch(1); val calls = AtomicInteger()
        val p = processor({ TimedTranscript(long, it.size, null) }, route = { "provider" }, writer = writerOf({ _, _ ->
            if (calls.incrementAndGet() == 1) { inCall.countDown(); release.await(10, TimeUnit.SECONDS) }
            reply
        }))
        try {
            p.kick(id)
            assertTrue(withContext(Dispatchers.IO) { inCall.await(5, TimeUnit.SECONDS) })
            assertEquals(NotesModel.WAIT, runCatching { p.regenerate(id, "meeting") }.exceptionOrNull()?.message)
            assertEquals(NotesModel.WAIT, NotesModel.switchKind(id, "meeting", p::regenerate))
        } finally { release.countDown() }
        p.drain()
        assertEquals(1, calls.get()); assertEquals(NoteStatus.ready, notes.load(id).status); assertNull(notes.load(id).kindChosen)
    }

    @Test fun aSwitchCancelledWhileWaitingForTheStoreLockWritesNothing() = runBlocking {
        val id = stoppedNote(listOf(1))
        processor({ TimedTranscript(long, it.size, null) }, route = { "provider" }, writer = writerOf({ _, _ -> reply })).apply { kick(id); drain() }
        val shown = notes.readNotes(id)!!
        val returned = CountDownLatch(1); val held = CountDownLatch(1); val release = CountDownLatch(1)
        val holder = Thread { synchronized(notes) { held.countDown(); release.await(10, TimeUnit.SECONDS) } }
        val own = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val p = processor(route = { "provider" }, scope = own, writer = writerOf({ _, _ -> holder.start(); held.await(); returned.countDown(); reply }))
        val switch = async(Dispatchers.IO) { runCatching { p.regenerate(id, "lecture") } }
        try {
            assertTrue(withContext(Dispatchers.IO) { returned.await(5, TimeUnit.SECONDS) })
            delay(500) // the switch waits for the store lock
            own.cancel()
        } finally { release.countDown() }
        assertTrue(switch.await().exceptionOrNull() is CancellationException)
        holder.join()
        assertArrayEquals("no notes were written", shown, notes.readNotes(id)); assertFalse(notes.hasPreviousNotes(id))
    }

    // --- Recognition of one chunk: LocalSpeech's note entry point, with a fake native library ---

    private class FakeNative(val timed: () -> ByteArray, val untimed: () -> ByteArray = { error("untimed path") }) : SpeechNative {
        val timedCalls = AtomicInteger(); val untimedCalls = AtomicInteger(); val canceled = AtomicBoolean(false)
        override fun createToken() = 1L
        override fun cancel(token: Long) { canceled.set(true) }
        override fun release(token: Long) {}
        override fun recognize(token: Long, model: ByteArray, samples: FloatArray, prompt: ByteArray, language: ByteArray): ByteArray { untimedCalls.incrementAndGet(); return untimed() }
        override fun recognizeTimed(token: Long, model: ByteArray, samples: FloatArray, prompt: ByteArray, language: ByteArray): ByteArray { timedCalls.incrementAndGet(); return timed() }
    }
    private fun payload(vararg segments: Triple<String, Long, Long>): ByteArray {
        val out = ByteArrayOutputStream()
        fun put(value: Long, bytes: Int) = out.write(ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(value).array(), 0, bytes)
        put(segments.size.toLong(), 4)
        for ((text, start, end) in segments) { val b = text.toByteArray(); put(start, 8); put(end, 8); put(b.size.toLong(), 4); out.write(b) }
        return out.toByteArray()
    }
    private val modelBytes = "fake model".toByteArray()
    private val catalog = SpeechModel("fake", "Fake", modelBytes.size.toLong(), MessageDigest.getInstance("SHA-256").digest(modelBytes).joinToString("") { "%02x".format(it) })
    private val modelFile by lazy { File(temporary.root, "model.bin").apply { writeBytes(modelBytes) } }
    private fun speech(native: SpeechNative, language: String = "en"): suspend (FloatArray) -> TimedTranscript? =
        { LocalSpeech(native, null).transcribeChunk(it, modelFile, catalog, emptyList(), language) }

    @Test fun silentChunkSkipsNativeAndIsNotAFailure() = runBlocking {
        val id = stoppedNote(listOf(1, 2), silent = setOf(1))
        val native = FakeNative({ payload(Triple(" Hello.", 10, 50)) })
        processor(speech(native)).apply { kick(id); drain() }
        assertEquals("Silence never reaches native code", 1, native.timedCalls.get())
        val first = notes.readCapture(id)!!.chunks[0]
        assertTrue(first.transcribed); assertEquals(NoteHeard(null, null, lost = false), first.heard)
        val t = transcript(id)
        assertEquals(listOf("Hello."), t.lines.map { it.text.trim() }); assertEquals(emptyList<NoteTranscript.Gap>(), t.gaps)
        assertEquals(NoteStatus.ready, notes.load(id).status)
    }

    @Test fun emptyNativeResultIsNoSpeechNotAFailure() = runBlocking {
        val id = stoppedNote(listOf(1))
        processor(speech(FakeNative({ payload(Triple(" [BLANK_AUDIO]", 0, 100)) }))).apply { kick(id); drain() }
        assertEquals(NoteHeard(null, null, lost = false), notes.readCapture(id)!!.chunks[0].heard)
        assertEquals(NoteStatus.ready, notes.load(id).status); assertTrue(transcript(id).lines.isEmpty())
        // Dictation's entry point still refuses an empty result.
        val wav = File(temporary.root, "d.wav").apply { writeBytes(WavHeader.create(16_000) + ByteArray(16_000) { if (it % 2 == 1) 10 else 0 }) }
        val native = FakeNative({ error("timed") }, untimed = { ByteArray(0) })
        assertTrue(runCatching { LocalSpeech(native, null).transcribe(wav, modelFile, catalog, emptyList(), "en") }.exceptionOrNull()!!.message!!.startsWith("No speech recognized"))
    }

    @Test fun autoLanguageOnAMultilingualModelUsesTheUntimedPassAndOneLinePerChunk() = runBlocking {
        val id = stoppedNote(listOf(1))
        val native = FakeNative({ error("timed path refuses auto") }, untimed = { " Bonjour.".toByteArray() })
        processor(speech(native, language = "auto")).apply { kick(id); drain() }
        assertEquals(0, native.timedCalls.get()); assertEquals(1, native.untimedCalls.get())
        val line = transcript(id).lines.single()
        assertEquals("Bonjour.", line.text); assertEquals(0L to 1_000L, line.start to line.end)
    }

    private fun refusal(): Nothing = throw IllegalStateException(TIMESTAMPS_UNAVAILABLE)

    @Test fun aTimestampRefusalFallsBackToTheUntimedPassAndIsRememberedForTheModel() = runBlocking {
        val id = stoppedNote(listOf(1, 2))
        val native = FakeNative({ refusal() }, untimed = { " Hello.".toByteArray() })
        val speech = LocalSpeech(native, null)
        processor({ speech.transcribeChunk(it, modelFile, catalog, emptyList(), "en") }).apply { kick(id); drain() }
        assertEquals("The next chunk uses the cached refusal", 1, native.timedCalls.get()); assertEquals(2, native.untimedCalls.get())
        assertEquals(List(2) { NoteHeard("Hello.", null) }, notes.readCapture(id)!!.chunks.map { it.heard })
        val t = transcript(id)
        assertEquals(listOf(0L to 1_000L, 1_000L to 2_000L), t.lines.map { it.start to it.end }) // chunk-level timing
        assertEquals(emptyList<NoteTranscript.Gap>(), t.gaps)
    }

    @Test fun theTimestampRefusalCacheIsClearedWhenTheModelChanges() = runBlocking {
        var refuse = true
        val native = FakeNative({ if (refuse) refusal() else payload(Triple(" Timed.", 10, 50)) }, untimed = { " Plain.".toByteArray() })
        val speech = LocalSpeech(native, null)
        val other = byteArrayOf(1, 2, 3)
        val otherCatalog = SpeechModel("other", "Other", other.size.toLong(), MessageDigest.getInstance("SHA-256").digest(other).joinToString("") { "%02x".format(it) })
        val otherFile = File(temporary.root, "other.bin").apply { writeBytes(other) }
        val samples = FloatArray(16_000) { 0.1f }
        suspend fun chunk(file: File, model: SpeechModel) = speech.transcribeChunk(samples, file, model, emptyList(), "en")!!
        assertNull(chunk(modelFile, catalog).cues); assertNull(chunk(modelFile, catalog).cues)
        assertEquals(1, native.timedCalls.get()); assertEquals(2, native.untimedCalls.get())
        refuse = false
        assertEquals(listOf(Cue(" Timed.", 10, 50)), chunk(otherFile, otherCatalog).cues)
        assertEquals("Back on the first model, timing is tried again", listOf(Cue(" Timed.", 10, 50)), chunk(modelFile, catalog).cues)
        assertEquals(3, native.timedCalls.get()); assertEquals(2, native.untimedCalls.get())
    }

    @Test fun otherTimedFailuresDoNotFallBack() = runBlocking {
        for (message in listOf("On-device transcription failed", "Model could not be loaded. Verify the model or choose a smaller one.",
            "Choose a language to transcribe with timestamps.")) {
            val id = stoppedNote(listOf(1, 2))
            val native = FakeNative({ throw IllegalStateException(message) }, untimed = { " Hello.".toByteArray() })
            processor(speech(native)).apply { kick(id); drain() }
            assertEquals(message, 0, native.untimedCalls.get()); assertEquals(message, 2, native.timedCalls.get())
            assertTrue(message, notes.readCapture(id)!!.chunks.all { it.heard == NoteHeard(null, null, lost = true) })
            assertEquals(message, NoteStatus.failed, notes.load(id).status)
        }
    }

    @Test fun cancelWaitsForNativeExitBeforeDeletingChunk() = runBlocking {
        val id = stoppedNote(listOf(1))
        val entered = CountDownLatch(1); val exit = CountDownLatch(1)
        val native = FakeNative({ entered.countDown(); check(exit.await(10, TimeUnit.SECONDS)); payload(Triple(" late", 0, 50)) })
        try {
            val p = processor(speech(native))
            p.kick(id)
            assertTrue(withContext(Dispatchers.IO) { entered.await(5, TimeUnit.SECONDS) })
            val removing = async(Dispatchers.IO) { p.remove(id) }
            delay(500)
            assertTrue(native.canceled.get())
            assertFalse("The note folder stays until the native call really exits", removing.isCompleted)
            assertTrue(File(temporary.root, "notes/${id.toString().uppercase()}/audio/00001.wav").isFile)
            exit.countDown(); withTimeout(5_000) { removing.await() }
            assertFalse(File(temporary.root, "notes/${id.toString().uppercase()}").exists())
            assertEquals("A cancelled chunk never falls back to the untimed pass", 0, native.untimedCalls.get())
        } finally { exit.countDown() }
    }

    // --- Lane 12's capture.json: recorder seals and processor marks share one lock ---

    @Test fun processorMarksAndRecorderSealsInterleaveWithoutLoss() {
        val clock = longArrayOf(0)
        val chunkCount = 6
        val steps = ArrayDeque(List(chunkCount) { NoteRecorder.CHUNK_FRAMES })
        lateinit var recorder: NoteRecorder
        val mic = object : NoteMicrophone {
            override fun open() = true
            override fun read(buffer: ShortArray): Int {
                val step = steps.removeFirstOrNull() ?: run { recorder.stop(); return 0 }
                val n = minOf(step, buffer.size); if (step > n) steps.addFirst(step - n)
                buffer.fill(1_000.toShort(), 0, n); clock[0] += n / 16L; return n
            }
            override fun close() {}
        }
        val marked = Collections.synchronizedSet(mutableSetOf<Int>())
        val id = notes.begin("off", null)
        // Deterministic interleaving: after each manifest write, each listed chunk whose WAV exists is marked once, never again.
        recorder = NoteRecorder(lazyOf(notes), mic, { clock[0] }, { Long.MAX_VALUE }, retryMs = 0, publish = { noteId, capture ->
            notes.writeCapture(noteId, capture)
            for (c in notes.readCapture(noteId)!!.chunks) if (c.index !in marked && notes.readChunk(noteId, c) != null) {
                if (notes.markTranscribed(noteId, c.index, NoteHeard("chunk ${c.index}", null))) marked += c.index
            }
        })
        // And a concurrent marker racing the recorder's seals on another thread.
        val done = AtomicBoolean(false)
        val racer = Thread {
            while (!done.get()) runCatching {
                notes.readCapture(id)?.chunks?.firstOrNull { it.index !in marked && notes.readChunk(id, it) != null }?.let { c ->
                    if (notes.markTranscribed(id, c.index, NoteHeard("chunk ${c.index}", null))) marked += c.index
                }
            }
        }.apply { start() }
        runBlocking { recorder.record(id) }
        done.set(true); racer.join()
        val capture = notes.readCapture(id)!!
        assertEquals("The recorder never loses a chunk it listed", (1..chunkCount).toList(), capture.chunks.map { it.index })
        assertEquals(NoteCapture.STOPPED, capture.state)
        for (c in capture.chunks) if (c.index in marked) {
            assertTrue("A mark is never cleared by a later seal: ${c.index}", c.transcribed)
            assertEquals(NoteHeard("chunk ${c.index}", null), c.heard)
        }
        assertTrue(marked.containsAll((1 until chunkCount).toList()))
        assertTrue(NoteStore.CAPTURE_BYTES >= 2 * 1024 * 1024)
    }

    @Test fun heardSurvivesTheCaptureJson() {
        val c = NoteCapture(NoteCapture.STOPPED, listOf(
            NoteChunk(1, 0, 16_000, true, NoteHeard("hi", listOf(Cue(" hi", 0, 50)))),
            NoteChunk(2, 1_000, 16_000, true, NoteHeard(null, null, lost = true)),
            NoteChunk(3, 2_000, 16_000)), emptyList())
        assertEquals(c, NoteCapture.decode(c.encode()))
        val heard = JSONObject(c.encode()).getJSONArray("chunks").getJSONObject(0).getJSONObject("heard")
        assertEquals(" hi", heard.getJSONArray("cues").getJSONObject(0).getString("text"))
        assertFalse(JSONObject(c.encode()).getJSONArray("chunks").getJSONObject(2).has("heard")) // absent, as Swift omits nil
    }

    // --- The plain completion: mocked responses only ---

    @Test fun plainCompletionDoesNotUseCleanupPrompt() = runBlocking {
        val api = ApiClient(OkHttpClient())
        MockWebServer().use { server ->
            val base = server.url("/v1").toString().trimEnd('/')
            server.enqueue(MockResponse().setBody("""{"choices":[{"message":{"content":"NOTE JSON"},"finish_reason":"stop"}]}"""))
            assertEquals("NOTE JSON", api.completion(Endpoint("custom", base, "m"), "sk-test-123", "SYSTEM TEXT", "USER TEXT", 90_000))
            val compat = server.takeRequest()
            assertEquals("/v1/chat/completions", compat.path); assertEquals("Bearer sk-test-123", compat.getHeader("Authorization"))
            val body = JSONObject(compat.body.readUtf8()); val messages = body.getJSONArray("messages")
            assertEquals(2, messages.length())
            assertEquals("SYSTEM TEXT", messages.getJSONObject(0).getString("content")); assertEquals("USER TEXT", messages.getJSONObject(1).getString("content"))
            assertEquals(4_000, body.getInt("max_completion_tokens")); assertEquals("m", body.getString("model"))

            server.enqueue(MockResponse().setBody("""{"content":[{"type":"text","text":"NOTE"},{"type":"text","text":" JSON"}],"stop_reason":"end_turn"}"""))
            assertEquals("NOTE JSON", api.completion(Endpoint("anthropic", base, "claude"), "sk-test-123", "SYSTEM TEXT", "USER TEXT", 90_000))
            val anthropic = server.takeRequest()
            assertEquals("/v1/messages", anthropic.path); assertEquals("sk-test-123", anthropic.getHeader("x-api-key"))
            val a = JSONObject(anthropic.body.readUtf8())
            assertEquals("SYSTEM TEXT", a.getString("system")); assertEquals(4_000, a.getInt("max_tokens"))
            assertEquals("USER TEXT", a.getJSONArray("messages").getJSONObject(0).getString("content"))

            // Failures are fixed text: an echoed key never reaches the message.
            server.enqueue(MockResponse().setResponseCode(401).setBody("""{"error":{"code":"invalid_api_key","message":"Incorrect API key provided: sk-test-123"}}"""))
            val failure = runCatching { api.completion(Endpoint("custom", base, "m"), "sk-test-123", "S", "U", 90_000) }.exceptionOrNull() as ApiFailure
            assertEquals(ApiFailure.Kind.invalidKey, failure.kind); assertFalse(failure.message!!.contains("sk-test"))
            // The deadline bounds the call.
            server.enqueue(MockResponse().setBody("{}").setHeadersDelay(3, TimeUnit.SECONDS))
            val late = runCatching { api.completion(Endpoint("custom", base, "m"), "sk-test-123", "S", "U", 300) }.exceptionOrNull() as ApiFailure
            assertEquals(ApiFailure.Kind.timeout, late.kind)
            // Model discovery shares the deadline: each request fits alone, both together don't.
            server.enqueue(MockResponse().setBody("""{"data":[{"id":"m"}]}""").setHeadersDelay(500, TimeUnit.MILLISECONDS))
            server.enqueue(MockResponse().setBody("""{"choices":[{"message":{"content":"NOTE JSON"},"finish_reason":"stop"}]}""").setHeadersDelay(500, TimeUnit.MILLISECONDS))
            val shared = runCatching { api.completion(Endpoint("custom", base, ""), "sk-test-123", "S", "U", 800) }.exceptionOrNull() as ApiFailure
            assertEquals(ApiFailure.Kind.timeout, shared.kind)
        }
    }
}
