package dev.parla.android

import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlin.math.sqrt
import kotlinx.coroutines.suspendCancellableCoroutine

internal interface SpeechNative {
    fun createToken(): Long
    fun cancel(token: Long)
    fun release(token: Long)
    fun recognize(token: Long, model: ByteArray, samples: FloatArray, prompt: ByteArray, language: ByteArray): ByteArray?
    /** [NativeSegments] payload: raw native segments with whisper 10 ms ticks. */
    fun recognizeTimed(token: Long, model: ByteArray, samples: FloatArray, prompt: ByteArray, language: ByteArray): ByteArray? = throw IllegalStateException("Timestamps aren't available.")
    /** Load and free the model with no audio (Safe Start's "Try loading once"). False: whisper refused the file. */
    fun prepare(model: ByteArray): Boolean = error("Loading without audio is unavailable.")
    /** The last recognize's native init ms, whisper_full ms (-1: not reached) and the stage that threw (1 init, 2 decode, 0 none). Same serial executor. */
    fun lastTimings(): LongArray? = null
    /** Load the model weights to stay resident, without audio (recording start). False: whisper refused the file. */
    fun warm(model: ByteArray): Boolean = true
    /** Free the resident weights, if any. */
    fun unload() {}
}
internal object WhisperJni : SpeechNative {
    init { System.loadLibrary("parla-whisper") }
    external override fun createToken(): Long
    external override fun cancel(token: Long)
    external override fun release(token: Long)
    external override fun recognize(token: Long, model: ByteArray, samples: FloatArray, prompt: ByteArray, language: ByteArray): ByteArray?
    external override fun recognizeTimed(token: Long, model: ByteArray, samples: FloatArray, prompt: ByteArray, language: ByteArray): ByteArray?
    external override fun prepare(model: ByteArray): Boolean
    external override fun lastTimings(): LongArray?
    external override fun warm(model: ByteArray): Boolean
    external override fun unload()
}
/** Mac RecognitionSegments.Cue: literal native segment text and whisper 1.9.1 PCM ticks (10 ms from sample zero). */
internal data class Cue(val text: String, val start: Long, val end: Long)
/** [cues] is null when native timing was refused; the independently bounded raw text is kept (Mac copyTimedResult). */
internal data class TimedTranscript(val text: String, val sampleCount: Int, val cues: List<Cue>?)

