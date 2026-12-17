package dev.parla.android

/** The ten built-in kinds of note: the Kotlin twin of Swift `NoteKind.all` (`fixtures/notes-v1.json` `kinds`). Adding a kind is adding a row. */
internal data class NoteKind(val id: String, val name: String, val guidance: String, val sections: List<Section>) {
    data class Section(val id: String, val heading: String, val type: String, val showsHeading: Boolean = true)

    companion object {
        private fun s(id: String, heading: String, type: String, showsHeading: Boolean = true) = Section(id, heading, type, showsHeading)

        /** Display order. Each guidance sentence goes into the prompt and never asks for anything beyond the recording. */
        val all = listOf(
            NoteKind("meeting", "Meeting", "Record what was decided, who agreed to do what, and what is still open.", listOf(
                s("summary", "Summary", "prose"), s("decisions", "Decisions", "point"), s("actions", "Action items", "task"),
                s("risks", "Risks", "point"), s("questions", "Open questions", "question"))),
            NoteKind("oneOnOne", "One-on-one",
                "Keep each update and piece of feedback with the person who gave it, and list only actions someone agreed to take.", listOf(
                s("summary", "Summary", "prose"), s("updates", "Updates", "point"), s("feedback", "Feedback", "point"),
                s("actions", "Action items", "task"), s("next", "For next time", "point"))),
            NoteKind("client", "Client call", "Keep each side's needs and promises apart, and copy prices, amounts and dates exactly as spoken.", listOf(
                s("summary", "Summary", "prose"), s("needs", "What they need", "point"), s("terms", "Budget and timeline", "point"),
                s("concerns", "Concerns", "point"), s("ours", "We promised", "task"), s("theirs", "They promised", "task"),
                s("next", "Next step", "point"))),
            NoteKind("interview", "Interview", "Copy quotes word for word, and describe problems in the speaker's terms without judging them.", listOf(
                s("summary", "Summary", "prose"), s("background", "Background", "point"), s("said", "In their words", "quote"),
                s("problems", "Problems they described", "point"), s("questions", "Follow-up questions", "question"))),
            NoteKind("lecture", "Lecture",
                "Record only the ideas, definitions and examples the speaker gave; do not add explanations or study questions.", listOf(
                s("summary", "Summary", "prose"), s("ideas", "Key ideas", "point"), s("terms", "Definitions", "point"),
                s("examples", "Examples", "point"), s("unclear", "Unclear or missed", "question"))),
            NoteKind("appointment", "Appointment", "Copy medicine names, doses and numbers exactly as spoken. Do not interpret or advise.", listOf(
                s("summary", "Summary", "prose"), s("said", "What was said", "point"), s("todo", "What to do", "task"),
                s("numbers", "Medicines, doses and numbers", "point"), s("ask", "To ask next time", "question"))),
            NoteKind("brainstorm", "Brainstorm",
                "Record every idea as it was said, including ones that were set aside, without ranking them or adding new ones.", listOf(
                s("summary", "Summary", "prose"), s("ideas", "Ideas", "point"), s("concerns", "Concerns", "point"), s("try", "To try", "task"))),
            NoteKind("journal", "Journal",
                "Write in the speaker's own voice and keep their feelings as they said them, with no advice or interpretation.", listOf(
                s("entry", "Today", "prose", showsHeading = false), s("mind", "On my mind", "point"), s("todo", "To do", "task"))),
            NoteKind("quickThought", "Quick thought",
                "Restate the thought briefly in the speaker's words, and add a to-do only if they said they would do it.", listOf(
                s("thought", "Thought", "prose", showsHeading = false), s("todo", "To do", "task"))),
            NoteKind("todo", "To-do list", "List each task the speaker said as its own item, with any date exactly as spoken.", listOf(
                s("tasks", "Tasks", "task"))),
        )

        fun named(id: String) = all.firstOrNull { it.id == id }
    }
}
