package dev.parla.android

import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.time.ZoneOffset
import java.time.ZonedDateTime
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** Lane 14: what the notes screens show, as state mapping (no device). */
class NotesScreensTest {
    @get:Rule val temporary = TemporaryFolder()
    private val utc = ZoneOffset.UTC
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    @After fun cancel() = scope.cancel()

    /** Saturday 28 Nov 2026, in UTC. */
    private fun ns(day: Int, hour: Int, minute: Int, month: Int = 11, year: Int = 2026) =
        ZonedDateTime.of(year, month, day, hour, minute, 0, 0, utc).toInstant().toEpochMilli() * 1_000_000
    private val now = ns(28, 16, 0) / 1_000_000
    private fun note(created: Long, title: String = "", status: NoteStatus = NoteStatus.ready, durationMs: Long = 60_000, continues: UUID? = null,
                     failure: String? = null, failedStep: String? = null, audioKept: Boolean = true, audioExpires: Long? = null) =
        NoteRecord(UUID.randomUUID(), created, listOf(NoteSource("Microphone", "microphone")), status, "off", audioKept, title = title, durationMs = durationMs,
            continues = continues, failure = failure, failedStep = failedStep, audioExpires = audioExpires)
    private fun line(id: Int, start: Long, audio: String = "00000.wav", offset: Long = start, text: String = "Line $id") =
        NoteTranscript.Line(id, 0, start, start + 2_000, text, audio, offset)
    private fun transcript(lines: List<NoteTranscript.Line>, gaps: List<NoteTranscript.Gap> = emptyList()) = NoteTranscript(lines, gaps, false, emptyList())
    private fun document(windows: List<NoteDocument.MissingWindow> = emptyList(), route: String = "provider", model: String = "m") =
        NoteDocument("meeting", "T", emptyList(), route, model, 0, 0, windows)

    @Test fun listGroupsByDayNewestFirst() {
        val kitchen = note(ns(28, 11, 20), "Kitchen plan with Ravi")
        val gift = note(ns(28, 9, 2), "Gift idea for Ma", durationMs = 21_000)
        val lecture = note(ns(27, 14, 0), "Distributed systems, week 9", durationMs = 4_320_000)
        val part2 = note(ns(28, 15, 0), status = NoteStatus.recording, continues = lecture.id)
        val dentist = note(ns(23, 17, 30), "Dentist follow-up")
        val older = note(ns(10, 8, 0), "Older")
        val lastYear = note(ns(3, 8, 0, month = 12, year = 2025), "")
        val groups = NotesModel.groups(listOf(part2, kitchen, gift, lecture, dentist, older, lastYear), now, utc)
        assertEquals(listOf("Today", "Yesterday", "Monday", "10 Nov", "3 Dec 2025"), groups.map { it.title })
        assertEquals(listOf("Kitchen plan with Ravi", "Gift idea for Ma"), groups[0].rows.map { it.title })
        assertEquals(listOf("11:20 AM", "9:02 AM"), groups[0].rows.map { it.time })
        assertEquals("21 sec", groups[0].rows[1].length)
        // S4: a later part sits under its first part, wherever it was created, labelled and marked as a part.
        assertEquals(listOf("Distributed systems, week 9", "Part 2"), groups[1].rows.map { it.title })
        assertEquals(listOf(null, 2), groups[1].rows.map { it.part })
        assertEquals("Recording", groups[1].rows[1].status); assertTrue(groups[1].rows[1].recording)
        assertEquals("an untitled note is titled from its date", "Note, 3 Dec, 8:00 AM", groups[4].rows.single().title)
    }

    @Test fun statusTextForEachStatus() {
        val expected = mapOf(NoteStatus.recording to "Recording", NoteStatus.saved to "Waiting", NoteStatus.transcribing to "Transcribing",
            NoteStatus.writing to "Writing notes", NoteStatus.ready to null, NoteStatus.failed to "This note couldn't be finished.")
        expected.forEach { (status, text) -> assertEquals(text, NotesModel.status(note(0, status = status))) }
        assertEquals("Notes couldn't be written.", NotesModel.status(note(0, status = NoteStatus.failed, failure = "Notes couldn't be written.")))
    }

