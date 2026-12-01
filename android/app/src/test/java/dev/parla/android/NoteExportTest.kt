package dev.parla.android

import java.time.ZoneOffset
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test

/** Lane 07's NoteExportTests on Android: the same Markdown shape and the same literal escaping. */
class NoteExportTest {
    private val utc = ZoneOffset.UTC
    /** 28 Nov 2026, 15:10 UTC, in nanoseconds. */
    private val created = 1_795_878_600L * 1_000_000_000
    private fun line(id: Int, start: Long, track: Int, text: String) = NoteTranscript.Line(id, track, start, start + 2_000, text, "00000.wav", start)
    private val transcript = NoteTranscript(listOf(
        line(1, 724_000, 1, "If legal signs off by Thursday, we can go live Friday."),
        line(2, 731_000, 0, "Okay, Friday then."),
        line(3, 1_900_000, 0, "I'll send the revised quote by Wednesday.")), emptyList(), true, listOf("You", "Others"))
    private fun record(checked: List<String> = emptyList(), title: String = "Pricing call") = NoteRecord(UUID.randomUUID(), created,
        listOf(NoteSource("Microphone", "microphone"), NoteSource("Zoom", "application")), NoteStatus.ready, "off", true,
        title = title, durationMs = 2_520_000, kind = "meeting", checked = checked)
    private val decision = NoteDocument.Item("point", "Launch moves to Friday, only if legal approves", null, null, listOf(2L, 1L))
    private val task = NoteDocument.Item("task", "Send the revised quote", "You", "Wednesday", listOf(3L))
    private fun document(sections: List<NoteDocument.Section>, route: String = "off", model: String = "") =
        NoteDocument("meeting", "Pricing call", sections, route, model, 0, 0, emptyList())

    @Test fun markdownShape() {
        val text = NoteExport.markdown(record(), document(listOf(NoteDocument.Section("decisions", listOf(decision)), NoteDocument.Section("actions", listOf(task)))),
            transcript, utc)
        assertEquals("""
            # Pricing call

            28 Nov 2026, 3:10 PM · 42 min · Mic and Zoom · Notes written on this phone

            ## Decisions

            - Launch moves to Friday, only if legal approves [12:04]

            ## Action items

            - [ ] Send the revised quote (You, Wednesday) [31:40]

            ## Transcript

            [12:04] Others: If legal signs off by Thursday, we can go live Friday.
            [12:11] You: Okay, Friday then.
            [31:40] You: I'll send the revised quote by Wednesday.

        """.trimIndent(), text)
    }

    @Test fun tasksRenderCheckedState() {
        val other = NoteDocument.Item("task", "Check with legal", null, null, listOf(1L))
        val text = NoteExport.notes(record(checked = listOf(task.id)), document(listOf(NoteDocument.Section("actions", listOf(task, other)))), transcript, utc)
        assertTrue(text.contains("- [x] Send the revised quote (You, Wednesday) [31:40]\n"))
        assertTrue(text.contains("- [ ] Check with legal [12:04]\n"))
        assertFalse("Copy takes the notes part only", text.contains("## Transcript"))
    }

    @Test fun emptySectionsOmitted() {
        val unproven = NoteDocument.Item("point", "Cites a line that is not there", null, null, listOf(9L))
        val text = NoteExport.notes(record(), document(listOf(NoteDocument.Section("decisions", emptyList()), NoteDocument.Section("risks", listOf(unproven)),
            NoteDocument.Section("actions", listOf(task)))), transcript, utc)
        assertFalse(text.contains("## Decisions")); assertFalse(text.contains("## Risks"))
        assertFalse("an item is shown only if every line it cites exists", text.contains("Cites a line"))
        assertTrue(text.contains("## Action items"))
    }

    @Test fun literalContentIsEscaped() {
        val hostile = record(title = "# Owned\n<script>alert(1)</script>")
        val point = NoteDocument.Item("point", "*bold* [link](http://x) `code` &amp; a_b", null, null, listOf(1L))
        val listy = NoteDocument.Item("point", "- nested\n\n> quote", null, null, listOf(1L))
        val numbered = NoteDocument.Item("point", "1. not a list", null, null, listOf(1L))
        val ship = NoteDocument.Item("task", "Ship", "Ann\n## Bob", "<b>Fri</b> | ~soon~", listOf(1L))
        val lines = NoteTranscript(listOf(line(1, 0, 0, "# not a heading\n- nor a list <img src=x>")), emptyList(), true, listOf("You"))
        val text = NoteExport.markdown(hostile, document(listOf(NoteDocument.Section("decisions", listOf(point, listy, numbered)), NoteDocument.Section("actions", listOf(ship)))), lines, utc)
        assertTrue(text, text.startsWith("# \\# Owned \\<script\\>alert(1)\\</script\\>\n\n"))
        assertTrue(text, text.contains("- \\*bold\\* \\[link\\](http://x) \\`code\\` \\&amp; a\\_b [0:00]\n"))
        assertTrue(text, text.contains("- \\- nested \\> quote [0:00]\n"))
        assertTrue(text, text.contains("- 1\\. not a list [0:00]\n"))
        assertTrue(text, text.contains("- [ ] Ship (Ann ## Bob, \\<b\\>Fri\\</b\\> \\| \\~soon\\~) [0:00]\n"))
        assertTrue(text, text.contains("[0:00] You: \\# not a heading - nor a list \\<img src=x\\>\n"))
        assertEquals("only the title and three real headings", 4, text.split("\n").count { it.startsWith("#") })
    }

    /** Only where the shown notes were written, from notes.json: no historical claim, and the provider is never named. */
    @Test fun processedDescribesOnlyTheShownNotes() {
        assertNull("no notes, no claim", NoteExport.processed(null))
        assertFalse(NoteExport.notes(record().copy(route = "provider"), null, transcript, utc).contains("Notes written"))
        assertEquals("Notes written on this phone", NoteExport.processed(document(emptyList())))
        val provided = document(emptyList(), route = "provider", model = "claude-haiku-4-5")
        assertEquals("Notes written by your AI provider", NoteExport.processed(provided))
        assertTrue(NoteExport.notes(record(), provided, transcript, utc).contains("· Notes written by your AI provider\n"))
    }

    @Test fun lengthsClocksAndUntitledNotes() {
        assertEquals(listOf("38 sec", "42 min", "1 h", "1 h 12 min"), listOf(38_000L, 2_520_000L, 3_600_000L, 4_320_000L).map(NoteExport::length))
        assertEquals("0:00", NoteExport.clock(-5))
        assertEquals("Note, 28 Nov, 3:10 PM", NoteExport.title(record(title = ""), utc))
        assertTrue(NoteExport.notes(record(title = ""), null, null, utc).startsWith("# Note, 28 Nov, 3:10 PM\n"))
    }
}
