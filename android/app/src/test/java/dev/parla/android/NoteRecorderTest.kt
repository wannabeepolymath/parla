package dev.parla.android

import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class NoteRecorderTest {
    @get:Rule val temporary = TemporaryFolder()

    /** Scripted microphone. Each step is a sample count to deliver (as non-zero signal), SILENCED or FAILED; the clock follows the audio. */
    private class FakeMic(val clock: LongArray, steps: List<Int>, val onEmpty: () -> Unit) : NoteMicrophone {
        val steps = ArrayDeque(steps)
        var opens = 0; var closes = 0
        var refuseOpen = false
        override fun open(): Boolean { opens++; return !refuseOpen }
        override fun read(buffer: ShortArray): Int {
            val step = steps.removeFirstOrNull() ?: run { onEmpty(); return 0 }
            if (step < 0) { clock[0] += 1_000; return step }
            val n = minOf(step, buffer.size)
            if (step > n) steps.addFirst(step - n)
            for (i in 0 until n) buffer[i] = 1_000
            clock[0] += n / 16L
            return n
        }
        override fun close() { closes++ }
    }

    private val notes by lazy { NoteStore(File(temporary.root, "notes")) }
    private fun recorder(mic: FakeMic, clock: LongArray, free: () -> Long = { Long.MAX_VALUE }, publish: ((UUID, NoteCapture) -> Unit)? = null) =
        NoteRecorder(lazyOf(notes), mic, { clock[0] }, free, retryMs = 0, publish = publish ?: notes::writeCapture)
    private fun samples(id: UUID, index: Int): ShortArray {
        val bytes = File(temporary.root, "notes/${id.toString().uppercase()}/audio/%05d.wav".format(index)).readBytes()
        val pcm = ByteBuffer.wrap(bytes, 44, bytes.size - 44).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
        return ShortArray(pcm.remaining()).also { pcm.get(it) }
    }
    private fun run(steps: List<Int>, free: () -> Long = { Long.MAX_VALUE }, publish: ((UUID, NoteCapture) -> Unit)? = null,
                    clock: LongArray = longArrayOf(0)): Pair<NoteRecorder, UUID> {
        lateinit var r: NoteRecorder
        val mic = FakeMic(clock, steps) { r.stop() }
        r = recorder(mic, clock, free, publish)
        val id = notes.begin("off", null)
        runBlocking { r.record(id) }
        return r to id
    }

    @Test fun chunkSealsAtThirtySecondsAndManifestListsIt() {
        val (_, id) = run(listOf(NoteRecorder.CHUNK_FRAMES + 16_000))
        val capture = notes.readCapture(id)!!
        assertEquals("stopped", capture.state)
        assertEquals(listOf(NoteChunk(1, 0, NoteRecorder.CHUNK_FRAMES), NoteChunk(2, 30_000, 16_000)), capture.chunks)
        assertEquals(NoteRecorder.CHUNK_FRAMES, samples(id, 1).size)
        assertEquals("00001.wav", NoteChunk(1, 0, 1).file)
        assertEquals(NoteStatus.saved, notes.load(id).status)
        assertEquals(31_000L, notes.load(id).durationMs)
    }

    @Test fun silencedMicrophoneOpensGapAndSavesNoZeroAudio() {
        val (_, id) = run(listOf(16_000, NoteMicrophone.SILENCED, NoteMicrophone.SILENCED, NoteMicrophone.SILENCED))
        val capture = notes.readCapture(id)!!
        assertEquals(listOf(NoteChunk(1, 0, 16_000)), capture.chunks)
        assertEquals("the partial chunk is sealed when silencing starts", 16_000, samples(id, 1).size)
        assertTrue(samples(id, 1).none { it.toInt() == 0 })
        assertEquals(1, capture.gaps.size)
        assertEquals(1_000L, capture.gaps[0].startMs)
        assertEquals("a stop while paused closes the gap at the stop", 4_000L, capture.gaps[0].endMs)
    }

    @Test fun resumeAfterSilenceClosesGapInNewChunk() {
        val (_, id) = run(listOf(16_000, NoteMicrophone.SILENCED, NoteMicrophone.SILENCED, 8_000))
        val capture = notes.readCapture(id)!!
        assertEquals(listOf(NoteChunk(1, 0, 16_000), NoteChunk(2, 3_000, 8_000)), capture.chunks)
        assertEquals(listOf(NoteGap(1_000, 3_000)), capture.gaps)
    }

    @Test fun failedReadReopensTheMicrophoneAndRecordsAGap() {
        val clock = longArrayOf(0)
        lateinit var r: NoteRecorder
        val mic = FakeMic(clock, listOf(16_000, NoteMicrophone.FAILED, 8_000)) { r.stop() }
        r = recorder(mic, clock)
        val id = notes.begin("off", null)
        runBlocking { r.record(id) }
        assertEquals(2, mic.opens); assertEquals(2, mic.closes)
        assertEquals(listOf(NoteChunk(1, 0, 16_000), NoteChunk(2, 2_000, 8_000)), notes.readCapture(id)!!.chunks)
        assertEquals(listOf(NoteGap(1_000, 2_000)), notes.readCapture(id)!!.gaps)
    }

    @Test fun recoveryMarksInterruptedAndKeepsSealedChunks() {
        val id = notes.begin("off", null)
        notes.writeChunk(id, 1, ShortArray(NoteRecorder.CHUNK_FRAMES) { 700 }, NoteRecorder.CHUNK_FRAMES)
        notes.writeCapture(id, NoteCapture("recording", listOf(NoteChunk(1, 0, NoteRecorder.CHUNK_FRAMES)), emptyList()))
        // The process died: the next one finalises the note.
        val next = NoteStore(File(temporary.root, "notes")).also { it.recover() }
        val capture = next.readCapture(id)!!
        assertEquals("interrupted", capture.state)
        assertEquals(listOf(NoteChunk(1, 0, NoteRecorder.CHUNK_FRAMES)), capture.chunks)
        assertEquals("the unsealed chunk is an open gap", listOf(NoteGap(30_000, null)), capture.gaps)
        assertEquals(NoteStatus.saved, next.load(id).status)
        assertEquals(30_000L, next.load(id).durationMs)
        assertEquals(NoteRecorder.CHUNK_FRAMES, samples(id, 1).size)
    }

    @Test fun recoveryDropsListedChunksWithoutASealedWav() {
        val id = notes.begin("off", null)
        notes.writeChunk(id, 1, ShortArray(NoteRecorder.CHUNK_FRAMES) { 700 }, NoteRecorder.CHUNK_FRAMES)
        // Chunk 2's header does not match its size, chunk 3 is all zeros, chunk 4 was never written.
        val audio = File(temporary.root, "notes/${id.toString().uppercase()}/audio")
        File(audio, "00002.wav").writeBytes(WavHeader.create(64_000) + ByteArray(100))
        File(audio, "00003.wav").writeBytes(ByteArray(44 + 32_000))
        val listed = listOf(NoteChunk(1, 0, NoteRecorder.CHUNK_FRAMES), NoteChunk(2, 30_000, 50), NoteChunk(3, 30_000, 16_000), NoteChunk(4, 31_000, 16_000))
        notes.writeCapture(id, NoteCapture("recording", listed, emptyList()))
        NoteStore(File(temporary.root, "notes")).recover()
        val capture = notes.readCapture(id)!!
        assertEquals("interrupted", capture.state)
        assertEquals(listOf(NoteChunk(1, 0, NoteRecorder.CHUNK_FRAMES)), capture.chunks)
        assertEquals(listOf(NoteGap(30_000, null)), capture.gaps)
        assertEquals(30_000L, notes.load(id).durationMs)
    }

    /** 1 s of audio, a 60 s pause, 0.5 s more; [crash] makes every capture.json write fail from its condition on, as a dead process. */
    private fun pausedNote(crash: (UUID, NoteCapture) -> Boolean): UUID {
        val clock = longArrayOf(0)
        lateinit var r: NoteRecorder
        val mic = FakeMic(clock, listOf(16_000, NoteMicrophone.SILENCED, 8_000)) { r.stop() }
        val pausing = object : NoteMicrophone by mic {
            override fun read(buffer: ShortArray) = mic.read(buffer).also { if (it == NoteMicrophone.SILENCED) clock[0] += 59_000 }
        }
        var dead = false
        r = NoteRecorder(lazyOf(notes), pausing, { clock[0] }, { Long.MAX_VALUE }, retryMs = 0, publish = { id, capture ->
            if (dead || crash(id, capture)) { dead = true; throw java.io.IOException("process died") }
            notes.writeCapture(id, capture)
        })
        val id = notes.begin("off", null)
        runCatching { runBlocking { r.record(id) } }
        NoteStore(File(temporary.root, "notes")).recover()
        return id
    }

    @Test fun crashAfterAResumedChunkKeepsItsTimeAndTheGap() {
        // The process dies at the first capture.json write after chunk 2's WAV exists.
        val id = pausedNote { id, _ -> File(temporary.root, "notes/${id.toString().uppercase()}/audio/00002.wav").exists() }
        val capture = notes.readCapture(id)!!
        assertEquals("interrupted", capture.state)
        assertEquals(listOf(NoteChunk(1, 0, 16_000), NoteChunk(2, 61_000, 8_000)), capture.chunks)
        assertEquals(listOf(NoteGap(1_000, 61_000), NoteGap(61_500, null)), capture.gaps)
        assertEquals(NoteStatus.saved, notes.load(id).status)
        assertEquals(61_500L, notes.load(id).durationMs)
        assertEquals(8_000, samples(id, 2).size)
    }

    @Test fun crashAfterAChunksEntryBeforeItsWavDropsOnlyThatEntry() {
        // capture.json lists chunk 2; the process dies before its WAV is written.
        val id = pausedNote { id, capture ->
            if (capture.chunks.size == 2) notes.writeCapture(id, capture)
            capture.chunks.size == 2
        }
        assertFalse(File(temporary.root, "notes/${id.toString().uppercase()}/audio/00002.wav").exists())
        val capture = notes.readCapture(id)!!
        assertEquals("interrupted", capture.state)
        assertEquals(listOf(NoteChunk(1, 0, 16_000)), capture.chunks)
        assertEquals(listOf(NoteGap(1_000, 61_000), NoteGap(61_000, null)), capture.gaps)
        assertEquals(NoteStatus.saved, notes.load(id).status)
        assertEquals(61_000L, notes.load(id).durationMs)
        assertEquals(16_000, samples(id, 1).size)
    }

    @Test fun recoverySavesANoteLeftRecordingAfterFinalisingItsCapture() {
        // Finalisation wrote capture.json stopped; the process died before note.json said saved.
        val id = notes.begin("off", null)
        notes.writeChunk(id, 1, ShortArray(16_000) { 700 }, 16_000)
        val stopped = NoteCapture("stopped", listOf(NoteChunk(1, 0, 16_000)), listOf(NoteGap(1_000, 4_000)))
        notes.writeCapture(id, stopped)
        NoteStore(File(temporary.root, "notes")).recover()
        assertEquals(NoteStatus.saved, notes.load(id).status)
        assertEquals(4_000L, notes.load(id).durationMs)
        assertEquals("a finished capture is left as it is", stopped, notes.readCapture(id))
    }

    @Test fun recoverySavesANoteLeftRecordingAfterAnEarlierRecovery() {
        // An earlier recovery wrote capture.json interrupted; the process died before note.json said saved.
        val id = notes.begin("off", null)
        val interrupted = NoteCapture("interrupted", listOf(NoteChunk(1, 0, 16_000)), listOf(NoteGap(1_000, null)))
        notes.writeChunk(id, 1, ShortArray(16_000) { 700 }, 16_000)
        notes.writeCapture(id, interrupted)
        NoteStore(File(temporary.root, "notes")).recover()
        assertEquals(NoteStatus.saved, notes.load(id).status)
        assertEquals(1_000L, notes.load(id).durationMs)
        assertEquals("no second open gap", interrupted, notes.readCapture(id))
    }

    @Test fun fourHoursSavesAndContinuesInLinkedPart() {
        assertEquals(4 * 3_600_000L, NoteRecorder.MAX_NOTE_MS)
        val clock = longArrayOf(0)
        lateinit var r: NoteRecorder
        var jumped = false
        val mic = FakeMic(clock, listOf(16_000)) {
            if (!jumped) { jumped = true; clock[0] = NoteRecorder.MAX_NOTE_MS } else r.stop()
        }
        val parts = mutableListOf<UUID>()
        r = NoteRecorder(lazyOf(notes), mic, { clock[0] }, { Long.MAX_VALUE }, retryMs = 0, onPart = { parts += it })
        val first = notes.begin("provider", null)
        val outcome = runBlocking { r.record(first) }
        assertEquals(NoteRecorder.Outcome.stopped, outcome)
        assertEquals(1, parts.size)
        val second = parts.single()
        assertEquals("S4: part 2 links to part 1", first, notes.load(second).continues)
        assertEquals("provider", notes.load(second).route)
        assertEquals("stopped", notes.readCapture(first)!!.state)
        assertEquals(NoteStatus.saved, notes.load(first).status)
        assertEquals(NoteRecorder.MAX_NOTE_MS, notes.load(first).durationMs)
        assertEquals(listOf(NoteChunk(1, 0, 16_000)), notes.readCapture(first)!!.chunks)
        assertEquals("stopped", notes.readCapture(second)!!.state)
        assertEquals(NoteStatus.saved, notes.load(second).status)
        assertEquals("the microphone stays open across parts", 1, mic.opens)
    }

    @Test fun refusesStartUnderFreeSpaceFloor() {
        val floor = NoteAdmission.FREE_FLOOR_BYTES
        assertEquals(200_000_000L, floor)
        fun refusal(free: Long) = NoteAdmission.refusal(ready = true, acknowledged = true, microphone = true, notifications = true, model = true,
            freeBytes = free, dictation = Phase.IDLE, recordingNote = false)
        assertEquals(NoteAdmission.STORAGE, refusal(floor - 1))
        assertNull(refusal(floor))
        // Under the floor mid-recording: seal, stop and save.
        var free = Long.MAX_VALUE
        val clock = longArrayOf(0)
        lateinit var r: NoteRecorder
        val mic = FakeMic(clock, listOf(NoteRecorder.CHUNK_FRAMES * 2 + 16_000)) { r.stop() }
        r = NoteRecorder(lazyOf(notes), mic, { clock[0] }, { free.also { free = floor - 1 } }, retryMs = 0)
        val id = notes.begin("off", null)
        assertEquals(NoteRecorder.Outcome.storageFull, runBlocking { r.record(id) })
        assertEquals(listOf(NoteChunk(1, 0, NoteRecorder.CHUNK_FRAMES), NoteChunk(2, 30_000, NoteRecorder.CHUNK_FRAMES)), notes.readCapture(id)!!.chunks)
        assertEquals("stopped", notes.readCapture(id)!!.state)
        assertEquals(NoteStatus.saved, notes.load(id).status)
    }

    @Test fun lowSpaceWhilePausedStopsAndSaves() {
        val clock = longArrayOf(0)
        lateinit var r: NoteRecorder
        val mic = FakeMic(clock, listOf(16_000) + List(5) { NoteMicrophone.SILENCED }) { r.stop() }
        r = NoteRecorder(lazyOf(notes), mic, { clock[0] }, { NoteAdmission.FREE_FLOOR_BYTES - 1 }, retryMs = 0)
        val id = notes.begin("off", null)
        assertEquals(NoteRecorder.Outcome.storageFull, runBlocking { r.record(id) })
        assertEquals("stopped at the first paused pass, not when the microphone ran out", 4, mic.steps.size)
        val capture = notes.readCapture(id)!!
        assertEquals("stopped", capture.state)
        assertEquals(listOf(NoteChunk(1, 0, 16_000)), capture.chunks)
        assertEquals(listOf(NoteGap(1_000, 2_000)), capture.gaps)
        assertEquals(NoteStatus.saved, notes.load(id).status)
    }

    @Test fun lowSpaceWhileRetryingTheMicrophoneStopsAndSaves() {
        val clock = longArrayOf(0)
        lateinit var r: NoteRecorder
        val mic = FakeMic(clock, listOf(16_000, NoteMicrophone.FAILED)) { r.stop() }
        var opens = 0
        // Opens once, then never again; a retry loop would stop itself after a few tries so a broken guard fails instead of hanging.
        val retrying = object : NoteMicrophone by mic { override fun open(): Boolean { if (++opens > 3) r.stop(); return opens == 1 } }
        r = NoteRecorder(lazyOf(notes), retrying, { clock[0] }, { NoteAdmission.FREE_FLOOR_BYTES - 1 }, retryMs = 0)
        val id = notes.begin("off", null)
        assertEquals(NoteRecorder.Outcome.storageFull, runBlocking { r.record(id) })
        assertEquals("the closed microphone is not retried under the floor", 1, opens)
        assertEquals(NoteStatus.saved, notes.load(id).status)
        assertEquals("stopped", notes.readCapture(id)!!.state)
    }

    @Test fun lowSpaceAtFourHoursStartsNoLinkedPart() {
        val clock = longArrayOf(0)
        lateinit var r: NoteRecorder
        val mic = FakeMic(clock, listOf(16_000)) { if (clock[0] < NoteRecorder.MAX_NOTE_MS) clock[0] = NoteRecorder.MAX_NOTE_MS else r.stop() }
        val parts = mutableListOf<UUID>()
        r = NoteRecorder(lazyOf(notes), mic, { clock[0] }, { NoteAdmission.FREE_FLOOR_BYTES - 1 }, retryMs = 0, onPart = { parts += it })
        val first = notes.begin("off", null)
        assertEquals(NoteRecorder.Outcome.storageFull, runBlocking { r.record(first) })
        assertTrue(parts.isEmpty())
        assertEquals(1, notes.list().notes.size)
        assertEquals(NoteStatus.saved, notes.load(first).status)
        assertEquals(listOf(NoteChunk(1, 0, 16_000)), notes.readCapture(first)!!.chunks)
    }

    @Test fun dictationAndMicrophoneTestRefusedWhileNoteRecordsAndReverse() {
        val note = Job()
        try {
            assertTrue(MicrophoneOwner.acquire(note))
            assertFalse("dictation, the microphone test and templates all take this owner", MicrophoneOwner.acquire(Job()))
            assertEquals("S3", "Dictation is off while a note is recording.", ParlaService.DICTATION_OFF_FOR_NOTE)
        } finally { note.complete() }
        val dictation = Job()
        try {
            assertTrue(MicrophoneOwner.acquire(dictation))
            assertFalse("a note cannot take a held microphone", MicrophoneOwner.acquire(Job()))
        } finally { dictation.complete() }
        fun refusal(phase: Phase, recordingNote: Boolean = false) = NoteAdmission.refusal(ready = true, acknowledged = true, microphone = true,
            notifications = true, model = true, freeBytes = Long.MAX_VALUE, dictation = phase, recordingNote = recordingNote)
        assertEquals(NoteAdmission.DICTATING, refusal(Phase.RECORDING))
        assertEquals(NoteAdmission.DICTATING, refusal(Phase.PROCESSING))
        assertNull(refusal(Phase.IDLE)); assertNull(refusal(Phase.ERROR))
        assertEquals(NoteAdmission.ALREADY, refusal(Phase.IDLE, recordingNote = true))
    }

    @Test fun everyNoteStartPassesAdmission() {
        // The service is not exported: command and recordNote are its only start paths, and command sends a note start to recordNote.
        assertEquals(Launch.NOTE, ParlaService.launch(ParlaService.RECORD_NOTE) { true })
        assertEquals(Launch.NOTE, ParlaService.launch(ParlaService.RECORD_NOTE) { false })
        assertEquals(Launch.SERVICE, ParlaService.launch(ParlaService.STOP_NOTE) { false })
        assertEquals(Launch.FOREGROUND, ParlaService.launch(ParlaService.SHOW) { true })
        assertEquals(Launch.SETUP, ParlaService.launch(ParlaService.TOGGLE) { false })
        assertEquals(Launch.SERVICE, ParlaService.launch(ParlaService.HIDE) { false })
        // The gate itself: S1 notice, notification permission and free space each refuse.
        fun refusal(ack: Boolean = true, notify: Boolean = true, free: Long = Long.MAX_VALUE) =
            NoteAdmission.refusal(true, ack, true, notify, true, free, Phase.IDLE, false)
        assertEquals("Confirm the recording notice first.", refusal(ack = false))
        assertEquals("Allow notifications so parla can show that a note is recording.", refusal(notify = false))
        assertEquals(NoteAdmission.STORAGE, refusal(free = NoteAdmission.FREE_FLOOR_BYTES - 1))
    }

    @Test fun decliningAccessibilityStopsANoteWithoutTheBubble() {
        assertTrue(ParlaService.hideOnDecline(armed = false, note = NoteState(recording = true)))
        assertTrue(ParlaService.hideOnDecline(armed = true, note = NoteState()))
        assertFalse("nothing runs: no service is started just to stop it", ParlaService.hideOnDecline(armed = false, note = NoteState()))
        assertFalse(ParlaService.needsAccessibilityConsent(ParlaService.HIDE))
    }

    @Test fun noteCommandsAdmittedWithoutAccessibilityConsentOrOverlay() {
        assertFalse(ParlaService.needsAccessibilityConsent(ParlaService.RECORD_NOTE))
        assertFalse(ParlaService.needsAccessibilityConsent(ParlaService.STOP_NOTE))
        assertTrue(ParlaService.needsAccessibilityConsent(ParlaService.SHOW))
        assertTrue(ParlaService.needsAccessibilityConsent(ParlaService.TOGGLE))
        assertTrue(ParlaService.needsAccessibilityConsent(ParlaService.STOP))
        assertFalse(ParlaService.needsAccessibilityConsent(ParlaService.HIDE))
        // Admission has no consent or overlay input; each of its own requirements is checked.
        fun refusal(ready: Boolean = true, ack: Boolean = true, mic: Boolean = true, notify: Boolean = true, model: Boolean = true) =
            NoteAdmission.refusal(ready, ack, mic, notify, model, Long.MAX_VALUE, Phase.IDLE, false)
        assertNull(refusal())
        listOf(refusal(ready = false), refusal(ack = false), refusal(mic = false), refusal(notify = false), refusal(model = false)).forEach { assertNotNull(it) }
    }

    @Test fun dictationSilencingStillLatchesAndFails() {
        val watch = SilenceWatch(sessionId = 3)
        watch.observe(3, clientSilenced = true)
        watch.observe(3, clientSilenced = false)
        assertTrue(runCatching { watch.check() }.exceptionOrNull() is MicrophoneSilencedException)
        assertEquals(600, WavRecorder.MAX_SECONDS)
    }

    @Test fun manifestPublishFailureStopsAndKeepsEarlierChunks() {
        var calls = 0
        val failure = runCatching {
            run(listOf(NoteRecorder.CHUNK_FRAMES * 3), publish = { id, capture ->
                if (++calls >= 2) throw java.io.IOException("disk") // chunk 1 is published, chunk 2's manifest fails
                notes.writeCapture(id, capture)
            })
        }.exceptionOrNull()
        assertEquals(NoteRecorder.WRITE_FAILED, failure?.message)
        val id = notes.list().notes.single().id
        assertEquals(listOf(NoteChunk(1, 0, NoteRecorder.CHUNK_FRAMES)), notes.readCapture(id)!!.chunks)
        assertEquals(NoteRecorder.CHUNK_FRAMES, samples(id, 1).size)
        assertEquals("recording stopped; recovery finalises the note", "recording", notes.readCapture(id)!!.state)
        NoteStore(File(temporary.root, "notes")).recover()
        assertEquals("interrupted", notes.readCapture(id)!!.state)
    }

    @Test fun microphoneUnavailableAtStartRemovesTheNote() {
        val clock = longArrayOf(0)
        val mic = FakeMic(clock, emptyList()) {}.apply { refuseOpen = true }
        val id = notes.begin("off", null)
        assertTrue(runCatching { runBlocking { recorder(mic, clock).record(id) } }.isFailure)
        assertTrue(notes.list().notes.isEmpty())
    }
}
