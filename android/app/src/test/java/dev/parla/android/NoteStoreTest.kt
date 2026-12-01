package dev.parla.android

import java.io.File
import java.util.UUID
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** Lane 01's NoteLibraryTests on Android, plus the shared fixture and S2 audio retention. */
class NoteStoreTest {
    @get:Rule val temporary = TemporaryFolder()
    private fun store(now: Long = 1_000L) = NoteStore(File(temporary.root, "notes"), clock = { now })
    private fun record(created: Long, id: UUID = UUID.randomUUID()) =
        NoteRecord(id = id, created = created, sources = listOf(NoteSource("Microphone", "microphone")), status = NoteStatus.saved, route = "off", audioKept = true)
    /** JSON value equality (key order and Int/Long width ignored); the compile classpath's org.json has no similar(). */
    private fun plain(value: Any?): Any? = when (value) {
        is JSONObject -> value.keys().asSequence().associateWith { plain(value.get(it)) }
        is org.json.JSONArray -> (0 until value.length()).map { plain(value.get(it)) }
        is Number -> java.math.BigDecimal(value.toString())
        else -> value
    }
    private fun failure(block: () -> Unit) = (runCatching(block).exceptionOrNull() as? NoteStoreException)?.failure

    @Test fun createThenListReturnsNewestFirst() {
        val s = store()
        val records = (1..3).map { record(it * 1_000_000L) }
        records.forEach(s::create)
        assertEquals(records.reversed().map { it.id }, s.list().notes.map { it.id })
    }

    @Test fun createTwiceThrowsExists() {
        val s = store(); val r = record(1)
        s.create(r)
        assertEquals(NoteStoreFailure.exists, failure { s.create(r) })
    }

    @Test fun updatePersistsAndKeepsIdentity() {
        val r = record(5)
        store().create(r)
        store().update(r.id) { it.copy(title = "Planning", created = 99, id = UUID.randomUUID(), schema = 7) }
        val loaded = store().load(r.id)
        assertEquals("Planning", loaded.title)
        assertEquals(r.id, loaded.id); assertEquals(5L, loaded.created); assertEquals(1, loaded.schema)
    }

    @Test fun oversizedTranscriptIsRefusedAndOldFileKept() {
        val s = store(); val r = record(1); s.create(r)
        s.writeTranscript(r.id, ByteArray(10) { 'a'.code.toByte() })
        assertEquals(NoteStoreFailure.tooLarge, failure { s.writeTranscript(r.id, ByteArray(NoteStore.TRANSCRIPT_BYTES + 1)) })
        assertEquals(10, s.readTranscript(r.id)!!.size)
    }

    @Test fun unreadableFolderIsCountedNotThrown() {
        val s = store(); val good = record(1); s.create(good)
        val bad = File(temporary.root, "notes/${UUID.randomUUID().toString().uppercase()}").apply { mkdirs() }
        File(bad, "note.json").writeText("{ not json")
        File(temporary.root, "notes/not-a-uuid").mkdirs()
        val listed = s.list()
        assertEquals(listOf(good.id), listed.notes.map { it.id })
        assertEquals(2, listed.unreadable)
    }

    @Test fun writeNotesKeepsPreviousOnlyWhenAskedAndRestoreSwaps() {
        val s = store(); val r = record(1); s.create(r)
        assertFalse(s.restorePreviousNotes(r.id))
        s.writeNotes(r.id, "a".toByteArray(), keepPrevious = false)
        s.writeNotes(r.id, "b".toByteArray(), keepPrevious = false)
        assertFalse("no previous unless asked", s.restorePreviousNotes(r.id))
        s.writeNotes(r.id, "c".toByteArray(), keepPrevious = true)
        assertEquals("c", String(s.readNotes(r.id)!!))
        assertTrue(s.restorePreviousNotes(r.id))
        assertEquals("b", String(s.readNotes(r.id)!!))
        assertTrue(s.restorePreviousNotes(r.id))
        assertEquals("c", String(s.readNotes(r.id)!!))
    }

    @Test fun interruptedKindSwitchSettlesOnRead() {
        val s = store(); val r = record(1); s.create(r)
        s.writeNotes(r.id, "old".toByteArray(), keepPrevious = false)
        val folder = File(temporary.root, "notes/${r.id.toString().uppercase()}")
        // Killed after notes.json became notes.previous.json and before notes.next.json was promoted.
        File(folder, "notes.json").renameTo(File(folder, "notes.previous.json"))
        File(folder, "notes.next.json").writeText("new")
        assertEquals("new", String(s.readNotes(r.id)!!))
        // Killed before the commit: the staged file is dropped and the current one stays.
        File(folder, "notes.next.json").writeText("never committed")
        assertEquals("new", String(s.readNotes(r.id)!!))
        assertFalse(File(folder, "notes.next.json").exists())
    }

