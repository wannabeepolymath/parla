# Lane 15 — Evaluation

Wave 2 · Risk: Medium · Depends on: lane 05. Needs recordings from the user.

## Goal

Know, with numbers from real recordings, whether the notes are good enough to release, and whether
on-device notes are good enough to be the default.

## What exists today

- An executable target `parla-eval` and `Sources/ParlaCore/Eval*.swift` evaluate dictation against a
  corpus. Nothing evaluates notes.
- Lane 05 guarantees by construction that every shown item cites real lines. It does not guarantee
  the item is *right*, or that nothing important was left out. Only people can judge that.

## Decisions

- **Recordings come from the user, with consent from everyone in them.** No synthetic meetings, no
  public datasets standing in for the product's real use, no invented scores.
- **A person scores; code counts.** The tool produces a review sheet and adds up the answers.
- **Compare two arrangements on the same recordings:** on-device and provider.
- **No Keychain from the command line.** `parla-eval notes --route provider` takes the provider and
  key from environment variables, the way the app does when launched from a terminal
  (`ANTHROPIC_API_KEY` or the OpenAI-compatible equivalents). `--route onDevice` needs Apple
  Intelligence on the machine running it and says so plainly if it is missing.
- **The gates below are a proposal (S5).** Change the numbers before the first run, not after.

## Files owned

- `Sources/parla-eval/` (a `notes` subcommand)
- `Sources/ParlaCore/NoteEval.swift` (new; pure counting)
- `Tests/ParlaCoreTests/NoteEvalTests.swift` (new)
- `docs/qualification/notes/README.md` (new; how to run, the consent note, the results table, empty)

## What the tool does

`parla-eval notes <folder>` where each subfolder holds `transcript.json` and, written by a person,
`reference.md`: the decisions, tasks and facts a careful listener would want in the note.

For each recording and arrangement it writes:

- `notes.<arrangement>.json` — the generated document.
- `review.<arrangement>.csv` — one row per item: section, text, cited lines' text, and empty columns
  `supported` (yes / partly / no) and `comment`. One further block lists each `reference.md` line
  with an empty `covered` column.
- `stats.<arrangement>.json` — counts needing no judgement: items, `dropped`, incomplete windows,
  model calls, seconds taken, transcript bytes.

`parla-eval notes --score <folder>` reads the filled sheets and prints, per arrangement: share of
items supported, share partly, share not; share of reference lines covered; dropped per recording.

## Gates (proposal)

On at least ten recordings: three meetings with two tracks, two one-on-ones, one lecture, one
appointment-style conversation, three quick thoughts; at least two not in English if the product
will claim other languages.

| Measure | Gate to release notes | Gate for on-device to be the default |
|---|---|---|
| Items judged supported | at least 95% | at least 95% |
| Items judged not supported | at most 1% | at most 1% |
| Reference lines covered | at least 80% | at least 70% |
| Recordings with any incomplete window | at most 1 in 10 | at most 1 in 10 |
| Time from stop to notes, one-hour recording | reported, no gate yet | reported, no gate yet |

If the simple pass misses the first two gates, that is the evidence for building the heavier
fact-checking pipeline in the research report. Not before.

## Tests first

`NoteEvalTests`:

- `testReviewSheetHasOneRowPerItemWithCitedText`.
- `testScoreCountsYesPartlyNo`.
- `testScoreIgnoresUnfilledRowsAndReportsHowMany`.
- `testCoverageCountsReferenceLines`.
- `testStatsComeFromDocumentAndNeedNoSheet`.

## Checklist for the user

- [ ] Ten or more recordings, each with everyone's consent to be used for testing.
- [ ] A `reference.md` for each, written before looking at Parla's notes.
- [ ] One person fills every review sheet.
- [ ] Results table filled in `docs/qualification/notes/README.md`.

## Acceptance

`NoteEvalTests` pass. The tool runs on a folder and produces sheets. The results table is empty
until a person fills it; no agent writes a score.
