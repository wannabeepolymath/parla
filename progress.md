# Parla — Backlog Implementation Progress

> Historical execution log. The feature and fix branches named below no longer exist and are not active.

Tracks execution of `docs/research/FEATURES-TO-ADD.md`, the ranked backlog
derived from the architecture audit of 24 open-source dictation apps.

**Branch:** `feat/audit-implementation` (pending)
**Started:** 2026-08-11
**Last updated:** 2026-10-08

Status: `todo` · `wip` · `done` · `blocked` · `skipped`

---

## Summary

| Tier | Items | done | wip | todo | skipped |
|---|---|---|---|---|---|
| 0 | 8 | 8 | 0 | 0 | 0 |
| 1 | 14 | 14 | 0 | 0 | 0 |
| 2 | 7 | 7 | 0 | 0 | 0 |
| **all** | **29** | **29** | **0** | **0** | **0** |

Suite: **407 tests, 0 failures.** Build clean. Eval baseline committed; `verify` green in CI.
Tier 0 #8 **verified against 4 live apps**; Tier 1 #14 **measured — Haiku stays**.
Both were the outstanding manual items; neither is outstanding now.

---

## Wave plan

Waves are ordered by dependency, not by tier. Each wave ends with
`swift build && swift test`, then one commit. Items touching the same file
are never parallelised.

| Wave | Contents | Gate |
|---|---|---|
| 1 | Tier 0 ×8 | build + test + smoke Slack/Ghostty/VS Code (item 8 only) |
| 2 | Tier 1 S-effort: 1, 2, 3, 6, 9, 12 | build + test + CI green |
| 3 | Tier 1 M-effort: 5 → 4+13, 7, 10, 11 | build + test + eval baseline |
| 4 | Tier 1 #8 `DictationSession` refactor | build + test, `main.swift` < 500 lines |
| 5 | Tier 2: 1, 2, 3, 4, 5, 6 | build + test |

**Hard sequencing constraints** (from the backlog's own analysis):
- T1#5 (WER harness) **before** T1#4 (model catalog) and T1#14 (Haiku default) — neither is honestly evaluable without it.
- T1#4 (model catalog) and T1#13 (idle unload) ship **in the same change**.
- T1#7 (warm mic) does not land without its Bluetooth exclusion.
- T1#1 (latency trace) before the rest of Tier 1 — every latency claim is unfalsifiable until it exists.
- T2#1 (HUD streaming preview) partially reverses T0#1 (shadow-stream gate); if it ships, the gate becomes "only while the HUD is visible and previews are on".

---

## Tier 0 — do these first

| # | Item | Files | Effort | Risk | Status | Commit |
|---|---|---|---|---|---|---|
| 1 | Gate shadow stream on freeze threshold | `Parla/main.swift`, `README.md` | S | low | **done** | wave 1 |
| 2 | Add `LICENSE` (AGPL root + MIT ParlaCore) | `LICENSE`, `Sources/ParlaCore/LICENSE`, `README.md` | S | none | **done** | wave 1 |
| 3 | Hoist `AVAudioConverter` out of tap callback | `ParlaCore/AudioRecorder.swift` | S | low | **done** | wave 1 |
| 4 | Detect Secure Event Input before typing | `ParlaCore/Inserter.swift` | S | low | **done** | wave 1 |
| 5 | Fence transcript + injection guards in cleanup prompt | `ParlaCore/Cleanup.swift` | S | low | **done** | wave 1 |
| 6 | Strip whisper markers per segment | `ParlaCore/Transcriber.swift` + tests | S | low | **done** | wave 1 |
| 7 | Delete `AXEnhancedUserInterface` write | `ParlaCore/Inserter.swift:97` | S | low | **done** | wave 1 |
| 8 | Chunk 20→200 units, cut inter-chunk sleep | `ParlaCore/Inserter.swift` | S | **med** | **done** | ✅ verified, 4 apps |

### Wave 1 notes

- **#1** gated on `snap.count`, not `tail.count` (post-cut the tail is ~5s and
  would re-gate itself off mid-dictation), with a `liveTyping ||` short-circuit
  so re-enabling live typing doesn't silently lose the first 15s of hypothesis.
- **#3** produced a `Resampler` class holding one cached converter + one reused
  output buffer, `.noDataNow` between buffers, `flush()` at stop. A fresh or
  rebuilt converter's first buffer is short by the filter priming delay
  (~240 samples); nothing is lost — it comes out of the next call or `flush()`.
  Also added `conversionFailures()` so total conversion failure is
  distinguishable from silence.
- **#4** `focusTarget(secureInput:)` takes the flag as a defaulted parameter
  purely so tests can force the branch.
- Two tests needed fixing after the fact, both my scoping error, not agent error:
  `OpenAICompatTests` asserted the pre-fence wire shape (now asserts against
  `PromptBuilder.user`), and the new resampler test asserted an exact output
  length on a priming buffer.

### Eval: the ASR leg is now scored, and running it found four defects

`scripts/make-asr-corpus.sh` generates 7 synthetic cases with `say(1)` — 16 kHz
mono, the same format `AudioRecorder` produces, with the input text as an
exactly-correct reference. **This is not a substitute for recorded human speech**
(no disfluency, no room tone, one speaker, perfect prosody), so the absolute WER
is far better than reality and must never be quoted as Parla's accuracy. Its job
is regression detection, and it did that immediately — the first run exposed:

1. **`parla-eval` exited 134 (SIGABRT).** ggml frees its Metal device from a C++
   static destructor at `exit()`; a live whisper context leaves the residency set
   non-empty and it aborts *after* the report prints. CI would have been
   permanently red the moment the eval was wired in, and 134 is none of the four
   documented exit codes. Fixed by releasing the context before exit.
2. **The silence guard was on the caller, not the shared path.** `syn-quiet.wav`
   (rms 8.3e-5) transcribed as *"Testosterone.swift,"*. The app never shows this
   — `Dictation.swift` calls `TextRules.audioWorthTranscribing` (minRMS 1e-4) —
   but `Pipeline.transcript`, which the eval drives and which is supposed to *be*
   the shipping path, never called it. Moved into `Pipeline`, so the app and the
   eval get one answer from one place, and the guard finally has a test.
3. **The eval reported a 57.1% failure on a correct transcription.** whisper
   heard "four hundred and twenty dollars… at nine thirty" and wrote
   `$420 … 9.30`. The normalizer folded single-word numbers but not compound
   ones. An eval that cries wolf is worse than no eval.
4. **jargon 21.4%** — "Kubernetes" → "Cubanets", "Postgres replica" →
   "post-Gasraplica". Genuine base.en weakness, and exactly what the personal
   dictionary, `initial_prompt` and the model catalog exist to fix. Left as a
   true finding in the baseline.