    @Test fun jsonMatchesSwiftFixture() {
        val fixture = JSONObject(File("../../fixtures/notes-v1.json").readText()).getJSONObject("record")
        val record = NoteRecord.decode(fixture.toString())
        assertEquals(NoteStatus.failed, record.status)
        assertEquals(UUID.fromString("1B4E28BA-2FA1-41D2-883F-0016D3CCA427"), record.continues)
        assertEquals(plain(fixture), plain(JSONObject(record.encode())))
        // Swift omits nil optionals; Kotlin reads that shape and writes it back the same way.
        val minimal = JSONObject(record(1).encode())
        assertFalse(minimal.has("kindChosen") || minimal.has("continues") || minimal.has("audioExpires"))
        assertEquals(record(1).copy(id = UUID.fromString(minimal.getString("id"))), NoteRecord.decode(minimal.toString()))
    }

    @Test fun removeDeletesFolder() {
        val s = store(); val r = record(1); s.create(r)
        s.writeChunk(r.id, 1, ShortArray(1600) { 500 }, 1600)
        s.writeNotes(r.id, "n".toByteArray(), keepPrevious = false)
        s.remove(r.id)
        assertFalse(File(temporary.root, "notes/${r.id.toString().uppercase()}").exists())
        assertTrue(s.list().notes.isEmpty())
    }

    @Test fun removeMissingThrowsMissing() {
        assertEquals(NoteStoreFailure.missing, failure { store().remove(UUID.randomUUID()) })
        assertEquals(NoteStoreFailure.missing, failure { store().load(UUID.randomUUID()) })
    }

    @Test fun audioIsKeptByDefaultAndKeepOffExpiresItAfterSevenDays() {
        val day = 86_400_000L
        val created = 10 * day
        val s = store(now = created)
        val id = s.begin(route = "off", continues = null)
        // The first chunk's manifest entry lands before its WAV, so audio/ must already exist (and be synced) at begin.
        assertTrue("audio/ exists before the first manifest entry", File(File(temporary.root, "notes/${id.toString().uppercase()}"), "audio").isDirectory)
        assertTrue(s.readCapture(id)!!.chunks.isEmpty())
        val begun = s.load(id)
        assertTrue("S2: Keep audio is on by default", begun.audioKept)
        assertNull(begun.audioExpires)
        assertEquals(NoteStatus.recording, begun.status)
        s.writeChunk(id, 1, ShortArray(1600) { 500 }, 1600)
        s.update(id) { it.copy(status = NoteStatus.ready) } // a note being processed never expires (lane 14)
        s.writeTranscript(id, "words".toByteArray())
        store(now = created + 30 * day).list() // kept audio never expires
        assertTrue(store().audioChunks(id).isNotEmpty())
        s.setKeepAudio(id, false)
        assertEquals((created + 7 * day) * 1_000_000, s.load(id).audioExpires)
        store(now = created + 7 * day - 1).list()
        assertTrue(store().audioChunks(id).isNotEmpty())
        store(now = created + 7 * day).list()
        assertTrue("audio expired", store().audioChunks(id).isEmpty())
        assertEquals("words stay", "words", String(store().readTranscript(id)!!))
        assertNull(store().load(id).audioExpires)
    }

    @Test fun audioPastItsDateGoesWhenTheLastHoldIsReleased() {
        val s = store(now = 10 * 86_400_000L)
        val id = s.begin(route = "off", continues = null)
        s.writeChunk(id, 1, ShortArray(1600) { 500 }, 1600)
        s.update(id) { it.copy(status = NoteStatus.ready, audioKept = false, audioExpires = 1) } // Keep off, date passed
        s.hold(id, true); s.hold(id, true)
        s.list()
        assertEquals("held: kept", listOf("00001.wav"), s.audioChunks(id))
        s.hold(id, false)
        assertEquals("one holder is left", listOf("00001.wav"), s.audioChunks(id))
        s.hold(id, false)
        assertEquals("gone at the last release, before any listing", emptyList<String>(), s.audioChunks(id))
        assertNull(s.load(id).audioExpires)
    }

    @Test fun notesSettingsDefaultOffAndRoundTrip() {
        assertEquals("off", Settings().notesRoute)
        assertNull(Settings().notesAcknowledgedAt)
        val saved = LocalData(Settings(notesRoute = "provider", notesAcknowledgedAt = 1_764_403_200_000L))
        val back = LocalDataCodec.decode(LocalDataCodec.encode(saved)).settings
        assertEquals("provider", back.notesRoute); assertEquals(1_764_403_200_000L, back.notesAcknowledgedAt)
        val old = JSONObject(LocalDataCodec.encode(LocalData())).also { it.getJSONObject("settings").remove("notesRoute") }
        assertEquals("off", LocalDataCodec.decode(old.toString()).settings.notesRoute)
        val bad = JSONObject(LocalDataCodec.encode(LocalData())).also { it.getJSONObject("settings").put("notesRoute", "onDevice") }
        assertTrue("Android has no on-device route", runCatching { LocalDataCodec.decode(bad.toString()) }.isFailure)
    }
}
