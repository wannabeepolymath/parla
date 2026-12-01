package dev.parla.android

import org.junit.Assert.*
import org.junit.Test

class NoteKindsTest {
    @Test fun tableEqualsTheSharedFixture() = with(NotesFixture) {
        val fixture = json.getJSONArray("kinds").objects().map { k ->
            NoteKind(k.getString("id"), k.getString("name"), k.getString("guidance"), k.getJSONArray("sections").objects().map {
                NoteKind.Section(it.getString("id"), it.getString("heading"), it.getString("type"), it.getBoolean("showsHeading"))
            })
        }
        assertEquals(10, fixture.size)
        assertEquals(fixture, NoteKind.all)
    }

    @Test fun everySectionTypeIsKnownAndIdsAreUnique() {
        assertEquals(NoteKind.all.size, NoteKind.all.map { it.id }.toSet().size)
        for (kind in NoteKind.all) {
            assertEquals(kind.id, kind.sections.size, kind.sections.map { it.id }.toSet().size)
            assertTrue(kind.id, kind.sections.all { it.type in setOf("prose", "point", "task", "quote", "question") })
        }
        assertEquals("meeting", NoteKind.named("meeting")?.id)
        assertNull(NoteKind.named("podcast"))
    }
}
