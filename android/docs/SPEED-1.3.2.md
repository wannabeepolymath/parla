# Android recognition speed (1.3.2-speed)

Phone report (Motorola edge 50, Dimensity 7300, Base English f16): about 2.7 s `whisper_decode` and 0.3 s `model_load` for every short dictation. All numbers below come from the **Mac proxy** (Apple M4 CPU, no Metal or Accelerate, the bridge's exact context and decode parameters, `parla-bench`). The Mac was shared with other work, so only interleaved runs are used for timing claims. Phone numbers still need `scripts/bench-device.sh`.

## Where the time goes

`whisper_print_timings` split, f16, 6 threads, one cold run per clip (Mac):

| clip | load | mel | encode | decode+batch | full |
|---|---|---|---|---|---|
| "branch" in 2 s | 104 | 2 | 700 | 24 | 735 |
| 5 s phrase in 15 s | 125 | 12 | 900 | 85 | 1008 |
| 5 s phrase in 24 s | 133 | 14 | 856 | 51 | 931 |
| 20 s paragraph | 116 | 12 | 887 | 348 | 1280 |
| 71 s file | 116 | 39 | 2648 | 2532 | 5400 |

A short dictation is almost entirely the fixed 30 s encoder pass, whatever was said. The model load repeats on every call.

## Accuracy method

There are 223 clips: 96 one-word clips (24 words including names, 4 `say` voices), 40 TTS phrases in 15 s recordings, 13 mixed clips, and 74 real-speech segments cut from the device recordings `09`/`12` (tight cuts, plus the same cuts padded inside 15 s of noise). Each config's text is compared with the f16 full-window text for the same clip, and disputed cases are checked against the true transcript.

## Results

| config | changed clips vs f16 full window (of 223) | whisper time |
|---|---|---|
| fresh `whisper_state` per call, weights resident | 0 (identical to a cold load) | load ~2 ms instead of a full load |
| any `audio_ctx` shrink on one-word clips (floor 384–1000, with or without trim) | 3–7 worse per 96 words ("invoice"→"inverse", "delete"→"the leaves"); floor 512 once looped "stop stop stop…" | 2–4× faster |
| shipped window (`window_for`: trim, ctx = speech + 64, floor 512, multiple of 256, speech ≥ 3 s only) | 4: 1 worse ("Our"→"Ava"), 1 better, 2 neutral | 0.35× on the 110 clips it shrinks |
| same with floor 256 | 7: 3 phrases repeated themselves | — |
| q8_0 Base, full window | 2 (both closer to the truth) | 0.56× |
| q5_1 Base, full window | 9, including "Sure"→"Shul" | 2.0× (slower) |
| whisper Silero VAD (v5.1.2), full window | 1 of 210 | no gain (the encoder still runs 30 s) |
| long files 09/12 (71 s, 114 s), WER vs truth | f16 1.0%/1.7%, q8_0 1.0%/1.7%, q5_1 1.0%/1.7% | q8_0 0.57–0.61× |

Interleaved medians, 4 threads, load + full in ms (`before` = cold load each call, as in 1.3.2):

| clip | before | resident | resident + window | q8_0 | q8_0 + window |
|---|---|---|---|---|---|
| 5 s phrase in 15 s | 519 | 515 | 196 | 332 | 134 |
| 5 s phrase in 24 s | 527 | 483 | 154 | 272 | 74 |
| "branch" in 12 s | 492 | 455 | 447 | 240 | 252 |
| 16 s paragraph in 23 s | 604 | 575 | 391 | 325 | 217 |

Mac threads (4P + 6E): 4 → 450 ms, 6 → 385, 8 → 328. The phone's A55 little cores are much weaker than M4 E-cores, so this does not transfer; measure on the phone.

## Why the window is restricted

- **Multiple of 256.** With flash attention, the decoder's cross-attention reads `GGML_PAD(audio_ctx, 256)` slots (`whisper.cpp` decoder graph), but the encoder writes only `audio_ctx` of them. In a reused state the extra slots held stale K/V from earlier calls, so results depended on the previous dictation. A fresh state per call plus a 256-multiple ctx removes that.
- **Speech under 3 s keeps the full window.** Every shrink flipped a few common single words. This matches the Mac app's note about "branch" → "*".
- **English-only, untimed, at most one window.** Untimed `whisper_full` seeks a whole 30 s after each window. Multilingual models have not been measured.

## Phone benchmark (for the device agent)

```sh
sh android/scripts/bench-clips.sh /tmp/parla-clips        # synthetic clips + expected text (never commit)
E=/Users/daksh/mySpace/code/wisper/android/evidence/device-1.3.2   # untracked, main checkout only
for n in 09 12; do cp $E/$n-long-source.wav /tmp/parla-clips/long$n.wav; cp $E/$n-long-expected.txt /tmp/parla-clips/long$n.txt; done
curl -L -o /tmp/ggml-base.en-q8_0.bin https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en-q8_0.bin
sh android/scripts/bench-device.sh /tmp/parla-clips path/to/ggml-base.en.bin /tmp/ggml-base.en-q8_0.bin
# defaults: THREADS="4 6 8" CTX="0 app" RUNS=3 CLIPS="w-*.wav p*.wav long*.wav" COOL=15; KEEP=1 keeps /data/local/tmp/parla-bench
```

The script prints one row per model × config: load, encode, decode, full (sums of per-clip minimums), clips with any word error, and fallbacks. Raw rows go to `android/app/build/device-bench/results/`. `ctx0` rows carry the stage split; `ctxapp` rows are the shipped lifecycle. The script pushes only to `/data/local/tmp/parla-bench` and removes it afterwards, without root or app data. Model files: f16 `ggml-base.en.bin` 147964211 B, SHA-256 `a03779c8…6d002`; q8_0 `ggml-base.en-q8_0.bin` 81781811 B, `a4d4a076…f8c87e`; q5_1 `ggml-base.en-q5_1.bin` 59721011 B, `4baf70dd…fdd2f`; Silero `ggml-silero-v5.1.2.bin` (huggingface ggml-org/whisper-vad) 885098 B, `29940d98…ea2cf`.

## Streaming head passes (Mac parity): not implemented

The Mac decodes 10 s "heads" during recording once the unconfirmed tail passes 15 s (`StreamWindow.threshold`), so after Finish it decodes only the tail. On the phone, a 10 s head at ctx 512 should take about 0.8 s (estimated from 2.3 s per full 30 s encode at 6 threads), roughly 0.1× real time, so passes would keep up. The gain is only for dictations longer than about 15 s. A 60 s dictation would go from two full windows after Finish (~5–6 s) to one tail of 15 s or less (~1 s). The owner's 5 s phrases gain nothing beyond the window above.

Design: port `StreamWindow` (`quietestCut`, `join`, `tailPrompt`) to a pure Kotlin policy with the Mac's fixtures. Run the head loop like `RecognitionPreview`: on `NativeTasks`, Safe Start `resolve = false`, canceled with the recording. Only a completed head commits a cut, and a failed head leaves the audio to the final pass. Final recognition decodes `samples[cut…]` with the confirmed text as prompt, and recovery keeps the whole WAV. Estimate: 1.5–2 days including device validation. Do it after the phone confirms the window and q8_0 numbers.
