# Parla eval harness

Reports output differences per leg, with separate offline scorer-drift and
[reviewed output-policy checks](quality/README.md):

- **zero-edit rate** — fraction where the output needs *zero* edits versus a
  human-written golden (case- and punctuation-sensitive). This is the product
  promise, and it is binary. All whitespace runs are folded, including newlines.
- **WER** — word error rate over a canonically normalized token stream, so a
  one-word regression is distinguishable from a total failure. Reported as
  corpus WER, **p50, p90 and failure rate (WER > 20 %)** — a mean hides exactly
  the tail that makes a dictation app feel broken.

- **structure-match** — case/punctuation-sensitive exact match after folding
  horizontal whitespace within lines and normalizing line endings/outer
  whitespace. Internal newlines and blank lines remain significant.
- **newline-fidelity** — exact match of newline positions at cumulative
  whitespace-delimited word offsets; repeated offsets encode blank lines.
  This isolates layout from spelling/punctuation but does not judge meaning.
  Together with structure-match it catches paragraph-only changes that retain
  zero WER. Horizontal indentation/spacing is not evaluated.

Both sides of every WER comparison go through the **same** normalizer
(`Eval.werTokens`): curly apostrophes folded first, then case, punctuation,
whitespace and single-word numbers (`six` == `6`). Normalizing one side only is
the most common way a WER harness lies. Digits still count for zero-edit rate,
which is why both metrics are reported.

```
swift run parla-eval [dir]            # full pipeline: wav → whisper → cleanup
swift run parla-eval --asr-only       # whisper leg only  (no API key needed)
swift run parla-eval --cleanup-only   # cleanup leg only  (no model needed)
swift run parla-eval --cleanup-only --apple-intelligence  # on this Mac only
swift run parla-eval verify           # scorer drift over committed hypotheses, offline
.build/debug/parla-eval quality-check  # explicit reviewed text-output policy, offline
swift run parla-eval compare a b      # diff two results files (see A/B below)
```

`dir` defaults to `eval/cases`. The two partial modes exist so an ASR
regression and a cleanup regression are never conflated.

`--apple-intelligence` requires on-device cleanup in full or cleanup-only runs.
It skips saved settings and refuses to run if the system model is unavailable.
Cleanup defaults to English. Use `--language fr`, for example, for French.
It cannot be combined with `--model` or `--cleanup-cmd`.

`--model <id>` swaps the cleanup model for that run
only, and `--out <path>` writes the fixtures somewhere other than
`eval/results.json`. Together they are the A/B recipe below.

## Collect four days of private drafts

1. In Data & Privacy, turn on **Keep history** and set **Keep the last**
   high enough for four days (default 50, maximum 1,000). Turn on **Keep
   audio from failed dictations** and leave **Delete after** at seven days
   or longer. This timer also prunes successful recordings kept for evaluation.
2. Quit Parla. Start it with `PARLA_KEEP_RECORDINGS=1 /Applications/Parla.app/Contents/MacOS/Parla`
   and use that launch command after any restart during the four days. This
   keeps successful audio and transcripts on disk. Quit and reopen normally
   to stop collecting. Export before History rolls over or the audio expires.
3. Run `swift run parla-eval collect --from 2026-12-01 --to 2026-12-04`,
   replacing both dates with the first and last local recording days (inclusive).
   The offline export creates an owner-only folder at
   `~/Library/Application Support/Parla-Evaluation/<today>/drafts`.
   For another export use `--out` with a new private local folder outside the
   repository. Files are owner-only (0600). The tool refuses iCloud Drive,
   CloudStorage, Dropbox, Google Drive, OneDrive and iCloud-synced Desktop
   or Documents folders. Keep drafts away from other sync services too.

`review.tsv` lists each draft by number. A recorded History ID takes precedence.
An older recording pairs by exact raw text only if a single recording and a
single unclaimed History row match. Unpaired drafts copy the
raw guess into the golden. **Listen to every WAV and correct both text files**
before counting a case. The raw file should contain exactly what you said,
and the golden should contain what you wanted typed. Never commit personal
recordings, transcripts or results. Delete private exports separately when done.

## Case kinds

A case is `NAME.golden.txt` — the expected **cleaned** text — plus at least one
input:

| File | Role |
|---|---|
| `NAME.wav` | 16 kHz mono audio; drives the whisper leg |
| `NAME.raw.txt` | verbatim transcript: the **ASR reference** when a `.wav` exists, otherwise the **cleanup input** (a text-only case) |

**Text cases need no microphone.** Provider runs exercise cleanup directly.
The separate `quality/cases` corpus adds 25 authored minimal-pair and layout
examples. These are textual goldens, not human speech/audio evidence. Existing
`cases` also includes synthetic WAV fixtures; consented human speech coverage
remains separate work. Offline checks never invoke cleanup.

Golden files may lead with header lines, which are stripped before comparison:

```
# category: terminal
# app: Ghostty
# bundle: com.mitchellh.ghostty
- npm install - npm run build - npm test
```