    @Test fun bannerTextForGapInterruptedNoProviderAndIncomplete() {
        val lines = listOf(line(1, 0), line(2, 900_000))
        val ready = note(0)
        fun banners(t: NoteTranscript?, d: NoteDocument?, note: NoteRecord = ready, gone: Boolean = false, route: String = "provider",
                    provider: String? = "Anthropic", lost: Set<Long> = emptySet(), interrupted: Boolean = false) = NotesModel.banners(note, t, d, gone, route, provider, lost, interrupted)
        val gap = NoteTranscript.Gap(0, 842_000, 880_000)
        assertEquals(listOf(NoteBanner("Not captured, 14:02 to 14:40.", "Your microphone stopped and came back.", retry = false)),
            banners(transcript(lines, listOf(gap)), document()))
        assertTrue("a gap whose chunk can be transcribed again offers Retry", banners(transcript(lines, listOf(gap)), document(), lost = setOf(842_000)).single().retry)
        assertEquals(listOf(NoteBanner("Recording stopped when the app was closed.")),
            banners(transcript(lines, listOf(NoteTranscript.Gap(0, 60_000, null))), document(), interrupted = true))
        assertEquals(listOf(NoteBanner("Add an AI provider in Settings to get notes. The transcript is below.")),
            banners(transcript(lines), null, route = "off", provider = null))
        assertEquals(listOf(NoteBanner("Notes are off. Turn on notes in Settings to get a summary.")), banners(transcript(lines), null, route = "off"))
        assertEquals(listOf(NoteBanner("Notes are missing for 12:00 to 18:00.", retry = true)),
            banners(transcript(lines), document(listOf(NoteDocument.MissingWindow(720_000, 1_080_000)))))
        assertEquals(listOf(NoteBanner("Audio is no longer kept. The words are still here.")), banners(transcript(lines), document(), gone = true))
        assertEquals(listOf(NoteBanner("Nothing was heard in this recording.")), banners(transcript(emptyList()), null))
        val failed = note(0, status = NoteStatus.failed, failure = "Notes couldn't be written.", failedStep = "notes")
        assertEquals(listOf(NoteBanner("Notes couldn't be written.", retry = true)), banners(transcript(lines), null, failed))
        assertEquals("nothing until the note is finished", emptyList<NoteBanner>(), banners(transcript(lines), null, note(0, status = NoteStatus.transcribing)))
        // Lane 07's order: gaps, missing coverage, missing notes, audio, notes off.
        val all = banners(transcript(lines, listOf(gap, NoteTranscript.Gap(0, 950_000, null))), document(listOf(NoteDocument.MissingWindow(0, 60_000))), gone = true, interrupted = true)
        assertEquals(listOf("Not captured, 14:02 to 14:40.", "Recording stopped when the app was closed.", "Notes are missing for 0:00 to 1:00.",
            "Audio is no longer kept. The words are still here."), all.map { it.title })
    }

