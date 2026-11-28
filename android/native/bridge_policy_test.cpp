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
    assert(span.first >= 16000L * 1 - 8000 - 320 && span.first <= 16000L * 1);       // half a second of lead kept
    assert(span.second >= 16000L * 6 && span.second <= 16000L * 6 + 8000 + 320);
    const auto w = parla::window_for(phrase.data(), long(phrase.size()));
    assert(w.begin == span.first && w.end == span.second && w.audio_ctx == 512);
    const auto word = clip(16000L * 8, 16000L * 1, 16000L * 1 + 9600);  // 0.6 s "word": whole clip, full window
    const auto ww = parla::window_for(word.data(), long(word.size()));
    assert(ww.begin == 0 && ww.end == long(word.size()) && ww.audio_ctx == 0);
    const auto quiet = clip(16000L * 10, 0, 0);  // no speech above the floor: untouched
    assert(parla::speech_span(quiet.data(), long(quiet.size())) == std::make_pair(0L, long(quiet.size())));
    const auto loud = clip(16000L * 10, 0, 16000L * 10);  // speech throughout: nothing trimmed, 10 s window
    const auto lo = parla::window_for(loud.data(), long(loud.size()));
    assert(lo.begin == 0 && lo.end == long(loud.size()) && lo.audio_ctx == 768);
    const auto longer = clip(16000L * 40, 16000L, 16000L * 39);  // past one window: never shrunk
    const auto lw = parla::window_for(longer.data(), long(longer.size()));
    assert(lw.begin == 0 && lw.end == long(longer.size()) && lw.audio_ctx == 0);
    const auto edge = clip(16000L * 12, 0, 16000L * 4);  // speech from sample 0: begin clamps to 0
    assert(parla::speech_span(edge.data(), long(edge.size())).first == 0);
    std::puts("bridge_policy_test: PASS");
}
