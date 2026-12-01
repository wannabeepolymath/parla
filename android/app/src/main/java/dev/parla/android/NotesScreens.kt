package dev.parla.android

import android.content.Intent
import android.os.SystemClock
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import java.io.File
import java.text.Normalizer
import java.time.Instant
import java.time.ZoneId
import java.time.temporal.ChronoUnit
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal data class NoteRow(val id: UUID, val title: String, val status: String?, val time: String, val length: String, val part: Int?, val recording: Boolean)
internal data class NoteGroup(val title: String, val rows: List<NoteRow>)
/** The cited lines, the chunk file the first one plays from, and the span inside that chunk (ms); [position] is where the moment sits, 0..1. */
internal data class NoteProof(val lines: List<NoteTranscript.Line>, val audio: String, val from: Long, val to: Long, val position: ClosedFloatingPointRange<Double>)
internal data class NoteBanner(val title: String, val detail: String? = null, val retry: Boolean = false)
/** One read of a note's files, made off the main thread. [lost] holds the starts of lost chunks whose audio is still on disk. */
internal data class LoadedNote(val note: NoteRecord, val transcript: NoteTranscript?, val document: NoteDocument?, val previous: Boolean, val lost: Set<Long>,
                               val interrupted: Boolean = false)

/** Lane 14: what the Notes tab, the recording screen and the note screen show (lane 07's rules, on the phone). */
internal object NotesModel {
    const val WAIT = "Available when the current note finishes."
    const val KIND_FAILED = "Notes couldn't be written. The previous notes are kept."
    const val TOO_LONG = "Too long to share. Export instead."
    const val INTERRUPTED = "Recording stopped when the app was closed."
    /** Lane 07's coverage wording, for an open gap that capture recovery did not leave (the transcript line cap). */
    const val MISSING = "Part of this recording may be missing."
    private const val UNFINISHED = "This note couldn't be finished."

    /** Newest first; Today, Yesterday, the weekday within the last week, then the date. Later parts of a long recording
     *  follow their first part, oldest first, wherever they were created (S4). */
    fun groups(notes: List<NoteRecord>, nowMs: Long, zone: ZoneId): List<NoteGroup> {
        val ids = notes.map { it.id }.toSet()
        val parts = mutableMapOf<UUID, MutableList<NoteRecord>>()
        for (note in notes) note.continues?.takeIf { it in ids && it != note.id }?.let { parts.getOrPut(it) { mutableListOf() } += note }
        val out = mutableListOf<NoteGroup>(); val seen = mutableSetOf<UUID>()
        for (first in notes.filter { note -> note.continues?.let { it !in ids || it == note.id } ?: true }) {
            val rows = mutableListOf(row(first, null, zone)); val chain = ArrayDeque(listOf(first.id)); seen += first.id
            while (chain.isNotEmpty()) {
                val id = chain.removeLast()
                for (next in parts[id].orEmpty().sortedBy { it.created }) if (seen.add(next.id)) { rows += row(next, rows.size + 1, zone); chain.addFirst(next.id) }
            }
            val title = day(first.created, nowMs, zone)
            if (out.lastOrNull()?.title == title) out[out.lastIndex] = NoteGroup(title, out.last().rows + rows) else out += NoteGroup(title, rows)
        }
        return out
    }

    private fun row(note: NoteRecord, part: Int?, zone: ZoneId) = NoteRow(note.id, part?.let { "Part $it" } ?: NoteExport.title(note, zone), status(note),
        NoteExport.format(note.created, "h:mm a", zone), NoteExport.length(note.durationMs), part, note.status == NoteStatus.recording)

    fun day(created: Long, nowMs: Long, zone: ZoneId): String {
        val date = Instant.ofEpochMilli(created / 1_000_000).atZone(zone).toLocalDate()
        val now = Instant.ofEpochMilli(nowMs).atZone(zone).toLocalDate()
        return when (ChronoUnit.DAYS.between(date, now)) {
            0L -> "Today"
            1L -> "Yesterday"
            in 2L..6L -> NoteExport.format(created, "EEEE", zone)
            else -> NoteExport.format(created, if (date.year == now.year) "d MMM" else "d MMM yyyy", zone)
        }
    }

    /** Row text that replaces the time and length when the note is not ready. */
    fun status(note: NoteRecord): String? = when (note.status) {
        NoteStatus.recording -> "Recording"
        NoteStatus.saved -> "Waiting"
        NoteStatus.transcribing -> "Transcribing"
        NoteStatus.writing -> "Writing notes"
        NoteStatus.failed -> note.failure ?: UNFINISHED
        NoteStatus.ready -> null
    }

    /** Date and time, length, and where the shown notes were written (from notes.json only). */
    fun facts(note: NoteRecord, document: NoteDocument?, nowMs: Long, zone: ZoneId): List<String> {
        val day = day(note.created, nowMs, zone)
        val time = if (day == "Today" || day == "Yesterday") "$day, " + NoteExport.format(note.created, "h:mm a", zone) else NoteExport.date(note.created, zone)
        return listOf(time, NoteExport.length(note.durationMs), NoteExport.processed(document) ?: "Transcript only")
    }

    /** Details menu: where the notes were written, then the model when it says something. The provider is never named. */
    fun writtenBy(document: NoteDocument?): List<String> {
        val processed = NoteExport.processed(document) ?: return emptyList()
        val model = document!!.model.takeIf { document.route == "provider" && it.isNotEmpty() && it != "server default" }
        return listOfNotNull(processed, model?.let { "Model: $it" })
    }

    fun proof(item: NoteDocument.Item, transcript: NoteTranscript, durationMs: Long): NoteProof? {
        val byId = transcript.lines.reversed().associateBy { it.id.toLong() }
        val cited = item.lines.toSortedSet()
        val lines = cited.mapNotNull { byId[it] }
        if (lines.isEmpty() || lines.size != cited.size) return null
        val first = lines.minWith(compareBy({ it.start }, { it.id }))
        val inChunk = lines.filter { it.audio == first.audio }
        val to = inChunk.maxOf { it.offset + maxOf(0, it.end - it.start) }
        val end = inChunk.maxOf { it.end }; val total = maxOf(1, durationMs, end).toDouble()
        return NoteProof(lines, first.audio, first.offset, to, first.start / total..end / total)
    }

