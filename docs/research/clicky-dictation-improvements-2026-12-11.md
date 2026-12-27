# Dictation improvements learned from Clicky — ranked plan

> Tier 1 implemented; hardware tuning and quality questions remain.

**Date:** 2026-12-11. **Parla baseline:** `main` at `de1b555`. **Clicky baseline:** the HeyClicky rebuild in the sibling `Reverse-engineer/clicky` repo at `b405e08e` (paths below are relative to that repo).

**Method.** Five read-only gpt-6.1-sol investigations (high effort) compared Clicky's push-to-talk dictation with Parla's, area by area: text delivery, speech engines and streaming, correction and dictionary learning, session/hotkey/audio/feedback, and a product-level feature inventory against the original HeyClicky. Each had to search Parla under several names before calling anything absent. Items marked **✅ verified** were re-checked by hand against `main`. The rest are investigator findings with file evidence but no second reading. Line numbers move — re-grep the symbol before trusting a number.

**Verdict.** Parla already covers almost all of Clicky's dictation, and is stronger on delivery receipts, clipboard restore, missed-release recovery, pre-roll, audio recovery, vocabulary budgets and the microphone self-test. The gaps worth closing are a handful of concrete failure paths and feedback loops, not new subsystems.

Effort: **S** ≤ half a day · **M** ≤ two days · **L** ≥ a week.

---

## Tier 1 — do first

### 1. Dictionary words switch off Apple Intelligence cleanup ✅ verified — M

- **Parla:** `AppleIntelligenceCleanup.prepare` (`Sources/ParlaCore/AppleIntelligenceCleanup.swift:188`) runs `language(word, expected:)` on **every** dictionary entry (line 202). `language` (line 214) needs ≥ 24 letters and ≥ 4 words, so an entry like `Sinead` always throws `unknownLanguage`. In effect, any one-word dictionary entry turns local cleanup off for every dictation. The refusal is deliberate and tested (`Tests/ParlaCoreTests/AppleIntelligenceCleanupTests.swift:119`, dictionary `["short-name"]`).
- **Clicky:** sends saved words as `known_terms` spelling hints with no per-word language gate (`app/Sources/ClickyDictation/DictationTranscriptionClient.swift` `wireContext`, `backend/prompts/dictation-cleanup.md`).
- **Change:** give dictionary hints their own admission policy: byte budget, no code-like characters, script consistent with the declared locale. Keep the full language check on the transcript, selection, snippets and output. Update the test to keep refusing a genuinely mixed-language *transcript* and to accept a short name hint.
- **Done when:** a profile with a 1-word dictionary entry still gets local cleanup on an English transcript, and a Hindi transcript with `localSourceLocale = "en"` still refuses.
- **Risk:** weaker language evidence from hints. Keep refusing when a hint is in a different script.

### 2. Undelivered text is discarded when History is off ✅ verified — S–M

- **Parla:** when no text field is focused at landing, `DictationSession` shows `"No text field and History is off — text discarded"` (`Sources/ParlaCore/DictationSession.swift:843`, `:966`, `:1012`). With History on the text survives, but only inside the Hub.
- **Clicky:** focused-target failures copy the text and show "Press ⌘V to paste" (`app/Sources/ClickyDictation/DictationController.swift` finish path, `app/Sources/ClickyApplication/NotchDictationClipboardSurface.swift`).
- **Change:** keep the final text in RAM for a short window (e.g. 60 s, one result) and show a **Copy** action on the HUD notice, whether or not History is on. Don't overwrite the clipboard automatically. Never offer it for secure targets or `surroundingTextRun.insertionOnly` runs. Reuse the bounded-RAM pattern of Original Copy (`Sources/Parla/OriginalCopy.swift`).
- **Done when:** History off, dictate with no focused field → HUD offers Copy, and the clipboard is unchanged until it is clicked. The result is gone after the window or the next dictation.

### 3. No watchdog for microphone callbacks that stop mid-recording ✅ verified — M

