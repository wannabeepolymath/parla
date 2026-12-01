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
```

The provider route uses the provider, model and base URL from Parla's `settings.json`. It reads the key
only from the environment: `ANTHROPIC_API_KEY`, or the variable named in `cleanup.apiKeyEnvVar` for an
OpenAI-compatible server. It never reads Keychain and never prints the key.

Each run writes three files beside each transcript: `notes.<route>.json`, `review.<route>.csv`, and
`stats.<route>.json`. The stats file holds items, dropped, incomplete windows, model calls, seconds and
transcript bytes. An existing review sheet is never overwritten. To regenerate a recording, delete its
sheet first.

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

## Gates (proposal, S5)

Change these numbers before the first run, not after. With fewer than ten recordings, the tool reports
"not enough recordings" instead of pass or fail. It also gives no verdict while any answer is still
blank.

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
