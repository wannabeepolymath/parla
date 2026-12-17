#pragma once
// Pure prompt policy for bridge.cpp. No JNI or whisper includes, so it can be checked on the host.
#include <algorithm>
#include <cmath>
#include <string>
#include <utility>
#include <vector>

namespace parla {
// Kotlin sends byte-admitted terms joined with "\n"; terms are whitespace-normalized, so never contain one.
inline std::vector<std::string> split_lines(const std::string& s) {
    std::vector<std::string> out;
    size_t start = 0;
    while (start <= s.size()) {
        const auto end = std::min(s.find('\n', start), s.size());
        if (end > start) out.push_back(s.substr(start, end - start));
        start = end + 1;
    }
    return out;
}

inline std::string join(const std::vector<std::string>& terms) {
    std::string out;
    for (const auto& t : terms) { if (!out.empty()) out += ", "; out += t; }
    return out;
}

// Untimed whisper_full still seeks a whole 30 s window after each window, even when the decoder ended early,
// so speech after its last token was skipped (F3: two sentences lost from a 114 s file). Past one window,
// timestamp tokens make each seek follow the decoded text. One window keeps the untimed (desktop) decode.
inline bool decode_timestamps(bool timed, long samples) { return timed || samples > 16000L * 30; }

// Encoder positions (20 ms each) for a clip: the clip plus margin, never below the floor, rounded up to a multiple
// of 256; 0 keeps whisper's full 30 s window. With flash attention the decoder reads GGML_PAD(audio_ctx, 256)
// cross-attention slots but the encoder writes only audio_ctx, so a non-multiple would attend to unwritten slots.
// Only a single window may shrink: untimed whisper_full always seeks a whole 30 s afterwards.
constexpr int AUDIO_CTX_FLOOR = 512;
inline int audio_ctx_for(long samples, int floor = AUDIO_CTX_FLOOR, int margin = 64) {
    if (samples > 16000L * 30) return 0;
    const long ctx = (std::max<long>(floor, (samples + 319) / 320 + margin) + 255) / 256 * 256;
    return ctx >= 1500 ? 0 : int(ctx);
}

// Unpadded [begin, end) samples from the first to the last 100 ms run of 20 ms frames above 3x the recording's
// noise floor (its quietest frames), inner pauses kept; {0, 0} when unsure: too short, a loud floor, or nothing clearly above it.
// The threshold never derives from the loudest speech, so a quiet lead-in or tail next to a loud phrase stays.
// ponytail: energy only; a bump or click outside the speech just trims less.
constexpr float SPEECH_MIN_RMS = 0.0005f;  // about -66 dBFS: below any speech, above digital silence
constexpr float NOISY_FLOOR = 0.01f;       // about -40 dBFS of steady background: do not trust energy
inline std::pair<long, long> speech_bounds(const float* s, long n) {
    constexpr long frame = 320;
    const long frames = n / frame;
    if (frames < 10) return {0, 0};
    // Remove the recording's constant offset only (common in raw or imported PCM), so it can't lift the floor and hide
    // quiet speech. Drift or a low hum still counts as background: a loud one falls back to the whole clip below.
    double dc = 0;
    for (long i = 0; i < frames * frame; ++i) dc += s[i];
    dc /= double(frames * frame);
    std::vector<float> rms(frames);
    for (long f = 0; f < frames; ++f) {
        double sq = 0;
        for (long k = 0; k < frame; ++k) { const double v = s[f * frame + k] - dc; sq += v * v; }
        rms[f] = float(std::sqrt(sq / frame));
    }
    auto sorted = rms;
    std::sort(sorted.begin(), sorted.end());
    const float noise = sorted[frames / 10], peak = sorted[frames - 1 - frames / 100];
    const float threshold = std::max(SPEECH_MIN_RMS, 3 * noise);
    if (noise > NOISY_FLOOR || peak < 2 * threshold) return {0, 0};
    // Speech edges are runs of `run` frames above the threshold. Pink noise reaches ~2.6x its floor in single frames
    // and 2x for 100+ ms (one-word clips then passed the 3 s gate); speech 32 dB below a phrase still clears 4x.
    constexpr long run = 5;
    const auto active = [&](long f) { for (long k = f; k < f + run; ++k) if (rms[k] < threshold) return false; return true; };
    long first = 0, last = frames - run;
    while (first <= frames - run && !active(first)) ++first;
    if (first > frames - run) return {0, 0};
    while (!active(last)) --last;
    last += run - 1;
    return {first * frame, last == frames - 1 ? n : (last + 1) * frame};
}
inline std::pair<long, long> padded(std::pair<long, long> b, long n, long pad, long min_len = 0) {
    long begin = std::max(0L, b.first - pad), end = std::min(n, b.second + pad);
    if (end - begin < min_len) {  // grow both ways inside the clip
        const long grow = min_len - (end - begin);
        begin = std::max(0L, begin - grow / 2);
        end = std::min(n, begin + min_len);
        begin = std::max(0L, end - min_len);
    }
    return {begin, end};
}
// The trim: speech_bounds padded generously (a second each side), never shorter than min_len; whole clip if unsure.
constexpr long SPEECH_PAD = 16000;
inline std::pair<long, long> speech_span(const float* s, long n, long pad = SPEECH_PAD, long min_len = 32000) {
    const auto b = speech_bounds(s, n);
    return b.second == 0 || n <= min_len ? std::make_pair(0L, n) : padded(b, n, pad, min_len);
}

// Untimed single-window decode of an English-only model: trim the outer silence and shrink the encoder to the
// speech (most of a short dictation's time is the fixed 30 s encode). Speech under SHORT_SPEECH (a word or two,
// measured before padding) or unsure bounds keep the whole clip and the full window: on the Mac proxy any shrink
// flipped common single words ("invoice" -> "inverse") and once looped ("stop stop stop..."), while 2-20 s
// phrases were unchanged. ponytail: multilingual models keep the full window until they are measured the same way.
constexpr long SHORT_SPEECH = 16000L * 3;
struct Window { long begin, end; int audio_ctx; };
inline Window window_for(const float* s, long n, int floor = AUDIO_CTX_FLOOR) {
    if (n > 16000L * 30) return {0, n, 0};
    const auto b = speech_bounds(s, n);
    if (b.second - b.first < SHORT_SPEECH) return {0, n, 0};
    const auto span = padded(b, n, SPEECH_PAD);
    return {span.first, span.second, audio_ctx_for(span.second - span.first, floor)};
}

// Languages of a loaded multilingual model: the language tokens sit between sot and translate.
inline int language_count(int sot, int translate) { return std::max(0, translate - sot - 1); }

// terms: priority order. count: tokens for a UTF-8 string. Returns the ", "-joined prompt.
template <class Count>
std::string select_prompt(const std::vector<std::string>& terms, int capacity, Count count) {
    std::vector<std::string> selected;
    long used = 0;
    for (const auto& term : terms) {
        const long cost = count(selected.empty() ? term : ", " + term);
        if (used + cost <= capacity) { selected.push_back(term); used += cost; }
    }
    // Tokenization is not additive across boundaries; the joined prompt is what whisper sees.
    while (!selected.empty() && count(join(selected)) > capacity) selected.pop_back();
    return join(selected);
}
}