/** Parses and validates the bridge's timed payload. Structural damage throws; a timing refusal only drops [cues]. */
internal object NativeSegments {
    const val MAX_COUNT = 10_000
    const val MAX_BYTES = 1_048_576
    class Parsed(val raw: ByteArray, val cues: List<Cue>?)
    fun parse(payload: ByteArray, sampleCount: Int): Parsed {
        val b = java.nio.ByteBuffer.wrap(payload).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        fun need(n: Long) = check(n >= 0 && b.remaining() >= n) { "On-device transcription failed" }
        need(4); val count = b.int.toLong() and 0xffffffffL
        check(count <= MAX_COUNT) { "The timed transcript is too large." }
        val raw = java.io.ByteArrayOutputStream()
        val segments = ArrayList<Triple<ByteArray, Long, Long>>(count.toInt())
        repeat(count.toInt()) {
            need(20); val start = b.long; val end = b.long; val length = b.int.toLong() and 0xffffffffL
            check(raw.size() + length <= MAX_BYTES) { "The timed transcript is too large." }
            need(length); val bytes = ByteArray(length.toInt()).also { b.get(it) }
            raw.write(bytes); segments += Triple(bytes, start, end)
        }
        check(!b.hasRemaining()) { "On-device transcription failed" }
        return Parsed(raw.toByteArray(), runCatching { validate(segments, sampleCount) }.getOrNull())
    }
    /** Mac RecognitionSegments.init: bounded count/bytes, start >= 0, end > start, both within the source, starts never decrease. */
    fun validate(segments: List<Triple<ByteArray, Long, Long>>, sampleCount: Int): List<Cue> {
        require(sampleCount > 0 && segments.size <= MAX_COUNT && segments.sumOf { it.first.size.toLong() } <= MAX_BYTES)
        var previous = 0L
        return segments.map { (bytes, start, end) ->
            require(start >= 0 && end > start && end <= sampleCount / 160 && start >= previous)
            previous = start
            // Strict UTF-8: a malformed native string refuses timing instead of being repaired.
            Cue(Charsets.UTF_8.newDecoder().decode(java.nio.ByteBuffer.wrap(bytes)).toString(), start, end)
        }
    }
}
/** bridge.cpp's refusal for a model whose timestamps can't be decoded (two text layers, vocabulary not 51,866). */
internal const val TIMESTAMPS_UNAVAILABLE = "Timestamps aren't available for this speech model."
internal class LocalSpeech(private val native: SpeechNative = WhisperJni, private val safeStart: SafeStart? = SafeStart.current) {
    suspend fun transcribe(wav: File, model: File, catalog: SpeechModel, words: List<String>, language: String, validate: () -> Unit = {}, timing: TimingSession? = null): String =
        recognize(model, catalog, words, language, validate, timing = timing) { WavInput.read(wav) }
    /** Already-decoded 16 kHz mono PCM (file import). Same admission and ceiling as recorded WAV. */
    suspend fun transcribe(samples: FloatArray, model: File, catalog: SpeechModel, words: List<String>, language: String, validate: () -> Unit = {}, timing: TimingSession? = null): String =
        recognize(model, catalog, words, language, validate, timing = timing) { WavInput.admit(samples, "This file is too short or silent. Use at least 0.4 seconds of speech."); samples }
    /** Explicit timed import: same admission and serial native owner; the text is the joined raw segments. */
    suspend fun transcribeTimed(samples: FloatArray, model: File, catalog: SpeechModel, words: List<String>, language: String, timing: TimingSession? = null): TimedTranscript {
        var cues: List<Cue>? = null
        val text = recognize(model, catalog, words, language, {}, timing = timing, run = native::recognizeTimed,
            raw = { payload -> NativeSegments.parse(payload, samples.size).also { cues = it.cues }.raw }) { WavInput.admit(samples, "This file is too short or silent. Use at least 0.4 seconds of speech."); samples }
        return TimedTranscript(text, samples.size, cues)
    }
    /**
     * One note chunk (lane 13). Silence, by [WavInput.admit]'s rule, never reaches native code; it and an empty result are no speech (null).
     * A multilingual model with language auto can't time audio, so it takes the untimed pass: one line per chunk (`cues` null).
     * So does a model the bridge refuses to time ([TIMESTAMPS_UNAVAILABLE]); that refusal is remembered for this model until the model changes.
     * Cancellation, a failed load and any other failure are not retried.
     */
    suspend fun transcribeChunk(samples: FloatArray, model: File, catalog: SpeechModel, words: List<String>, language: String): TimedTranscript? {
        if (runCatching { WavInput.admit(samples) }.isFailure) return null
        val identity = model.absolutePath to catalog
        if (untimedModel != identity) untimedModel = null // another model: its timing is unknown again
        var cues: List<Cue>? = null
        suspend fun untimed() = recognize(model, catalog, words, language, {}, allowEmpty = true) { samples }
        val text = if (SpeechLanguagePolicy.language(catalog, language) == "auto" || untimedModel == identity) untimed()
            else try {
                recognize(model, catalog, words, language, {}, allowEmpty = true, run = native::recognizeTimed,
                    raw = { payload -> NativeSegments.parse(payload, samples.size).also { cues = it.cues }.raw }) { samples }
            } catch (refused: IllegalStateException) {
                if (refused.message != TIMESTAMPS_UNAVAILABLE) throw refused
                untimedModel = identity
                untimed()
            }
        return text.takeIf { it.isNotEmpty() }?.let { TimedTranscript(it, samples.size, cues) }
    }
    /** The model whose timed call was refused, by path and catalog entry. One per instance: the note processor keeps one LocalSpeech. */
    @Volatile private var untimedModel: Pair<String, SpeechModel>? = null
    /** Recording preview: may be empty. [verify] once per session; the private model cannot change mid-recording without failing to load. */
    suspend fun draft(samples: FloatArray, model: File, catalog: SpeechModel, words: List<String>, language: String, verify: Boolean): String =
        recognize(model, catalog, words, language, {}, verify, draft = true) { samples }
    private suspend fun recognize(model: File, catalog: SpeechModel, words: List<String>, language: String, validate: () -> Unit,
                                  verify: Boolean = true, draft: Boolean = false, allowEmpty: Boolean = draft, timing: TimingSession? = null,
                                  run: (Long, ByteArray, FloatArray, ByteArray, ByteArray) -> ByteArray? = native::recognize,
                                  raw: (ByteArray) -> ByteArray = { it }, load: () -> FloatArray): String = suspendCancellableCoroutine { c ->
        val revoked = AtomicBoolean(false)
        val token = native.createToken()
        c.invokeOnCancellation { revoked.set(true); native.cancel(token) }
        // Start outside the caller's cancellable job. Only actual native exit releases the token.
        nativeSubmit {
            try {
                if(revoked.get()) return@nativeSubmit
                validate()
                if(verify) {
                    val begun = timing?.now()
                    try { ModelCatalog.verifyOnce(model, catalog) }
                    catch(t: Throwable) { timing?.mark(TimingStage.model_verify, begun, TimingOutcome.failed); throw t }
                    timing?.mark(TimingStage.model_verify, begun)
                }
                val samples = load()
                if(revoked.get()) return@nativeSubmit
                validate()
                // Durable marker before native code, cleared only by an actual native return.
                val mark = safeStart?.begin(catalog)
                var threw = false
                val bytes = try {
                    run(token, model.absolutePath.toByteArray(Charsets.UTF_8), samples,
                        VocabularyHints.asrTerms(words).toByteArray(Charsets.UTF_8), SpeechLanguagePolicy.language(catalog,language).toByteArray(Charsets.UTF_8))
                } catch(t: Throwable) { threw = true; ModelCatalog.forget(model); throw t } // a failed load re-verifies next time
                finally {
                    safeStart?.end(mark, resolve = !draft)
                    ResidentSpeech.used(native)
                    timing?.let { t -> native.lastTimings()?.takeIf { it.size == 3 }?.let { (load, decode, failed) ->
                        fun outcome(stage: Long) = when { threw && failed == stage -> TimingOutcome.failed; revoked.get() -> TimingOutcome.canceled; else -> TimingOutcome.ok }
                        if(load >= 0) t.duration(TimingStage.model_load, load, outcome(1))
                        if(decode >= 0) t.duration(TimingStage.whisper_decode, decode, outcome(2))
                    } }
                }
                val text = bytes?.takeIf { !revoked.get() }?.let(raw)?.toString(Charsets.UTF_8)?.let(TextRules::stripNonSpeech).orEmpty().trim()
                if(c.isActive && !revoked.get()) {
                    if(text.isEmpty() && !allowEmpty) c.resumeWithException(IllegalStateException("No speech recognized. Try a longer recording closer to the microphone.")) else c.resume(text)
                }
            } catch(t: Throwable) { if(c.isActive && !revoked.get()) c.resumeWithException(t) }
            finally { native.release(token) }
        }
    }
    /**
     * Recording start: verify (once) and load the resident context on the native executor, so the final
     * recognition queued behind it finds the model loaded. Best effort: any refusal leaves it to recognition.
     */
    fun warm(model: File, catalog: SpeechModel) = nativeSubmit {
        try {
            ModelCatalog.verifyOnce(model, catalog)
            // A load is native work: marked like any other. resolve = false: a load returning proves nothing about decode.
            val mark = safeStart?.begin(catalog)
            try { if(!native.warm(model.absolutePath.toByteArray(Charsets.UTF_8))) ModelCatalog.forget(model) }
            catch(t: Throwable) { ModelCatalog.forget(model); throw t }
            finally { safeStart?.end(mark, resolve = false) }
            ResidentSpeech.used(native)
        } catch(_: Throwable) {}
    }
    private fun nativeSubmit(work: () -> Unit) = NativeTasks.submit(work)
}
/**
 * The resident whisper context's lifetime (bridge.cpp holds it). Released after [IDLE_MS] without use, on memory
 * pressure and on every model mutation ([ModelCatalog.forget]). All releases run on the native executor.
 * ponytail: one fixed idle window; tune [IDLE_MS] from device memory evidence if phones evict the service.
 */
