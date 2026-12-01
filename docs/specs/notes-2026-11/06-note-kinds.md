# Lane 06 — Note kinds (core)

Wave 1 · Risk: Low · Depends on: lane 05 (`NoteGenerator`, `NoteDocument`)

## Goal

Ten kinds of note, each with its own sections, in one shared layout. Parla picks the kind; the user
can change it on the finished note.

## What competitors do (from `docs/research/note-kinds-2026-11-28/summary.md`)

Evidence is from public help pages and vendor screenshots. Complete heading lists were mostly not
public, so the sections below are ours, not copies.

| Finding | What we take from it |
|---|---|
| Granola, Jamie, Otter, Fireflies and Notta put a template control on the finished note. | The kind menu sits on the note, not before recording. |
| Pocket has "Auto Detect"; Plaud has "Intelligent generation"; Jamie and Otter apply rules. | Parla picks the kind. No rules engine. |
| Most kinds change headings inside the same layout. Tasks, timestamps and transcript access are the real visual differences. | One layout. Five item types decide how a line is drawn. |
| AudioPen and Letterly give short memos prose, not sections. | Quick thought and Journal lead with prose. |
| Switching differs: Otter replaces, Notta adds another, Plaud asks, Jamie can restore the original. | Switching replaces, and one "Restore previous" is kept. |
| Notta needs 200 transcript characters; Notion needs one minute. | Under 200 characters there is no model call (lane 05). |
| Sales templates have the richest vocabulary (budget, authority, needs, timeline). | Client call has the most sections. |

Not verified anywhere public: whether user edits survive regeneration, and how libraries mark kinds.

## Decisions

- **Ten built-in kinds, no custom kinds in version 1.**
- **Kinds are data.** One table. Adding a kind is adding a row.
- **Auto.** The model picks from all ten. There is no duration rule.
- **Switching replaces the generated note** and keeps the previous one for a single undo.
- **Empty sections are not shown.** A meeting with no risks has no Risks heading.
- **Nothing generated beyond the recording.** No study questions, no suggested next steps.

## Item types

| Type | Drawn as | Extra fields |
|---|---|---|
| `prose` | a paragraph | — |
| `point` | a bullet line | — |
| `task` | a checkbox line; ticking it is stored in `note.json` `checked` | `owner`, `due` shown as plain text after the line |
| `quote` | the speaker's words in the serif face, with the speaker label | — |
| `question` | a bullet line; when the text ends with "Not said." that part is greyed | — |

Every item, whatever its type, shows its time and opens its proof.

## The kinds

Section order is display order. The id is what the model returns and what `notes.json` stores.

| Kind (id) | Sections: heading (id, type) |
|---|---|
| Meeting (`meeting`) | Summary (`summary`, prose) · Decisions (`decisions`, point) · Action items (`actions`, task) · Risks (`risks`, point) · Open questions (`questions`, question) |
| One-on-one (`oneOnOne`) | Summary (`summary`, prose) · Updates (`updates`, point) · Feedback (`feedback`, point) · Action items (`actions`, task) · For next time (`next`, point) |
| Client call (`client`) | Summary (`summary`, prose) · What they need (`needs`, point) · Budget and timeline (`terms`, point) · Concerns (`concerns`, point) · We promised (`ours`, task) · They promised (`theirs`, task) · Next step (`next`, point) |
| Interview (`interview`) | Summary (`summary`, prose) · Background (`background`, point) · In their words (`said`, quote) · Problems they described (`problems`, point) · Follow-up questions (`questions`, question) |
| Lecture (`lecture`) | Summary (`summary`, prose) · Key ideas (`ideas`, point) · Definitions (`terms`, point) · Examples (`examples`, point) · Unclear or missed (`unclear`, question) |
| Appointment (`appointment`) | Summary (`summary`, prose) · What was said (`said`, point) · What to do (`todo`, task) · Medicines, doses and numbers (`numbers`, point) · To ask next time (`ask`, question) |
| Brainstorm (`brainstorm`) | Summary (`summary`, prose) · Ideas (`ideas`, point) · Concerns (`concerns`, point) · To try (`try`, task) |
| Journal (`journal`) | Today (`entry`, prose) · On my mind (`mind`, point) · To do (`todo`, task) |
| Quick thought (`quickThought`) | Thought (`thought`, prose) · To do (`todo`, task) |
| To-do list (`todo`) | Tasks (`tasks`, task) |

A `prose` section holds at most three items per window; this is a writing rule in the prompt, not a
parse rule. A note built from several windows keeps every window's prose items (lane 05 merge), so a
long recording's Summary can be longer than three sentences. Nothing is cut, because cutting would
lose later windows. `Summary` is two or three sentences, each its own item so each has its own proof. The "Thought" and "Today" headings are not displayed; the prose opens the
note.

Each kind also has one sentence of guidance for the prompt, for example Appointment: "Copy
medicine names, doses and numbers exactly as spoken. Do not interpret or advise." That sentence is
part of the table.

## Files owned

- `Sources/ParlaCore/NoteKinds.swift` (new)
- `Sources/ParlaCore/NoteGenerator.swift` (remove the placeholder `meeting` kind)
- `Tests/ParlaCoreTests/NoteKindsTests.swift` (new)
- `fixtures/notes-v1.json` (add `kinds`: the table as JSON, compared by Swift and Kotlin tests)

## Interface

```swift
public struct NoteKind: Codable, Equatable, Sendable {
    public struct Section: Codable, Equatable, Sendable {
        public let id: String, heading: String, type: String, showsHeading: Bool
    }
    public let id: String, name: String, guidance: String, sections: [Section]
    public static let all: [NoteKind]
    public static func named(_ id: String) -> NoteKind?
}
```

## Switching kind (behaviour lanes 07, 11 and 14 implement)

1. The user picks a kind from the menu on the note.
2. `note.json` gets `kindChosen`. Notes are generated again with `fixedKind` set. This needs only
   the transcript and the model, so it works while another note records.
3. On success `NoteLibrary.writeNotes(keepPrevious: true)` keeps the old file as
   `notes.previous.json` and the note shows "Restore previous" until the next kind switch or until
   the user uses it. A Retry does not replace the kept file.
4. On failure the old notes stay on screen with the failure message. Nothing is lost.
5. Ticked tasks stay ticked only where the item id is unchanged (same type and text).
6. Choosing "Auto" clears `kindChosen` and generates again.

## Tests first

`NoteKindsTests`:

- `testTenKindsWithUniqueIds`.
- `testSectionIdsUniqueWithinKind`.
- `testEverySectionTypeIsAKnownItemType`.
- `testTableMatchesFixture` — `NoteKind.all` equals the fixture's `kinds` value.
- `testParseRejectsSectionFromAnotherKind` (`NoteGeneratorTests`) — a `decisions` section in a
  `lecture` note is dropped.

## Acceptance

The suites pass. `NoteGenerator.prompt` lists all ten kinds, or only the fixed one. The fixture and the table are
equal.
