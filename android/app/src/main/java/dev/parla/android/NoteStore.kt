package dev.parla.android

import android.content.Context
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.attribute.PosixFilePermissions
import java.util.Locale
import java.util.UUID
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import org.json.JSONArray
import org.json.JSONObject

internal enum class NoteStatus { recording, saved, transcribing, writing, ready, failed }
internal data class NoteSource(val label: String, val kind: String)

/** One note's `note.json`: the Kotlin twin of Swift `NoteRecord` (`fixtures/notes-v1.json`). `created` and `audioExpires` are wall-clock nanoseconds. */
internal data class NoteRecord(
    val id: UUID, val created: Long, val sources: List<NoteSource>, val status: NoteStatus, val route: String, val audioKept: Boolean,
    val title: String = "", val titleEdited: Boolean = false, val durationMs: Long = 0, val kind: String = "", val kindChosen: String? = null,
    val failure: String? = null, val failedStep: String? = null, val continues: UUID? = null, val checked: List<String> = emptyList(),
    val audioExpires: Long? = null, val legacyRecording: Boolean = false, val schema: Int = 1,
) {
    // Swift's Codable omits nil optionals and writes UUIDs in upper case; both are matched so one fixture tests both platforms.
    fun encode(): String = JSONObject().put("id", id.text()).put("created", created).put("title", title).put("titleEdited", titleEdited)
        .put("durationMs", durationMs).put("sources", JSONArray(sources.map { JSONObject().put("label", it.label).put("kind", it.kind) }))
        .put("kind", kind).putOpt("kindChosen", kindChosen).put("status", status.name).putOpt("failure", failure).putOpt("failedStep", failedStep)
        .put("route", route).putOpt("continues", continues?.text()).put("checked", JSONArray(checked)).put("audioKept", audioKept)
        .putOpt("audioExpires", audioExpires).put("legacyRecording", legacyRecording).put("schema", schema).toString()
    companion object {
        fun decode(json: String): NoteRecord {
            val o = JSONObject(json)
            fun optional(key: String) = if (o.isNull(key)) null else o.getString(key)
            val sources = o.getJSONArray("sources").let { a -> (0 until a.length()).map { a.getJSONObject(it).let { s -> NoteSource(s.getString("label"), s.getString("kind")) } } }
            val checked = o.getJSONArray("checked").let { a -> (0 until a.length()).map { a.getString(it) } }
            return NoteRecord(UUID.fromString(o.getString("id")), o.getLong("created"), sources, NoteStatus.valueOf(o.getString("status")), o.getString("route"),
                o.getBoolean("audioKept"), o.getString("title"), o.getBoolean("titleEdited"), o.getLong("durationMs"), o.getString("kind"), optional("kindChosen"),
                optional("failure"), optional("failedStep"), optional("continues")?.let(UUID::fromString), checked,
                if (o.isNull("audioExpires")) null else o.getLong("audioExpires"), o.getBoolean("legacyRecording"), o.getInt("schema"))
        }
    }
}

/**
 * One chunk's recognition, kept beside its `transcribed` flag (iOS `NoteCapture.Heard`). [cues] are 10 ms ticks from the chunk's first
 * sample; text alone becomes one line. No text and no cues is silence; [lost] is a failure the transcript shows as a gap.
 */
internal data class NoteHeard(val text: String?, val cues: List<Cue>?, val lost: Boolean = false)
/** `audio/NNNNN.wav`: 16 kHz mono PCM16, sealed every 30 seconds or when capture pauses. Times are ms from the recording start. */
internal data class NoteChunk(val index: Int, val startMs: Long, val frames: Int, val transcribed: Boolean = false, val heard: NoteHeard? = null) {
    val file get() = String.format(Locale.ROOT, "%05d.wav", index)
    val endMs get() = startMs + frames * 1000L / WavRecorder.SAMPLE_RATE
}
/** Audio not captured; [endMs] is null when it never ended (the process died). */
internal data class NoteGap(val startMs: Long, val endMs: Long?)
/** `capture.json` (lane 10's shape): [state] is recording, stopped or interrupted. */
internal data class NoteCapture(val state: String, val chunks: List<NoteChunk>, val gaps: List<NoteGap>) {
    fun encode(): String = JSONObject().put("state", state)
        .put("chunks", JSONArray(chunks.map { JSONObject().put("index", it.index).put("startMs", it.startMs).put("frames", it.frames).put("transcribed", it.transcribed)
            .putOpt("heard", it.heard?.let { h -> JSONObject().putOpt("text", h.text).put("lost", h.lost)
                .putOpt("cues", h.cues?.let { cues -> JSONArray(cues.map { c -> JSONObject().put("start", c.start).put("end", c.end).put("text", c.text) }) }) }) }))
        .put("gaps", JSONArray(gaps.map { JSONObject().put("startMs", it.startMs).putOpt("endMs", it.endMs) })).toString()
    companion object {
        const val RECORDING = "recording"; const val STOPPED = "stopped"; const val INTERRUPTED = "interrupted"
        fun decode(json: String): NoteCapture {
            val o = JSONObject(json)
            val chunks = o.getJSONArray("chunks").let { a -> (0 until a.length()).map { a.getJSONObject(it).let { c -> NoteChunk(c.getInt("index"), c.getLong("startMs"), c.getInt("frames"), c.getBoolean("transcribed"), heard(c.optJSONObject("heard"))) } } }
            val gaps = o.getJSONArray("gaps").let { a -> (0 until a.length()).map { a.getJSONObject(it).let { g -> NoteGap(g.getLong("startMs"), if (g.isNull("endMs")) null else g.getLong("endMs")) } } }
            return NoteCapture(o.getString("state").also { require(it in setOf(RECORDING, STOPPED, INTERRUPTED)) }, chunks, gaps)
        }
        private fun heard(h: JSONObject?) = h?.let {
            NoteHeard(if (it.isNull("text")) null else it.getString("text"),
                it.optJSONArray("cues")?.let { a -> (0 until a.length()).map { i -> a.getJSONObject(i).let { c -> Cue(c.getString("text"), c.getLong("start"), c.getLong("end")) } } },
                it.getBoolean("lost"))
        }
    }
}

internal enum class NoteStoreFailure { missing, tooLarge, unreadable, exists }
internal class NoteStoreException(val failure: NoteStoreFailure) : Exception("Note ${failure.name}.")
internal data class NoteList(val notes: List<NoteRecord>, val unreadable: Int)

private fun UUID.text() = toString().uppercase(Locale.ROOT)

/**
 * Lane 01's NoteLibrary on Android: `notes/<ID>/` holds note.json, capture.json, audio/, transcript.json and notes.json.
 * One lock for every operation; one process owns the store.
 */
internal class NoteStore(private val root: File, private val clock: () -> Long = System::currentTimeMillis) {
    private val notes by lazy { PrivateFiles(root) }
    private val changed = MutableStateFlow(0)
    /** Counts writes, so the notes screens read again when a note changes (lane 14). */
    val changes = changed.asStateFlow()