internal object ResidentSpeech {
    const val IDLE_MS = 180_000L
    @Volatile private var native: SpeechNative? = null // null until native work ran: JVM-only callers never load it
    private val uses = java.util.concurrent.atomic.AtomicLong()
    private val timer = Executors.newSingleThreadScheduledExecutor { r -> Thread(r,"parla-resident").apply { isDaemon = true } }
    /** After each native return: (re)start the idle window. */
    fun used(n: SpeechNative) {
        native = n
        val use = uses.incrementAndGet()
        timer.schedule({ NativeTasks.submit { if(uses.get() == use) n.unload() } }, IDLE_MS, java.util.concurrent.TimeUnit.MILLISECONDS)
    }
    /** Call on the native executor (every [ModelCatalog.forget] site is). */
    fun release() { native?.unload() }
    /** From any thread: queued behind in-flight native work, so a release during a (first) load frees it on return. */
    fun releaseLater() = NativeTasks.submit { release() }
    /** A different speech model was selected: bridge.cpp keeps one context, so free the previous one now. */
    fun selected(before: String, after: String) { if(before != after) releaseLater() }
    /** onTrimMemory: real pressure only. UI_HIDDEN fires whenever parla's screen leaves; dictation then happens elsewhere. */
    fun releaseOnTrim(level: Int) = level >= 10 /* TRIM_MEMORY_RUNNING_LOW */ && level != 20 /* TRIM_MEMORY_UI_HIDDEN */
}
// Shared executor for all real native work and destructive model operations.
internal object NativeTasks {
    private val executor = Executors.newSingleThreadExecutor { r -> Thread(r,"parla-inference").apply { isDaemon = true } }
    fun submit(work: () -> Unit) { executor.execute(work) }
    suspend fun <T> run(work: () -> T): T = suspendCancellableCoroutine { c ->
        submit { try { val result = work(); if(c.isActive) c.resume(result) } catch(t: Throwable) { if(c.isActive) c.resumeWithException(t) } }
    }
}
/**
 * Phone dictation/import ceiling: 10 minutes, matching desktop. Kept equal across WavRecorder, this parser,
 * RecordingStore (via MAX_BYTES) and bridge.cpp's sample-count check (AudioLimitsTest asserts all of them).
 * Peak JVM heap at full length is about 58 MB: 19.2 MB WAV bytes plus 38.4 MB float samples while parsing.
 */
