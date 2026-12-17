// Host self-check for bridge_policy.h:
// (if the newest macOS SDK cannot link, add -isysroot .../MacOSX26.5.sdk)
// c++ -std=c++17 -Wall -Wextra -o "$TMPDIR/bridge_policy_test" android/native/bridge_policy_test.cpp && "$TMPDIR/bridge_policy_test"
#undef NDEBUG
#include "bridge_policy.h"
#include <algorithm>
#include <cassert>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <set>
#include <sstream>

namespace {
long bytes(const std::string& s) { return long(s.size()); }

// Test-only mirror of Kotlin VocabularyHints.select admission (ASCII case folding is enough here).
std::vector<std::string> admit(const std::vector<std::string>& words) {
    std::vector<std::string> out; std::set<std::string> seen;
    for (const auto& raw : words) {
        std::istringstream in(raw); std::string part, word;
        while (in >> part) word += (word.empty() ? "" : " ") + part;
        std::string key = word;
        std::transform(key.begin(), key.end(), key.begin(), [](unsigned char c) { return char(std::tolower(c)); });
        if (!word.empty() && word.size() <= 256 && seen.insert(key).second) out.push_back(word);
    }
    return out;
}

size_t separators(const std::string& s) {
    size_t n = 0;
    for (size_t i = s.find(", "); i != std::string::npos; i = s.find(", ", i + 2)) ++n;
    return n;
}
}