    /** A quote's speaker label: the speaker of its first cited line; none on a single-track (phone) note. */
    fun speaker(item: NoteDocument.Item, transcript: NoteTranscript): String? =
        item.lines.minOrNull()?.let { l -> transcript.lines.firstOrNull { it.id.toLong() == l } }?.let { transcript.speakers.getOrNull(it.track) }

    /** TalkBack: the item's text, then "at 12 minutes 4 seconds, has source". */
    fun spoken(item: NoteDocument.Item, starts: Map<Long, Long>): String {
        val seconds = (NoteExport.start(item, starts) ?: 0) / 1000
        fun unit(n: Long, name: String) = "$n $name" + if (n == 1L) "" else "s"
        val at = listOfNotNull(unit(seconds / 60, "minute").takeIf { seconds >= 60 }, unit(seconds % 60, "second").takeIf { seconds % 60 > 0 || seconds < 60 })
        return "${item.text}, at ${at.joinToString(" ")}, has source"
    }

    /** Starts of lost chunks whose WAV is still on disk: only these can be transcribed again. */
    fun lostChunks(capture: NoteCapture?, wavs: Collection<String>): Set<Long> =
        capture?.chunks.orEmpty().filter { it.heard?.lost == true && it.file in wavs }.map { it.startMs }.toSet()

    private fun retranscribable(gap: NoteTranscript.Gap, lost: Set<Long>) = gap.end != null && gap.start in lost

    /** Lane 07's Retry table. A chunk Retry only when a chunk can really be transcribed again; otherwise it falls through to writing notes. */
    fun retryStep(note: NoteRecord, transcript: NoteTranscript?, document: NoteDocument?, lost: Set<Long>): NoteStatus? = when (note.status) {
        NoteStatus.failed -> when (note.failedStep) {
            "notes" -> NoteStatus.writing
            "transcript" -> NoteStatus.saved.takeIf { lost.isNotEmpty() }
            else -> null
        }
        NoteStatus.ready -> when {
            transcript?.gaps.orEmpty().any { retranscribable(it, lost) } -> NoteStatus.saved
            document?.incompleteWindows?.isNotEmpty() == true -> NoteStatus.writing
            else -> null
        }
        else -> null
    }

    /** Banners above the sections, in lane 07's order, with this phone's texts. [provider] is the configured provider's name, or null. */
    /** [interrupted]: capture recovery marked the capture interrupted. [kindFailed]: the last kind switch failed; its Retry writes the saved choice. */
    fun banners(note: NoteRecord, transcript: NoteTranscript?, document: NoteDocument?, audioGone: Boolean, route: String, provider: String?, lost: Set<Long>,
                interrupted: Boolean = false, kindFailed: Boolean = false): List<NoteBanner> {
        if (note.status != NoteStatus.ready && note.status != NoteStatus.failed) return emptyList()
        val chunks = if (audioGone) emptySet() else lost
        val retry = retryStep(note, transcript, document, chunks)
        val out = mutableListOf<NoteBanner>()
        if (kindFailed) out += NoteBanner(KIND_FAILED, retry = true)
        if (note.status == NoteStatus.failed) out += NoteBanner(note.failure ?: UNFINISHED, retry = retry != null && !kindFailed)
        val gaps = transcript?.gaps.orEmpty()
        val retried = if (note.status == NoteStatus.ready && retry == NoteStatus.saved) gaps.indexOfFirst { retranscribable(it, chunks) } else -1
        gaps.forEachIndexed { index, gap ->
            val end = gap.end ?: return@forEachIndexed
            out += NoteBanner("Not captured, ${NoteExport.clock(gap.start)} to ${NoteExport.clock(end)}.",
                if (gap.track == 1) "The other side's audio stopped and came back." else "Your microphone stopped and came back.", index == retried)
        }
        // An open gap is launch recovery's (lane 12) only when the capture says interrupted; else the line cap's, and coverage is unknown.
        if (gaps.any { it.end == null }) out += NoteBanner(if (interrupted) INTERRUPTED else MISSING)
        document?.incompleteWindows?.takeIf { it.isNotEmpty() }?.let { windows ->
            out += NoteBanner("Notes are missing for ${windows.joinToString(", ") { "${NoteExport.clock(it.start)} to ${NoteExport.clock(it.end)}" }}.",
                retry = note.status == NoteStatus.ready && retry == NoteStatus.writing)
        }
        if (audioGone) out += NoteBanner("Audio is no longer kept. The words are still here.")
        if (route == "off" && document == null && transcript != null && transcript.lines.isNotEmpty())
            out += NoteBanner(if (provider == null) "Add an AI provider in Settings to get notes. The transcript is below." else "Notes are off. Turn on notes in Settings to get a summary.")
        if (transcript != null && transcript.lines.isEmpty()) out += NoteBanner("Nothing was heard in this recording.")
        return out
    }

    /** S2: audio goes only when Keep audio is off and its expiry has passed (the store then clears the date). */
    fun audioGone(note: NoteRecord, nowMs: Long): Boolean {
        if (note.status == NoteStatus.recording || note.audioKept) return false
        return note.audioExpires?.let { it <= nowMs * 1_000_000 } ?: true
    }

    /** This note records or the processor works on it now (its worker or a kind switch): Keep audio and Delete wait. A note only queued waits for neither. */
    fun processing(note: NoteRecord, working: Boolean) = working || note.status == NoteStatus.recording

    /** Details menu, worded as the Mac's. */
    fun dropped(document: NoteDocument?): String? = document?.dropped?.takeIf { it > 0 }?.let { "$it ${if (it == 1) "line" else "lines"} left out because they had no source." }

    /** Playing would be heard by a recording note's microphone, so Play waits while any note records. */
    fun canPlay(note: NoteRecord, audioGone: Boolean, recordingAny: Boolean) =
        !recordingAny && !audioGone && (note.status == NoteStatus.ready || note.status == NoteStatus.failed)