    @Test fun retryRowsFollowLaneSeven() {
        val gap = NoteTranscript.Gap(0, 30_000, 60_000)
        val lines = transcript(listOf(line(1, 0)), listOf(gap))
        val failedNotes = note(0, status = NoteStatus.failed, failedStep = "notes")
        val failedTranscript = note(0, status = NoteStatus.failed, failedStep = "transcript")
        assertEquals(NoteStatus.writing, NotesModel.retryStep(failedNotes, lines, null, emptySet()))
        assertEquals(NoteStatus.saved, NotesModel.retryStep(failedTranscript, lines, null, setOf(30_000)))
        assertNull("no chunk can be transcribed again", NotesModel.retryStep(failedTranscript, lines, null, emptySet()))
        assertEquals(NoteStatus.saved, NotesModel.retryStep(note(0), lines, document(), setOf(30_000)))
        val missing = document(listOf(NoteDocument.MissingWindow(0, 60_000)))
        assertEquals("falls through to writing notes again", NoteStatus.writing, NotesModel.retryStep(note(0), lines, missing, emptySet()))
        assertNull(NotesModel.retryStep(note(0), lines, document(), emptySet()))

        // The store side: a lost chunk whose WAV is still there is transcribed again; one without audio is not offered.
        val store = NoteStore(File(temporary.root, "notes"))
        val id = store.begin("off", null)
        store.writeChunk(id, 1, ShortArray(16_000), 16_000)
        store.writeCapture(id, NoteCapture(NoteCapture.STOPPED, listOf(NoteChunk(0, 0, 16_000), NoteChunk(1, 30_000, 16_000)), emptyList()))
        store.markTranscribed(id, 0, NoteHeard(null, null, lost = true)); store.markTranscribed(id, 1, NoteHeard(null, null, lost = true))
        store.update(id) { it.copy(status = NoteStatus.failed, failedStep = "transcript", failure = NoteProcessor.UNTRANSCRIBED) }
        val lost = NotesModel.lostChunks(store.readCapture(id), store.audioChunks(id))
        assertEquals(setOf(30_000L), lost)
        NotesModel.retry(store, id, NoteStatus.saved)
        val after = store.load(id)
        assertEquals(NoteStatus.saved, after.status); assertNull(after.failure); assertNull(after.failedStep)
        assertEquals(listOf(true, false), store.readCapture(id)!!.chunks.map { it.transcribed })
    }

    @Test fun proofResolvesItemToChunkFileAndOffset() {
        val t = transcript(listOf(line(1, 724_000, "00024.wav", 4_000), line(2, 731_000, "00024.wav", 11_000), line(3, 750_000, "00025.wav", 0)))
        val item = NoteDocument.Item("point", "Granite counter", null, null, listOf(2L, 1L, 3L))
        val proof = NotesModel.proof(item, t, durationMs = 1_000_000)!!
        assertEquals(listOf(1, 2, 3), proof.lines.map { it.id })
        assertEquals("00024.wav", proof.audio)
        assertEquals(4_000L, proof.from); assertEquals(13_000L, proof.to) // playback stays inside the first line's chunk
        assertEquals(0.724, proof.position.start, 1e-9)
        assertNull("a citation that is not in the transcript has no proof", NotesModel.proof(item.copy(lines = listOf(1L, 9L)), t, 1_000_000))
        assertEquals("Granite counter, at 12 minutes 4 seconds, has source", NotesModel.spoken(item, NoteExport.starts(t)))

        // The played span is cut from the chunk's PCM, inside the chunk.
        val samples = ShortArray(32_000) { it.toShort() }
        val wav = ByteBuffer.allocate(44 + samples.size * 2).order(ByteOrder.LITTLE_ENDIAN).put(WavHeader.create(samples.size * 2L)).apply { samples.forEach { putShort(it) } }.array()
        val cut = NotesModel.slice(wav, 500, 1_000)
        assertArrayEquals(WavHeader.create(16_000), cut.copyOf(44))
        assertEquals(8_000.toShort(), ByteBuffer.wrap(cut, 44, 2).order(ByteOrder.LITTLE_ENDIAN).short)
        assertEquals(44 + (32_000 - 16_000) * 2, NotesModel.slice(wav, 1_000, null).size)
        assertEquals("clamped to the chunk", wav.size, NotesModel.slice(wav, 0, 99_000).size)
    }

    @Test fun playbackUnavailableWhileRecording() {
        val ready = note(0)
        assertTrue(NotesModel.canPlay(ready, audioGone = false, recordingAny = false))
        assertFalse(NotesModel.canPlay(ready, audioGone = false, recordingAny = true))
        assertEquals("Available when the current note finishes.", NotesModel.WAIT)
        assertFalse(NotesModel.canPlay(ready, audioGone = true, recordingAny = false))
        assertFalse(NotesModel.canPlay(note(0, status = NoteStatus.transcribing), audioGone = false, recordingAny = false))
        assertTrue(NotesModel.canPlay(note(0, status = NoteStatus.failed), audioGone = false, recordingAny = false))
        // S2: audio goes only with Keep off, after its expiry.
        assertFalse(NotesModel.audioGone(ready, now))
        assertFalse(NotesModel.audioGone(note(0, audioKept = false, audioExpires = (now + 1) * 1_000_000), now))
        assertTrue(NotesModel.audioGone(note(0, audioKept = false, audioExpires = now * 1_000_000), now))
    }

