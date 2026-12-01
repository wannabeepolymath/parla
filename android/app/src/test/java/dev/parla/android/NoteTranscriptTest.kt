package dev.parla.android

import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** Shared contract: `fixtures/notes-v1.json`, read the same way by the Swift tests. */
internal object NotesFixture {
    val json: JSONObject by lazy {
        val root = generateSequence(File(requireNotNull(System.getProperty("user.dir")))) { it.parentFile }.first { File(it, "fixtures/notes-v1.json").isFile }
        JSONObject(File(root, "fixtures/notes-v1.json").readText())
    }
    fun JSONArray.objects() = (0 until length()).map { getJSONObject(it) }
    fun JSONArray.strings() = (0 until length()).map { getString(it) }
    fun JSONObject.optionalString(key: String) = if (!has(key) || isNull(key)) null else getString(key)
    /** JSON value equality (key order and number width ignored). */
    fun plain(value: Any?): Any? = when (value) {
        is JSONObject -> value.keys().asSequence().associateWith { plain(value.get(it)) }
        is JSONArray -> (0 until value.length()).map { plain(value.get(it)) }
        is Number -> java.math.BigDecimal(value.toString())
        else -> value
    }
}

class NoteTranscriptTest {
    @Test fun everyTranscriptCaseMatchesTheFixture() {
        val cases = NotesFixture.json.getJSONArray("transcriptCases").let { a -> (0 until a.length()).map { a.getJSONObject(it) } }
        assertEquals(2, cases.size)
        for (case in cases) with(NotesFixture) {
            val chunks = case.getJSONArray("chunks").objects().map { c ->
                NoteTranscript.Chunk(c.getString("audio"), c.getInt("track"), c.getLong("start"), c.getLong("duration"), c.optionalString("text"),
                    if (c.isNull("cues")) null else c.getJSONArray("cues").objects().map { Cue(it.getString("text"), it.getLong("start"), it.getLong("end")) },
                    c.getBoolean("lost"))
            }
            val gaps = case.getJSONArray("measuredGaps").objects().map { NoteTranscript.Gap(it.getInt("track"), it.getLong("start"), if (it.isNull("end")) null else it.getLong("end")) }
            val built = NoteTranscript.build(chunks, case.getJSONArray("speakers").strings(), gaps, case.getBoolean("approximate"))
            val name = case.getString("name")
            assertEquals(name, plain(case.getJSONObject("expected")), plain(JSONObject(built.encode())))
            assertEquals(name, case.getString("plainText"), built.plainText)
            assertEquals(name, built, NoteTranscript.decode(built.encode()))
        }
    }

    @Test fun linesPastTheMaximumBecomeAnOpenGap() {
        val chunks = (0..NoteTranscript.MAXIMUM_LINES).map { NoteTranscript.Chunk("$it.wav", 0, it * 10L, 10, "w$it", null, false) }
        val t = NoteTranscript.build(chunks, emptyList(), emptyList(), false)
        assertEquals(NoteTranscript.MAXIMUM_LINES, t.lines.size)
        assertEquals(listOf(NoteTranscript.Gap(0, t.lines.last().end, null)), t.gaps)
    }

    @Test fun trimmingFollowsSwiftWhitespaceNotJava() {
        // U+00A0 and U+0085 are Swift whitespace; U+001F is not (Java's isWhitespace says the opposite for each).
        val t = NoteTranscript.build(listOf(NoteTranscript.Chunk("a.wav", 0, 0, 1000, " \u0085hi ", null, false),
            NoteTranscript.Chunk("b.wav", 0, 1000, 1000, "\u001fx", null, false)), emptyList(), emptyList(), false)
        assertEquals(listOf("hi", "\u001fx"), t.lines.map { it.text })
    }
}