    /** Capped like history sharing. */
    fun shareRefusal(text: String): String? = TOO_LONG.takeIf { text.toByteArray(Charsets.UTF_8).size > MAX_HISTORY_SHARE_BYTES }

    fun routeLabel(settings: Settings, provider: String?) = if (settings.notesRoute == "provider" && provider != null) provider else "Off"

    /** The configured provider's name; reads no key, only whether one is saved (as [connectionSummary]). */
    fun provider(store: Store, settings: Settings): String? =
        runCatching { settings.endpoint() }.getOrNull()?.takeIf { it.custom || store.hasKey(it.scope) }?.label

    /** Lane 06 kind switch; null is Auto. [regenerate] saves the choice first, so a failed switch keeps it for Retry; the old notes stay. */
    suspend fun switchKind(id: UUID, kind: String?, regenerate: suspend (UUID, String?) -> Unit): String? =
        try { regenerate(id, kind); null } catch (cancelled: CancellationException) { throw cancelled } catch (e: Exception) { if (e.message == WAIT) WAIT else KIND_FAILED }

    /** The failed switch's Retry: writes the saved choice again. */
    suspend fun retryKind(store: NoteStore, id: UUID, regenerate: suspend (UUID, String?) -> Unit): String? = switchKind(id, store.load(id).kindChosen, regenerate)

    /** Single use: the previous notes come back and the file is gone. */
    fun restorePrevious(store: NoteStore, id: UUID): Boolean {
        if (!store.takePreviousNotes(id)) return false
        val document = store.readNotes(id)?.let { runCatching { NoteDocument.decode(it.toString(Charsets.UTF_8)) }.getOrNull() }
        if (document != null) store.update(id) {
            it.copy(kindChosen = document.kind, kind = document.kind, status = NoteStatus.ready, failure = null, failedStep = null,
                title = if (it.titleEdited) it.title else document.title)
        }
        return true
    }

    /** Re-queues by the Retry table; the caller kicks the processor. No Retry replaces notes.previous.json. */
    fun retry(store: NoteStore, id: UUID, step: NoteStatus) = synchronized(store) { // one step, so expiry never sees the chunks queued but the note idle
        if (step == NoteStatus.saved) store.retryLostChunks(id)
        store.update(id) { it.copy(status = step, failure = null, failedStep = null) }
    }

    fun load(store: NoteStore, id: UUID): LoadedNote? {
        val note = runCatching { store.load(id) }.getOrNull() ?: return null
        val transcript = runCatching { store.readTranscript(id)?.let { NoteTranscript.decode(it.toString(Charsets.UTF_8)) } }.getOrNull()
        val document = runCatching { store.readNotes(id)?.let { NoteDocument.decode(it.toString(Charsets.UTF_8)) } }.getOrNull()
        val capture = runCatching { store.readCapture(id) }.getOrNull()
        val lost = runCatching { lostChunks(capture, store.audioChunks(id)) }.getOrDefault(emptySet())
        return LoadedNote(note, transcript, document, runCatching { store.hasPreviousNotes(id) }.getOrDefault(false), lost, capture?.state == NoteCapture.INTERRUPTED)
    }

    // ponytail: reads every note's files per query, off the main thread; fine to a few hundred notes, index them if search lags.
    fun matches(store: NoteStore, note: NoteRecord, query: String): Boolean {
        val loaded = load(store, note.id) ?: return false
        val texts = listOf(NoteExport.title(note)) + loaded.document?.let { d -> listOf(d.title) + d.sections.flatMap { s -> s.items.map { it.text } } }.orEmpty() +
            loaded.transcript?.lines.orEmpty().map { it.text }
        val wanted = folded(query)
        return texts.any { folded(it).contains(wanted) }
    }
    private fun folded(text: String) = Normalizer.normalize(text, Normalizer.Form.NFD).replace(Regex("\\p{M}+"), "").lowercase()

    /** The last two lines heard so far, for the recording screen. */
    fun lastHeard(capture: NoteCapture?): List<String> = capture?.chunks.orEmpty()
        .flatMap { c -> c.heard?.cues?.map { it.text } ?: listOfNotNull(c.heard?.text) }.map { it.swiftTrim() }.filter { it.isNotEmpty() }.takeLast(2)

    /**
     * Reserves and writes a playable clip off the main thread. The caller owns the returned file; if the caller is cancelled at any
     * point, including as the IO block returns, the clip is released here (deleted and dropped from [CaptureAudio]'s active set).
     */
    suspend fun clip(directory: File, read: () -> ByteArray?, fromMs: Long, toMs: Long?): File? {
        var made: File? = null
        try {
            withContext(Dispatchers.IO) {
                val bytes = runCatching(read).getOrNull() ?: return@withContext
                runCatching { CaptureAudio.reserve(directory).also { made = it }.writeBytes(slice(bytes, fromMs, toMs)) }
                    .onFailure { made?.let(CaptureAudio::release); made = null }
            }
            return made.also { made = null }
        } finally { made?.let(CaptureAudio::release) }
    }

    /** The played span, cut from a chunk's 16 kHz PCM16 WAV and kept inside it; [toMs] null is the chunk's end. */
    fun slice(wav: ByteArray, fromMs: Long, toMs: Long?): ByteArray {
        val frames = maxOf(0, wav.size - 44) / 2
        fun frame(ms: Long) = (ms * WavRecorder.SAMPLE_RATE / 1000).coerceIn(0, frames.toLong()).toInt()
        val from = frame(fromMs); val to = maxOf(from, toMs?.let(::frame) ?: frames)
        return WavHeader.create((to - from) * 2L) + wav.copyOfRange(44 + from * 2, 44 + to * 2)
    }
}

private val NoteInk = Color(0xFF1A1A1A)
private val NoteSoft = Color(0xFF5D5D5A)
private val NoteLive = Color(0xFFEE6A6A)
private val NoteWarn = Color(0x38E8B34B)
private val NoteLine = Color(0x1F1A1A1A)

/** The process's note store, opened off the main thread (its first use finalises notes a killed process left recording).
 *  Opening the Notes tab or a note also finishes unfinished notes, without restarting the service (lane 13). */
@Composable private fun rememberNoteStore(): NoteStore? {
    val context = LocalContext.current
    return produceState<NoteStore?>(null) {
        value = withContext(Dispatchers.IO) { NoteStore.get(context).also { runCatching { ParlaService.noteProcessor(context).resume() } } }
    }.value
}

@Composable private fun NoteCard(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    Column(modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(Color.White).padding(16.dp), content = content)
}

/** The Notes tab: the library, newest first, with one button at the bottom. */
@Composable internal fun NotesScreen(settings: Settings, onAcknowledge: () -> Boolean, onOpen: (UUID) -> Unit, onRecording: () -> Unit, message: (String) -> Unit) {
    val context = LocalContext.current
    val store = rememberNoteStore()
    val live by ParlaService.note.collectAsStateWithLifecycle()
    var list by remember { mutableStateOf<NoteList?>(null) }
    LaunchedEffect(store) { val s = store ?: return@LaunchedEffect; s.changes.collectLatest { list = withContext(Dispatchers.IO) { runCatching { s.list() }.getOrNull() } } }
    var query by rememberSaveable { mutableStateOf("") }
    var matches by remember { mutableStateOf<Set<UUID>?>(null) }
    LaunchedEffect(query, list) {
        val q = query.trim(); val s = store; val notes = list?.notes.orEmpty()
        matches = if (q.isEmpty() || s == null) null else withContext(Dispatchers.IO) { notes.filter { NotesModel.matches(s, it, q) }.map { it.id }.toSet() }
    }
    var acknowledge by remember { mutableStateOf(false) }
    fun record() {
        if (live.recording) { onRecording(); return }
        if (settings.notesAcknowledgedAt == null) { acknowledge = true; return }
        ParlaService.recordNote(context)?.let(message) ?: onRecording()
    }
    val groups = NotesModel.groups(list?.notes.orEmpty().filter { matches?.contains(it.id) ?: true }, System.currentTimeMillis(), ZoneId.systemDefault())
    Box(Modifier.fillMaxSize()) {
        LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 180.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            item {
                OutlinedTextField(query, { query = it.take(200) }, Modifier.fillMaxWidth().height(54.dp), placeholder = { Text("Search", style = BodyStyle) },
                    leadingIcon = { Icon(painterResource(R.drawable.ic_search), "Search", tint = M3Gray) }, singleLine = true, shape = RoundedCornerShape(8.dp), textStyle = BodyStyle,
                    colors = OutlinedTextFieldDefaults.colors(unfocusedBorderColor = Color.Transparent, focusedBorderColor = Primary800, unfocusedContainerColor = Color.White, focusedContainerColor = Color.White))
            }
            if (!live.recording && live.message.isNotEmpty()) item { NoteCard { Text(live.message, style = BodyStyle) } }
            if (list != null && groups.isEmpty()) item {
                Text(if (query.isBlank()) "No notes yet. Tap the button below to record one." else "No notes match your search",
                    Modifier.fillMaxWidth().padding(top = 48.dp, start = 16.dp, end = 16.dp), style = TranscriptStyle, color = Neutral500, textAlign = androidx.compose.ui.text.style.TextAlign.Center)
            }
            groups.forEach { group ->
                item { Text(group.title, Modifier.padding(top = 16.dp, start = 4.dp), color = NoteSoft, fontSize = 14.sp, fontWeight = FontWeight.SemiBold) }
                items(group.rows, key = { it.id }) { row ->
                    Row(Modifier.fillMaxWidth().padding(start = if (row.part != null) 24.dp else 0.dp).clip(RoundedCornerShape(16.dp)).background(Color.White)
                        .clickable { if (row.recording && live.recording) onRecording() else onOpen(row.id) }.padding(horizontal = 16.dp, vertical = 12.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text(row.title, fontWeight = if (row.part != null) FontWeight.Medium else FontWeight.SemiBold, fontSize = 16.sp, lineHeight = 22.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                if (row.recording) { Box(Modifier.size(8.dp).clip(CircleShape).background(NoteLive)); Spacer(Modifier.width(6.dp)) }
                                Text(row.status ?: "${row.time}   ${row.length}", color = NoteSoft, fontSize = 13.sp, lineHeight = 18.sp)
                            }
                        }
                        Icon(painterResource(R.drawable.ic_chevron_right), null, Modifier.size(24.dp), tint = Neutral500)
                    }
                }
            }
        }
        Column(Modifier.align(Alignment.BottomCenter).fillMaxWidth().background(androidx.compose.ui.graphics.Brush.verticalGradient(listOf(PageGray.copy(alpha = 0f), PageGray, PageGray)))
            .padding(top = 28.dp, bottom = 20.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            Box(Modifier.size(74.dp).clip(CircleShape).background(if (live.recording) NoteLive else NoteInk).clickable(onClickLabel = if (live.recording) "Open the recording" else "Record a note") { record() }
                .semantics { contentDescription = if (live.recording) "Recording. Open the recording" else "Record a note"; role = Role.Button }, contentAlignment = Alignment.Center) {
                Icon(painterResource(R.drawable.ic_parla_mark), null, Modifier.size(30.dp), tint = Color.White)
            }
            Spacer(Modifier.height(9.dp))
            Text(if (live.recording) "Recording" else "Tap to record", fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = NoteInk)
        }
    }
    // S1: asked once, before the first note.
    if (acknowledge) AlertDialog(onDismissRequest = { acknowledge = false }, shape = RoundedCornerShape(16.dp), containerColor = Color.White,
        text = { Text("Everyone in this meeting knows it's being recorded.", style = TranscriptStyle) },
        confirmButton = { TextButton(onClick = {
            acknowledge = false
            if (onAcknowledge()) ParlaService.recordNote(context)?.let(message) ?: onRecording() else message("Couldn't save your answer. Try again.")
        }) { Text("Record") } },
        dismissButton = { TextButton(onClick = { acknowledge = false }) { Text("Cancel", color = M3Gray) } })
}

private fun elapsed(ms: Long): String {
    val s = maxOf(0, ms) / 1000
    return if (s >= 3600) "%d:%02d:%02d".format(s / 3600, s / 60 % 60, s % 60) else "%d:%02d".format(s / 60, s % 60)
}

