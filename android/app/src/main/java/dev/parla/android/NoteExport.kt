package dev.parla.android

import java.text.BreakIterator
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

/** Markdown for Copy, Share and Export, plus the small text pieces the notes screens share with it: the Kotlin twin of Swift `NoteExport`. */
internal object NoteExport {
    data class Visible(val id: String, val heading: String?, val items: List<NoteDocument.Item>)

    /** Title, facts line, sections as `##`, then `## Transcript`. Every generated or user text is kept literal. */
    fun markdown(record: NoteRecord, document: NoteDocument?, transcript: NoteTranscript?, zone: ZoneId = ZoneId.systemDefault()): String {
        val plain = transcript?.let { t -> t.copy(lines = t.lines.map { it.copy(text = literal(it.text)) }, speakers = t.speakers.map(::literal)).plainText }
        return notes(record, document, transcript, zone) + "\n## Transcript\n\n" + plain.orEmpty() + "\n"
    }

    /** The notes part only: what Copy puts on the clipboard. */
    fun notes(record: NoteRecord, document: NoteDocument?, transcript: NoteTranscript?, zone: ZoneId = ZoneId.systemDefault()): String {
        val out = StringBuilder("# ${literal(title(record, zone))}\n\n")
        out.append(listOfNotNull(date(record.created, zone), length(record.durationMs), sources(record.sources), processed(document)).joinToString(" · ", transform = ::literal)).append("\n")
        val starts = starts(transcript)
        for (section in visibleSections(document, starts)) {
            if (!section.heading.isNullOrEmpty()) out.append("\n## ${literal(section.heading)}\n")
            out.append("\n").append(section.items.joinToString("\n") { item ->
                val box = if (item.type == "task") (if (item.id in record.checked) "[x] " else "[ ] ") else ""
                val extra = listOfNotNull(item.owner, item.due).map(::literal)
                val text = if (item.type == "quote") "“${literal(item.text)}”" else literal(item.text)
                "- $box$text${if (extra.isEmpty()) "" else " (${extra.joinToString(", ")})"} [${clock(start(item, starts) ?: 0)}]"
            }).append("\n")
        }
        return out.toString()
    }

    /**
     * One line of literal text: whitespace runs (newlines too) become one space, Markdown and HTML characters are
     * backslash-escaped, and a leading block marker (`#`, `>`, `-`, `+`, `=`, `1.`) cannot start a block. Walks graphemes, as Swift's Characters.
     */
    fun literal(text: String): String {
        val flat = graphemes(text).fold(mutableListOf(StringBuilder())) { words, g ->
            if (g[0].swiftSpace()) { if (words.last().isNotEmpty()) words += StringBuilder() } else words.last().append(g); words
        }.filter { it.isNotEmpty() }.joinToString(" ")
        val out = StringBuilder(); var digits = true
        graphemes(flat).forEachIndexed { index, c ->
            if (c.length == 1 && ("\\`*_[]<>&|~".contains(c) || (index == 0 && "#>-+=".contains(c)) || (digits && index > 0 && ".)".contains(c)))) out.append('\\')
            digits = digits && c.length == 1 && c[0] in '0'..'9'
            out.append(c)
        }
        return out.toString()
    }

    private fun graphemes(text: String): List<String> {
        val breaks = BreakIterator.getCharacterInstance().apply { setText(text) }
        val out = mutableListOf<String>(); var from = breaks.first()
        while (true) { val to = breaks.next(); if (to == BreakIterator.DONE) return out; out += text.substring(from, to); from = to }
    }

    /** Line id to its start, in ms. */
    fun starts(transcript: NoteTranscript?): Map<Long, Long> = transcript?.lines.orEmpty().reversed().associate { it.id.toLong() to it.start }

    /** Sections in kind order with their display heading (null when the kind hides it). An item is kept only when every
     *  line it cites exists; a section left with no items is omitted. */
    fun visibleSections(document: NoteDocument?, starts: Map<Long, Long>): List<Visible> {
        document ?: return emptyList()
        val kind = NoteKind.named(document.kind)
        return document.sections.mapNotNull { section ->
            val items = section.items.filter { item -> item.lines.isNotEmpty() && item.lines.all { it in starts } }
            if (items.isEmpty()) return@mapNotNull null
            val definition = kind?.sections?.firstOrNull { it.id == section.id }
            Visible(section.id, if (definition != null) definition.heading.takeIf { definition.showsHeading } else section.id, items)
        }
    }

    /** The start of the item's first cited line, in ms. */
    fun start(item: NoteDocument.Item, starts: Map<Long, Long>): Long? = item.lines.mapNotNull { starts[it] }.minOrNull()

    /** `m:ss`, the same clock as `NoteTranscript.plainText`. */
    fun clock(ms: Long): String = NoteTranscript.clock(maxOf(0, ms))

    /** "38 sec", "42 min", "1 h 12 min". */
    fun length(ms: Long): String {
        val seconds = maxOf(0, ms) / 1000
        if (seconds < 60) return "$seconds sec"
        val minutes = seconds / 60
        if (minutes < 60) return "$minutes min"
        return if (minutes % 60 == 0L) "${minutes / 60} h" else "${minutes / 60} h ${minutes % 60} min"
    }

    /** "Mic", "Zoom" or "Mic and Zoom". */
    fun sources(sources: List<NoteSource>): String =
        sources.map { if (it.kind == "microphone") "Mic" else it.label }.ifEmpty { listOf("Mic") }.joinToString(" and ")

    /** Where the shown notes were written, from notes.json alone; null without notes. No historical claim, and notes.json
     *  does not record the provider, so it is never named. */
    fun processed(document: NoteDocument?): String? =
        document?.let { if (it.route == "provider") "Notes written by your AI provider" else "Notes written on this phone" }

    /** The note's title, or for a note processing left untitled, its date: "Note, 28 Nov, 3:10 PM". */
    fun title(record: NoteRecord, zone: ZoneId = ZoneId.systemDefault()) = record.title.ifEmpty { "Note, " + format(record.created, "d MMM, h:mm a", zone) }

    /** "28 Nov 2026, 3:10 PM". */
    fun date(created: Long, zone: ZoneId = ZoneId.systemDefault()) = format(created, "d MMM yyyy, h:mm a", zone)

    /** [created] is nanoseconds since 1970. */
    fun format(created: Long, pattern: String, zone: ZoneId): String =
        DateTimeFormatter.ofPattern(pattern, Locale.US).withZone(zone).format(Instant.ofEpochMilli(created / 1_000_000))
}
