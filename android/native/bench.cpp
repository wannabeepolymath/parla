// parla-bench: times bridge.cpp's untimed decode (same context params, greedy, flash attention, CPU) on WAV files.
// Built for the phone by android/scripts/bench-device.sh and for the Mac proxy by android/scripts/bench-host.sh.
// usage: parla-bench [-t threads] [-P] [-a audio_ctx|auto] [-f floor] [-T] [-r runs] [-c] [-V vad.bin] model.bin a.wav[=expected.txt] ...
//   -P: the app's policy (bridge_policy.h window_for, with -f floor);
//   -a auto: bridge_policy.h audio_ctx_for (with -f floor); -T: trim with bridge_policy.h speech_span;
//   -c: cold, create the context for every run (the app before 1.3.2-speed); -V: whisper's own Silero VAD;
//   -S: the app's lifecycle: resident weights, a fresh whisper_state per run (load = state init; no stage split).
// One tab-separated row per run. Times in ms; other = full - (mel+encode+decode+batchd+prompt) (sampling, setup).
#include "bridge_policy.h"
#include "whisper_runtime.h"
#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

namespace {
std::vector<float> wav(const std::string &path) {  // 16 kHz mono s16le, as WavRecorder writes
    std::ifstream f(path, std::ios::binary);
    std::vector<char> b((std::istreambuf_iterator<char>(f)), {});
    std::vector<float> out;
    for (size_t i = 12; i + 8 <= b.size();) {
        uint32_t n; memcpy(&n, &b[i + 4], 4);
        if (!memcmp(&b[i], "data", 4)) {
            for (size_t k = 0; k + 1 < n && i + 9 + k < b.size(); k += 2) { int16_t s; memcpy(&s, &b[i + 8 + k], 2); out.push_back(s / 32768.0f); }
            break;
        }
        i += 8 + n + (n & 1);
    }
    return out;
}
std::vector<std::string> words(const std::string &s) {
    std::vector<std::string> out; std::string w;
    for (char c : s + " ") {
        if (std::isalnum((unsigned char)c) || c == '\'') w += char(std::tolower((unsigned char)c));
        else if (!w.empty()) { out.push_back(w); w.clear(); }
    }
    return out;
}
double wer(const std::string &ref, const std::string &hyp) {  // word-level Levenshtein / reference words
    const auto r = words(ref), h = words(hyp);
    std::vector<size_t> d(h.size() + 1);
    for (size_t j = 0; j <= h.size(); ++j) d[j] = j;
    for (size_t i = 1; i <= r.size(); ++i) {
        size_t diag = d[0]; d[0] = i;
        for (size_t j = 1; j <= h.size(); ++j) {
            const size_t up = d[j];
            d[j] = std::min({d[j] + 1, d[j - 1] + 1, diag + (r[i - 1] == h[j - 1] ? 0 : 1)});
            diag = up;
        }
    }
    return r.empty() ? (h.empty() ? 0 : 1) : double(d[h.size()]) / r.size();
}
// whisper_print_timings is the only source of per-stage totals; parse what it logs.
struct Timings { double mel = 0, encode = 0, decode = 0, batchd = 0, prompt = 0; int fallbacks = 0; };  // fallbacks: context total
Timings captured;
bool verbose = false;
void log(ggml_log_level, const char *text, void *) {
    double v; int p, h;
    if (sscanf(text, "whisper_print_timings: fallbacks = %d p / %d h", &p, &h) == 2) captured.fallbacks = p + h;
    else if (sscanf(text, "whisper_print_timings: mel time = %lf", &v) == 1) captured.mel = v;
    else if (sscanf(text, "whisper_print_timings: encode time = %lf", &v) == 1) captured.encode = v;
    else if (sscanf(text, "whisper_print_timings: decode time = %lf", &v) == 1) captured.decode = v;
    else if (sscanf(text, "whisper_print_timings: batchd time = %lf", &v) == 1) captured.batchd = v;
    else if (sscanf(text, "whisper_print_timings: prompt time = %lf", &v) == 1) captured.prompt = v;
    else if (verbose) fputs(text, stderr);
}
double since(std::chrono::steady_clock::time_point t) { return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t).count(); }
}

