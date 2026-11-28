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

// [begin, end) samples from the first to the last 20 ms frame clearly above the noise floor, padded by pad and
// never shorter than min_len. Inner pauses are kept. ponytail: energy only, a steady loud noise defeats it (no trim).
inline std::pair<long, long> speech_span(const float* s, long n, long pad = 8000, long min_len = 32000) {
    constexpr long frame = 320;
    const long frames = n / frame;
    if (frames < 10 || n <= min_len) return {0, n};
    std::vector<float> rms(frames);
    for (long f = 0; f < frames; ++f) {
        double sum = 0;
        for (long k = 0; k < frame; ++k) sum += double(s[f * frame + k]) * s[f * frame + k];
        rms[f] = float(std::sqrt(sum / frame));
    }
    auto sorted = rms;
    std::sort(sorted.begin(), sorted.end());
    const float noise = sorted[frames / 10], peak = sorted[frames - 1 - frames / 100];
    if (peak < 4 * noise + 1e-4f) return {0, n};  // no clear speech above the floor: leave it to whisper
    const float threshold = noise + 0.03f * (peak - noise);
    long first = 0, last = frames - 1;
    while (rms[first] < threshold) ++first;
    while (rms[last] < threshold) --last;
    long begin = std::max(0L, first * frame - pad), end = std::min(n, (last + 1) * frame + pad);
    if (end - begin < min_len) {  // grow both ways inside the clip
        const long grow = min_len - (end - begin);
        begin = std::max(0L, begin - grow / 2);
        end = std::min(n, begin + min_len);
        begin = std::max(0L, end - min_len);
    }
    return {begin, end};
}

// Untimed single-window decode of an English-only model: trim the outer silence and shrink the encoder to the
// speech (most of a short dictation's time is the fixed 30 s encode). Speech under SHORT_SPEECH (a word or two)
// keeps the whole clip and the full window: on the Mac proxy any shrink flipped common single words
// ("invoice" -> "inverse") and once looped ("stop stop stop..."), while 2-20 s phrases were unchanged.
// ponytail: multilingual models keep the full window until they are measured the same way.
constexpr long SHORT_SPEECH = 16000L * 3;
struct Window { long begin, end; int audio_ctx; };
inline Window window_for(const float* s, long n, int floor = AUDIO_CTX_FLOOR) {
    if (n > 16000L * 30) return {0, n, 0};
    const auto span = speech_span(s, n);
    if (span.second - span.first < SHORT_SPEECH) return {0, n, 0};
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
