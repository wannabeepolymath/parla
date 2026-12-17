# Parla Notes — design and lane specs (2026-11)

Tap once, talk, tap again: Parla turns the recording into a short note where every line can show the
words it came from. Hold-to-dictate stays exactly as it is.

Baseline: branch `android/1.3.2` at `a4e212d`. Order of work and checkboxes are in [PLAN.md](PLAN.md).

The set was checked twice after writing: every statement about existing code was compared with the
source (`docs/research/notes-spec-check-2026-11-28.md`), and a second reader listed what a builder
would still have to guess. Each lane's "Constraints found in the code" section comes from the first.

Sources this set argues from:

- Product and competitor research: `docs/research/anytime-notes-2026-11-28/report.html`,
  `docs/research/pocket-2026-11-28/`, `docs/research/note-kinds-2026-11-28/summary.md`.
- Code maps: `docs/research/anytime-notes-2026-11-28/code-evidence.json` (Mac),
  `docs/research/notes-code-digest-2026-11-28/ios.md`, `.../android.md`.
- Mockups: `docs/design/parla-notes-desktop.html`, `docs/design/parla-notes-mobile.html`.

Mac and iPhone claims were checked against the source at `a4e212d`. The Android code map was written
at `4c473f3`; three Android merges landed after it. The Android lanes carry the corrections the check
found, and wave 4 starts with a fresh read of the Android code.

## What we are building

| Piece | What the user gets |
|---|---|
| Record a note | Start from the menu bar, a shortcut or the app. A pill and a red menu bar icon stay visible until you stop. |
| Library | Every recording is a note in a list, newest first, searchable. |
| The note | Short sections that fit the kind of recording (meeting, lecture, quick thought and seven more). |
| Proof | Each line carries a time. Opening it shows the transcript lines it came from and plays that audio. |
| Honesty | If something was not captured, or notes could not be written for a stretch, the note says so. |
| Privacy | Audio never leaves the device. Notes are written on the device where that is possible; a single setting sends transcript text to the AI provider the user already configured. |

## Decisions

Each one is my call unless marked "needs your sign-off". A lane may not reverse one silently.

1. **One recording is one note folder.** `Application Support/Parla/notes/<note-id>/`.
2. **Capture storage is not rewritten.** Each note folder holds one unchanged `MeetingSessionStore`
   root (`recording/`). The ledger format stays `parla.meeting.1`.
3. **Notes and transcript are derived files** beside the recording (`note.json`, `transcript.json`,
   `notes.json`). They stay until the user deletes the note. Audio follows the store's own policy.
4. **Times are approximate first, exact later.** Lane 04 orders lines from each track's own sample
   position. Lane 08 adds capture-time clock anchors and measured gaps.
5. **A note line without proof is never shown.** The model must cite transcript line numbers. Code
   checks every citation and drops what it cannot verify. No second "checker" model.
6. **Two ways to write notes, never an automatic switch between them.** On-device (Apple
   Intelligence) or the user's configured provider. If the chosen one fails, the note says so and
   offers Retry. Android has no on-device model, so it is provider or transcript only.
7. **Recording starts only from an explicit action.** No meeting detection, no always-on mode.
8. **Speakers are tracks, not people.** On the Mac a call has two tracks: "You" (mic) and "Others"
   (the chosen app). A phone recording has one track and no speaker labels.
9. **If the call app's audio is lost mid-recording, the note is saved and recording continues with
   the microphone in a linked new note.** The capture code retires both sources together and never
   retargets a source; this keeps that rule.
10. **Play, Keep audio and Delete need the note's recording store, and only one store is open at a
    time.** They wait while any note is recording or being processed. Reading notes and transcripts,
    and switching kind, never wait.
11. **Each part of a long recording is its own note** with its own kind and notes.
12. **Version 1 leaves out:** pause, editing generated text, custom kinds, speaker naming, sync,
   accounts, chat, integrations, Linux, Windows, and phone-call recording.

### Sign-off (answered 2026-11-29)

The user's answer to every open question: do what the best competitors do. Rulings:

| # | Question | Ruling | Competitor basis |
|---|---|---|---|
| S1 | **Recording acknowledgement.** | Ask once, the first time. After that the pill and red menu bar icon are the notice. Lane 03. | Granola, Jamie: a one-time notice, no per-meeting prompt. |
| S2 | **How long audio is kept.** | **Audio is kept with the note until the user deletes it.** "Keep audio" is on by default for every note; turning it off lets the 7-day expiry remove the audio (words stay). `successfulAudioRetention` still becomes 7 days so a note with Keep off follows one rule. Lanes 02, 07, 10, 11, 12, 14. | Otter, Plaud, Pocket, Notta, Fireflies, Voice Memos keep audio until deleted. |
| S3 | **Dictation during a note.** | Refused with a clear message while a note records (`CaptureAdmission` allows one mic owner). Lane 03. | No competitor does both; a later lane may share the mic. |
| S4 | **Recordings over an hour on the Mac.** | At the store limit Parla saves and continues in a linked new note ("part 2"); the library shows the parts together under one title. The store limits do not change (Global Constraints). Lane 03, 07. | Otter and Plaud record for hours in one item; linked parts are the closest without changing the ledger. |
| S5 | **Quality bar before release.** | The gates in lane 15, on at least ten recordings the user approves. | Competitors publish no gate; ours stays. |