int main(int argc, char **argv) {
    int threads = 6, runs = 1, floor = parla::AUDIO_CTX_FLOOR; bool trim = false, cold = false, autoCtx = false, policy = false, perState = false; int fixedCtx = 0;
    std::string vad; int i = 1;
    for (; i < argc && argv[i][0] == '-'; ++i) {
        const std::string o = argv[i]; const char *v = i + 1 < argc ? argv[i + 1] : "";
        if (o == "-t") threads = atoi(v), ++i;
        else if (o == "-a") { autoCtx = !strcmp(v, "auto"); fixedCtx = autoCtx ? 0 : atoi(v); ++i; }
        else if (o == "-f") floor = atoi(v), ++i;
        else if (o == "-r") runs = atoi(v), ++i;
        else if (o == "-V") vad = v, ++i;
        else if (o == "-T") trim = true;
        else if (o == "-P") policy = true;
        else if (o == "-S") perState = true;
        else if (o == "-c") cold = true;
        else if (o == "-v") verbose = true;
        else { fprintf(stderr, "unknown option %s\n", o.c_str()); return 2; }
    }
    if (argc - i < 2) { fprintf(stderr, "usage: parla-bench [options] model.bin a.wav[=expected.txt] ...\n"); return 2; }
    const std::string model = argv[i++];
    whisper_log_set(log, nullptr);
    printf("wav\tsec\tused_sec\tthreads\taudio_ctx\ttrim\tvad\trun\tload\tmel\tencode\tdecode\tbatchd\tprompt\tother\tfull\tfallbacks\twer\ttext\n");
    whisper_context *ctx = nullptr; int fellBack = 0;  // whisper_reset_timings keeps the fallback count
    for (; i < argc; ++i) {
        std::string path = argv[i], expected;
        if (const auto eq = path.find('='); eq != std::string::npos) {
            std::ifstream e(path.substr(eq + 1)); std::stringstream ss; ss << e.rdbuf(); expected = ss.str(); path = path.substr(0, eq);
        }
        auto samples = wav(path);
        const double sec = samples.size() / 16000.0;
        int audioCtx = fixedCtx;
        if (policy) {
            const auto w = parla::window_for(samples.data(), long(samples.size()), floor);
            samples = std::vector<float>(samples.begin() + w.begin, samples.begin() + w.end); audioCtx = w.audio_ctx;
        } else if (trim) {
            const auto span = parla::speech_span(samples.data(), long(samples.size()));
            samples = std::vector<float>(samples.begin() + span.first, samples.begin() + span.second);
        }
        if (autoCtx) audioCtx = parla::audio_ctx_for(long(samples.size()), floor);
        for (int r = 0; r < runs; ++r) {
            const auto t0 = std::chrono::steady_clock::now();
            if (!ctx) { ctx = parla::load_context(model, !perState); fellBack = 0; }
            if (!ctx) { fprintf(stderr, "model load failed\n"); return 1; }
            whisper_state *state = perState ? whisper_init_state(ctx) : nullptr;
            if (perState && !state) { fprintf(stderr, "state init failed\n"); return 1; }
            const double load = since(t0);
            auto p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
            p.n_threads = threads; p.no_timestamps = !parla::decode_timestamps(false, long(samples.size()));
            p.print_progress = p.print_realtime = p.print_special = p.print_timestamps = false;
            p.language = "en"; p.audio_ctx = audioCtx;
            if (!vad.empty()) { p.vad = true; p.vad_model_path = vad.c_str(); }
            if (!perState) whisper_reset_timings(ctx);
            captured = {};
            const auto t1 = std::chrono::steady_clock::now();
            if ((perState ? whisper_full_with_state(ctx, state, p, samples.data(), int(samples.size())) : whisper_full(ctx, p, samples.data(), int(samples.size()))) != 0) { fprintf(stderr, "whisper_full failed\n"); return 1; }
            const double full = since(t1);
            if (!perState) whisper_print_timings(ctx);
            std::string text;
            if (perState) { for (int s = 0; s < whisper_full_n_segments_from_state(state); ++s) text += whisper_full_get_segment_text_from_state(state, s); whisper_free_state(state); }
            else for (int s = 0; s < whisper_full_n_segments(ctx); ++s) text += whisper_full_get_segment_text(ctx, s);
            const auto &c = captured;
            const double other = perState ? 0 : full - c.mel - c.encode - c.decode - c.batchd - c.prompt;
            printf("%s\t%.1f\t%.1f\t%d\t%d\t%d\t%d\t%d\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%d\t%s\t%s\n",
                   path.substr(path.find_last_of('/') + 1).c_str(), sec, samples.size() / 16000.0, threads, audioCtx, trim, !vad.empty(), r,
                   load, c.mel, c.encode, c.decode, c.batchd, c.prompt, other, full, c.fallbacks - fellBack,
                   expected.empty() ? "-" : std::to_string(wer(expected, text)).substr(0, 5).c_str(), text.c_str());
            fflush(stdout); fellBack = c.fallbacks;
            if (cold) { whisper_free(ctx); ctx = nullptr; }
        }
    }
    if (ctx) whisper_free(ctx);
}
