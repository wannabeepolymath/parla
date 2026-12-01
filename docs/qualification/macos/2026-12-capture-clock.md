# macOS capture clock and gaps qualification (lane 08), 2026-12

Status: **not run.** A person fills this in on a real Mac. An agent may not write any result here.

What lane 08 changed: the microphone tap and the selected app's IO callback pass the host time of each buffer on to the
meeting ingress. The ingress anchors each track once from its first buffer's host time. Each chunk's time is then
worked out from that anchor and the chunk's sample count. A buffer that arrives more than 500 ms later than its sample
count predicts counts as a dropout: the ledger gets a measured gap, then a new segment anchored at the arrival. A source
with no host time, or one that loses it, stays unknown, and the note then uses the approximate order.

Things to watch for:
- The host clock is mach absolute time, which stops while the Mac sleeps. A lid close may show a shorter gap than the
  wall clock, or none at all. In practice the audio engine may end the source instead (a linked part 2 note).
- Clock drift: a device clock slower than the host clock adds up over a long recording. Past 500 ms it shows as a
  short false gap, and the timing re-anchors. A faster device clock is never corrected.

For each row, record what was done, what the note showed, and pass or fail. Add the Mac model, the macOS version, the
input device and the call app.

| # | Check | What was done | What the note showed | Pass / fail |
|---|---|---|---|---|
| 1 | Mute and unmute the call app's output device for 30 seconds mid-recording. | | | |
| 2 | Switch from the built-in microphone to AirPods mid-recording. | | | |
| 3 | Close the lid for 30 seconds, then reopen it. | | | |
| 4 | Record 55 minutes on both tracks. Compare a clap heard on both tracks at the start and at the end. | | | |
| 5 | Quit the call app mid-recording: the note ends and a linked microphone-only note begins. | | | |

Mac / macOS / input device / call app:

Tester and date:
