package dev.parla.android

import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

/** One note's `transcript.json`, the Kotlin twin of Swift `NoteTranscript` (`fixtures/notes-v1.json` `transcriptCases`). Times are ms from the recording start. */
internal data class NoteTranscript(val lines: List<Line>, val gaps: List<Gap>, val approximate: Boolean, val speakers: List<String>) {
    /** [id] is 1-based in time order; [track] 0 is the microphone; [audio] is the chunk file name on the phone; [offset] is ms into it. */
    data class Line(val id: Int, val track: Int, val start: Long, val end: Long, val text: String, val audio: String, val offset: Long)
    /** [end] is null when something is missing and its length is unknown. */
    data class Gap(val track: Int, val start: Long, val end: Long?)
    /** [text] null: silent or no result. [cues] null: no timing ([Cue] times are 10 ms ticks from the chunk's first sample). [lost]: capture or recognition failed. */
    data class Chunk(val audio: String, val track: Int, val start: Long, val duration: Long, val text: String?, val cues: List<Cue>?, val lost: Boolean)

    /** "[12:04] You: text" per line; no speaker when [speakers] is empty (rule 7). */
    val plainText: String get() = lines.joinToString("\n") { "[${clock(it.start)}] ${speaker(it.track, speakers)}${it.text}" }

    fun encode(): String = JSONObject()
        .put("lines", JSONArray(lines.map { JSONObject().put("id", it.id).put("track", it.track).put("start", it.start).put("end", it.end)
            .put("text", it.text).put("audio", it.audio).put("offset", it.offset) }))
        .put("gaps", JSONArray(gaps.map { JSONObject().put("track", it.track).put("start", it.start).put("end", it.end ?: JSONObject.NULL) }))
        .put("approximate", approximate).put("speakers", JSONArray(speakers)).toString()

    companion object {
        const val MAXIMUM_LINES = 20_000

        /** Rules 1 to 7 of lane 04. */
        fun build(chunks: List<Chunk>, speakers: List<String>, measuredGaps: List<Gap>, approximate: Boolean): NoteTranscript {
            val drafts = mutableListOf<Line>(); val gaps = mutableListOf<Gap>()
            for (chunk in chunks) when {
                chunk.lost -> gaps += Gap(chunk.track, chunk.start, if (chunk.duration > 0) chunk.start + chunk.duration else null) // rule 4
                !chunk.cues.isNullOrEmpty() -> chunk.cues.mapTo(drafts) { // rule 1
                    Line(0, chunk.track, chunk.start + it.start * 10, chunk.start + it.end * 10, it.text, chunk.audio, it.start * 10)
                }
                chunk.text != null -> drafts += Line(0, chunk.track, chunk.start, chunk.start + chunk.duration, chunk.text, chunk.audio, 0) // rule 2; rule 3 is silence
            }
            // Rule 5: trim, drop blanks, order by (start, track) keeping input order for ties (a stable sort), number from 1.
            val ordered = drafts.map { it.copy(text = it.text.swiftTrim()) }.filter { it.text.isNotEmpty() }.sortedWith(compareBy({ it.start }, { it.track }))
            val lines = ordered.take(MAXIMUM_LINES).mapIndexed { i, line -> line.copy(id = i + 1) }
            if (ordered.size > MAXIMUM_LINES) gaps += Gap(0, lines.lastOrNull()?.end ?: 0, null)
            return NoteTranscript(lines, (gaps + measuredGaps).sortedBy { it.start }, approximate, speakers) // rule 6
        }

        fun decode(json: String): NoteTranscript {
            val o = JSONObject(json)
            fun JSONArray.objects() = (0 until length()).map { getJSONObject(it) }
            return NoteTranscript(
                o.getJSONArray("lines").objects().map { Line(it.getInt("id"), it.getInt("track"), it.getLong("start"), it.getLong("end"), it.getString("text"), it.getString("audio"), it.getLong("offset")) },
                o.getJSONArray("gaps").objects().map { Gap(it.getInt("track"), it.getLong("start"), if (it.isNull("end")) null else it.getLong("end")) },
                o.getBoolean("approximate"),
                o.getJSONArray("speakers").let { a -> (0 until a.length()).map { a.getString(it) } })
        }

        /** m:ss from ms; minutes pass 59. */
        internal fun clock(ms: Long): String = (ms / 1000).let { "${it / 60}:${String.format(Locale.ROOT, "%02d", it % 60)}" }
        internal fun speaker(track: Int, speakers: List<String>) = speakers.getOrNull(track)?.let { "$it: " } ?: ""
    }
}

/** Swift `whitespacesAndNewlines` and `Character.isWhitespace`: the Unicode White_Space property (Java's isWhitespace differs). */
internal fun Char.swiftSpace() = this in '\u0009'..'\u000D' || this == '\u0085' ||
    Character.getType(this).toByte().let { it == Character.SPACE_SEPARATOR || it == Character.LINE_SEPARATOR || it == Character.PARAGRAPH_SEPARATOR }
internal fun String.swiftTrim() = trim { it.swiftSpace() }
