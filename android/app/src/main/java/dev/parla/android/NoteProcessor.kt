package dev.parla.android

import android.content.Context
import android.os.PowerManager
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.job
import kotlinx.coroutines.launch

/**
 * Turns a note's sealed chunks into transcript.json and notes.json (lanes 04, 05 and 07 on the phone). Chunks are transcribed one
 * at a time, in order, while the note records and after it stops; each result is kept beside its chunk in capture.json, so a killed
 * process resumes where it stopped. Transcription waits while the phone is hot or saving battery. Notes are written only on the
 * provider route and never while a note records; a note left writing resumes from its saved transcript.
 */
internal class NoteProcessor(
    notes: Lazy<NoteStore>,
    private val scope: CoroutineScope,
    /** One chunk's 16 kHz samples. Null is no speech; a throw is a lost chunk. */
    private val recognize: suspend (FloatArray) -> TimedTranscript?,
    private val route: () -> String,
    /** The provider's model and its name; throws when it can't be used. Reached only on the provider route. */
    private val writer: () -> Pair<NoteModel, String>,
    private val recording: () -> Boolean = { false },
    private val mayTranscribe: () -> Boolean = { true },
    /** After every run, from the worker thread. */
    private val onIdle: () -> Unit = {},
    private val now: () -> Long = { System.currentTimeMillis() * 1_000_000 },
) {
    // Lazy: the service creates this before its first startForeground; the store's first use runs launch recovery on disk.
    private val store by notes
    private val pending = LinkedHashSet<UUID>()
    /**
     * One claim per note, taken under this lock: the run's worker (its [work] job) or a kind switch (its own job). Ordinary work
     * skips a note a switch has, and a switch refuses a note the worker has, so only one of them ever publishes its notes.
     */
    private val claims = mutableMapOf<UUID, Job>()
    private val claimed = MutableStateFlow(emptySet<UUID>())
    private val switching = MutableStateFlow(emptySet<UUID>())
    private val switchFailed = MutableStateFlow(emptySet<UUID>())
    /** Notes whose kind switch is running (at most one per note). */
    val regenerating = switching.asStateFlow()
    /** Notes the processor works on now (the worker's note or a kind switch): their audio is held, and Keep audio and Delete wait. */
    val working = claimed.asStateFlow()
    // ponytail: kept in memory like the Mac's message; a restart drops the banner, not the saved choice.
    /** Notes whose last kind switch failed: they show [NOTES_FAILED]'s banner with a Retry of the saved choice until one succeeds. */
    val kindFailed = switchFailed.asStateFlow()
    private var work: Job? = null
    private var again = false
    private var writing = false
    private var held: UUID? = null // the worker's note in the store's hold set; only the worker changes it

    /** A run or a kind switch is in progress. False while waiting (hot, battery saver, a recording to finish): the service may leave the foreground. */
    val busy: Boolean get() = synchronized(this) { work != null || claims.isNotEmpty() }

    /** Adds [id] to the work and starts a run, or asks the running one to look again. */
    fun kick(id: UUID? = null) {
        val job = synchronized(this) {
            id?.let(pending::add)
            if (work != null) { again = true; return }
            again = false
            scope.launch(Dispatchers.IO, CoroutineStart.LAZY) { run() }.also { work = it }
        }
        job.invokeOnCompletion { finished(job) }
        job.start()
    }

    /** At launch: every stopped note that is not finished, oldest first. */
    fun resume() {
        val waiting = runCatching { store.list().notes }.getOrDefault(emptyList())
            .filter { it.status == NoteStatus.saved || it.status == NoteStatus.transcribing || it.status == NoteStatus.writing }
        synchronized(this) { waiting.asReversed().forEach { pending += it.id } }
        kick()
    }

    /** A new recording cancels a model call in flight. That note stays writing and resumes after the recording. */
    @Synchronized fun cancelWrite() { if (writing) work?.cancel() }

    suspend fun drain() { while (true) (synchronized(this) { work } ?: return).join() }

    /** Deletes a note. Work on it is cancelled first, and its folder goes only once a cancelled native call has really exited. */
    suspend fun remove(id: UUID) {
        val claim = synchronized(this) { pending -= id; claims[id] } // out of the queue first, so no run claims it again
        claim?.cancelAndJoin() // the worker's or a kind switch's model call has returned before the folder goes
        switchFailed.update { it - id }
        NativeTasks.run {} // the serial native executor: an abandoned recognition on this note's audio has returned
        store.remove(id)
        kick()
    }

    /**
     * Lane 06 kind switch (null is Auto), as the Mac's regenerateNote. Needs only the transcript, so it runs while another note
     * records. The choice is saved first, so a failure keeps it for Retry. On success the old notes become notes.previous.json;
     * on failure the notes files are untouched. It runs in the processor's scope, so [remove] can cancel and wait for it.
     * It takes the note's claim before it reads anything: while the worker has the note it refuses with [NotesModel.WAIT].
     */
    suspend fun regenerate(id: UUID, kind: String?) {
        val job = synchronized(this) {
            val holder = claims[id]
            check(holder == null) { if (holder === work) NotesModel.WAIT else REFUSED }
            scope.async(Dispatchers.IO, CoroutineStart.LAZY) {
                val record = store.load(id); val route = route()
                val transcript = runCatching { store.readTranscript(id)?.let { NoteTranscript.decode(it.toString(Charsets.UTF_8)) } }.getOrNull()
                check((record.status == NoteStatus.ready || (record.status == NoteStatus.failed && record.failedStep == "notes")) &&
                    route == PROVIDER && transcript != null && transcript.lines.isNotEmpty()) { REFUSED }
                store.hold(id, true)
                try {
                    store.update(id) { it.copy(kindChosen = kind, route = route) }
                    val document = generate(transcript, kind, route)
                    val encoded = document.encode().toByteArray()
                    val self = currentCoroutineContext().job
                    // The commit boundary: a switch cancelled (a Delete) while it waited for the store lock writes nothing.
                    synchronized(store) { if (self.isActive) { store.writeNotes(id, encoded, keepPrevious = true); store.update(id) { adopt(it, document) } } }
                    currentCoroutineContext().ensureActive()
                    switchFailed.update { it - id }
                } catch (cancelled: CancellationException) { throw cancelled
                } catch (_: Exception) {
                    switchFailed.update { it + id }
                    throw IllegalStateException(NOTES_FAILED) // fixed text: provider replies and keys never reach the UI
                } finally { store.hold(id, false) }
            }.also { claims[id] = it; published() }
        }
        job.invokeOnCompletion {
            val queued = synchronized(this) { if (claims[id] === job) claims -= id; published(); id in pending }
            if (queued) kick() else onIdle() // a Retry the worker skipped runs now; else the service may leave the foreground
        }
        job.start()
        job.await()
    }

    /**
     * Lane 07's Retry, by the Retry table read again from disk. It runs under the processor lock with no claim on the note, so a
     * kind switch or the worker can't take it meanwhile; while one of them has it, nothing changes and the caller shows [NotesModel.WAIT].
     * A note no longer eligible (already queued, nothing to retry) is left alone. No Retry replaces notes.previous.json.
     */
    fun retry(id: UUID): String? {
        synchronized(this) {
            if (id in claims) return NotesModel.WAIT
            // ponytail: disk reads under the processor lock; Retry is a tap, and the store lock is always taken after this one.
            val loaded = NotesModel.load(store, id) ?: return null
            val step = NotesModel.retryStep(loaded.note, loaded.transcript, loaded.document, loaded.lost) ?: return null
            runCatching {
                synchronized(store) { // one step, so expiry never sees the chunks queued but the note idle
                    if (step == NoteStatus.saved) store.retryLostChunks(id)
                    store.update(id) { it.copy(status = step, failure = null, failedStep = null) }
                }
            }.onFailure { return null }
            pending += id
        }
        kick()
        return null
    }

    private suspend fun run() {
        try {
            do {
                synchronized(this) { again = false }
                while (step()) Unit
            } while (synchronized(this) { again })
        } finally { workOn(null) }
    }

    /**
     * Moves the worker's claim, and the store's hold on that note's audio, to [id]; null releases it. False (holding nothing) when
     * [id] is no longer queued or a kind switch has it: the note stays queued, and the switch kicks again when it ends.
     */
    // ponytail: the hold follows the scan, so skipping an earlier blocked note (one still recording) briefly releases the
    // note being worked on; if that note's audio is already past its date, it expires between chunks and the rest become
    // lost gaps. Only overdue audio is affected; keep the hold across skipped entries if retrying old notes matters.
    private fun workOn(id: UUID?): Boolean {
        val taken = synchronized(this) {
            work?.let { claims.values.remove(it) }
            (id != null && id in pending && id !in claims).also { if (it) claims[id!!] = work!!; published() }
        }
        val now = id.takeIf { taken }
        if (held != now) { held?.let { store.hold(it, false) }; now?.let { store.hold(it, true) }; held = now }
        return taken
    }

    private fun published() { claimed.value = claims.keys.toSet(); switching.value = claims.filterValues { it !== work }.keys }

    private fun finished(job: Job) {
        synchronized(this) {
            if (work !== job) return
            work = null; writing = false
        }
        // A kick that arrived after the run's last look starts a new run.
        if (synchronized(this) { again }) kick() else onIdle()
    }

    /** One unit of work on the oldest note that can move. False when nothing can be done now. */
    private suspend fun step(): Boolean {
        for (id in synchronized(this) { pending.toList() }) {
            if (!workOn(id)) continue
            val record = runCatching { store.load(id) }.getOrNull() ?: run { drop(id); return true } // deleted
            when (record.status) {
                NoteStatus.ready, NoteStatus.failed -> { drop(id); return true }
                NoteStatus.writing -> if (writeNotes(id, null)) return true else continue
                else -> Unit
            }
            val capture = runCatching { store.readCapture(id) }.getOrNull()
            val stopped = record.status != NoteStatus.recording && capture?.state != NoteCapture.RECORDING
            if (capture == null) {
                if (!stopped) continue
                fail(id, "transcript", UNTRANSCRIBED); return true
            }
            if (stopped && record.status == NoteStatus.saved) update(id) { it.copy(status = NoteStatus.transcribing) }
            val chunk = capture.chunks.firstOrNull { !it.transcribed }
            if (chunk != null) {
                if (!mayTranscribe()) continue
                return transcribe(id, chunk, stopped) ?: continue
            }
            if (!stopped) continue
            writeTranscript(id, capture)
            return true
        }
        return false
    }

    /** True when the result was kept; false stops the run (capture.json unwritable); null when the chunk's WAV is not written yet. */
    private suspend fun transcribe(id: UUID, chunk: NoteChunk, stopped: Boolean): Boolean? {
        val bytes = runCatching { store.readChunk(id, chunk) }.getOrNull()
        // ponytail: the manifest lists a chunk just before its WAV lands; the next seal or the stop kicks again.
        if (bytes == null && !stopped) return null
        val heard = try {
            val samples = WavInput.parse(checkNotNull(bytes), admitSpeech = false)
            recognize(samples)?.let { NoteHeard(it.text, it.cues) } ?: NoteHeard(null, null)
        } catch (cancelled: CancellationException) { throw cancelled
        } catch (_: Exception) { NoteHeard(null, null, lost = true) }
        currentCoroutineContext().ensureActive()
        return runCatching { store.markTranscribed(id, chunk.index, heard) }.getOrDefault(false)
    }

    /** Lane 04's builder with the phone's measured times (not approximate) and the capture's gaps, then the notes. */
    private suspend fun writeTranscript(id: UUID, capture: NoteCapture) {
        val chunks = capture.chunks.map { c ->
            NoteTranscript.Chunk(c.file, 0, c.startMs, c.endMs - c.startMs, c.heard?.text, c.heard?.cues, c.heard?.lost ?: true)
        }
        val transcript = NoteTranscript.build(chunks, emptyList(), capture.gaps.map { NoteTranscript.Gap(0, it.startMs, it.endMs) }, approximate = false)
        val unheard = chunks.any { it.lost } && chunks.none { it.text != null || !it.cues.isNullOrEmpty() } // every chunk with speech failed
        if (runCatching { store.writeTranscript(id, transcript.encode().toByteArray()) }.isFailure || unheard) return fail(id, "transcript", UNTRANSCRIBED)
        writeNotes(id, transcript)
    }

    /** False when it must wait for a recording to end. A cancelled model call leaves the note writing; it resumes from transcript.json. */
    private suspend fun writeNotes(id: UUID, saved: NoteTranscript?): Boolean {
        val transcript = saved ?: runCatching { store.readTranscript(id)?.let { NoteTranscript.decode(it.toString(Charsets.UTF_8)) } }.getOrNull()
            ?: run { fail(id, "transcript", UNTRANSCRIBED); return true }
        val route = route()
        // Only the provider route sends transcript text anywhere.
        if (route != PROVIDER || transcript.lines.isEmpty()) {
            update(id) { it.copy(route = route, status = NoteStatus.ready, failedStep = null, failure = null) }
            drop(id); return true
        }
        update(id) { it.copy(status = NoteStatus.writing, route = route) }
        synchronized(this) { writing = true }
        try {
            if (recording()) return false // set after `writing`, so a recording that starts now either is seen here or cancels below
            val kind = store.load(id).kindChosen
            val document = generate(transcript, kind, route)
            val encoded = document.encode().toByteArray()
            val job = currentCoroutineContext().job
            // The commit boundary. A recording raises its flag before its note begins under this same lock, then cancels this job;
            // so a recording that started at any point before here is seen here, and one that starts later waits for the publish.
            val published = synchronized(store) {
                if (!job.isActive || recording()) false
                else { store.writeNotes(id, encoded, keepPrevious = false); update(id) { adopt(it, document) }; true }
            }
            currentCoroutineContext().ensureActive()
            if (!published) return false // still writing; resumes from transcript.json after the recording
        } catch (cancelled: CancellationException) { throw cancelled
        } catch (_: Exception) { update(id) { it.copy(status = NoteStatus.failed, failedStep = "notes", failure = NOTES_FAILED) }
        } finally { synchronized(this) { writing = false } }
        drop(id); return true
    }

    private suspend fun generate(transcript: NoteTranscript, kind: String?, route: String): NoteDocument {
        val (model, name) = writer()
        return NoteGenerator.generate(transcript, NoteKind.all, kind, NoteGenerator.PROVIDER_WINDOW_BYTES, route, name, now(), model)
    }

    private fun adopt(record: NoteRecord, document: NoteDocument) = record.copy(kind = document.kind, status = NoteStatus.ready,
        failedStep = null, failure = null, title = if (record.titleEdited) record.title else document.title)
    private fun fail(id: UUID, step: String, failure: String) {
        update(id) { it.copy(status = NoteStatus.failed, failedStep = step, failure = failure) }
        drop(id)
    }
    private fun update(id: UUID, change: (NoteRecord) -> NoteRecord) { runCatching { store.update(id, change) } }
    private fun drop(id: UUID) = synchronized(this) { pending -= id }

    companion object {
        const val UNTRANSCRIBED = "This recording couldn't be transcribed."
        const val NOTES_FAILED = "Notes couldn't be written."
        const val DEADLINE_MS = 90_000L
        private const val PROVIDER = "provider"
        private const val REFUSED = "Notes can't be written for this recording right now."

        /** The app's processor: the selected local model, the user's provider (only on the provider route), and the phone's heat and battery state. */
        fun create(context: Context, scope: CoroutineScope, recording: () -> Boolean, onIdle: () -> Unit): NoteProcessor {
            val app = context.applicationContext
            val settings = Store.get(app)
            val power = app.getSystemService(PowerManager::class.java)
            val speech = lazy { LocalSpeech(safeStart = SafeStart.get(app)) } // one instance: it remembers a model that can't be timed
            return NoteProcessor(lazy { NoteStore.get(app) }, scope,
                recognize = { samples ->
                    val data = settings.data.value
                    val models = ModelManager.get(app)
                    val model = models.selected(data.settings)?.takeIf { models.file(it).isFile } ?: error("Your speech model is missing. Download it in Models.")
                    check(!SafeStart.get(app).paused(model)) { SafeStart.PAUSED }
                    speech.value.transcribeChunk(samples, models.file(model), model, data.dictionary, data.settings.language)
                },
                route = { settings.data.value.settings.notesRoute },
                writer = {
                    val endpoint = settings.data.value.settings.endpoint()
                    val key = settings.readKey(endpoint.scope)
                    val api = ApiClient()
                    val model: NoteModel = { system, user -> api.completion(endpoint, key, system, user, DEADLINE_MS) }
                    Pair(model, endpoint.model.ifEmpty { "server default" })
                },
                recording = recording,
                mayTranscribe = { power.currentThermalStatus < PowerManager.THERMAL_STATUS_SEVERE && !power.isPowerSaveMode },
                onIdle = onIdle)
        }
    }
}