After the fixes: ASR **WER 9.8% → 4.3%**, failures **3/7 → 1/7**.

### Baseline numbers — first ever measured

| leg | n | zero-edit | corpus WER | p50 | p90 | fail >20% |
|---|---|---|---|---|---|---|
| asr (base.en, synthetic) | 7 | 2/7 | 4.3% | 0.0% | 21.4% | 1 |
| cleanup (gpt-oss-120b via Groq) | 32 | 12/32 | 9.5% | 0.0% | 37.5% | 8 |

`injection`, `lists` and `snippets` all score **0.0%** — the Tier 0 #5 prompt
fencing, the list formatting and the deterministic snippet path are working
against real inputs, not just unit tests. **Zero-edit is 37.5% against
`product.md`'s 90% north star**, which is the honest gap and the first time it
has ever been measured.

`verify` now gates on **drift**, not on the absolute threshold: it re-derives
each committed fixture's score and fails only if the scorers move under fixed
inputs. A baseline containing known failures would otherwise peg CI red forever
and train everyone to ignore it. Full runs still exit 1 on a real quality
regression. Wired into `.github/workflows/ci.yml`.

Cleanup numbers move run-to-run (LLM non-determinism) — which is precisely why
`verify` re-scores committed hypotheses instead of re-calling the model.

### Tier 0 #8 — automated as far as it goes: `parla-insert-check`

`swift run parla-insert-check [bundleID]` types five known strings into a real
app and reads each one back through AX: a 600-char single line (30 bursts at the
old size), a multi-line payload, an emoji astride the 200-unit boundary,
combining marks + RTL, and exactly 201 units. It replaces "dictate into three
apps and eyeball it" with one command plus one click.

Design points that matter: it refuses outright without Accessibility (synthetic
CGEvents are silently dropped, so every case would fail for the wrong reason),
and a field it cannot read back is **SKIP, never PASS** — it distinguishes
"nothing focused" from "focused but AX exposes no value" so the reader knows
which to fix.

**No longer needs a human at all** — see the verified result below. The previous
session's blocker (AX reporting 0 windows for TextEdit while CGWindowList saw 3)
did not reproduce; Accessibility is inherited by binaries launched from this
session's process tree, and `AXIsProcessTrusted()` plus a live `AXWindows` read
both answer. What actually stopped it was the tool, in six separate places.

### ✅ Tier 0 #8 verified — 4 apps, 20/20 cases, nothing dropped

Chunk size is 200 UTF-16 units (was 20) and the inter-chunk sleep is 1ms (was
5ms). `typeBackspaces` was deliberately left at 5ms — erasing is the dangerous
path and `ISSUES.md` §6 is about erase safety. **The 200-unit chunk stands; do
not revert.**

| Target | How it was read back | Result |
|---|---|---|
| TextEdit (AppKit) | AX value | **5/5** |
| Ghostty (terminal) | bytes, via `cat > file` | **5/5** |
| Slack (Chromium) | AX value, search field | **5/5** |
| Cursor (Chromium editor) | bytes, via autosaved file | **5/5** |

VS Code is **not installed on this machine**; Cursor is a VS Code fork with the
same Electron/Chromium text-input path and stands in for it. That substitution
is the one gap in the coverage the backlog asked for.

Two of the four are byte-exact against a file, which is stronger than an AX
readback: the 630-character payload was independently confirmed present and
complete in both. No `[Pasted text #N]` fan-out anywhere.

**Getting a real verdict took fixing six defects in the check itself** — it had
never completed a run, so none of them had ever been exercised. Two would have
produced a *false* FAIL, and the documented response to a FAIL here is to revert
the chunk size, so an unfixed tool would have argued for reverting a change that
is fine:

1. **The drain sleep was on the wrong side of the loop.** The `\n\n` separator
   got no settle at all, so the next case's `before` was read one keystroke
   short and that keystroke counted as text we had typed — a 33-unit payload
   reported as 34. Replaced with a settle-until-stable read.
2. **Stability alone could not tell "finished" from "hasn't started".** Two
   equal samples 150 ms apart declared victory on the *old* value, so Cursor's
   600-char case skipped on every run while the file on disk held all 630
   characters. The after-read now waits for a change first, then for it to stop.