- **Parla:** `AudioRecorder` records `lastFeed` in `receive` (`Sources/ParlaCore/AudioRecorder.swift:562`/`594`) and can rebuild while keeping the samples so far (`scheduleRebuild`, line 629). That rebuild only runs from `configurationChanged` (line 604), i.e. when an `AVAudioEngineConfigurationChange` arrives. If the driver stops delivering buffers without that notification, the HUD keeps "listening" and everything after the stall is lost. The first-PCM deadline in `CaptureDiagnostics` only records evidence.
- **Clicky:** `CaptureWorker.startWatchdog`/`watchdogTick`/`rebuild` checks every 0.5 s. Once audio has started, a > 1 s gap triggers a rebuild, with a 1.5 s cooldown and up to 3 attempts. Healthy audio resets the budget (`app/Sources/ClickyAudio/MicrophoneCapture.swift`, `MicrophoneRebuildLadder`).
- **Change:** while recording, a timer checks `recentlyFed` and calls the existing `scheduleRebuild` on a gap. Track buffer delivery, not loudness, because silence is valid audio. Respect the existing resume limit and capture generations. If recovery runs out, finalize the prefix and say so in the HUD.
- **Done when:** a unit test with an injected clock shows a gap triggers one rebuild, silence-with-buffers does not, and the attempt budget is respected.
- **Risk:** Bluetooth scheduling hiccups. Tune the gap on hardware and keep it configurable internally.

### 4. Ask about a learned spelling at the moment it is learned — S–M

- **Parla:** `CorrectionWatcher` (`Sources/Parla/Dictation.swift:883`) stores a `DictionaryLearner` proposal. The only place it is shown is `DictionaryPage` (`Sources/Parla/Hub/HubPages.swift:613`), read on appear.
- **Clicky:** shows "Added … to your dictionary" with Remove, straight after the edit (`app/Sources/ClickyApplication/NotchExperience.swift` `showLearnedWord`).
- **Change:** when `Store.add` accepts a proposal, show a short HUD notice "Remember 'X'?" with Add / Dismiss. Unanswered proposals stay on the Dictionary page. **Keep Parla's ask-first approach.** Clicky adds words automatically, which can quietly corrupt future recognition prompts.
- **Risk:** interruptions. Show at most one notice at a time, never during recording, and keep the dismissal dedupe.

### 5. Practise the real shortcut during onboarding — S–M

- **Parla:** the first-run tryout uses Start/Stop buttons and suspends global hotkeys (`Sources/Parla/Hub/Onboarding.swift`, `tryoutStart` line 397). A user can finish setup without ever trying hold-and-release.
- **Clicky:** the dictation tutorial routes the real push-to-talk shortcut through the normal controller into a tutorial-owned field, and can be replayed (`app/Sources/ClickyApplication/ApplicationRuntime.swift` `practice(.dictation)`, `DictationAnnouncement.swift`).
- **Change:** in the tryout step, accept the configured push-to-talk shortcut (hold → speak → release) with the result going only into the tryout field. Keep the button as an accessibility fallback. Add a "Practise shortcut" entry to replay it later.
- **Risk:** the tryout's existing ownership, cancellation and window-close protections must still hold.

---

## Tier 2 — smaller wins

| # | Item | Evidence | Change | Effort |
|---|---|---|---|---|
| 6 | **Dictation sounds can't be turned off** ✅ | `Sound.play` always plays at volume 0.25 (`Sources/Parla/Dictation.swift:7`). No setting exists. Clicky gates its cues on a saved preference (`app/Sources/ClickyNotch/NotchChimes.swift`). | `settings.soundsEnabled` (default on), checked in `Sound.play`, with a toggle in the Hub. | S |
| 7 | **Paste always sends keycode 9** ✅ | `Inserter.postPaste` hardcodes `virtualKey: 9` (`Sources/ParlaCore/Inserter.swift:42`), which isn't V on layouts like Dvorak. Clicky resolves the key for the current layout (`app/Sources/ClickyDictation/MacDictationPasteEvents.swift` `pasteKeyCode`). Parla already has layout translation in `ShortcutDisplay.swift`. | Resolve the key that produces `v` in the current layout, falling back to 9. Test on Dvorak, AZERTY and "Dvorak – QWERTY ⌘" before shipping. | S code, M testing |
| 8 | **Direct hands-free start/stop** | Hands-free currently needs push-to-talk held, then the latch chord (`Sources/ParlaCore/Hotkey.swift`). Clicky has a double-press toggle (`DictationController.toggleHandsFree`). | Optional double-tap or dedicated toggle shortcut. Keep the fn+Space latch. | M |
| 9 | **Language picker: search + native names** | Alphabetical list of Whisper's English language names. Clicky has search and shows each language in its own name (`app/Sources/ClickySettings/ExtendedSettingsViews.swift`). | Searchable picker that shows `Locale.localizedString(forLanguageCode:)` in the language itself, filtered to what the current engine supports. | S–M |
| 10 | **Hide the HUD from screen sharing** ✅ | No `sharingType` anywhere in Parla. The HUD panel is created in `Sources/Parla/HUD.swift:151`. Clicky has a General setting for this (`RebuiltApplication.swift`). | Optional `panel.sharingType = .none`. Check how current macOS ScreenCaptureKit treats it before promising exclusion. | M |
| 11 | **Receipt readback is unbounded and on the main thread** | `GuardedDictationController.confirm` (`Sources/Parla/GuardedDictationController.swift:69`) reads the full field value via `Inserter.dictationField` on the main thread, with a 1 s AX timeout and no size cap. Clicky caps reads at 200k characters with a 250 ms timeout and reads off the main thread (`DictationPastePlatformPolicy.swift` `DictationPasteTextReadPolicy`). | Check the character count before reading the value, cap the size, and run reads on a serial worker with generation checks (pattern: `SurroundingAXWorker` in `NativeSurroundingText.swift`). | M |
| 12 | **One captured target from paste through learning** | `postPaste` posts to whichever app is in front at that moment. `CorrectionWatcher.arm`/`attach` (`Dictation.swift:902`/`912`) look up focus again 250 ms later. Clicky keeps the captured element and PID for paste and observation (`MacDictationInsertion.swift` `MacFocusedInsertionEffects`). | Pass the landed destination's element through to the watcher. Test PID-targeted posting separately before adopting it. | M |

