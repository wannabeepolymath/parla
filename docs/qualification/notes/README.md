# Notes qualification (lane 15)

Shows whether notes are good enough to release, and whether on-device notes are good enough to be the
default. The scores come from real recordings and from one person's judgement. No agent writes a score
here.

## Consent

Use only recordings where everyone who speaks has agreed to the recording being used to test Parla.
Do not use synthetic meetings or public datasets in place of them. Keep the folder out of git.

## Folder

One subfolder per recording:

```
recordings/
  2026-12-03-standup/
    transcript.json   # the note's transcript.json, copied from Parla
    reference.md      # written by a person BEFORE reading Parla's notes
```

`reference.md` lists the decisions, tasks and facts that a careful listener would want in the note, one
per line. Lines that start with `#` are headings and are skipped. A leading `- ` or `* ` is removed.

## Run

```sh
swift run parla-eval notes recordings --route onDevice    # needs Apple Intelligence on this Mac
ANTHROPIC_API_KEY=… swift run parla-eval notes recordings --route provider
OPENAI_API_KEY=… swift run parla-eval notes recordings --route provider --model gpt-…
OPENAI_BASE_URL=http://localhost:11434/v1 swift run parla-eval notes recordings --route provider   # keyless local server
```

The provider route takes everything from the environment. It never reads Parla's `settings.json` or
Keychain, and never prints the key.

- `ANTHROPIC_API_KEY` selects Anthropic.
- Otherwise `OPENAI_API_KEY` selects an OpenAI-compatible server: OpenAI, or the one at `OPENAI_BASE_URL`.
- `OPENAI_BASE_URL` with no key is allowed for a local server; the tool says on stderr that it runs without a key.
- `--model` picks the model. Without it, Anthropic uses Parla's default cleanup model and an
  OpenAI-compatible server uses its first listed model.
- With none of these set, the tool names the variables and exits with status 2.

Each run writes three files beside each transcript: `notes.<route>.json`, `review.<route>.csv`, and
`stats.<route>.json`. The stats file holds items, dropped, incomplete windows, model calls, seconds and
transcript bytes. If generation fails, it writes `failed.<route>.txt` with the reason instead. A recording
that already has any of these files for the route is skipped, so nothing is overwritten. To regenerate a
recording, delete its files for that route first.

Do not run two evaluations at once on the same folder.

## Score

1. Open each `review.<route>.csv`. For every item, set `supported` to `yes`, `partly` or `no`, judged
   against the cited lines. For every reference line, set `covered` to `yes` or `no`.
2. Run `swift run parla-eval notes --score recordings`.

The score prints, for each arrangement:

- the share of items that are supported, partly supported and not supported;
- the share of reference lines that are covered;
- how many recordings had an incomplete window;
- the dropped items and the seconds taken for each recording.

Blank answers are counted as unfilled and are reported, not scored.

Every recording folder is accounted for. A recording whose generation failed, that has no sheet, or whose
sheet cannot be read is listed as missing, and the tool gives no verdict and exits with status 1 until it
is fixed. A sheet cannot be read if its header row or its reference block is missing, if an answer is not
one of the allowed values, or if its item rows do not match the item count in the stats file. When both
arrangements were run, each is scored only on the recordings that both have.

## Gates (proposal, S5)

Change these numbers before the first run, not after. With fewer than ten recordings, the tool reports
"not enough recordings" instead of pass or fail. It also gives no verdict while any answer is still
blank, while any recording is missing, or when there are no items or no reference lines to judge.

| Measure | Release notes | On-device as default |
|---|---|---|
| Items judged supported | at least 95% | at least 95% |
| Items judged not supported | at most 1% | at most 1% |
| Reference lines covered | at least 80% | at least 70% |
| Recordings with any incomplete window | at most 1 in 10 | at most 1 in 10 |
| Time from stop to notes, one-hour recording | reported | reported |

The ten recordings should be three meetings with two tracks, two one-on-ones, one lecture, one
appointment-style conversation and three quick thoughts. If the product will claim other languages, at
least two should not be in English. The tool counts recordings. It does not check this mix, so the
person checks it.

## Results

Filled in by the person who scored the sheets.

| Date | Arrangement | Recordings | Supported | Partly | Not supported | Covered | With incomplete window | One-hour time | Release gate | Default gate |
|---|---|---|---|---|---|---|---|---|---|---|
