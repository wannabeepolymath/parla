import Foundation

/// The ten built-in kinds of note. Kinds are data: adding a kind is adding a row.
/// `fixtures/notes-v1.json` `kinds` holds the same table for the Kotlin port; keep them equal.
public struct NoteKind: Codable, Equatable, Sendable {
    public struct Section: Codable, Equatable, Sendable {
        public let id: String, heading: String, type: String, showsHeading: Bool
        public init(id: String, heading: String, type: String, showsHeading: Bool) {
            self.id = id; self.heading = heading; self.type = type; self.showsHeading = showsHeading
        }
    }
    public let id: String, name: String, guidance: String, sections: [Section]
    public init(id: String, name: String, guidance: String, sections: [Section]) {
        self.id = id; self.name = name; self.guidance = guidance; self.sections = sections
    }

    /// Display order. Each guidance sentence goes into the prompt and never asks for anything beyond the recording.
    public static let all: [NoteKind] = [
        kind("meeting", "Meeting", "Record what was decided, who agreed to do what, and what is still open.",
             s("summary", "Summary", "prose"), s("decisions", "Decisions", "point"), s("actions", "Action items", "task"),
             s("risks", "Risks", "point"), s("questions", "Open questions", "question")),
        kind("oneOnOne", "One-on-one",
             "Keep each update and piece of feedback with the person who gave it, and list only actions someone agreed to take.",
             s("summary", "Summary", "prose"), s("updates", "Updates", "point"), s("feedback", "Feedback", "point"),
             s("actions", "Action items", "task"), s("next", "For next time", "point")),
        kind("client", "Client call", "Keep each side's needs and promises apart, and copy prices, amounts and dates exactly as spoken.",
             s("summary", "Summary", "prose"), s("needs", "What they need", "point"), s("terms", "Budget and timeline", "point"),
             s("concerns", "Concerns", "point"), s("ours", "We promised", "task"), s("theirs", "They promised", "task"),
             s("next", "Next step", "point")),
        kind("interview", "Interview", "Copy quotes word for word, and describe problems in the speaker's terms without judging them.",
             s("summary", "Summary", "prose"), s("background", "Background", "point"), s("said", "In their words", "quote"),
             s("problems", "Problems they described", "point"), s("questions", "Follow-up questions", "question")),
        kind("lecture", "Lecture",
             "Record only the ideas, definitions and examples the speaker gave; do not add explanations or study questions.",
             s("summary", "Summary", "prose"), s("ideas", "Key ideas", "point"), s("terms", "Definitions", "point"),
             s("examples", "Examples", "point"), s("unclear", "Unclear or missed", "question")),
        kind("appointment", "Appointment", "Copy medicine names, doses and numbers exactly as spoken. Do not interpret or advise.",
             s("summary", "Summary", "prose"), s("said", "What was said", "point"), s("todo", "What to do", "task"),
             s("numbers", "Medicines, doses and numbers", "point"), s("ask", "To ask next time", "question")),
        kind("brainstorm", "Brainstorm",
             "Record every idea as it was said, including ones that were set aside, without ranking them or adding new ones.",
             s("summary", "Summary", "prose"), s("ideas", "Ideas", "point"), s("concerns", "Concerns", "point"), s("try", "To try", "task")),
        kind("journal", "Journal",
             "Write in the speaker's own voice and keep their feelings as they said them, with no advice or interpretation.",
             s("entry", "Today", "prose", showsHeading: false), s("mind", "On my mind", "point"), s("todo", "To do", "task")),
        kind("quickThought", "Quick thought",
             "Restate the thought briefly in the speaker's words, and add a to-do only if they said they would do it.",
             s("thought", "Thought", "prose", showsHeading: false), s("todo", "To do", "task")),
        kind("todo", "To-do list", "List each task the speaker said as its own item, with any date exactly as spoken.",
             s("tasks", "Tasks", "task")),
    ]

    public static func named(_ id: String) -> NoteKind? { all.first { $0.id == id } }

    public static func newTemplate() -> NoteKind { .init(id: "", name: "", guidance: "", sections: []) }
    public func validatedTemplate(others: [NoteKind] = []) throws -> NoteKind { self }
    public func prompted() -> NoteKind { self }

    private static func kind(_ id: String, _ name: String, _ guidance: String, _ sections: Section...) -> NoteKind {
        NoteKind(id: id, name: name, guidance: guidance, sections: sections)
    }
    private static func s(_ id: String, _ heading: String, _ type: String, showsHeading: Bool = true) -> Section {
        Section(id: id, heading: heading, type: type, showsHeading: showsHeading)
    }
}