---

## Tier 3 — later or only with evidence

- **Learn technical spellings** (digits, `_`, 2-character terms). `DictionaryLearner.isWordlike` (`Sources/ParlaCore/DictionaryLearner.swift:79`) excludes them on purpose. Clicky accepts them (`DictationAutomaticCorrection.swift` `acceptsShape`). Add as a separate branch that always needs confirmation. M.
- **Correction learning in fields without `AXValueChanged`.** `CorrectionWatcher.attach` gives up when registration fails. Clicky polls a retained reader (`DictationCorrectionObserver.swift`). Keep notifications as the main path and add bounded polling only as a fallback. M.
- **Automatic local engine fallback.** If Parakeet or Apple Speech fails operationally, retry once with an installed Whisper model. Today recovery is manual (`HubAudioRecovery.swift` `transcribeRecovery`). Cancellation, config errors and an empty result stay final. M.
- **Voice-edit the previous dictation** ("shorten that"), only while a verified guarded-edit receipt still matches the exact text. M–L.
- **Multi-modifier hold shortcuts** (`HotkeyBindings.problem`, `Hotkey.swift:199`, rejects them). L, few users.
- **Optional cloud streaming engine** (Clicky: Deepgram/Gemini streams). L, and it conflicts with Parla's on-device default. Only with measured latency data.
- **Unexpected-script guard** (Clicky `DictationLanguageFilter.swift`). Only if a Parla corpus shows the hallucinations. Never drop text silently.
- **Mixed Hindi/English/Urdu:** Clicky's marketing claims mid-sentence switching, but neither app has proof of quality. Build an eval set first.
- **UI localization.** L.

## Not worth copying

- **Clicky's echo cancellation and system-output muting:** wired to assistant conversation, not dictation.
- **Clicky's countdown ring:** assistant feedback only.
- **Automatic dictionary admission and the 50-word cap.** Parla's confirm-first learner with prompt budgets is better.
- **Overwriting the clipboard automatically on delivery failure.** Parla's receipts and restore are stricter.
- **Clicky's simpler event-tap re-enable.** Parla's missed-release reconciliation and tap recovery are stronger.
- **Clicky's 24 kHz transport format.** It brings no benefit over Parla's 16 kHz recognizer format.

## Where Parla is already equal or better

Insertion receipts (`GuardedDictationEdits.confirmInsertion`), clipboard snapshot and restore with privacy markers (`ClipboardDelivery`), remote-app paste policy, landing-time destination checks (`InsertionDestination.matches`), single-line/terminal/chat text shaping, pre-roll first-word protection, missed-release and dead-tap recovery, short-press filter and cancel undo, route-change rebuild that keeps the audio so far, live RMS waveform, microphone self-test, capture leases, frozen-prefix long-dictation finalization, live previews, vocabulary prompt budgets, Whisper language correction, Apple Speech on-device-only policy, failed-audio recovery, per-app profiles, Scratchpad and the sandboxed tryout.

## Open questions

1. Should History-off allow a short RAM-only Copy offer (item 2)? The Original Copy precedent says yes.
2. How often do callbacks stall without a configuration notification (item 3)? This needs hardware logs to tune the gap.
3. Which keyboard layouts actually break ⌘V with keycode 9 (item 7)?
4. Should proposals notify individually or as a quiet badge (item 4)?
5. What admission policy should local cleanup use for name and term hints (item 1)? This is a product call; the current strictness was intentional.