    @Test fun kindSwitchReplacesAndOffersRestore() = runBlocking {
        val store = NoteStore(File(temporary.root, "notes"))
        val id = UUID.randomUUID()
        store.create(NoteRecord(id, 1, listOf(NoteSource("Microphone", "microphone")), NoteStatus.ready, "provider", true, kind = "meeting", title = "Launch"))
        val words = "We agreed to move the launch to Friday if legal approves the copy and the pricing page is ready. ".repeat(3)
        store.writeTranscript(id, transcript(listOf(line(1, 0, text = words))).encode().toByteArray())
        val lecture = """{"kind":"lecture","title":"Launch talk","sections":[{"id":"ideas","items":[{"type":"point","text":"Launch depends on legal","lines":[1]}]}]}"""
        fun processor(reply: String?): NoteProcessor {
            val model: NoteModel = { _, _ -> reply ?: throw ApiFailure("rejected") }
            return NoteProcessor(lazy { store }, scope, recognize = { null }, route = { "provider" }, writer = { Pair(model, "m") })
        }
        val first = NoteDocument("meeting", "Launch", listOf(NoteDocument.Section("decisions", listOf(NoteDocument.Item("point", "Launch moves to Friday", null, null, listOf(1L))))),
            "provider", "m", 0, 0, emptyList())
        store.writeNotes(id, first.encode().toByteArray(), keepPrevious = false)
        fun kind() = NoteDocument.decode(store.readNotes(id)!!.toString(Charsets.UTF_8)).kind

        assertNull(NotesModel.switchKind(id, "lecture", processor(lecture)::regenerate))
        assertEquals("lecture", kind()); assertEquals("lecture", store.load(id).kindChosen)
        assertTrue("Restore previous is offered", store.hasPreviousNotes(id))
        assertTrue(NotesModel.restorePrevious(store, id))
        assertEquals("meeting", kind()); assertEquals("meeting", store.load(id).kind); assertEquals("meeting", store.load(id).kindChosen)
        assertFalse("single use", store.hasPreviousNotes(id))
        assertFalse(NotesModel.restorePrevious(store, id))

        // A failed switch keeps the old notes and the user's choice, so Retry writes the chosen kind; Auto clears it.
        assertEquals(NotesModel.KIND_FAILED, NotesModel.switchKind(id, "journal", processor(null)::regenerate))
        assertEquals("meeting", kind()); assertEquals("journal", store.load(id).kindChosen)
        NotesModel.switchKind(id, null, processor(null)::regenerate)
        assertNull(store.load(id).kindChosen)
    }

    @Test fun openGapSaysInterruptedOnlyAfterCaptureRecovery() {
        val lines = transcript(listOf(line(1, 0)), listOf(NoteTranscript.Gap(0, 60_000, null)))
        fun titles(interrupted: Boolean) = NotesModel.banners(note(0), lines, null, false, "off", null, emptySet(), interrupted).map { it.title }
        assertTrue("recovery marked the capture interrupted", NotesModel.INTERRUPTED in titles(true))
        assertFalse(NotesModel.MISSING in titles(true))
        assertTrue("the line cap's open gap: lane 07's coverage wording", "Part of this recording may be missing." in titles(false))
        assertFalse(NotesModel.INTERRUPTED in titles(false))

        // The flag comes from capture.json's state, read with the note.
        val store = NoteStore(File(temporary.root, "notes"))
        val id = store.begin("off", null)
        assertFalse(NotesModel.load(store, id)!!.interrupted)
        store.writeCapture(id, NoteCapture(NoteCapture.INTERRUPTED, emptyList(), listOf(NoteGap(0, null))))
        assertTrue(NotesModel.load(store, id)!!.interrupted)
    }

