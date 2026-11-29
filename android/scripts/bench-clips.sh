#!/bin/sh
# Writes the benchmark's synthetic speech clips (macOS `say`) as 16 kHz mono WAV plus expected text, into $1.
# Each clip is speech placed in a recording-length buffer with pink noise (a phone mic is never digitally silent).
# Never commit the output. usage: bench-clips.sh out-dir
set -eu
out=$1; mkdir -p "$out"; tmp=$(mktemp -d)
clip() {  # name voice lead_s total_s text
  name=$1 voice=$2 lead=$3 total=$4 text=$5
  say -v "$voice" -o "$tmp/$name.aiff" "$text"
  ffmpeg -loglevel error -y -i "$tmp/$name.aiff" -f lavfi -i "anoisesrc=color=pink:amplitude=0.004:sample_rate=16000:duration=$total" \
    -filter_complex "[0:a]aresample=16000,aformat=channel_layouts=mono,adelay=${lead}s:all=1,apad[s];[s][1:a]amix=inputs=2:normalize=0:duration=shortest" \
    -ar 16000 -ac 1 -c:a pcm_s16le "$out/$name.wav"
  printf '%s\n' "$text" > "$out/$name.txt"
}
for v in Samantha Daniel; do
  clip "w-branch-$v" $v 0.4 2 "branch"
  clip "w-yes-$v" $v 0.4 2 "yes"
  clip "w-sinead-$v" $v 0.4 2 "Sinead"
  clip "w-branch-pad12-$v" $v 1 12 "branch"
done
clip p2-Samantha Samantha 0.5 3 "Send it to me tomorrow."
clip p5-pad15-Samantha Samantha 1 15 "Please move the design review to Thursday afternoon and invite the whole team."
clip p5-pad24-Daniel Daniel 1 24 "Can you check whether the invoice was paid before Friday's meeting with the client?"
clip p10-Daniel Daniel 0.5 12 "The new build fixes the crash on startup, makes the settings screen faster, and adds a button to export your history as a text file."
clip p20-Samantha Samantha 0.5 23 "I spent most of the morning on the onboarding flow. The permission screen now explains why we need the microphone, the model download shows its real size, and the first dictation opens a short tip about the floating button. Next week I want to test it with five new users."
# One-word set: short audio_ctx and trimming are most fragile on single words (Mac: "branch" became "*").
n=0
for w in yes no okay thanks branch merge deploy Sinead Siobhan Nguyen Kubernetes tomorrow delete sure maybe hello stop send coffee Tuesday invoice Aoife Joaquin Priya; do
  for v in Samantha Daniel Karen Rishi; do
    n=$((n + 1)); total=2.5; [ $((n % 2)) = 0 ] && total=8
    clip "x-$w-$v" $v 0.5 $total "$w"
  done
done
# Phrase set: 2-8 s of speech placed 1 s into a 15 s recording (the owner's typical short dictation).
n=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  for v in Samantha Daniel Karen Rishi; do n=$((n + 1)); clip "y-$(printf %02d $n)-$v" $v 1 15 "$line"; done
done <<'PHRASES'
Sounds good, see you then.
Can you send me the slides before lunch?
I'm running about ten minutes late.
Please add milk, eggs and bread to the shopping list.
The meeting has moved to three thirty on Wednesday.
Let's ship the fix today and write the tests tomorrow morning.
Remind me to call the dentist after work.
Thanks for the update, I'll review the pull request tonight.
The quarterly numbers look better than we expected, but marketing spend is still too high.
Could you book a table for four at seven o'clock on Saturday?
PHRASES
# Quiet set: speech 24 or 32 dB below a louder phrase, before it, after it or both (trimming must never cut it).
quiet() {  # name voice gain_db lead_text loud_text tail_text (empty lead or tail: none)
  name=$1 v=$2 g=$3 lead=$4 loud=$5 tail=$6 ga=$3 gc=$3
  [ -n "$lead" ] || ga=-100; [ -n "$tail" ] || gc=-100
  say -v "$v" -o "$tmp/$name-a.aiff" "${lead:-.}"; say -v "$v" -o "$tmp/$name-b.aiff" "$loud"; say -v "$v" -o "$tmp/$name-c.aiff" "${tail:-.}"
  f='aresample=16000,aformat=sample_fmts=fltp:channel_layouts=mono'
  ffmpeg -loglevel error -y -i "$tmp/$name-a.aiff" -i "$tmp/$name-b.aiff" -i "$tmp/$name-c.aiff" \
    -f lavfi -i "anoisesrc=color=pink:amplitude=0.004:sample_rate=16000:duration=15" \
    -filter_complex "[0:a]$f,volume=${ga}dB[a];aevalsrc=0:d=0.5:s=16000[g1];[1:a]$f[b];aevalsrc=0:d=0.5:s=16000[g2];[2:a]$f,volume=${gc}dB[c];[a][g1][b][g2][c]concat=n=5:v=0:a=1,adelay=1s:all=1,apad[s];[s][3:a]amix=inputs=2:normalize=0:duration=shortest" \
    -ar 16000 -ac 1 -c:a pcm_s16le "$out/$name.wav"
  printf '%s\n' "$(echo "$lead $loud $tail" | xargs)" > "$out/$name.txt"
}
for v in Samantha Daniel Karen Rishi; do for g in -24 -32; do
  quiet "q1$g-$v" $v $g "Okay, so" "please move the design review to Thursday afternoon" "and invite the whole team."
  quiet "q2$g-$v" $v $g "Hey Priya," "can you check whether the invoice was paid" ""
  quiet "q3$g-$v" $v $g "" "Remind me to call the dentist after work" "and pick up the dry cleaning."
done; done
rm -rf "$tmp"
ls "$out" | wc -l