3. **`maxDepth: 12` could not see any Electron app.** Measured: Slack's composer
   is at depth 24, Cursor's editor at 18, its scratch-workspace editor at 29 —
   all under an `AXWebArea` at depth 8. Every Chromium target returned
   `.noTextInput` and fell back to asking a human to click, which is exactly what
   the tool exists to avoid. Now 40, plus `AXManualAccessibility` before the
   walk (`focusTarget()` already did this; the walk didn't).
4. **Raising the depth broke the termination guarantee**, so `firstMatch` gained
   a `NodeBudget`: a self-referencing node with two children is 2^depth, and the
   existing cyclic test only had branching factor 1, so it passed either way. A
   new test uses branching factor 2 at depth 40 — without the budget it does not
   fail, it hangs.
5. **Chromium applies AX focus asynchronously.** The set succeeds and returns
   immediately; the read on the next line still says false, so Cursor was
   reported `.refused` and every case skipped. Now polls up to 1s. AppKit apps
   answer on the first poll and pay nothing.
6. **A permanently-empty readback was scored as total character loss.** VS Code
   and Cursor's editor publishes an empty `AXValue` and says so in its
   `AXDescription`; `"" vs ""` diffed to "characters were DROPPED". Now a SKIP
   naming both possibilities, since AX cannot distinguish them.

Also: **a terminal's AX value is not a document.** Ghostty's is the visible
screen — a fixed 52-line, 183-column buffer that scrolls — so the before/after
diff is undefined, not merely noisy, and a 630-character payload scrolls its own
"before" off the top. That is what `--echo-file` is for, and an append-only
guard now SKIPs rather than inventing a verdict when the prefix is gone.

Three findings that are **not** defects, recorded so nobody re-investigates:

- **TextEdit auto-capitalizes** the first word of a sentence
  (`NSAutomaticCapitalizationEnabled`, on by default), so three cases came back
  with one letter changed at identical length. Same for a **single-line field
  storing a space where it cannot store a newline** (Slack's search box did this
  to all three newlines). Both substitute a character *in place* — nothing
  dropped, reordered or split at a seam — so both are now PASS with the reason
  printed. They were the two false FAILs.
- **A newline-only payload does not reach Ghostty at all**, and a bare `"\n"`
  arrives as a literal **`a`** — `virtualKey: 0` (the A key) showing through when
  the app ignores the unicode string, the same hazard the comment at
  `Inserter.swift:56` already warns about. Newlines *inside* text are unaffected
  (`"X\n\nY"` lands exactly). Left alone: `TextRules.flattenForTerminal` strips
  newlines before they ever reach a terminal, and a 200-unit chunk of nothing but
  newlines is not producible from speech. It makes the check's separator vanish
  in terminals, which changes no verdict — the diff is positional.
- Slack was checked through its **conversation search box**, not its message
  composer. The composer is the first `AXTextArea` the walk finds, and this check
  types newlines, which would have posted five messages to a real channel.
  `--field-role` / `--field-index` exist for that reason.

### Not yet done from Wave 1's items

- ~~`LICENSE-COMMERCIAL.md` stub~~ — done in the closing pass. `08-cost.md:182,212`
  called for it in TypeWhisper's shape; it reserves the dual-license option while
  Parla still has sole copyright, which is the only moment it is cheap.
- No regression test for #1's gate: `stream()` lives in the app target and isn't
  importable from `ParlaCoreTests`. Needs a seam in ParlaCore to be testable —
  revisit during Tier 1 #8 (`DictationSession` extraction), which creates one.

Item 8 landed alone, after 1–7. Its smoke test is now done and green — see
"Tier 0 #8 verified" above.

## Tier 1 — high value, more work

| # | Item | Files | Effort | Risk | Status | Commit |
|---|---|---|---|---|---|---|
| 1 | Env-gated latency trace | `ParlaCore/Trace.swift` (new), `main.swift`, `AudioRecorder.swift` | S | none | **done** | wave 2 |
| 2 | Get `Settings` off the keypress path | `ParlaCore/Settings.swift`, `main.swift` | S | low | **done** | wave 2 |
| 3 | Set `params.language = "en"`; drop stale `flash_attn` | `ParlaCore/Transcriber.swift` | S | low | **done** | wave 2 |
| 4 | Model catalog + hardened download | `ParlaCore/ModelCatalog.swift` (new), `Transcriber.swift`, `main.swift`, Hub | M | med | **done** | wave 3 |
| 5 | WER harness (replaces exact-match) | `ParlaCore/Eval.swift`, `parla-eval/`, `eval/cases/` | M | low | **done** | wave 3 |
| 6 | CI — `swift build` + `swift test` | `.github/workflows/ci.yml` | S | none | **done** | wave 2 |
| 7 | Mic prepare/start split + pre-roll ring, BT excluded | `ParlaCore/AudioRecorder.swift` | M | med | **done** | wave 3 |
| 8 | Extract `DictationSession` state machine | `ParlaCore/DictationSession.swift` (new), `Parla/Dictation.swift` (new), `main.swift` | M-L | med | **done** | wave 4 |
| 9 | Process + capture lifecycle safety | `Parla/main.swift`, `ParlaCore/AudioRecorder.swift` | M | low | **done** | wave 2 |
| 10 | `AppCategory` enum replacing free-text app sentence | `ParlaCore/Cleanup.swift`, `TextRules.swift` | M | low | **done** | wave 3 |
| 11 | Deterministic snippets | `ParlaCore/Pipeline.swift`, `Cleanup.swift` | M | low | **done** | wave 3 |
| 12 | Sample frontmost app at finalize, not fn-down | `Parla/main.swift` | S | low | **done** | wave 2 |
| 13 | Idle model-unload policy | `ParlaCore/Transcriber.swift`, `main.swift` | M | med | **done** | wave 3 |
| 14 | Default `cleanupModel` to Haiku 4.5 | `ParlaCore/Settings.swift` | S | low | **done** | ✅ measured, kept |

### ✅ Tier 1 #14 — measured, and the default stands

`cleanupModel` now defaults to `claude-haiku-4-5` (was `claude-sonnet-5`) on
cost and latency grounds. It shipped unverified — the corpus that would settle it
was built in the same wave and had never been executed. **It has now been run;
the result is below and the default survives it.**

Two corrections to the backlog found while doing it:
- The backlog claims Haiku is "~4.6× cheaper". The audit's own cost table
  (`08-cost.md:40-41`) computes **3.0×** from the rates it recorded. 3.0× is the
  defensible number; the direction of the change is unaffected.
- `README.md:143` already documented the default as `claude-haiku-4-5`, so the
  docs were ahead of the code. This makes them agree.

Blast radius beyond the literal default: `CleanupFactory.swift:87-88` substitutes
`Settings().cleanupModel` when a user's configured model is blank, so existing
installs with an empty model field silently move to Haiku. Users with an explicit
`cleanupModel` are untouched. Revert is one string.

**Measured. The default stands: `claude-haiku-4-5` stays.** There is no
evidence Haiku is materially worse than Sonnet on this corpus, and the reason is
now numbers rather than an argument.

Getting them needed a detour. There is no Anthropic key on this machine
(`ANTHROPIC_API_KEY` unset, no `anthropicApiKey`, provider is Groq/
openai-compatible), so `--model claude-haiku-4-5` would have asked *Groq* for a
Claude model. `parla-eval` gained a `--cleanup-cmd` seam instead: the cleanup leg
runs through an external command, with **both prompts still built by Parla's own
`PromptBuilder`**, so what is measured is Parla's prompt and only the transport
moved. The command is a four-line wrapper around `claude -p`.

| Run | Model | zero-edit | corpus WER | p50 | p90 | fail >20% |
|---|---|---|---|---|---|---|
| A | claude-haiku-4-5 | 19/30 (63.3%) | 3.4% | 0.0% | 20.0% | 3/30 |
| A′ | claude-haiku-4-5 — **same config** | 15/30 (50.0%) | 5.7% | 0.0% | 25.0% | 4/30 |
| B | claude-sonnet-5 | 18/30 (60.0%) | 3.1% | 0.0% | 7.1% | 3/30 |

**The same-model pair is the whole result.** Two runs of Haiku against identical
inputs differ by **13.3pp of zero-edit and 9 of 30 cases**, one of them by 60pp
on its own. Against that floor:

| Pair | zero-edit flips | net |
|---|---|---|
| haiku vs haiku′ — *same model* | 5 lost, 1 gained | −4 |
| haiku vs sonnet | 4 lost, 2 gained | −2 |
| haiku′ vs sonnet | 3 lost, 5 gained | **+2** |

The between-model movement is smaller than the within-model movement, and **the
net sign flips depending on which Haiku run you compare against**. `eval/README.md`
sets the bar at *six or more cases flipping one way with none flipping back*;
every pair here is mixed movement, so nothing here beats a coin toss. Two runs
of the same model before reading an A/B is advice that repaid itself
immediately — run A alone against B would have read as "Sonnet is 3.3pp worse",
and run A′ alone as "Sonnet is 10pp better".

What *does* reproduce across both Haiku runs is small and points the same way as
the shipped default: `injection-tag`, `snippet-signoff` and
`terminal-chat-newlines` are zero-edit for Haiku both times and not for Sonnet,
against `list-bullets` the other way — 3–1 to Haiku, still far below the bar.

**The actionable finding is not about models at all.** The failing tail is
*identical* in all three runs and both models — `code-identifier` 42.9%,
`numbers-money` 33.3%, `terminal-command` 37.5%, the same cases at the same
scores. Those are prompt and corpus problems that no model choice fixes, and
they are where the next hour should go. Per `eval/README.md`, the honest way to
resolve a close model call is **more cases, not more runs**; the noise measured
here is the concrete argument for that.

Two things these numbers are **not**:

- **Not comparable to `eval/results.json`.** A CLI wraps its own harness around
  the model, so 63.3% zero-edit here and 37.5% in the committed Groq baseline
  are not the same measurement. Only the three runs above compare with each other.
- **Not a latency result.** Sonnet measured *faster* than Haiku (p50 6.5s vs
  9.3s), which is backwards and is the tell that these timings are CLI startup
  and queueing, not model latency. The cost-and-latency case for Haiku is
  untouched by this and remains unmeasured.

The committed baseline was never written: `--cleanup-only` refuses to overwrite
it, all three runs went to `/tmp`, and `parla-eval verify` still reports no drift.

### Eval harness — real but not yet load-bearing

`parla-eval` now scores WER (p50/p90/failure-rate) with one canonical normalizer
applied to both sides, splits ASR-only from cleanup-only so the two regressions
are distinguishable, and has a `verify` mode that re-scores committed hypotheses
offline. 23 text cases added (fillers, self-correction, lists, numbers, code,
terminal, injection, jargon, snippets).

Two honest gaps: `eval/results.json` does not exist yet, so `verify` currently
reports zero fixtures and passes vacuously — it only becomes a CI gate once
someone commits a real run. And the two `.wav` cases have no `.raw.txt`
reference, so **the ASR leg is entirely unscored**; text cases do not substitute
for recorded audio, and the silence/long-form categories where the guards live
cannot be exercised at text level at all.

### Wave 4 — what the adversarial reviews caught

Both reviewers returned `changed-behaviour`. The refactor built and passed 281
tests *before* these were found, which is the point of reviewing separately from
implementing:

1. **Off-main `session.state` read** — a real data race. `State` carries a
   `Session`, which carries `Settings`, i.e. Swift arrays and dictionaries.
   Replaced with an `OSAllocatedUnfairLock<Int>` mirroring "which generation
   holds the mic" (0 = nobody). The comment above it still claimed a "benign
   stop-flag race" from when it guarded a `Bool`; deleted.
2. **The interpreter broke its own documented contract** — `Dictation.swift`
   opens with "effect order is the contract, never reordered", then re-entered
   `send()` from inside `perform()`, so nested effect lists ran *inside* effect
   #2. That silently moved the cleanup-endpoint warm-up to after
   `recorder.start()`, a ~50ms Electron AX probe, and a possible 574MB model
   load — regressing the exact latency path it exists to serve. Now a real queue
   inside the machine; nested sends append.
3. **A test certifying a guarantee that did not exist** — `captureEnded` was
   passed the *live* generation, making the staleness check a tautology. Fixed by
   reading the gen on the tap thread as capture ends, so the guard is now real.
4. Cancel no longer serialized behind the in-flight stream pass — a late
   `.streamTyped` could resurrect a ledger that was just erased. Cancel now bumps
   `gen`, with the hazard documented at the site.

Both new invariants were mutation-checked: reverting the queue fails the
interleave test, and removing cancel's `gen += 1` fails
`testLateStreamTypedAfterCancelCannotResurrectTheLedger`. I re-ran the second
mutation independently to confirm it wasn't a vacuous test — it fails as claimed.

The implementing agent also noticed its own first interleave test was vacuous
(with today's effect lists, every dispatching effect happens to be last, so
recursion and queueing are observationally identical) and rewrote it to hang the
nested dispatch off the *first* effect.

## Tier 2 — later

| # | Item | Files | Effort | Risk | Status | Commit |
|---|---|---|---|---|---|---|
| 1 | Streaming preview in Parla's own HUD | `HUD.swift`, `Dictation.swift`, `DictationSession.swift` | M | low | **done** | wave 5 |
| 2 | Per-dictation `PipelineMetrics` on `HistoryEntry` | `ParlaCore/History.swift`, `Cleanup.swift`, `OpenAICompatClient.swift`, Hub | M | low | **done** | wave 5 |
| 3 | Rebindable hotkeys | `ParlaCore/Hotkey.swift`, `Settings.swift`, Hub | M | med | **done** | wave 5 |
| 4 | Recording persistence + recovery | `ParlaCore/RecordingStore.swift` (new), `Dictation.swift`, Hub | M | low | **done** | wave 5 |
| 5 | Automatic dictionary learning | `ParlaCore/DictionaryLearner.swift` (new), `Dictation.swift`, Hub | L | med | **done** | wave 5 |
| 6 | Onboarding flow | `Parla/Hub/Onboarding.swift` (new), `HubWindow.swift`, `main.swift` | L | low | **done** | wave 5 |
| 7 | Prompt caching | `ParlaCore/Cleanup.swift` | M | low | **done** | threshold-gated |

### Wave 5 notes

- **#1** extends the Tier 0 gate rather than replacing it:
  `liveTyping || preview || snap.count > threshold`. `streamPreviewEnabled`
  defaults **off**, so with previews disabled the stream loop is byte-identical
  to before and the ~33% GPU duty cycle Tier 0 #1 removed stays removed.
  Preview text emits only `.hud(.preview)` — it never reaches insertion,
  history, or the transcript.
- **#2** mirrors `Trace`'s stamp vocabulary instead of adding a second timing
  path, so the persisted metrics and the env-gated trace cannot drift. Unknown
  models are recorded as **unpriced, never $0** — a local Ollama really is free,
  but so is an unknown hosted model right up until the bill arrives.
- **#4** writes the WAV before transcription. Secure dictations are refused at
  `.focusSampled` so no file is ever written; `resolve(secure:)` covers only the
  case of focus *moving* into a password field mid-dictation, which cannot be
  known in advance. Corpus mode writes `.hyp.txt`, deliberately **not** the
  `.raw.txt` the eval reads as its ASR reference — scoring whisper against its
  own hypothesis would report 0% WER forever. A human still has to correct the
  draft into a real reference, so this feeds the ASR corpus, it does not fill it.
- **#5** proposes, never applies. Nothing in `DictionaryLearner` writes
  `Settings.dictionary`; the user confirms in the Hub. This is the right bias —
  a wrong entry is injected into both the whisper `initial_prompt` and the
  cleanup prompt, so it would corrupt every future dictation.
- One build break to fix afterwards: `HubModel.onTryoutStop`'s inner closure
  parameter was non-escaping by default, but the tryout completion outlives the
  call because transcription is async.

**#7 is implemented — as a gated mechanism, not as padding.**

The audit framed this as a binary: pad the prompt with few-shot examples to
cross the cache minimum, or skip it. The third option is to ship the mechanism
and gate it on the prompt genuinely exceeding the configured model's minimum —
`cache_control` on the system block when it qualifies, **no block at all** when
it doesn't, and the prompt text left byte-identical. Today that is a documented
no-op; it activates by itself if the dictionary/snippets grow or a
lower-threshold model is configured.

Verified minimums (from the `claude-api` skill, cross-checked against
`08-cost.md:34`): opus-5 512 · sonnet-5 1024 · opus-4-5 4096 · **haiku-4-5
4096**. They are *not* monotonic across generations, which is why the table
carries a re-check-per-release warning. An unknown model never caches — a wrong
low threshold would silently send inert blocks forever.

Measured today: the fully loaded system prompt is 2,128 chars ≈ 425 est. tokens
against the Haiku default's 4,096. The estimator deliberately undercounts
(5 chars/token vs the ~4 rule of thumb) so the gate opens late — a missed cache
costs one uncached request; an inert block costs the next reader's time.

Original deferral reasoning, which the measurement confirms:

Re-checked against the shipped code rather than the audit's estimate. The
dictation system prompt literal is **560 chars ≈ 140 tokens** (~350 loaded with
dictionary, snippets and a category tone hint). Anthropic's minimum cacheable
prefix is 1024 tokens — and **4096 for Haiku**, which Tier 1 #14 made the
default. (An earlier revision of this note said 2048; the verified table in
`Cleanup.swift` is 4096, and that is what shipped.) So the gap is *wider* than when the audit was written, not narrower:
a `cache_control` block today would be silently inert, and crossing the
threshold means padding the prompt with ~1700 tokens of few-shot examples paid
on every single request to save on repeats within a 5-minute window. Measured
cleanup latency is p50 0.80s / p95 7.36s, and there is still no usage data
showing sustained bursts. Building it would be a token and latency regression
justified by nothing.

Original reasoning, still valid: the backlog's own finding is that Parla's
system prompt is ~334 tokens, below the 1,024-token cache minimum, so a
`cache_control` block today is silently inert. Crossing the threshold means
*growing* the prompt with few-shot examples, which only pays off above ~4
dictations per 5-minute window. That is unknowable until Tier 2 #2 ships usage
data. Implementing it now would be a latency and token regression justified by
nothing. Revisit after #2 has real numbers.

---

## Final review — what shipped broken

> Full structured set — all 63 findings with file:line, failure scenarios and
> verifier reasoning, confirmed and refuted — is in
> [`docs/research/11-review-findings.md`](docs/research/11-review-findings.md).
> The sections below are the narrative; that file is the record.


An adversarial review of the whole branch (six dimensions, every finding then
independently verified by a second agent told to refute it) raised 32 findings.
25 survived verification. **Three shipped items did not actually work**, which
is the part worth remembering: all three built, passed their tests, and were
committed.

| Finding | Why the tests missed it |
|---|---|
| **`AudioRecorder.prepare()` had no call site** — the warm engine and pre-roll ring (Tier 1 #7, the biggest latency item) never ran. `warm` was never true, so the engine was torn down after every dictation, `PreRollRing` was always empty, `mediaPlaying()` never ran, `scheduleRebuild()` was unreachable. | The unit tests tested the ring and the transport gate as pure logic. Nothing tested that anything *called* them. |
| **The cleanup prompt got no app context at all** — `Pipeline.clean`, the only production caller, never passed a `bundleID`, so `category` was permanently `.unknown` and `toneHint` always nil. The branch *lost* a hint `main` had. | `CleanupTests` tested `PromptBuilder` directly and stayed green throughout. The new test goes through `Pipeline.clean` for exactly this reason. |
| **Warp was never classified as a terminal** — table key `dev.warp.Warp`, real bundle ID `dev.warp.Warp-Stable`. Dictated newlines submit as shell commands. | `TextRulesTests` asserted against the non-existent ID, so it passed while the real app was unprotected. |

Plus two that were live-path defects rather than dead code:

- **`canEraseTyped` ignored selection length** (`focusedFieldState` threw
  `range.length` away), so it could not tell a bare caret from the start of a
  live selection — and the first `Delete` eats the whole selection. That is the
  ISSUES.md #6 invariant (*never delete text Parla did not write*) failing on
  the cleaned-swap path, which runs on every dictation. Now refuses whenever a
  selection is live, and the decision is a pure function with six tests.
- **The hands-free latch was unreachable in command mode** and leaked a Space
  keystroke into the front app: Tier 2 #3 routed it through exact modifier
  matching, but command mode means shift is held by definition. Hands-free now
  matches as a superset (it only fires while the trigger is physically held, so
  it cannot steal a chord); idle chords stay exact.

Also fixed: an onboarding tryout that leaked an open mic and a permanently
suspended hotkey tap (`onDisappear` cannot fire when
`isReleasedWhenClosed = false`), a `Metrics` singleton clobbered by the next
fn-down while a polish was in flight, an unconsumed `StreamWindow` splicing into
a later dictation, an unreachable secure-deletion guard on the one path that
retains the WAV, and six tests that passed whether or not the code was correct.

### Round 2 — reviewing the fixes caught two majors the fixes created

Fixes are unreviewed code. Reviewing commit `de20782` itself raised 12 findings,
11 confirmed:

- **The warm-engine fix reintroduced the exact bug its own guard was added to
  prevent.** Wiring `prepare()` latches `warm = true` at launch *before* any
  permission check, and the TCC guard lives inside `warmUp()`, so it gates only
  the warm build — `start()`'s cold path builds regardless. With `warm` true,
  `stop()` never tears down, so a unit built before the mic grant is kept alive
  forever delivering zeros, and a later grant never reaches it. Reachable by
  skipping the onboarding permission page. Fixed with a `builtAuthorized` flag
  read at build time, so an unauthorized engine is always handed back at `stop()`.
- **The hands-free chord fix was too broad — my error.** I passed the first
  reviewer's "match as a superset" suggestion through without questioning its
  scope. The only extra modifier command mode needs is `.shift`; `isSuperset`
  tolerates all of them, so `fn+⌘+Space` got swallowed (Spotlight stopped
  opening, and the dictation silently latched into hands-free). In `.idle` it
  was worse: macOS auto-decorates arrows/Home/End with the fn bit, so idle
  chords could match a synthetic fn. And the commit **deleted
  `testExtraModifierDoesNotLatchHandsFree`**, which existed to assert exactly
  the behaviour being broken. Now: shift-only tolerance, and only while a
  session is live; idle stays exact; the deleted test is restored.

Also fixed: the metrics parking mis-attributed buckets into a permanent
off-by-one; `finish()`'s no-model early return kept a stashed WAV without
consulting the secure signal; the pasteboard-invariant test attributed writes to
the nearest preceding `func`, so an unsanctioned write beside `copy()` would
pass; and five user-facing strings — including `NSMicrophoneUsageDescription`,
which is what the macOS permission dialog shows — still claimed the mic is only
open while a key is held. The warm mic is the point of the feature, so the copy
was fixed, not the behaviour. The README now also states plainly that the orange
mic indicator stays lit while Parla runs.

Seven findings were correctly **refuted** by the verifier — including a claimed
`stripNonSpeech` over-deletion and a claimed duplicate download path.

### Round 3 — the matcher was patched twice and wrong twice

Findings by round: **25 → 11 → 9**. The useful signal is not the count, it is
that the same two subsystems kept reappearing. By round 3 `AudioRecorder` came
back **fully refuted** (all four audio findings died in verification) — the warm
engine is dry. `Hotkey` produced three more majors, so it was rebuilt as a whole
rather than patched a third time.

- **The hands-free STOP matcher had never been fixed.** Round 2 fixed the
  *latch* and left its sibling two lines below alone: no `modifiers` term at
  all, under a comment claiming "bare this time: the trigger has been released,
  so no chord can match". A verifier swept all 32 modifier sets from the latched
  state: **64 swallowed, 0 passed through** — ⌘Space, ⌃Space, ⇧Return and
  ⌘Return destroyed at the tap. Pre-existing, and correctly reclassified by the
  reviewer as an incomplete fix rather than a new regression.
- **Two majors from one root cause:** `CGEventFlags` has no left/right
  distinction, so either key of a modifier pair sets the bit while `handle()`
  only sees the keycode it is bound to. Pressing the twin of a rebound trigger
  left the session stuck in `.push`, and the idle latch swallowed keystrokes
  with no edge forever.
- **Hand-written arrow/Home/End/Page/F-key chords in settings.json could never
  match**, because macOS decorates those keycodes with a synthetic fn bit the
  hand-written spelling does not carry.

The rebuild was mutation-tested per fix by extracting the pure matcher into a
standalone harness: reverting fix 1 → 116 failing assertions, 2 → 3, 3 → 1,
4 → 1, 5 → 4. The missing latched-state modifier sweep is now a test.

### The copy fix from round 2 was itself wrong

I reported last round that fixing the copy rather than the warm-mic behaviour
was the right trade. The trade was right; my execution was not — the rewrite
replaced one false claim with three:

- "idle audio ... never written to disk" was **false**: the 0.45 s pre-roll is
  prepended to the capture and written by `RecordingStore` like the rest of it.
  That is exactly the sentence a privacy-conscious reader would rely on.
- "keeps the mic open from launch" is untrue for Bluetooth, which is
  deliberately excluded (holding one open forces 16 kHz call quality and halves
  headset battery).
- "transcribes only while you hold" contradicts the shipped hands-free latch —
  including in `NSMicrophoneUsageDescription`, the one string macOS shows in the
  permission dialog.

All three now state what the code actually does, with the retention window, the
deletion point and the eval-corpus opt-in named explicitly.

### Round 4 — dry

6 raised, 4 confirmed, **all nits**. The rebuilt matcher produced exactly one
finding — a pre-existing Esc nit — and the AudioRecorder dimension was not
re-raised at all. That is the stopping condition.

Closed: the onboarding still promised *"Nothing you say leaves it"*, which cloud
cleanup contradicts (the transcript text does leave the Mac — the app says so
correctly in the README and on the Privacy page, just not here); the README's
7-day retention promise was true only at the next dictation, so the Data &
Privacy page now prunes on appear rather than listing files it simultaneously
claims are deleted; and the metrics park was created for dictations that were
owed nothing, which with history *off* handed each row the previous dictation's
numbers forever. That last fix is mutation-checked — reverting it fails the new
test with 3 assertions.

Left deliberately: **Esc stays modifier-blind.** It swallows ⌘⌥Esc once
mid-dictation, but "Esc always cancels" is a rule `problem()` enforces, an abort
you have to press bare is not an abort, the session is `.idle` immediately after
so the second press goes through, and the naive fix breaks an existing test. The
trade is now written at the branch instead of being implicit.

One refutation worth recording: a reviewer claimed this tracker misdescribed
⇧Return as un-swallowed. Refuted — the sentence describes the *bug* (pre-fix,
all 32 modifier sets were swallowed, ⇧Return included), and ⇧Return stays
swallowed by design because it produces whitespace.

## The warm mic became a setting, off by default

Round 2 concluded "the warm mic is the point of the feature, so the copy was
fixed, not the behaviour". That was the wrong half to fix. The audit that
specified the feature had already said otherwise — `01-landscape.md:248`, item
9: *"Ship the persistent hold **off by default** — openwhispr's note is that a
warm mic keeps the OS indicator lit, which users hate."* It shipped inverted,
with no setting, and no document records deciding to reverse it. A user noticed
the lit indicator within days of running it.

The evidence for the hold is weaker than the code comments imply. Every number
defending it is FluidVoice's, not Parla's — `03-latency.md:17` marks Parla's own
press→first-PCM as *"not measured, not instrumented"*, and the same
240–270 / 650–700 ms figure is credited to FluidVoice, macparakeet and hyprwhspr
in three different docs, so at most one attribution is right. The idle cost was
never measured either. `PARLA_TRACE=1` shipped in wave 2 and its output appears
nowhere in this repo.

So: `Settings.warmMic`, default false, and `prepare()` became `setWarm(_:)`.
The gate lives in the recorder rather than at the three call sites, which also
retires the one-way latch — `warm = true` was its only assignment, and both
`stop()` and `scheduleRebuild()` call `warmUp()` unconditionally, so a toggle
that did not clear it would relight the mic seconds after being switched off.
Off during a latched hands-free capture defers to `stop()` rather than pulling
the tap out mid-sentence. Four copy sites that asserted the mic is always held
open — Hub permission row, onboarding subtitle, `NSMicrophoneUsageDescription`,
README — now describe the cold default and the opt-in; the Hub toggle is
labelled by consequence ("the orange indicator stays lit"), not mechanism.

**Known cost, not yet paid down:** cold-by-default means every press now runs a
240–700 ms CoreAudio open synchronously inside the head-insert `CGEvent` tap
callback, where previously only Bluetooth did. `Hotkey.swift:491` already
recovers from `.tapDisabledByTimeout`, and Bluetooth has shipped on that path
without complaint, but it has never been measured. The fix is VoiceInk's
off-main hardware start (`03-latency.md:69`), which needs a new "starting" state
in the recorder. Measure with `PARLA_TRACE=1` before building it.

## Mic and hotkey reliability (2026-10-02)

**Branch:** `fix/mic-hotkey-reliability` (off `main` at 4be2021, not yet landed)

Two reports: the mic indicator is "sometimes always on", and the app "stops
working if left open a long time". The first was not a code defect — two builds
were installed under one bundle ID (`/Applications` held 0.1.0, which predates
`Settings.warmMic` and holds the mic for the process lifetime; the repo copy was
0.2.0). The second left no evidence: NSLog is stored as `<private>` in the
unified log, so no past failure could be read back. What follows is every
defect the investigation could demonstrate from the code, plus the log file that
makes the next report diagnosable.

| # | Item | Files | Status | Check |
|---|---|---|---|---|
| 1 | Replay a trigger release the tap never saw (`reconcile`), on tap revive and every watchdog tick | `ParlaCore/Hotkey.swift` | **done** | 4 tests |
| 2 | Unlatch the monitor when a capture ends by itself (`endSession`) — it swallowed the next Space/Return/Esc | `ParlaCore/Hotkey.swift`, `Parla/main.swift` | **done** | 2 tests |
| 3 | Rebuild a warm engine that reports running but stopped feeding: stale pre-roll ring at `start()`, or a capture with zero samples at `stop()` | `ParlaCore/AudioRecorder.swift` | **done** | 3 tests; OS trigger unverified |
| 4 | A failed model reload was permanent (`activeTranscriber` gated on `modelReady`); now retried for a model that has loaded before (`lastGoodModelPath`) | `Parla/main.swift` | **done** | build only — app target has no tests |
| 5 | Shortcut recorder left the global tap suspended after an app switch or window close | `Parla/Hub/HubPages.swift` | **done** | build only |
| 6 | Onboarding tryout kept the mic open and the tap suspended behind a minimised/background Hub | `Parla/Hub/Onboarding.swift` | **done** | build only |
| 7 | NSLog → `~/Library/Logs/Parla.log` (one `dup2` onto stderr); dictated text removed from the three log lines that carried it | `Parla/main.swift`, `ParlaCore/DictationSession.swift`, `Parla/Dictation.swift` | **done** | 1 test + mechanism verified standalone |
| 8 | The event tap runs on its own thread; edges hop to main (`emit`) | `ParlaCore/Hotkey.swift` | **done** | 3 tests; the thread itself needs a keyboard |
| 9 | A route change mid-dictation rebuilds the engine under the capture instead of recording silence to the end (`rebuildAction`) | `ParlaCore/AudioRecorder.swift` | **done** | 5 tests; needs a real device switch |
| 10 | One shortcut recorder armed at a time | `Parla/Hub/HubPages.swift` | **done** | build only |

**#1 trusts the HID modifier flags only for a press whose trigger-down they
agreed with** (`hidTracksTrigger`, sampled per press at callback entry). A
trigger that never appears in `CGEventSource.flagsState(.hidSystemState)` — a
firmware fn, Screen Sharing, a remapper — would otherwise have its dictation cut
at the next 5 s watchdog tick; with the gate it keeps the old behaviour. A
replayed release is never "short", so its audio is transcribed, not discarded.
**Needs one check on real hardware:** hold fn for 15 s and confirm the dictation
is not cut short.

**Review of the first commit (f6b4fad): 7 raised, 5 fixed, 2 answered.** The
trust was sampled *after* the capture start it was meant to protect, so a
release during that stall — the motivating case — left it unearned; it also
latched for the process. A wedge that landed mid-capture reset the ring and hid
from `isStale` forever (hence the zero-sample check). A failed `freopen` closes
fd 2 before failing. The dictionary-learning line still logged the corrected
words. The reload retry ran on every press for a model that had never loaded.
Answered, not changed: the clock question is moot now that a replayed release
carries no timestamp, and the tests cover the pure halves only — the HID read
and the tap wiring need a keyboard.

**#8 was first skipped, then done a different way.** The named fix was an
off-main hardware start, which needs a "starting" state in the recorder and the
reducer. The cheaper cut is the other side of the same seam: leave the capture
start on main and take the *tap* off it. The callback now runs the pure state
machine under a lock and returns in microseconds; `emit` queues each edge to
main in decision order. That removes the tap timeout as a failure at all —
main can stall for as long as it likes — and stops every keystroke in every app
from waiting behind Parla's device open. Main still blocks ~150–500 ms per
press; only Parla's own HUD can feel that. `endSession` is skipped while an edge
is still queued, so a cap firing on main cannot unlatch a press main has not
seen yet.

**#9.** `AVAudioEngine` stops itself on a configuration change and nothing
restarted it mid-capture: the dictation went on "recording" nothing until
release. The debounced rebuild now covers a live capture too — same samples,
new engine, `capturing` never drops. Roughly the 0.5 s debounce plus the device
open is lost from the audio. A selected mic that vanishes falls back to the
system default; no input at all still ends the capture as `.deviceLost`. Bounded
at `maxResumes` laps in case a route never settles.

**Review of that commit (9190fb6): no definite defect; 3 hedges taken, 1 test
tightened.** A dead port's tap thread would have stayed parked in `mach_msg` —
removing a run loop's only source does not wake it — so `ensureAlive` now stops
it. The tap callback drains its own autorelease pool. And `isRunning` alone is
no longer what decides a mid-capture resume: the tap's own heartbeat
(`recentlyFed`) is the second opinion, because an engine can report running and
deliver nothing. Left as it was: `build()` registers the configuration observer
after `engine.start()`, so a change that opening the engine itself provokes can
be missed — moving it earlier risks ending AirPods dictations at the resume
limit, and that path has shipped without complaint.

**Still open:** main blocks for the device open on every press (see #8). And
everything marked "needs a keyboard / a real device switch" above is unverified
on hardware.

## Log

| When | What |
|---|---|
| 2026-08-11 | Audit complete — 64 agents, 0 errors. 13 docs written to `docs/research/`. |
| 2026-08-11 | All 8 Tier 0 claims verified against source; every `file:line` reference accurate. |
| 2026-08-11 | This tracker created. Branch `feat/audit-implementation`, docs committed (8e4f58e). |
| 2026-08-11 | Wave 1: Tier 0 #1–#7 landed. 6 agents on disjoint files, 0 conflicts. 173/173 pass. |
| 2026-08-11 | Tier 0 #8 landed alone (chunk 20→200). 174/174 pass. Manual smoke test still outstanding. |
| 2026-08-11 | Wave 2: Tier 1 #1, #2, #3, #6, #9, #12 landed. 190/190 pass. |
| 2026-08-11 | Wave 3: Tier 1 #4, #5, #7, #10, #11, #13, #14 landed. 240/240 pass. Model catalog hashes + sizes verified against Hugging Face. |
| 2026-08-11 | Wave 4: Tier 1 #8 `DictationSession` extracted. main.swift 1364 → 458 lines at the refactor (499 today; the audit measured 1,170). Two adversarial reviews found 5 defects; all fixed. 284/284 pass. **Tier 1 complete.** |
| 2026-08-11 | Wave 5: Tier 2 #1–#6 landed. 356/356 pass. **All 28 implementable items done; #7 skipped by the audit's own reasoning.** |
| 2026-08-11 | Closing pass: `LICENSE-COMMERCIAL.md` added. |
| 2026-08-11 | Review round 1 (whole branch): 32 raised, **25 confirmed / 7 refuted**. All fixed. 367/367 pass. |
| 2026-08-11 | Review round 2 (the fix commit itself): 12 raised, **11 confirmed / 1 refuted** — the fixes had introduced 2 majors. All fixed. 373/373 pass. |
| 2026-08-11 | Review round 3 (twice-wrong subsystems): 13 raised, **9 confirmed / 4 refuted**. AudioRecorder came back fully refuted — dry. Hotkey rebuilt wholesale. 381/381 pass. |
| 2026-08-11 | Review round 4: 6 raised, **4 confirmed / 2 refuted — all nits, zero majors, zero minors.** Dry. 382/382 pass. |
| 2026-08-11 | **Tier 0 #8 verified: TextEdit, Ghostty, Slack, Cursor — 20/20 cases, 0 dropped characters, exit 0 each.** Required fixing 6 defects in `parla-insert-check` (2 of which produced false FAILs) and raising the AX walk past Electron depth. 398/398 pass. |
| 2026-08-11 | **Tier 1 #14 settled: `claude-haiku-4-5` stays.** No Anthropic key, so `parla-eval` gained `--cleanup-cmd` and ran Parla's real prompts through `claude -p`. 3 runs: the same-model noise floor (9/30 cases, 13.3pp) exceeds the Haiku-vs-Sonnet signal, whose net sign flips between runs. The failing tail is identical across both models. |
| 2026-08-13 | **Merged `fix/dictation-bugs` (2026-08-06/07) into the audit line.** 12 conflicted files; the audit rewrite already covered most of the bugfixes in its own design, so the resolution takes the state-machine architecture and ports the four fixes it lacked: the secure-field guard on paste-last/history inserts, swallowing autorepeats of swallowed keys, the tap-liveness watchdog + App Nap opt-out, and multi-word marker spans in the stripNonSpeech emptiness check. Also implemented the fallible transcribe for real — the branch had changed the signature and docs but left `return ""` at the one line that detects failure, so an errored stream pass could still commit a cut and silently delete that audio span; `transcribe` now returns nil on error/abort and every caller distinguishes failure from silence. 404/404 pass. |
| 2026-08-13 | **Merge-resolution review: 6 raised, 5 fixed, 1 documented.** The atomic AX swap had survived only as an uncalled helper — now wired into `.replaceTailIfOurs` with the keystroke path as fallback; the non-live landing branched on fn-down-latched focus instead of the landing probe; transforms regained the sanitizer's quote-strip ("put this in quotes" undone) — trim-only again; the 60s cleanup timeout (safe only in the old detached-polish design) held the next dictation hostage on audit's serialized chain — back to 15s with the ceiling named; dead `warmCleanupConnection` deleted and four stale doc claims corrected. Documented, not fixed: a refused fn-down can leave the hotkey monitor holding a ghost session that eats one keystroke (ISSUES #5). 405/405 pass. |
| 2026-08-14 | **Warm mic is now `Settings.warmMic`, off by default** — the audit specified that default (`01-landscape.md:248`) and it shipped inverted. `prepare()` → `setWarm(_:)` puts the gate in the recorder and retires the one-way `warm` latch, so switching it off actually puts the indicator out. Four copy sites corrected. Open cost: the cold path's 240–700 ms device open now runs on every press inside the event-tap callback — measure with `PARLA_TRACE=1` before deciding on an off-main start. 407/407 pass. |
| 2026-10-02 | **Mic/hotkey reliability, 7 fixes on `fix/mic-hotkey-reliability`.** Missed trigger release replayed from the HID flags; self-ended capture unlatches the monitor; wedged warm engine rebuilt at start(); failed model reload retried; armed shortcut recorder and backgrounded tryout no longer leave the tap suspended; NSLog lands in `~/Library/Logs/Parla.log` with transcripts kept out of it. Root cause of "mic always on" was a stale 0.1.0 build in `/Applications`, not code. 417/417 pass. |
| 2026-10-02 | **The three items left open, closed.** Event tap moved to its own thread with edges delivered on main in order; a route change mid-dictation resumes the capture on a rebuilt engine; one shortcut recorder armed at a time. Reviewed: no defect, three hedges taken. 425/425 pass. |
| 2026-10-02 | **Cleaned swap doubled the text in Electron** (user report, reproduced in T3 Code: raw landed, then the cleaned text appeared on top of it). `replaceTypedTail` read back ONCE immediately after `AXUIElementSetAttributeValue`, but Chromium applies AX sets in the renderer after returning success (the async behaviour the `AXFocused` poll already documents), so the stale read made it report failure and the keystroke fallback typed the cleaned text a second time while the write landed anyway. The read-back now polls (≤10×50 ms; AppKit confirms on the first pass), and an issued-but-unconfirmed write returns `.unverified` — the field is left alone and history keeps the cleaned text, because two write mechanisms must never run for one edit. Keystroke fallback remains only when no write was issued (`.unavailable`). 427/427 pass. |
| 2026-10-02 | **Reconcile's re-press gap closed** (user report: "what is said in one dictation carries over to another" — a missed fn release merged two dictations into one capture, and a re-press inside the watchdog's 5 s window re-armed `triggerHeld` so the tick ended nothing). The bound key reporting DOWN again while its own push session is live is itself proof the release was missed: `handle()` now splits there — finalizes the old session, starts the new one. Twins stay safe via `downKeyCode` + per-key `CGEventSource.keyState`. 427/427 pass. |
| 2026-10-08 | **v0.5.0: first binary release.** `scripts/release.sh` tags, builds a universal Developer ID-signed DMG with the hardened runtime and the `audio-input` entitlement (without it the hardened mic is silently dead), notarizes, staples, and opens a draft GitHub release. Bundle version now read from the tag (the plist had drifted to 0.3.0 behind the v0.4.0 tag, which would have made the update check nag about the running version). Bundle ID → `io.github.wannabeepolymath.parla`; upgraders re-grant Mic/Accessibility once. Also shipped: paste validation keyed on destination identity, not its text. Smoke-tested: notarization accepted, Gatekeeper accepts, app launches and Metal initializes from the DMG; a real dictation on the signed build is still unverified. 459/459 pass. |