    @Test fun failedKindSwitchShowsRetryThatWritesTheSavedChoice() = runBlocking {
        val store = NoteStore(File(temporary.root, "notes"))
        val id = UUID.randomUUID()
        store.create(NoteRecord(id, 1, listOf(NoteSource("Microphone", "microphone")), NoteStatus.ready, "provider", true, kind = "meeting", title = "Launch"))
        val t = transcript(listOf(line(1, 0, text = "We agreed to move the launch to Friday if legal approves the copy. ".repeat(3))))
        store.writeTranscript(id, t.encode().toByteArray())
        val first = NoteDocument("meeting", "Launch", listOf(NoteDocument.Section("decisions", listOf(NoteDocument.Item("point", "Launch moves to Friday", null, null, listOf(1L))))),
            "provider", "m", 0, 0, emptyList())
        store.writeNotes(id, first.encode().toByteArray(), keepPrevious = false)
        fun shown() = NoteDocument.decode(store.readNotes(id)!!.toString(Charsets.UTF_8))
        // The model answers "meeting"; only a switch that passes the saved choice (lecture) as the fixed kind turns it into a lecture.
        var reply: String? = null
        val model: NoteModel = { _, _ -> reply ?: throw ApiFailure("rejected") }
        val p = NoteProcessor(lazy { store }, scope, recognize = { null }, route = { "provider" }, writer = { Pair(model, "m") })

        assertEquals(NotesModel.KIND_FAILED, NotesModel.switchKind(id, "lecture", p::regenerate))
        assertArrayEquals("the old notes stay", first.encode().toByteArray(), store.readNotes(id))
        assertTrue(id in p.kindFailed.value)
        val banner = NotesModel.banners(store.load(id), t, shown(), false, "provider", "Anthropic", emptySet(), kindFailed = id in p.kindFailed.value).first()
        assertEquals(NoteBanner(NotesModel.KIND_FAILED, retry = true), banner)

        reply = """{"kind":"meeting","title":"Launch talk","sections":[{"id":"ideas","items":[{"type":"point","text":"Launch depends on legal","lines":[1]}]}]}"""
        assertNull(NotesModel.retryKind(store, id, p::regenerate))
        assertEquals("Retry wrote the saved choice", "lecture", shown().kind)
        assertEquals("lecture", store.load(id).kindChosen)
        assertFalse("the banner goes once a switch succeeds", id in p.kindFailed.value)
        assertTrue("Restore previous brings back the old notes", store.hasPreviousNotes(id))
    }

    @Test fun keepAudioAndDeleteWaitWhileTheNoteIsProcessed() {
        listOf(NoteStatus.recording, NoteStatus.saved, NoteStatus.transcribing, NoteStatus.writing).forEach {
            assertTrue(it.name, NotesModel.processing(note(0, status = it), regenerating = false))
        }
        assertFalse(NotesModel.processing(note(0), regenerating = false))
        assertFalse(NotesModel.processing(note(0, status = NoteStatus.failed), regenerating = false))
        assertTrue("a kind switch", NotesModel.processing(note(0), regenerating = true))

        // Expired audio is never removed while the note is processed; it goes once that ends.
        val store = NoteStore(File(temporary.root, "notes"), clock = { now })
        val id = store.begin("off", null)
        store.writeChunk(id, 0, ShortArray(16_000), 16_000)
        for (status in listOf(NoteStatus.saved, NoteStatus.transcribing, NoteStatus.writing)) {
            store.update(id) { it.copy(status = status, audioKept = false, audioExpires = 1) }
            store.list()
            assertEquals(status.name, listOf("00000.wav"), store.audioChunks(id))
        }
        store.update(id) { it.copy(status = NoteStatus.ready) }
        store.hold(id, true); store.list()
        assertEquals("held by a kind switch", listOf("00000.wav"), store.audioChunks(id))
        store.hold(id, false); store.list()
        assertEquals(emptyList<String>(), store.audioChunks(id))
        assertNull(store.load(id).audioExpires)
    }