/** While a note records: elapsed time, level bars, the last two lines heard, and Stop. The notification mirrors it. */
@Composable internal fun NoteRecordingScreen(onFinished: (UUID?) -> Unit, message: (String) -> Unit) {
    val context = LocalContext.current
    val store = rememberNoteStore()
    val live by ParlaService.note.collectAsStateWithLifecycle()
    var lastId by remember { mutableStateOf<UUID?>(null) }
    var seen by remember { mutableStateOf(false) }
    LaunchedEffect(live.id) { live.id?.let { lastId = it } }
    LaunchedEffect(live.recording) {
        if (live.recording) { seen = true; return@LaunchedEffect }
        if (!seen) delay(3_000) // the service raises `recording` just after the tap
        ParlaService.note.value.message.takeIf { it.isNotEmpty() }?.let(message)
        onFinished(lastId)
    }
    var now by remember { mutableLongStateOf(SystemClock.elapsedRealtime()) }
    val levels = remember { mutableStateListOf<Float>().apply { repeat(34) { add(0f) } } }
    LaunchedEffect(live.recording) { while (live.recording) { now = SystemClock.elapsedRealtime(); levels.removeAt(0); levels.add(ParlaService.note.value.level); delay(100) } }
    var heard by remember { mutableStateOf(emptyList<String>()) }
    LaunchedEffect(store, live.id) {
        val s = store ?: return@LaunchedEffect; val id = live.id ?: return@LaunchedEffect
        s.changes.collectLatest { heard = withContext(Dispatchers.IO) { NotesModel.lastHeard(runCatching { s.readCapture(id) }.getOrNull()) } }
    }
    Column(Modifier.fillMaxSize().background(NoteInk).statusBarsPadding().navigationBarsPadding().padding(horizontal = 22.dp, vertical = 22.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Row(Modifier.semantics { liveRegion = LiveRegionMode.Polite }, verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.size(8.dp).clip(CircleShape).background(if (live.paused) Color(0xFFE8B34B) else NoteLive)); Spacer(Modifier.width(7.dp))
            Text(if (live.paused) "Paused" else "Recording", color = if (live.paused) Color(0xFFE8B34B) else NoteLive, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
        }
        Text(elapsed(if (live.startedAt > 0) now - live.startedAt else 0), Modifier.padding(top = 8.dp), color = Color.White, fontSize = 62.sp, lineHeight = 68.sp, fontWeight = FontWeight.ExtraLight)
        Text(if (live.paused) NoteRecorder.PAUSED else "Phone microphone", color = Color(0xFFA6A6A2), fontSize = 13.sp)
        Row(Modifier.fillMaxWidth().height(74.dp).padding(vertical = 0.dp).clearAndSetSemantics {}, horizontalArrangement = Arrangement.spacedBy(3.dp, Alignment.CenterHorizontally), verticalAlignment = Alignment.CenterVertically) {
            levels.forEach { level -> Box(Modifier.width(3.dp).fillMaxHeight((0.08f + kotlin.math.sqrt(level) * 1.6f).coerceAtMost(1f)).clip(RoundedCornerShape(2.dp)).background(Color.White)) }
        }
        Spacer(Modifier.height(22.dp))
        Column(Modifier.fillMaxWidth()) {
            heard.forEachIndexed { index, line ->
                Text(line, color = if (index < heard.lastIndex) Color(0xFF77776F) else Color.White, fontFamily = Garamond, fontSize = 18.sp, lineHeight = 26.sp)
            }
        }
        Spacer(Modifier.weight(1f))
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(painterResource(R.drawable.ic_check), null, Modifier.size(14.dp), tint = Color(0xFF6FCF8F)); Spacer(Modifier.width(6.dp))
            Text("Saved on this phone as you speak", color = Color(0xFFA6A6A2), fontSize = 13.sp)
        }
        Spacer(Modifier.height(18.dp))
        Box(Modifier.size(74.dp).clip(CircleShape).background(NoteLive).clickable(enabled = live.recording) { ParlaService.command(context, ParlaService.STOP_NOTE) }
            .semantics { contentDescription = "Stop and save"; role = Role.Button }, contentAlignment = Alignment.Center) {
            Box(Modifier.size(22.dp).clip(RoundedCornerShape(5.dp)).background(NoteInk))
        }
        Text("Stop", Modifier.padding(top = 7.dp).clearAndSetSemantics {}, color = Color.White, fontSize = 12.sp)
    }
}

private enum class NoteTab { Notes, Transcript }