- `category` — groups the per-category WER breakdown in the report.
- `app` — the app name given to the cleanup prompt (tone).
- `bundle` — the insertion target. Terminals and chat apps where Return submits
  get `TextRules.flattenForTerminal` applied to the output, exactly as the app
  does, so a list dictated into a terminal is checked on one line.

Categories currently covered by text cases: `fillers`, `self-correction`,
`lists`, `numbers`, `code`, `terminal`, `injection` (instruction-shaped speech
that must be transcribed, never obeyed), `jargon`, `snippets`.

## Reproducibility

The cleanup context is pinned to `eval/context.json` (dictionary, snippets and replacements),
**not** to your live Settings — an eval that reads the developer's settings is
not reproducible. Only provider credentials (key, model, base URL) still come
from Settings. Omitted replacement rules default to an empty list; without a
fixture, all three vocabulary fields are empty. The ASR leg uses the same
fixture dictionary: the engine is acquired with it and derives the Whisper prompt
exactly as the app does. The ASR rows in the committed `eval/results.json` were
produced before this, through an explicit prompt path; they have not been regenerated.

## A/B: comparing two cleanup models

The default `cleanupModel` was picked on cost and latency. This is the recipe
for measuring it. **It has been run once** — haiku-4-5 vs sonnet-5, plus a
same-model calibration run — and the answer was that this corpus cannot tell
them apart: the noise between two runs of the *same* model (9 of 30 cases,
13.3pp of zero-edit) was larger than anything between the two models, and the
net sign flipped depending on which calibration run you compared against. See
`progress.md`, "Tier 1 #14". The default stands, and the next useful move is
more cases, not more runs.

`--model` replaces the cleanup model for one run and never writes
`settings.json`. It covers both provider shapes — `anthropic` reads
`cleanupModel`, `openai-compatible` reads `cleanup.model` — so pass whatever id
your configured provider serves. Credentials and base URL still come from
Settings; only the model name moves.

```
swift run parla-eval --cleanup-only --model <A> --out /tmp/ab-a.json
swift run parla-eval --cleanup-only --model <B> --out /tmp/ab-b.json
swift run parla-eval compare /tmp/ab-a.json /tmp/ab-b.json
```

`--cleanup-only` keeps whisper out of it: no model download, and the ASR leg
cannot drift between the two runs. The output goes to `/tmp` deliberately —
`eval/` is not gitignored, and these files are scratch. Only the default
`eval/results.json` is the baseline `verify` gates on, and it must stay a run of
the default model, which is why a partial mode still refuses to write it.

`compare` prints, per leg and per category, zero-edit rate, corpus WER and
p50/p90 — then **the cases the two runs scored differently, worst first, with
the golden and both outputs**. Read that list. The aggregates tell you *whether*
something moved; only the per-case diff tells you *why*, and whether the model
that scores better is better in ways you want.

It exits `0` even when one model is plainly worse: that is the result, not a
failure. Non-zero means the comparison could not be made at all — `3` for a
missing or unreadable file, `2` for two files with no case in common.

### How big a delta is worth acting on?

Cleanup is **not deterministic**. The same model on the same case can return
different text on two runs, so both metrics move when nothing has changed. Two
runs of the *same* model are the calibration for this, and are worth doing once
before reading any A/B. Against today's corpus — **n = 32** cleanup cases, ~370
reference words — the resolution is coarse:

| Smallest thing that can move | What it shows up as |
|---|---|
| one case flipping zero-edit | 3.1pp of zero-edit rate |
| one word edited | 0.27pp of corpus WER |

So, concretely:

- **One or two cases (≈3–6pp of zero-edit) is noise.** A corpus WER move under
  ~1pp is three or four edited words across all 32 cases — also noise. Do not
  move the default on either.
- **Six or more cases flipping one way with none flipping back** is the smallest
  result that beats a coin toss at this n (sign test, p ≈ 0.03). Mixed movement
  needs more than that.
- **Do not decide on p90.** At n = 32 it is set by the worst three or four
  cases. Use it to find cases to read, not to pick a model.

Re-running to break a tie helps less than it feels like it should. More runs
average out the model's per-run noise, but they cannot shrink the uncertainty
that comes from having only 32 cases, and they keep resampling the same 32
choices. **The honest way to settle a close call is more cases** — ideally in
the category where `compare` showed the two models disagreeing — not more runs
of the cases already here.

## Recording an audio case

`say` and other TTS **will not do** — the whole point is real speech (fillers,
self-corrections, trailing-off). Record yourself:

- QuickTime Player → New Audio Recording → export, converted to 16 kHz mono, or
- `sox -d -r 16000 -c 1 eval/cases/name.wav` (Ctrl-C to stop).

Then write `name.raw.txt` (what was actually said, verbatim — this scores the
ASR leg) and `name.golden.txt` (what Parla should have inserted).

## Decoder experiments

`--experiment`, `--whisper-model`, `--language` and `--evidence-out` run eval-only decoder switches
(non-speech suppression, carried prompt, beam search, native VAD, another model file) and record
native decoder evidence. No app setting changes. See [`experiments.md`](experiments.md).

## Acoustic smoke tier