internal object WavInput {
    const val MAX_SECONDS = 600
    const val MAX_SAMPLES = 16000 * MAX_SECONDS
    const val MAX_DATA_BYTES = MAX_SAMPLES * 2
    const val MAX_BYTES = MAX_DATA_BYTES + 65536
    fun read(file: File, admitSpeech: Boolean = true): FloatArray {
        require(file.length() in 44L..MAX_BYTES.toLong()) { "Recording has an invalid size." }
        // readBytes allocates the file length once; readNBytes would buffer a second copy.
        return parse(file.readBytes(),admitSpeech)
    }
    /** [message] replaces both the too-short and the no-sound copy (file import uses its own). */
    fun admit(samples: FloatArray, message: String? = null) {
        require(samples.size <= MAX_SAMPLES) { "Recording is longer than ${MAX_SECONDS/60} minutes." }
        var squares = 0.0; for(sample in samples) squares += sample.toDouble()*sample
        val rms = if(samples.isEmpty()) 0.0 else sqrt(squares/samples.size)
        // 6400 samples = 0.4 s at 16 kHz, matching the Mac minimum. Keep the copy in step with this value.
        require(samples.size >= 6400) { message ?: "Recording is too short. Speak for at least 0.4 seconds." }
        require(rms >= 1e-4) { message ?: "No sound was picked up. Speak closer to the microphone and try again." }
    }
    fun parse(bytes: ByteArray, admitSpeech: Boolean = true): FloatArray {
        require(bytes.size in 44..MAX_BYTES) { "This recording cannot be read" }
        val b = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        fun tag(i: Int) = String(bytes,i,4,Charsets.US_ASCII)
        fun u32(i: Int) = b.getInt(i).toLong() and 0xffffffffL
        require(tag(0) == "RIFF" && tag(8) == "WAVE" && u32(4) == bytes.size-8L) { "This recording is damaged" }
        var i = 12; var format = false; var data: IntRange? = null
        while(i+8 <= bytes.size) {
            val size = u32(i+4); val start = i+8; val end = start.toLong()+size
            require(end <= bytes.size && size <= MAX_BYTES) { "This recording is incomplete" }
            when(tag(i)) {
                "fmt " -> {
                    require(!format && size >= 16 && b.getShort(start).toInt() == 1 && b.getShort(start+2).toInt() == 1 && u32(start+4) == 16000L && u32(start+8) == 32000L && b.getShort(start+12).toInt() == 2 && b.getShort(start+14).toInt() == 16) { "This recording uses an unsupported audio format" }
                    format = true
                }
                "data" -> { require(data == null && size % 2 == 0L && size <= MAX_DATA_BYTES) { "This recording contains invalid audio" }; data = start until end.toInt() }
            }
            i = (end + (size and 1)).toInt()
        }
        require(i == bytes.size && format && data != null) { "This recording is incomplete" }
        val range = data; val samples = FloatArray(range.count()/2) { index -> b.getShort(range.first+2*index)/32768f }
        require(samples.isNotEmpty()) { "Empty recording" }
        if(admitSpeech) admit(samples)
        return samples
    }
}

internal object SpeechLanguagePolicy {
    fun language(model: SpeechModel, requested: String): String = when {
        model.id in setOf("base.en","base.en-q8_0","small.en-q5_1") -> "en"
        requested in SpeechLanguages.codes -> requested
        else -> "auto"
    }
}