### Mockups

The three mockups in `docs/design/` match these specs: Stop only, "You" and "Others", `⌃⌘R` on the
Mac (a bare fn tap is already treated as an accidental press, `HotkeyMonitor.Edge.up(short:)`), and
two tabs, Notes and Transcript. `parla-notes-kinds.html` shows the ten kinds of lane 06.

## Approaches considered

| Approach | Trade-off | Verdict |
|---|---|---|
| **One store per note folder** | Reuses the tested capture, recovery and deletion code unchanged. One hour per store, so long recordings become linked parts. | Chosen |
| Teach the ledger to hold many sessions | One place for everything, but rewrites a strict, heavily tested format (`MeetingSession.Ledger`, bounded to 240 chunks and a fixed deletion bitmap). High risk for no user-visible gain. | Rejected |
| New, simpler capture stack for notes | Fast to write, but throws away crash recovery, ownership and deletion guarantees, and would run a second microphone engine next to dictation. | Rejected |

For note writing: a fact-ledger pipeline with a verifier model was considered (research report §7).
It is not built until lane 15 shows the simple pass fails the gates.

## Ground rules for every lane

- Locate code by **symbol**, never by line number.
- Smallest diff. No new dependency. No interface with one implementation.
- No build commands. Use only the check commands in [PLAN.md](PLAN.md).
- Never fabricate data: no invented recordings, transcripts, device results or quality numbers.
  Where a lane needs a person, a device or a recording, it ships the code plus the checklist it names.
- A lane edits only the files it owns. If it must touch another, stop and report.
- Dictation behaviour must not change. A note is never typed into the focused app.
- No audio and no transcript leaves the device unless the user chose the provider route.
- User-visible text is plain: sentence case, no "AI", no percentages of accuracy.
- Untracked files `docs/HANDOFF-*.md` are the user's. No lane touches them.

## Shared file shapes

All three are JSON, written atomically, and read with a size cap. Field names are the same on every
platform so one fixture set tests Swift and Kotlin.

```
note.json        id, created, title, titleEdited, durationMs, sources[], kind, kindChosen,
                 status, failure, failedStep, route, continues, checked[], audioKept,
                 audioExpires, legacyRecording, schema
transcript.json  lines[{id, track, start, end, text, audio, offset}], gaps[{track, start, end}],
                 approximate, speakers[]
notes.json       kind, title, sections[{id, items[{id, type, text, owner, due, lines[]}]}],
                 route, model, generatedAt, dropped, incompleteWindows[]
```

Times are milliseconds from the start of the recording. `status` is one of `recording`, `saved`,
`transcribing`, `writing`, `ready`, `failed`. `audio` names the audio piece a line plays from: the
chunk's id on the Mac, the chunk's file name on the phones. `speakers` is empty for a single-track
note. `fixtures/notes-v1.json` holds one example of each shape and the shared test cases; lanes 01,
04, 05 and 06 each add their part.

## Lanes

| # | Lane | Platform | Risk | Depends on |
|---|---|---|---|---|
| 01 | [Note library](01-note-library.md) | core | Low | — |
| 02 | [One recording per note, app-level lifetime](02-recording-per-note.md) | Mac | High | 01 |
| 03 | [Start and stop controls](03-start-stop-controls.md) | Mac | Medium | 02 |
| 04 | [Timeline and transcript](04-timeline-and-transcript.md) | core + Mac | Medium | 02 |
| 05 | [Note generation](05-note-generation.md) | core | Medium | 04 |
| 06 | [Note kinds](06-note-kinds.md) | core | Low | 05 |
| 07 | [Mac notes window](07-mac-notes-window.md) | Mac | Medium | 03, 06 |
| 08 | [Capture clock and gaps](08-capture-clock-and-gaps.md) (may follow version 1) | Mac | High | 04 |
| 09 | [iPhone notes home](09-ios-notes-home.md) | iOS | Low | 01 |
| 10 | [iPhone long recording](10-ios-long-recording.md) | iOS | High | 05, 09 |
| 11 | [iPhone note screen](11-ios-note-screen.md) | iOS | Medium | 06, 10 |
| 12 | [Android note recorder](12-android-note-recorder.md) | Android | High | a fresh read of the Android code |
| 13 | [Android transcript and notes](13-android-transcript-and-notes.md) | Android | Medium | 06, 12 |
| 14 | [Android notes screens](14-android-notes-screens.md) | Android | Medium | 13 |
| 15 | [Evaluation](15-evaluation.md) | core | Medium | 05 |

## Not established

- Whether Apple's on-device model writes usable notes. Lane 15 measures it.
- Battery, heat and speed of transcribing while recording on a phone. Lanes 10 and 12 carry device
  checklists.
- Whether the selected-app audio tap behaves for each call app. Existing limit; see
  `docs/features/meeting-workspace.md`.
- Hindi and mixed Hindi-English quality on any engine.
- What the three Android merges after `4c473f3` added beyond the corrections already made here
  (the merge titles mention scratchpad, file import and history work).
