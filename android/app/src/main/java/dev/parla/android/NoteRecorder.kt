package dev.parla.android

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioRecordingConfiguration
import android.media.MediaRecorder
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.sqrt
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive

/** The note recorder's microphone. Unlike dictation's [SilenceWatch], silencing here is not latched: it pauses, then resumes. */
internal interface NoteMicrophone {
    fun open(): Boolean
    /** Samples read; 0 when none are ready; [SILENCED] while Android silences this client (its samples are zeros); [FAILED] when the recorder broke. */
    fun read(buffer: ShortArray): Int
    fun close()
    companion object { const val SILENCED = -1; const val FAILED = -2 }
}

@SuppressLint("MissingPermission") // NoteAdmission checks RECORD_AUDIO before the service starts a note.
internal class AndroidNoteMicrophone : NoteMicrophone {
    private var recorder: AudioRecord? = null
    private var watcher: AudioManager.AudioRecordingCallback? = null
    private val silenced = AtomicBoolean(false)
    override fun open(): Boolean {
        close()
        val minimum = AudioRecord.getMinBufferSize(WavRecorder.SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        if (minimum <= 0) return false
        return try {
            val r = AudioRecord(MediaRecorder.AudioSource.MIC, WavRecorder.SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, maxOf(minimum * 2, 4096))
            recorder = r
            if (r.state != AudioRecord.STATE_INITIALIZED) { close(); return false }
            silenced.set(false)
            val w = object : AudioManager.AudioRecordingCallback() {
                override fun onRecordingConfigChanged(configs: List<AudioRecordingConfiguration>) {
                    configs.firstOrNull { it.clientAudioSessionId == r.audioSessionId }?.let { silenced.set(it.isClientSilenced) }
                }
            }
            watcher = w
            r.registerAudioRecordingCallback({ it.run() }, w)
            r.startRecording()
            (r.recordingState == AudioRecord.RECORDSTATE_RECORDING).also { if (!it) close() }
        } catch (_: Exception) { close(); false }
    }
    override fun read(buffer: ShortArray): Int {
        val r = recorder ?: return NoteMicrophone.FAILED
        val count = r.read(buffer, 0, buffer.size, AudioRecord.READ_NON_BLOCKING)
        if (count < 0) return NoteMicrophone.FAILED
        // Checked per read as well as by callback, so zero-filled samples are never handed on as a recording.
        return if (silenced.get() || r.activeRecordingConfiguration?.isClientSilenced == true) NoteMicrophone.SILENCED else count
    }
    override fun close() {
        recorder?.let { r ->
            watcher?.let { runCatching { r.unregisterAudioRecordingCallback(it) } }
            runCatching { if (r.recordingState == AudioRecord.RECORDSTATE_RECORDING) r.stop() }
            runCatching { r.release() }
        }
        recorder = null; watcher = null
    }
}

/** The service's note, for the screens and notification. [recording] from start to end; [id] is null until the note exists; [message] is the last stop's notice. */
internal data class NoteState(val recording: Boolean = false, val id: UUID? = null, val startedAt: Long = 0, val paused: Boolean = false, val level: Float = 0f, val message: String = "")

/** Who may start a note. No accessibility consent, overlay or editor: notes never touch another app's text. */
internal object NoteAdmission {
    const val FREE_FLOOR_BYTES = 200_000_000L
    const val STORAGE = "Not enough storage to record a note. Free at least 200 MB and try again."
    const val DICTATING = "Finish the current dictation first."
    const val ALREADY = "A note is already recording."
    fun refusal(ready: Boolean, acknowledged: Boolean, microphone: Boolean, notifications: Boolean, model: Boolean,
                freeBytes: Long, dictation: Phase, recordingNote: Boolean): String? = when {
        recordingNote -> ALREADY
        !ready -> "Reload or repair local data in Settings → Data recovery."
        !acknowledged -> "Confirm the recording notice first."
        !microphone -> "Microphone permission is missing. Open parla setup to allow it."
        !notifications -> "Allow notifications so parla can show that a note is recording."
        !model -> "Your speech model is missing. Download it in Models."
        dictation == Phase.RECORDING || dictation == Phase.PROCESSING -> DICTATING
        freeBytes < FREE_FLOOR_BYTES -> STORAGE
        else -> null
    }
}

/**
 * Records one note in 30-second chunks, rewriting capture.json after each. Silencing or a broken microphone seals the
 * partial chunk and opens a gap; recording continues in a new chunk. At four hours the note is saved and recording
 * continues in a linked part (S4). A killed process loses at most the unsealed chunk ([NoteStore.recover]).
 */
internal class NoteRecorder(
    notes: Lazy<NoteStore>,
    private val microphone: NoteMicrophone,
    private val clock: () -> Long,
    private val freeBytes: () -> Long,
    private val retryMs: Long = 500,
    private val publish: (UUID, NoteCapture) -> Unit = { id, capture -> notes.value.writeCapture(id, capture) },
    private val onPart: (UUID) -> Unit = {},
    private val onPaused: (Boolean) -> Unit = {},
    private val onLevel: (Float) -> Unit = {},
) {
    enum class Outcome { stopped, storageFull }
    // Lazy: the service reaches startForeground before the store's first use, which runs launch recovery on disk.
    private val store by notes
    private val stopped = AtomicBoolean(false)
    fun stop() = stopped.set(true)

    suspend fun record(first: UUID): Outcome {
        if (!microphone.open()) { runCatching { store.remove(first) }; error(UNAVAILABLE) }
        var id = first
        var started = clock()
        val chunk = ShortArray(CHUNK_FRAMES); var filled = 0; var chunkStart = 0L
        val samples = ShortArray(1_600)
        var chunks = mutableListOf<NoteChunk>(); var gaps = mutableListOf<NoteGap>()
        var audioEnd = 0L
        var open = true; var paused = false
        var outcome = Outcome.stopped
        fun elapsed() = clock() - started
        fun lowSpace() = (freeBytes() < NoteAdmission.FREE_FLOOR_BYTES).also { if (it) { outcome = Outcome.storageFull; stop() } }
        fun seal() {
            if (filled == 0) return
            val sealed = NoteChunk((chunks.lastOrNull()?.index ?: 0) + 1, chunkStart, filled)
            try {
                // Manifest first: its timing and gaps reach disk before the audio, so every WAV on disk has its true place.
                // A crash between the two leaves an entry without a WAV, which recovery drops ([NoteStore.recover]).
                publish(id, NoteCapture(NoteCapture.RECORDING, chunks + sealed, gaps.toList()))
                store.writeChunk(id, sealed.index, chunk, filled)
                filled = 0; chunks += sealed
            } catch (e: Exception) { throw IllegalStateException(WRITE_FAILED, e) }
        }
        fun finish(endMs: Long) {
            if (paused) gaps[gaps.lastIndex] = gaps.last().copy(endMs = endMs)
            publish(id, NoteCapture(NoteCapture.STOPPED, chunks.toList(), gaps.toList()))
            store.update(id) { it.copy(status = NoteStatus.saved, durationMs = endMs) }
        }
        try {
            while (!stopped.get()) {
                currentCoroutineContext().ensureActive()
                // Seals check free space below. Paused or retrying writes nothing, but the disk can still fill.
                // ponytail: one statfs per paused pass (about ten a second); throttle if it ever shows in a profile.
                if (paused && lowSpace()) continue
                if (elapsed() >= MAX_NOTE_MS) {
                    if (lowSpace()) continue // never start another part under the floor
                    seal(); finish(elapsed())
                    val next = store.begin(store.load(id).route, continues = id)
                    id = next; started = clock(); chunks = mutableListOf(); gaps = mutableListOf(); audioEnd = 0
                    if (paused) gaps += NoteGap(0, null)
                    onPart(next)
                    continue
                }
                if (!open) { delay(retryMs); open = microphone.open(); continue }
                val count = microphone.read(samples)
                when {
                    count > 0 -> {
                        if (paused) {
                            val resumed = maxOf(audioEnd, elapsed() - count * 1000L / WavRecorder.SAMPLE_RATE)
                            gaps[gaps.lastIndex] = gaps.last().copy(endMs = resumed)
                            audioEnd = resumed; paused = false; onPaused(false)
                        }
                        var offset = 0; var squares = 0.0
                        while (offset < count) {
                            if (filled == 0) chunkStart = audioEnd
                            val take = minOf(count - offset, CHUNK_FRAMES - filled)
                            samples.copyInto(chunk, filled, offset, offset + take)
                            filled += take; offset += take
                            audioEnd = chunkStart + filled * 1000L / WavRecorder.SAMPLE_RATE
                            if (filled == CHUNK_FRAMES) {
                                seal()
                                lowSpace()
                            }
                        }
                        for (i in 0 until count) squares += samples[i].toDouble() * samples[i]
                        onLevel((sqrt(squares / count) / 32768.0).toFloat().coerceIn(0f, 1f))
                    }
                    count == 0 -> delay(10)
                    else -> {
                        if (!paused) { seal(); gaps += NoteGap(audioEnd, null); paused = true; onPaused(true) }
                        if (count == NoteMicrophone.SILENCED) delay(100) else { microphone.close(); open = false }
                    }
                }
            }
        } finally {
            // Also on cancellation and failure: save what was captured. If this write fails too, the next launch recovers the note.
            runCatching { seal(); finish(elapsed()) }
            microphone.close()
        }
        return outcome
    }

    companion object {
        const val CHUNK_FRAMES = WavRecorder.SAMPLE_RATE * 30
        const val MAX_NOTE_MS = 4 * 3_600_000L
        const val UNAVAILABLE = "The microphone is unavailable. Close other recording apps and try again."
        const val WRITE_FAILED = "Couldn't save the recording. Recording stopped; earlier audio is kept."
        const val CONTINUED = "Recording limit reached. Continuing in a new note."
        const val STORAGE_STOPPED = "Storage is almost full. Recording stopped. Saved."
        const val PAUSED = "Paused. Another app is using the microphone."
    }
}
