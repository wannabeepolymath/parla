# Lane 09 — iPhone notes home

Wave 3 · Risk: Low · Depends on: lane 01

Code facts come from `docs/research/notes-code-digest-2026-11-28/ios.md` and were checked against
the source at `a4e212d`.

## Goal

Opening the app shows your notes and one button. Tap records a note. Hold speaks a quick thought
that is saved when you let go.

Design reference: `docs/design/parla-notes-mobile.html`, first phone.

## What exists today (iOS map §5, §7)

- `RootView` uses a `NavigationStack` with menu-driven routes: Home → `HistoryView`, Scratchpad →
  `NotesView`, then Dictionary, Snippets, Models, Settings, Local account.
- `Note` is `id`, `date`, `text`, stored in `library-v1.json` by `LibraryStore`. `NotesView` lists,
  searches, creates, shares and deletes; `NoteEditor` edits and can append dictation.
- A dictation with the `.note` destination already saves a `Note` (`DictationCoordinator.save`).
  Capture is in memory and capped at five minutes (`DictationEngine.maximumSamples`).

## Constraints found in the code

- Three intents set `DictationCoordinator.shared.route = "Scratchpad"` (`DictateToNotesIntent`,
  `OpenNotesIntent`, `TextToNoteIntent` in `SystemIntents.swift`), and shortcut titles say
  Scratchpad. An unknown route falls back to History.
- The top-bar record button in `RootView` calls `coordinator.start()`: ordinary dictation, not a
  note.

## Decisions

- **"Scratchpad" stays as an accepted route name** that opens Notes, so existing shortcuts keep
  working. Intent titles change to "Notes".
- **The top-bar record button is removed from the Notes screen.** The large button is the only
  record control there.
- **Home becomes Notes.** History moves into the menu where Scratchpad was. The "Scratchpad" label
  leaves the screens; its notes stay.
- **One list, two sources.** Existing text `Note`s and recorded notes (`NoteLibrary`, from lane 10)
  appear together, newest first. A text note opens in the existing `NoteEditor`. Nothing is
  migrated.
- **Hold reuses what exists.** Hold-and-release runs the existing `.note` dictation: at most five
  minutes, saved as a text `Note`, cleaned as dictation is. No new capture code.
- **Tap, until lane 10 ships,** also runs the existing `.note` dictation, ended by a second tap.
  Lane 10 replaces the tap path with long recording. This lane is shippable alone.

## Files owned

- `ios/Sources/App/RootView.swift` (`destinations`, route switch, top-bar button)
- `ios/Sources/Shared/SystemIntents.swift` (titles only)
- `ios/Sources/App/NotesHomeView.swift` (new)
- `ios/Sources/App/NotesAndLexicon.swift` (`NotesView` is folded into the home list; `NoteEditor`
  stays)
- `ios/Scripts/parlacore.py` (`CORE_SWIFT`: add `NoteLibrary`), `ios/Scripts/generate_project.py`
  (new file), regenerated `ios/Parla.xcodeproj`
- `ios/Tests/ParlaTests.swift` (new suite `NotesHomeTests`)

## Behaviour

- List rows: title (first line of a text note, cut to 60 characters), time, length when recorded.
  Grouped by day as on the Mac. Search matches title and text.
- Empty: "No notes yet. Tap the button and start talking."
- Button, bottom centre, 74 pt, the Parla mark. Under it: "Tap to record" and "Hold for a quick
  thought".
- Hold threshold 350 ms. Under it, the press is a tap. While held: the button grows, a timer shows,
  release saves, sliding the finger off the button cancels.
- A press while a keyboard dictation session is active is refused with the existing session banner.
- Swipe to delete with the existing confirmation. Share from the row's context menu.
- VoiceOver: the button is "Record a note" with the hint "Double-tap to start. Double-tap and hold
  for a quick thought."

## Tests first

`NotesHomeTests`:

- `testListMergesTextNotesAndRecordedNotesNewestFirst`.
- `testPressUnderThresholdIsTapOverIsHold` (pure function over press duration).
- `testHoldReleaseSavesNoteThroughNoteDestination`.
- `testSlideOffCancelsHold`.
- `testSearchMatchesTitleAndText`.
- `testHistoryStillReachableFromMenu`.
- `testScratchpadRouteOpensNotes`.

## Checks

`python3 Scripts/typecheck.py` and `python3 Scripts/validate_project.py` from `ios/`.

## Acceptance

Checks and `NotesHomeTests` pass. Existing notes are all still listed and open in the editor.