int main() {
    // Mirrors fixtures/desktop-android-v1.json "promptBudget" verbatim (count = UTF-8 byte length).
    struct Case { std::vector<std::string> words; int capacity; std::vector<std::string> expected; };
    const std::vector<Case> cases = {
        {{"alpha", "beta", "gamma"}, 11, {"alpha", "beta"}},
        {{"alpha", "a-very-long-term", "b"}, 8, {"alpha", "b"}},
        {{"Café", "次", "नमस्ते"}, 10, {"Café", "次"}},
        {{"  Name0 ", "name0", "Name1"}, 100, {"Name0", "Name1"}},
        {{"alpha"}, 0, {}},
    };
    for (const auto& c : cases) {
        std::string wire;  // Kotlin wire format: admitted terms joined with "\n"
        for (const auto& t : admit(c.words)) wire += (wire.empty() ? "" : "\n") + t;
        assert(parla::select_prompt(parla::split_lines(wire), c.capacity, bytes) == parla::join(c.expected));
    }

    // Non-additive counters: the joined prompt never exceeds capacity.
    const auto onePerSeparator = [](const std::string& s) { return bytes(s) + long(separators(s)); };
    const auto superadditive = [](const std::string& s) { const long n = long(separators(s)); return bytes(s) + n * n; };
    const std::vector<std::string> terms = {"alpha", "b", "gamma", "de", "x", "longer-term", "y"};
    for (int capacity = 0; capacity <= 60; ++capacity) {
        assert(onePerSeparator(parla::select_prompt(terms, capacity, onePerSeparator)) <= capacity);
        assert(superadditive(parla::select_prompt(terms, capacity, superadditive)) <= capacity);
    }

    assert(parla::split_lines("").empty());
    assert((parla::split_lines("a\n\nb\n") == std::vector<std::string>{"a", "b"}));
    assert(parla::language_count(50258, 50358) == 99);   // 51865 vocabulary
    assert(parla::language_count(50258, 50359) == 100);  // 51866 vocabulary
    assert(parla::language_count(50258, 50258) == 0);    // degenerate
    assert(parla::language_count(50258, 50000) == 0);
    // Live dictation and file import share this: only a single 30 s window may decode without timestamps.
    assert(!parla::decode_timestamps(false, 16000L * 30));
    assert(parla::decode_timestamps(false, 16000L * 30 + 1));
    assert(parla::decode_timestamps(false, 1821352));  // F3's 113.8 s file
    assert(parla::decode_timestamps(true, 6400));
    // audio_ctx: speech plus 64 positions, floor 512, multiples of 256 (no unwritten cross-attention slots),
    // 0 (full window) at or past 1500 positions or for more than one window.
    assert(parla::audio_ctx_for(16000L * 3) == 512);
    assert(parla::audio_ctx_for(16000L * 8) == 512 && parla::audio_ctx_for(16000L * 9) == 768);  // 450 + 64 rounds up
    for (long n = 6400; n <= 16000L * 30; n += 1601) {
        const int c = parla::audio_ctx_for(n);
        assert(c == 0 || (c % 256 == 0 && c >= 512 && c < 1500 && c >= (n + 319) / 320 + 64));
        assert(c != 0 || (n + 319) / 320 + 64 > 1280);
    }
    assert(parla::audio_ctx_for(16000L * 30 + 1) == 0);
    // speech_span / window_for on synthetic audio: low noise with a loud tone burst.
    const auto clip = [](long n, long from, long to) {
        std::vector<float> s(static_cast<size_t>(n)); unsigned r = 1;
        for (long i = 0; i < n; ++i) {
            r = r * 1103515245u + 12345u;
            s[size_t(i)] = 0.002f * (float((r >> 16) & 0x7fff) / 16384.0f - 1.0f) + (i >= from && i < to ? 0.3f * std::sin(i * 0.05f) : 0.0f);
        }
        return s;
    };
    const auto phrase = clip(16000L * 15, 16000L * 1, 16000L * 6);  // 5 s of "speech" in a 15 s recording
    const auto span = parla::speech_span(phrase.data(), long(phrase.size()));
    assert(span.first >= 16000L * 1 - parla::SPEECH_PAD - 320 && span.first <= 16000L * 1 - parla::SPEECH_PAD + 320);  // a second of lead kept
    assert(span.second >= 16000L * 6 + parla::SPEECH_PAD - 320 && span.second <= 16000L * 6 + parla::SPEECH_PAD + 320);
    const auto w = parla::window_for(phrase.data(), long(phrase.size()));
    assert(w.begin == span.first && w.end == span.second && w.audio_ctx == 512);
    const auto word = clip(16000L * 8, 16000L * 1, 16000L * 1 + 9600);  // 0.6 s "word": whole clip, full window
    const auto ww = parla::window_for(word.data(), long(word.size()));
    assert(ww.begin == 0 && ww.end == long(word.size()) && ww.audio_ctx == 0);
    const auto quiet = clip(16000L * 10, 0, 0);  // no speech above the floor: untouched
    assert(parla::speech_span(quiet.data(), long(quiet.size())) == std::make_pair(0L, long(quiet.size())));
    const auto loud = clip(16000L * 10, 0, 16000L * 10);  // loud without a single quiet frame: unsure, full window
    const auto lo = parla::window_for(loud.data(), long(loud.size()));
    assert(lo.begin == 0 && lo.end == long(loud.size()) && lo.audio_ctx == 0);
    const auto filled = clip(16000L * 10, 16000L * 2, 16000L * 10);  // speech to the end: nothing trimmed there
    const auto fw = parla::window_for(filled.data(), long(filled.size()));
    assert(fw.begin == 16000L * 2 - parla::SPEECH_PAD && fw.end == long(filled.size()) && fw.audio_ctx == 768);
    const auto longer = clip(16000L * 40, 16000L, 16000L * 39);  // past one window: never shrunk
    const auto lw = parla::window_for(longer.data(), long(longer.size()));
    assert(lw.begin == 0 && lw.end == long(longer.size()) && lw.audio_ctx == 0);
    const auto edge = clip(16000L * 12, 0, 16000L * 4);  // speech from sample 0: begin clamps to 0
    assert(parla::speech_span(edge.data(), long(edge.size())).first == 0);
    const auto tone = [](std::vector<float> s, long from, long to, float amp) {
        for (long i = from; i < to; ++i) s[size_t(i)] += amp * std::sin(i * 0.05f);
        return s;
    };
    // The short-speech gate measures speech before padding: 2 s of signal in 15 s keeps the full window.
    const auto two = clip(16000L * 15, 16000L * 5, 16000L * 7);
    const auto tw = parla::window_for(two.data(), long(two.size()));
    assert(tw.begin == 0 && tw.end == long(two.size()) && tw.audio_ctx == 0);
    // Quiet speech around a louder phrase is never trimmed (0.006 at 1-3 s and 10-12 s, 0.3 at 4-9 s).
    const auto mixed = tone(tone(clip(16000L * 15, 16000L * 4, 16000L * 9), 16000L * 1, 16000L * 3, 0.006f), 16000L * 10, 16000L * 12, 0.006f);
    const auto mw = parla::window_for(mixed.data(), long(mixed.size()));
    assert(mw.begin <= 16000L * 1 - parla::SPEECH_PAD + 320 && mw.end >= 16000L * 12 + parla::SPEECH_PAD - 320);
    const auto ms = parla::speech_span(mixed.data(), long(mixed.size()));
    assert(ms.first == mw.begin && ms.second == mw.end);
    // A DC offset changes nothing: the quiet sections stay (bounds use AC energy).
    for (const float dc : {0.002f, 0.02f, -0.05f}) {
        auto shifted = mixed; for (auto& v : shifted) v += dc;
        const auto dw = parla::window_for(shifted.data(), long(shifted.size()));
        assert(dw.begin == mw.begin && dw.end == mw.end && dw.audio_ctx == mw.audio_ctx);
    }
    // A loud low hum (5 Hz, 0.05) under the same speech is a loud floor: whole clip, full window.
    auto hum = mixed; for (size_t i = 0; i < hum.size(); ++i) hum[i] += 0.05f * std::sin(2.0f * 3.14159265f * 5.0f * float(i) / 16000.0f);
    const auto hw = parla::window_for(hum.data(), long(hum.size()));
    assert(hw.begin == 0 && hw.end == long(hum.size()) && hw.audio_ctx == 0);
    // A lone noise frame after the phrase (well above the floor, but 20 ms) does not stop the trim.
    auto blip = phrase; for (long i = 16000L * 13; i < 16000L * 13 + 320; ++i) blip[size_t(i)] += 0.01f * std::sin(i * 0.05f);
    assert(parla::speech_span(blip.data(), long(blip.size())) == span);
    // Quiet speech alone (no louder phrase) is never cut: kept with its padding, or the whole clip when unsure.
    for (const float amp : {0.006f, 0.02f}) {
        const auto soft = tone(clip(16000L * 15, 0, 0), 16000L * 3, 16000L * 9, amp);
        const auto sw = parla::window_for(soft.data(), long(soft.size()));
        assert(sw.begin <= 16000L * 3 - parla::SPEECH_PAD + 320 && sw.end >= 16000L * 9 + parla::SPEECH_PAD - 320);
    }
    // A loud steady floor is unsure: no trim and the full window, even around a louder phrase.
    std::vector<float> noisy(16000L * 15);
    for (size_t i = 0; i < noisy.size(); ++i) noisy[i] = 0.05f * std::sin(float(i) * 0.3f) + (i >= 16000u * 4 && i < 16000u * 9 ? 0.3f * std::sin(float(i) * 0.05f) : 0.0f);
    const auto nw = parla::window_for(noisy.data(), long(noisy.size()));
    assert(nw.begin == 0 && nw.end == long(noisy.size()) && nw.audio_ctx == 0);
    assert(parla::speech_span(noisy.data(), long(noisy.size())) == std::make_pair(0L, long(noisy.size())));
    std::puts("bridge_policy_test: PASS");
}