    @Synchronized fun create(record: NoteRecord) {
        val folder = notes.file(record.id.text())
        if (notes.exists(folder)) throw NoteStoreException(NoteStoreFailure.exists)
        Files.createDirectory(folder.toPath(), PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rwx------")))
        try { save(record) } catch (t: Throwable) { runCatching { remove(record.id) }; throw t }
    }

    /** A new recording note. S2: its audio is kept until the user deletes it or turns Keep audio off. */
    @Synchronized fun begin(route: String, continues: UUID?): UUID {
        val record = NoteRecord(UUID.randomUUID(), clock() * 1_000_000, listOf(NoteSource("Microphone", "microphone")), NoteStatus.recording, route,
            audioKept = true, continues = continues)
        create(record)
        // audio/ is durable in the note folder before capture.json can list a chunk; the recorder writes the manifest before each WAV.
        existing(record.id).directory(AUDIO)
        writeCapture(record.id, NoteCapture(NoteCapture.RECORDING, emptyList(), emptyList()))
        return record.id
    }

    // ponytail: a directory scan is fine to about a thousand notes; add an index when listing is measurably slow.
    /** Newest first. Expired audio of notes with Keep audio off is removed here, as RecordingStore prunes on listing. */
    @Synchronized fun list(): NoteList {
        val found = mutableListOf<NoteRecord>(); var unreadable = 0
        for (name in notes.names(MAX_ENTRIES)) {
            if (name.startsWith(".")) continue
            val id = runCatching { UUID.fromString(name) }.getOrNull()?.takeIf { it.text() == name }
            val record = id?.let { runCatching { load(it) }.getOrNull() }
            if (record == null) unreadable++ else found += expire(record)
        }
        return NoteList(found.sortedWith(compareByDescending<NoteRecord> { it.created }.thenByDescending { it.id.text() }), unreadable)
    }

    @Synchronized fun load(id: UUID): NoteRecord {
        val bytes = read(existing(id), "note.json", RECORD_BYTES) ?: throw NoteStoreException(NoteStoreFailure.missing)
        return runCatching { NoteRecord.decode(bytes.toString(Charsets.UTF_8)) }.getOrNull()?.takeIf { it.id == id } ?: throw NoteStoreException(NoteStoreFailure.unreadable)
    }

    /** `id`, `created` and `schema` never change. */
    @Synchronized fun update(id: UUID, change: (NoteRecord) -> NoteRecord): NoteRecord {
        val old = load(id)
        return change(old).copy(id = old.id, created = old.created, schema = old.schema).also(::save)
    }

    /** S2: Keep off lets the audio go 7 days after the recording; the words stay. */
    @Synchronized fun setKeepAudio(id: UUID, keep: Boolean) = update(id) {
        it.copy(audioKept = keep, audioExpires = if (keep) null else it.created + AUDIO_RETENTION_MS * 1_000_000)
    }

    @Synchronized fun readTranscript(id: UUID): ByteArray? = read(existing(id), "transcript.json", TRANSCRIPT_BYTES)
    @Synchronized fun writeTranscript(id: UUID, data: ByteArray) = write(existing(id), "transcript.json", data, TRANSCRIPT_BYTES)
    @Synchronized fun readCapture(id: UUID): NoteCapture? = read(existing(id), "capture.json", CAPTURE_BYTES)?.let { NoteCapture.decode(it.toString(Charsets.UTF_8)) }
    /** The recorder publishes chunks from memory; a chunk already marked on disk (same index, start and length) keeps its mark and result. */
    @Synchronized fun writeCapture(id: UUID, capture: NoteCapture) {
        val marked = runCatching { readCapture(id) }.getOrNull()?.chunks.orEmpty().filter { it.transcribed }.associateBy { it.index }
        val kept = capture.chunks.map { c -> marked[c.index]?.takeIf { it.startMs == c.startMs && it.frames == c.frames }?.let { c.copy(transcribed = true, heard = it.heard) } ?: c }
        write(existing(id), "capture.json", capture.copy(chunks = kept).encode().toByteArray(), CAPTURE_BYTES)
    }
    /** Lane 13: one chunk's result, read, changed and written under the store lock so it never drops a chunk the recorder just listed. False when the chunk is not listed. */
    @Synchronized fun markTranscribed(id: UUID, index: Int, heard: NoteHeard): Boolean {
        val capture = readCapture(id) ?: return false
        if (capture.chunks.none { it.index == index }) return false
        val marked = capture.copy(chunks = capture.chunks.map { if (it.index == index) it.copy(transcribed = true, heard = heard) else it })
        write(existing(id), "capture.json", marked.encode().toByteArray(), CAPTURE_BYTES)
        return true
    }
    /** A sealed chunk's WAV bytes; null when it is not on disk (not written yet, or its audio expired). */
    @Synchronized fun readChunk(id: UUID, chunk: NoteChunk): ByteArray? = audio(id)?.let { read(it, chunk.file, 44 + CHUNK_BYTES.toInt()) }

    @Synchronized fun readNotes(id: UUID): ByteArray? = existing(id).let { settle(it); read(it, NOTES, NOTES_BYTES) }

    /**
     * [keepPrevious] is true only on a kind switch. Stage notes.next.json, move notes.json to notes.previous.json, promote next.
     * A crash leaves next beside current (never committed: dropped) or next without current (committed: promoted); see [settle].
     */
    @Synchronized fun writeNotes(id: UUID, data: ByteArray, keepPrevious: Boolean) {
        if (data.size > NOTES_BYTES) throw NoteStoreException(NoteStoreFailure.tooLarge)
        val files = existing(id); settle(files)
        val current = files.file(NOTES)
        if (!keepPrevious || !files.exists(current)) return files.atomic(current, data).also { changed.update { it + 1 } }
        files.atomic(files.file(NEXT), data)
        files.publish(current, files.file(PREVIOUS))
        files.publish(files.file(NEXT), current)
        changed.update { it + 1 }
    }

    @Synchronized fun hasPreviousNotes(id: UUID): Boolean = existing(id).let { settle(it); it.exists(it.file(PREVIOUS)) }

    /** "Restore previous", single use: notes.previous.json replaces notes.json in one rename. False when there is none. */
    @Synchronized fun takePreviousNotes(id: UUID): Boolean {
        val files = existing(id); settle(files)
        if (!files.exists(files.file(PREVIOUS))) return false
        files.publish(files.file(PREVIOUS), files.file(NOTES)); changed.update { it + 1 }
        return true
    }

    /** Lane 07's chunk Retry: lost chunks whose audio is still on disk are transcribed again. False when there is none. */
    @Synchronized fun retryLostChunks(id: UUID): Boolean {
        val capture = readCapture(id) ?: return false
        val wavs = audioChunks(id).toSet()
        val retried = capture.chunks.map { if (it.heard?.lost == true && it.file in wavs) it.copy(transcribed = false, heard = null) else it }
        if (retried == capture.chunks) return false
        write(existing(id), "capture.json", capture.copy(chunks = retried).encode().toByteArray(), CAPTURE_BYTES)
        return true
    }

    /** Swaps notes.json and notes.previous.json; false when there is no previous file. */
    @Synchronized fun restorePreviousNotes(id: UUID): Boolean {
        val files = existing(id); settle(files)
        val previous = read(files, PREVIOUS, NOTES_BYTES) ?: return false
        writeNotes(id, previous, keepPrevious = true)
        return true
    }

    @Synchronized fun writeChunk(id: UUID, index: Int, samples: ShortArray, frames: Int) {
        existing(id)
        val bytes = ByteBuffer.allocate(44 + frames * 2).order(ByteOrder.LITTLE_ENDIAN).put(WavHeader.create(frames * 2L))
        for (i in 0 until frames) bytes.putShort(samples[i])
        val audio = PrivateFiles(audioFolder(id))
        audio.atomic(audio.file(NoteChunk(index, 0, 0).file), bytes.array())
    }

    @Synchronized fun audioChunks(id: UUID): List<String> = audio(id)?.names(MAX_ENTRIES)?.filter { it.endsWith(".wav") }?.sorted().orEmpty()

    /** Deletes the whole note folder. Unknown entries are never swept: they make this throw and the folder stays. */
    @Synchronized fun remove(id: UUID) {
        val files = existing(id)
        removeAudio(id)
        files.names(MAX_ENTRIES).forEach { files.remove(files.file(it)) }
        Files.delete(files.root.toPath())
        changed.update { it + 1 }
    }

    /**
     * First use in a process: notes an earlier process left recording become interrupted, keeping every sealed chunk.
     * A crash can land between any two writes (capture.json then chunk, capture.json then note.json), so each step is
     * repaired on its own: a capture still recording is finalised, and a note still recording beside a finished capture is saved.
     */
    @Synchronized fun recover() {
        for (record in list().notes) runCatching {
            var capture = readCapture(record.id) ?: NoteCapture(NoteCapture.RECORDING, emptyList(), emptyList()).takeIf { record.status == NoteStatus.recording }
                ?: return@runCatching
            if (capture.state == NoteCapture.RECORDING) {
                capture = capture.copy(chunks = sealed(record.id, capture.chunks))
                // The unsealed chunk is lost: say so with a gap that has no end.
                val gaps = if (capture.gaps.lastOrNull()?.let { it.endMs == null } == true) capture.gaps else capture.gaps + NoteGap(capture.end(), null)
                capture = capture.copy(state = NoteCapture.INTERRUPTED, gaps = gaps)
                writeCapture(record.id, capture)
            }
            if (record.status == NoteStatus.recording) update(record.id) { it.copy(status = NoteStatus.saved, durationMs = maxOf(it.durationMs, capture.end())) }
        }
    }

    /** capture.json lists a chunk before its WAV is written: entries whose WAV is missing or not the sealed size are dropped. */
    private fun sealed(id: UUID, chunks: List<NoteChunk>): List<NoteChunk> {
        val audio = audio(id) ?: return emptyList()
        return chunks.filter { chunk -> runCatching { sealedFrames(audio, audio.file(chunk.file)) }.getOrNull() == chunk.frames }
    }

    /** Frames of a chunk the recorder sealed: its header is exactly what [writeChunk] writes for its size, at most 30 seconds. Else null. */
    private fun sealedFrames(audio: PrivateFiles, file: File): Int? {
        val data = audio.attributes(file, 44L + CHUNK_BYTES).size() - 44
        if (data <= 0 || data % 2 != 0L) return null
        val header = audio.channel(file, 44L + CHUNK_BYTES).use { c -> ByteBuffer.allocate(44).also { b -> while (b.hasRemaining() && c.read(b) >= 0) Unit }.array() }
        return if (header.contentEquals(WavHeader.create(data))) (data / 2).toInt() else null
    }

    private fun NoteCapture.end() = maxOf(chunks.lastOrNull()?.endMs ?: 0, gaps.maxOfOrNull { it.endMs ?: it.startMs } ?: 0)

    /** Notes the processor works on now (its worker's note or a kind switch), counted per holder; their audio does not expire meanwhile. */
    private val held = mutableMapOf<UUID, Int>()
    /** The last release runs [list]'s expiry for this note at once, so audio past its date while held goes now, not at the next listing. */
    @Synchronized fun hold(id: UUID, on: Boolean) {
        val n = (held[id] ?: 0) + if (on) 1 else -1
        if (n > 0) held[id] = n else held -= id
        if (!on && n == 0) runCatching { expire(load(id)) }
    }

    /**
     * S2: never while the note records or is held (actively worked on); it expires once that ends. A note only queued expires on
     * its date: the processor later turns its chunks that have no audio into lost gaps and finishes from what was heard.
     */
    private fun expire(record: NoteRecord): NoteRecord {
        val due = record.audioExpires ?: return record
        if (record.audioKept || record.status == NoteStatus.recording || record.id in held || due > clock() * 1_000_000) return record
        return runCatching { removeAudio(record.id); update(record.id) { it.copy(audioExpires = null) } }.getOrDefault(record)
    }

    private fun audioFolder(id: UUID) = File(folder(id), AUDIO)
    private fun audio(id: UUID): PrivateFiles? = audioFolder(id).takeIf { Files.isDirectory(it.toPath(), NOFOLLOW_LINKS) }?.let(::PrivateFiles)
    private fun removeAudio(id: UUID) {
        val audio = audio(id) ?: return
        audio.names(MAX_ENTRIES).forEach { audio.remove(audio.file(it)) }
        Files.delete(audio.root.toPath())
    }
    private fun folder(id: UUID) = notes.file(id.text())
    private fun existing(id: UUID): PrivateFiles {
        val folder = folder(id)
        if (!Files.isDirectory(folder.toPath(), NOFOLLOW_LINKS)) throw NoteStoreException(NoteStoreFailure.missing)
        return PrivateFiles(folder)
    }
    private fun save(record: NoteRecord) = write(existing(record.id), "note.json", record.encode().toByteArray(), RECORD_BYTES)
    private fun settle(files: PrivateFiles) {
        val next = files.file(NEXT)
        if (!files.exists(next)) return
        val current = files.file(NOTES)
        if (files.exists(current)) files.remove(next) else files.publish(next, current)
    }
    /** null when the file does not exist. */
    private fun read(files: PrivateFiles, name: String, cap: Int): ByteArray? {
        val file = files.file(name)
        if (!files.exists(file)) return null
        val size = runCatching { files.attributes(file, Long.MAX_VALUE).size() }.getOrElse { throw NoteStoreException(NoteStoreFailure.unreadable) }
        if (size > cap) throw NoteStoreException(NoteStoreFailure.tooLarge)
        return runCatching { files.read(file, cap) }.getOrElse { throw NoteStoreException(NoteStoreFailure.unreadable) }
    }
    private fun write(files: PrivateFiles, name: String, data: ByteArray, cap: Int) {
        if (data.size > cap) throw NoteStoreException(NoteStoreFailure.tooLarge)
        files.atomic(files.file(name), data)
        changed.update { it + 1 }
    }

    companion object {
        const val RECORD_BYTES = 65_536
        const val TRANSCRIPT_BYTES = 2_097_152
        const val NOTES_BYTES = 524_288
        const val CAPTURE_BYTES = 2_097_152 // each chunk's text and cues live here (four hours is about 0.5 MB)
        const val AUDIO_RETENTION_MS = 7 * 86_400_000L
        private const val MAX_ENTRIES = 10_000
        private const val CHUNK_BYTES = NoteRecorder.CHUNK_FRAMES * 2L
        private const val AUDIO = "audio"
        private const val NOTES = "notes.json"
        private const val NEXT = "notes.next.json"
        private const val PREVIOUS = "notes.previous.json"
        @Volatile private var instance: NoteStore? = null
        /** The first use in a process finalises notes an earlier process left recording. */
        fun get(context: Context): NoteStore = instance ?: synchronized(this) {
            instance ?: NoteStore(File(context.noBackupFilesDir, "notes")).also { runCatching { it.recover() }; instance = it }
        }
    }
}