/** One note: facts, kind, banners, the notes with proof on every line, and the transcript. */
@Composable internal fun NoteScreen(id: UUID, settings: Settings, provider: String?, onCopy: (String) -> Unit, onGone: () -> Unit, message: (String) -> Unit) {
    val context = LocalContext.current
    val store = rememberNoteStore()
    val scope = rememberCoroutineScope()
    val live by ParlaService.note.collectAsStateWithLifecycle()
    var loaded by remember(id) { mutableStateOf<LoadedNote?>(null) }
    LaunchedEffect(store, id) {
        val s = store ?: return@LaunchedEffect
        // collectLatest drops a read a newer change made stale; reads run off the main thread.
        s.changes.collectLatest { loaded = withContext(Dispatchers.IO) { NotesModel.load(s, id) } ?: run { onGone(); return@collectLatest } }
    }
    var tab by rememberSaveable(id) { mutableStateOf(NoteTab.Notes) }
    var open by rememberSaveable(id) { mutableStateOf<String?>(null) }
    var switching by remember(id) { mutableStateOf(false) } // from the tap until the processor lists the switch
    val processor = produceState<NoteProcessor?>(null) { value = withContext(Dispatchers.IO) { ParlaService.noteProcessor(context) } }.value
    val regenerating by remember(processor) { processor?.regenerating ?: MutableStateFlow(emptySet()) }.collectAsStateWithLifecycle()
    val kindFailures by remember(processor) { processor?.kindFailed ?: MutableStateFlow(emptySet()) }.collectAsStateWithLifecycle()
    val working by remember(processor) { processor?.working ?: MutableStateFlow(emptySet()) }.collectAsStateWithLifecycle()
    var rename by remember { mutableStateOf<String?>(null) }
    var delete by remember { mutableStateOf(false) }
    var details by remember { mutableStateOf(false) }
    var kinds by remember { mutableStateOf(false) }
    BackHandler(enabled = open != null) { open = null } // a proof closes before the note does

    // Playback: one screen-owned player inside one chunk; it stops when the screen is left, the app is backgrounded or a note records.
    val player = remember { AndroidRecoveryPlayer() }
    var playing by remember { mutableStateOf<String?>(null) }
    var clip by remember { mutableStateOf<File?>(null) }
    fun stop() { player.stop(); clip?.let(CaptureAudio::release); clip = null; playing = null }
    val lifecycle = LocalLifecycleOwner.current
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_STOP) stop() }
        lifecycle.lifecycle.addObserver(observer)
        onDispose { lifecycle.lifecycle.removeObserver(observer); stop() }
    }
    LaunchedEffect(live.recording) { if (live.recording) stop() }

    val state = loaded ?: run { Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = Primary800) }; return }
    val note = state.note; val transcript = state.transcript; val document = state.document
    val nowMs = System.currentTimeMillis(); val zone = ZoneId.systemDefault()
    val gone = NotesModel.audioGone(note, nowMs)
    LaunchedEffect(gone) { if (gone) stop() }
    val canPlay = NotesModel.canPlay(note, gone, live.recording)
    val starts = NoteExport.starts(transcript)
    val switchBusy = switching || id in regenerating
    val kindFailed = id in kindFailures
    val processing = NotesModel.processing(note, switchBusy || id in working)
    val banners = NotesModel.banners(note, transcript, document, gone, settings.notesRoute, provider, state.lost, state.interrupted, kindFailed)
    val retryStep = NotesModel.retryStep(note, transcript, document, if (gone) emptySet() else state.lost)
    fun switchKind(run: suspend (NoteProcessor) -> String?) {
        val p = processor ?: return
        switching = true
        scope.launch {
            val failed = try { withContext(Dispatchers.IO) { run(p) } } finally { switching = false }
            if (failed != null && id !in p.kindFailed.value) message(failed) // a failed switch has its banner; this is one that could not start
        }
    }
    val canSwitch = !switchBusy && settings.notesRoute != "off" && transcript?.lines?.isNotEmpty() == true &&
        (note.status == NoteStatus.ready || (note.status == NoteStatus.failed && note.failedStep == "notes"))
    fun io(block: suspend (NoteStore) -> Unit) { val s = store ?: return; scope.launch { withContext(Dispatchers.IO) { runCatching { block(s) } } } }

    fun play(key: String, audio: String, from: Long, to: Long?) {
        if (playing == key) { stop(); return }
        val s = store ?: return
        stop(); playing = key
        scope.launch {
            val file = NotesModel.clip(File(context.cacheDir, "audio"), { s.readChunk(id, NoteChunk(audio.removeSuffix(".wav").toInt(), 0, 0)) }, from, to)
            if (playing != key || file == null) { file?.let(CaptureAudio::release); if (playing == key) { playing = null; message("Couldn't play this audio.") }; return@launch }
            clip = file
            runCatching { player.play(file) { if (clip === file) stop() } }.onFailure { stop(); message("Couldn't play this audio.") }
        }
    }
    val export = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("text/markdown")) { uri ->
        uri ?: return@rememberLauncherForActivityResult
        val text = NoteExport.markdown(note, document, transcript)
        scope.launch {
            val saved = withContext(Dispatchers.IO) { runCatching { context.contentResolver.openOutputStream(uri, "wt")!!.use { it.write(text.toByteArray()) } }.isSuccess }
            message(if (saved) "Note exported" else "Export failed. Choose a writable destination.")
        }
    }

    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 4.dp, bottom = 32.dp)) {
        item { Column {
            Text(NoteExport.title(note), Modifier.fillMaxWidth().clickable(onClickLabel = "Rename") { rename = NoteExport.title(note) }.padding(top = 6.dp, bottom = 4.dp),
                fontSize = 23.sp, lineHeight = 28.sp, fontWeight = FontWeight.Bold, color = NoteInk)
            Text(NotesModel.facts(note, document, nowMs, zone).joinToString("   "), color = NoteSoft, fontSize = 13.sp, lineHeight = 18.sp)
            if (switchBusy) Text("Writing notes…", color = NoteSoft, fontSize = 13.sp)
            else if (note.status != NoteStatus.ready && note.status != NoteStatus.failed) NotesModel.status(note)?.let { Text("$it…", color = NoteSoft, fontSize = 13.sp) }
            Row(Modifier.fillMaxWidth().padding(top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                Box {
                    OutlinedButton(onClick = { kinds = true }, enabled = canSwitch, contentPadding = PaddingValues(horizontal = 12.dp)) {
                        Text(NoteKind.named(document?.kind ?: note.kind)?.name ?: "Kind", fontSize = 14.sp); Text(" ▾", fontSize = 12.sp)
                    }
                    DropdownMenu(kinds, { kinds = false }) {
                        (listOf<NoteKind?>(null) + NoteKind.all).forEach { kind ->
                            DropdownMenuItem(text = { Text((kind?.name ?: "Auto") + if (note.kindChosen == kind?.id) "  ✓" else "") }, onClick = {
                                kinds = false; switchKind { p -> NotesModel.switchKind(id, kind?.id, p::regenerate) }
                            })
                        }
                    }
                }
                Spacer(Modifier.weight(1f))
                // Copy and Share wait for this note's read, so they never leave out its content.
                TextButton(onClick = { onCopy(NoteExport.notes(note, document, transcript)) }) { Text("Copy") }
                TextButton(onClick = {
                    val text = NoteExport.markdown(note, document, transcript)
                    NotesModel.shareRefusal(text)?.let(message) ?: runCatching {
                        context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text), "Share note"))
                    }.onFailure { message("Could not share this note. Try Export.") }
                }) { Text("Share") }
                Box {
                    IconButton(onClick = { details = true }) { Icon(painterResource(R.drawable.ic_bar_menu), "More options", Modifier.size(24.dp), tint = M3Gray) }
                    DropdownMenu(details, { details = false }) {
                        DropdownMenuItem(text = { Text("Export") }, onClick = { details = false; export.launch(NoteExport.title(note).replace(Regex("[^A-Za-z0-9 ,._-]"), "").trim().ifEmpty { "Note" }.take(80) + ".md") })
                        // Keep audio and Delete wait while this note records or is worked on now; a queued note's Delete leaves the queue first.
                        if (!gone) DropdownMenuItem(text = { Text("Keep audio") }, enabled = !processing,
                            trailingIcon = { Checkbox(note.audioKept, null, enabled = !processing) }, onClick = { details = false; stop(); io { it.setKeepAudio(id, !note.audioKept) } })
                        if (processing) DropdownMenuItem(text = { Text(NotesModel.WAIT) }, onClick = {}, enabled = false)
                        if (!gone && !note.audioKept) note.audioExpires?.let { DropdownMenuItem(text = { Text("Audio is removed on " + NoteExport.format(it, "d MMM yyyy", zone)) }, onClick = {}, enabled = false) }
                        (NotesModel.writtenBy(document) + listOfNotNull(NotesModel.dropped(document))).forEach { DropdownMenuItem(text = { Text(it) }, onClick = {}, enabled = false) }
                        if (state.previous && !switchBusy) DropdownMenuItem(text = { Text("Restore previous") }, onClick = { details = false; io { NotesModel.restorePrevious(it, id) } })
                        DropdownMenuItem(text = { Text("Delete note", color = if (processing) NoteSoft else MaterialTheme.colorScheme.error) }, enabled = !processing,
                            onClick = { details = false; delete = true })
                    }
                }
            }
        } }
        items(banners) { banner ->
            Row(Modifier.fillMaxWidth().padding(top = 10.dp).clip(RoundedCornerShape(10.dp)).background(NoteWarn).padding(horizontal = 11.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(banner.title, fontSize = 13.sp, lineHeight = 18.sp, fontWeight = FontWeight.SemiBold, color = NoteInk)
                    banner.detail?.let { Text(it, fontSize = 13.sp, lineHeight = 18.sp, color = NoteInk) }
                }
                if (banner.retry && (banner.title == NotesModel.KIND_FAILED || retryStep != null)) TextButton(onClick = {
                    if (banner.title == NotesModel.KIND_FAILED) store?.let { s -> switchKind { p -> NotesModel.retryKind(s, id, p::regenerate) } }
                    else retryStep?.let { step -> io { NotesModel.retry(it, id, step); ParlaService.noteProcessor(context).kick(id) } }
                }, enabled = !switchBusy) { Text("Retry") }
            }
        }
        item {
            Row(Modifier.fillMaxWidth().padding(top = 12.dp, bottom = 4.dp).clip(RoundedCornerShape(9.dp)).background(Color(0x121A1A1A)).padding(2.dp)) {
                NoteTab.entries.forEach { t ->
                    Text(t.name, Modifier.weight(1f).clip(RoundedCornerShape(7.dp)).background(if (tab == t) Color.White else Color.Transparent)
                        .clickable { tab = t }.padding(vertical = 6.dp).semantics { selected = tab == t; role = Role.Tab },
                        color = if (tab == t) NoteInk else NoteSoft, fontSize = 13.sp, fontWeight = if (tab == t) FontWeight.SemiBold else FontWeight.Normal,
                        textAlign = androidx.compose.ui.text.style.TextAlign.Center)
                }
            }
        }
        if (tab == NoteTab.Notes) {
            NoteExport.visibleSections(document, starts).forEach { section ->
                if (section.heading != null) item { Text(section.heading, Modifier.padding(top = 14.dp), color = NoteSoft, fontSize = 13.sp, fontWeight = FontWeight.SemiBold) }
                items(section.items) { item -> Column {
                    val key = "${section.id}-${item.id}"
                    val proof = if (open == key) transcript?.let { NotesModel.proof(item, it, note.durationMs) } else null
                    NoteItemRow(item, starts, transcript?.let { NotesModel.speaker(item, it) }, open == key, checked = item.id in note.checked, onToggle = {
                        io { s -> s.update(id) { r -> r.copy(checked = if (item.id in r.checked) r.checked - item.id else r.checked + item.id) } }
                    }, onOpen = { open = if (open == key) null else key })
                    if (proof != null) ProofCard(proof, transcript?.approximate == true, playing == key, canPlay, gone, live.recording, note.durationMs) {
                        play(key, proof.audio, proof.from, proof.to)
                    }
                } }
            }
        } else {
            items(transcript?.lines.orEmpty(), key = { "l-${it.id}" }) { line -> Column {
                val key = "line-${line.id}"
                Row(Modifier.fillMaxWidth().clickable(enabled = canPlay, onClickLabel = if (playing == key) "Stop" else "Play") { play(key, line.audio, line.offset, null) }
                    .padding(vertical = 8.dp)) {
                    Text(NoteExport.clock(line.start), Modifier.width(52.dp), color = if (playing == key) Primary800 else NoteSoft, fontSize = 12.sp, lineHeight = 22.sp)
                    Text(NoteTranscript.speaker(line.track, transcript?.speakers.orEmpty()) + line.text, fontFamily = Garamond, fontSize = 17.sp, lineHeight = 23.sp, color = NoteInk)
                }
                HorizontalDivider(color = NoteLine)
            } }
        }
    }
    rename?.let { draft ->
        AlertDialog(onDismissRequest = { rename = null }, shape = RoundedCornerShape(16.dp), containerColor = Color.White,
            title = { Text("Rename note", style = TranscriptStyle) },
            text = { OutlinedTextField(draft, { rename = it.take(200) }, singleLine = true, textStyle = BodyStyle) },
            confirmButton = { TextButton(onClick = { val title = draft.trim(); rename = null; io { it.update(id) { r -> r.copy(title = title, titleEdited = true) } } }, enabled = draft.isNotBlank()) { Text("Save") } },
            dismissButton = { TextButton(onClick = { rename = null }) { Text("Cancel", color = M3Gray) } })
    }
    if (delete) AlertDialog(onDismissRequest = { delete = false }, shape = RoundedCornerShape(16.dp), containerColor = Color.White,
        text = { Text("Delete this note and its recording? This can't be undone.", style = TranscriptStyle) },
        confirmButton = { TextButton(onClick = {
            delete = false; stop()
            scope.launch {
                val deleted = withContext(Dispatchers.IO) { runCatching { ParlaService.noteProcessor(context).remove(id) }.isSuccess }
                if (deleted) onGone() else message("Couldn't finish deleting. Try again.")
            }
        }) { Text("Delete", color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton(onClick = { delete = false }) { Text("Cancel", color = M3Gray) } })
}

/** Lane 06's item types: prose as paragraphs, points and questions as bullet lines, quotes in the serif face under their speaker,
 *  tasks as checkbox lines with owner and due after them. Every item keeps its time and opens its proof. */
@Composable private fun NoteItemRow(item: NoteDocument.Item, starts: Map<Long, Long>, speaker: String?, open: Boolean, checked: Boolean, onToggle: () -> Unit, onOpen: () -> Unit) = Column {
    val prose = item.type == "prose"; val quote = item.type == "quote"; val done = item.type == "task" && checked
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        when (item.type) {
            // One toggle node: TalkBack reads the task, "checkbox" and its state.
            "task" -> Box(Modifier.size(36.dp).toggleable(checked, role = Role.Checkbox, onValueChange = { onToggle() }).semantics { contentDescription = item.text },
                contentAlignment = Alignment.Center) { Checkbox(checked, null) }
            "point", "question" -> { Box(Modifier.size(5.dp).clip(CircleShape).background(NoteInk)); Spacer(Modifier.width(10.dp)) }
        }
        Row(Modifier.weight(1f).clickable(onClickLabel = if (open) "Close source" else "Open source", onClick = onOpen).padding(vertical = if (prose) 6.dp else 9.dp)
            .clearAndSetSemantics { contentDescription = NotesModel.spoken(item, starts); role = Role.Button }, verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                if (quote && speaker != null) Text(speaker, color = NoteSoft, fontSize = 11.5.sp, fontWeight = FontWeight.SemiBold)
                val said = "Not said."
                val text = androidx.compose.ui.text.buildAnnotatedString {
                    if (quote) append("“${item.text}”")
                    else if (item.type == "question" && item.text.endsWith(said)) {
                        append(item.text.dropLast(said.length)); withStyle(SpanStyle(color = NoteSoft)) { append(said) }
                    } else append(item.text)
                }
                Text(text, fontFamily = if (quote) Garamond else null, fontSize = if (prose || quote) 15.5.sp else 14.5.sp, lineHeight = if (prose || quote) 23.sp else 20.sp,
                    color = if (done) NoteSoft else NoteInk, textDecoration = if (done) androidx.compose.ui.text.style.TextDecoration.LineThrough else null)
                val who = listOfNotNull(item.owner, item.due).joinToString(", ")
                if (item.type == "task" && who.isNotEmpty()) Text(who, color = NoteSoft, fontSize = 12.sp, lineHeight = 16.sp)
            }
            Spacer(Modifier.width(10.dp))
            Text("▶ " + NoteExport.clock(NoteExport.start(item, starts) ?: 0), Modifier.clip(RoundedCornerShape(11.dp)).background(if (open) NoteInk else Color.Transparent)
                .border(1.dp, if (open) NoteInk else NoteLine, RoundedCornerShape(11.dp)).padding(horizontal = 8.dp, vertical = 2.dp),
                color = if (open) Color.White else NoteSoft, fontSize = 11.5.sp)
        }
    }
    if (!prose) HorizontalDivider(color = NoteLine)
}