`eval/smoke/` holds a small, separate tier that runs real recognition with the pinned `base.en`
model on a few licensed clips (`.github/workflows/acoustic-smoke.yml`, manual and weekly). It
catches native integration breakage, not model quality. See [`smoke/README.md`](smoke/README.md).

## `verify` — the scorer-drift CI gate

A full run writes `eval/results.json`: every scored leg with its reference and
hypothesis. Commit it. `parla-eval verify` re-scores those committed
hypotheses with today's normalizer and scorers — **no model, no API key, no
network** — so scorer drift in fixed inputs is caught in seconds. It does not rerun cleanup,
sanitization, delivery or model inference, and does not enforce absolute quality.
Existing failing baseline hypotheses remain visible but do not fail this mode.
Until a full run has been done
and committed, `verify` reports zero fixtures and exits 0.

## `quality-check` — the explicit output-policy CI gate

[Policy, format, exit codes, limitations and real-result workflow](quality/README.md).
This separate offline gate checks complete case coverage, structure-sensitive
accepted text (including reviewed alternatives) and protected literal counts.
CI checks the authored outputs; a pass validates the evaluator and reviewed
fixtures, **not measured live model quality**. Real generated results can be
checked with `quality-check --out /path/to/results.json` without a model/network.
Missing cases, unreadable results and malformed rules fail rather than skip.

Report/compare show structure-match and newline-fidelity alongside unchanged
WER and zero-edit. Compare includes layout-only disagreements, including when
both outputs miss the golden, and escapes newlines in case details. These new
metrics do not change `verify` drift semantics or full-run WER exit thresholds;
`compare` still never returns 1.

## Requirements (full run only)

- The whisper model at `~/Library/Application Support/Parla/models/ggml-base.en.bin`.
- An Anthropic API key: `ANTHROPIC_API_KEY`, or `anthropicApiKey` in Settings.

## Output

```
near cleanup correction-number (wer 0.0%)
  golden: The timeout is 10 seconds.
  actual: The timeout is ten seconds.
cleanup: n=23  zero-edit 21/23 (91.3%)  wer 1.8%  p50 0.0%  p90 5.0%  fail(>20%) 0/23
  by category: code 2.1%  fillers 0.0%  injection 0.0%  ...
  latency p50/p95: 0.81s/1.02s
```

Exit codes: `0` clean · `1` quality regression (some case scored WER > 20 %) ·
`2` model or API key missing, or unusable `compare` arguments · `3`
infrastructure error (unreadable WAV, cleanup request failed, unreadable
`compare` input). A network flake and a real quality regression must never
share an exit code — and for the same reason `compare` never returns `1`: one
model scoring worse than another is its answer, not its failure.

`swift run parla-eval --self-check` asserts the `compare` arithmetic offline in
a few milliseconds — no corpus, no key, no network. It is the only check the
comparison math gets, because exercising it for real costs two full runs.


## `corpus-check` — bounded offline corpus admission/reporting

```
parla-eval corpus-check MANIFEST [--results SAVED_RUN [--against OTHER_RUN]]
```

All paths are read inputs. No `--out` is accepted, and no files, settings,
credentials, cleanup command or model are created/accessed by this mode. Mixed,
unknown, duplicate and incomplete arguments refuse before legacy dispatch.
Exit `0` means valid declared bindings, **not a quality pass**; exit `2` means
invalid/unreadable input. Manifest-only success measures no model quality.
Saved results require strict complete terminal coverage and exact manifest,
audio/reference/revision/input bindings; scores are recomputed with the existing
scorers. Failures/skips and no-speech controls remain visible separately from
scored speech. Paired pipeline cleanup remains dependent on its ASR inputs.
No transcripts or private paths are printed.

[Exact versioned schema, bounds, filesystem/attestation limits, external-generator
contract and proposed human collection/reference/withdrawal protocol](human-corpus-protocol.md).
Consent/engine declarations are not truth certification. No actual human corpus
or live quality evidence is supplied; B02 remains partial. Existing verify,
quality-check, comparison, scorer arithmetic and live-run contracts are unchanged.

## Human corpus

1. Collect consented audio and reviewed references per the
   [protocol](human-corpus-protocol.md); author `manifest.json`.
2. `parla-eval corpus-check MANIFEST` — admission only.
3. `parla-eval corpus-run MANIFEST --out RUN.json --run-id ID --config-revision ID [--whisper-model PATH] [--context FILE]`
   — runs the local ASR leg once and writes only `RUN.json` (new file, 0600),
   then re-admits it. Exit 0 written and admitted, 2 refused input or arguments,
   3 infrastructure. Keep corpus and run files out of git unless consent covers
   publication. Paths must be canonical (for example `/private/tmp`, not `/tmp`).
4. `parla-eval corpus-check MANIFEST --results RUN.json [--against OTHER.json]`
   — scores and, with two runs, pairs them.

For WER comparable to published Whisper numbers, use OpenAI's English text
normalizer **externally**: export each row's `hypothesis` and the manifest's
verbatim reference from a run file, then score them with the upstream `whisper`
Python package's normalizer in a separate environment. Nothing in this repo
ports or vendors it, and those numbers are not what `corpus-check` reports.