    @Test fun cancelledPlaybackPreparationLeavesNoClip() = runBlocking {
        val directory = temporary.newFolder("audio")
        val wav = WavHeader.create(32_000) + ByteArray(32_000)
        assertNotNull(NotesModel.clip(directory, { wav }, 0, 500)?.also(CaptureAudio::release))
        val reading = CountDownLatch(1); val release = CountDownLatch(1)
        val preparing = launch(Dispatchers.Default) { NotesModel.clip(directory, { reading.countDown(); release.await(); wav }, 0, 500) }
        assertTrue(reading.await(5, TimeUnit.SECONDS))
        preparing.cancel() // cancelled while the IO block runs: the clip is written, then withContext throws as it returns
        release.countDown(); preparing.join()
        assertEquals(emptyList<String>(), directory.list()!!.toList())
    }

    @Test fun detailsMenuCountsDroppedLines() {
        assertNull(NotesModel.dropped(document()))
        assertEquals("1 line left out because they had no source.", NotesModel.dropped(document().copy(dropped = 1)))
        assertEquals("3 lines left out because they had no source.", NotesModel.dropped(document().copy(dropped = 3)))
    }

    @Test fun shareOverCapOffersExport() {
        assertNull(NotesModel.shareRefusal("a".repeat(MAX_HISTORY_SHARE_BYTES)))
        assertEquals("Too long to share. Export instead.", NotesModel.shareRefusal("a".repeat(MAX_HISTORY_SHARE_BYTES + 1)))
        assertEquals("measured in UTF-8 bytes", "Too long to share. Export instead.", NotesModel.shareRefusal("é".repeat(MAX_HISTORY_SHARE_BYTES / 2 + 1)))
    }

    @Test fun settingsRouteDefaultsToOff() {
        assertEquals("off", Settings().notesRoute)
        assertEquals("Off", NotesModel.routeLabel(Settings(), "Anthropic"))
        assertEquals("Anthropic", NotesModel.routeLabel(Settings(notesRoute = "provider"), "Anthropic"))
        assertEquals("no provider to send to", "Off", NotesModel.routeLabel(Settings(notesRoute = "provider"), null))
    }

    @Test fun factsDescribeOnlyTheShownNotes() {
        val today = note(ns(28, 11, 20), durationMs = 1_620_000)
        assertEquals(listOf("Today, 11:20 AM", "27 min", "Transcript only"), NotesModel.facts(today, null, now, utc))
        assertEquals("Notes written by your AI provider", NotesModel.facts(today, document(), now, utc).last())
        assertEquals("10 Nov 2026, 8:00 AM", NotesModel.facts(note(ns(10, 8, 0)), null, now, utc).first())
        assertEquals(listOf("Notes written by your AI provider", "Model: claude-haiku-4-5"), NotesModel.writtenBy(document(model = "claude-haiku-4-5")))
        assertEquals(listOf("Notes written by your AI provider"), NotesModel.writtenBy(document(model = "server default")))
        assertEquals(emptyList<String>(), NotesModel.writtenBy(null))
    }

    @Test fun recordingScreenShowsTheLastTwoLinesHeard() {
        val capture = NoteCapture(NoteCapture.RECORDING, listOf(
            NoteChunk(0, 0, 1, true, NoteHeard(null, listOf(Cue(" so the counter comes out first,", 0, 100), Cue("then the plumbing.", 100, 200)))),
            NoteChunk(1, 30_000, 1, true, NoteHeard(null, null)),
            NoteChunk(2, 60_000, 1, true, NoteHeard("Granite hi rakhte hain.", null)),
            NoteChunk(3, 90_000, 1)), emptyList())
        assertEquals(listOf("then the plumbing.", "Granite hi rakhte hain."), NotesModel.lastHeard(capture))
        assertEquals(emptyList<String>(), NotesModel.lastHeard(null))
    }
}