@Composable private fun ProofCard(proof: NoteProof, approximate: Boolean, playing: Boolean, canPlay: Boolean, gone: Boolean, recording: Boolean, durationMs: Long, onPlay: () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(top = 6.dp, bottom = 10.dp).clip(RoundedCornerShape(12.dp)).background(Color.White).padding(horizontal = 12.dp, vertical = 11.dp)) {
        proof.lines.forEach { line ->
            Text((if (approximate) "about " else "") + NoteExport.clock(line.start), color = NoteSoft, fontSize = 11.5.sp)
            Text(line.text, fontFamily = Garamond, fontSize = 16.sp, lineHeight = 22.sp, color = NoteInk)
        }
        if (!gone) Row(Modifier.padding(top = 10.dp), verticalAlignment = Alignment.CenterVertically) { // else the banner says the audio is gone
            Box(Modifier.size(28.dp).clip(CircleShape).background(if (canPlay) NoteInk else NoteLine).clickable(enabled = canPlay, onClick = onPlay)
                .semantics { contentDescription = if (playing) "Stop" else "Play from ${NoteExport.clock(proof.lines.first().start)}"; role = Role.Button }, contentAlignment = Alignment.Center) {
                Text(if (playing) "■" else "▶", color = Color.White, fontSize = 10.sp)
            }
            Spacer(Modifier.width(9.dp))
            Row(Modifier.weight(1f).height(20.dp).clearAndSetSemantics {}, horizontalArrangement = Arrangement.spacedBy(2.dp), verticalAlignment = Alignment.CenterVertically) {
                repeat(44) { i ->
                    val at = (i + 0.5) / 44; val on = at >= proof.position.start - 0.5 / 44 && at <= proof.position.endInclusive + 0.5 / 44
                    val h = (20 + kotlin.math.abs(kotlin.math.sin(i * 1.7) * 48 + kotlin.math.sin(i * 0.37) * 32)).coerceAtMost(100.0) / 100
                    Box(Modifier.weight(1f).fillMaxHeight(h.toFloat()).clip(RoundedCornerShape(1.dp)).background(if (on) NoteInk else Color(0x291A1A1A)))
                }
            }
            Spacer(Modifier.width(9.dp))
            Text(if (recording) NotesModel.WAIT else "${maxOf(1, (proof.to - proof.from + 999) / 1000)} sec", color = NoteSoft, fontSize = 11.5.sp)
        }
    }
}
