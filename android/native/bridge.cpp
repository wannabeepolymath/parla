#include <jni.h>
#include <whisper.h>
#include "bridge_policy.h"
#include "whisper_runtime.h"
#include <atomic>
#include <algorithm>
#include <chrono>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>
#include <cstdint>
#include <thread>
#include <stdexcept>

namespace {
struct Token { std::atomic<bool> canceled{false}; };
std::mutex registryMutex, inferenceMutex;
std::unordered_map<jlong, std::shared_ptr<Token>> tokens;
jlong nextID = 1;
std::string lastLanguage = "en", lastModel;
// Diagnostics only: the last recognize's native init and decode milliseconds (-1: not reached), and the stage
// that threw (1 init, 2 decode, 0 none).
std::atomic<long long> lastLoadMs{-1}, lastDecodeMs{-1};
std::atomic<int> lastFailedStage{0};
struct StageTimer {  // records on every exit, including a throw
    std::atomic<long long> &out;
    std::chrono::steady_clock::time_point begun = std::chrono::steady_clock::now();
    ~StageTimer() { out = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - begun).count(); }
};
std::shared_ptr<Token> lookup(jlong id) {
    std::lock_guard<std::mutex> lock(registryMutex);
    auto i = tokens.find(id); return i == tokens.end() ? nullptr : i->second;
}
void failure(JNIEnv *env, const char *message) noexcept {
    if (env->ExceptionCheck()) return;
    auto cls = env->FindClass("java/lang/IllegalStateException");
    if (cls) env->ThrowNew(cls, message);
}
std::string bytes(JNIEnv *env, jbyteArray a, size_t limit) {
    if (!a) throw std::runtime_error("Missing UTF-8 bytes");
    auto n = env->GetArrayLength(a);
    if (n < 0 || size_t(n) > limit) throw std::runtime_error("Oversized UTF-8 input");
    std::string s(n, '\0');
    env->GetByteArrayRegion(a, 0, n, reinterpret_cast<jbyte *>(s.data()));
    if (env->ExceptionCheck() || s.find('\0') != std::string::npos) throw std::runtime_error("Invalid UTF-8 input");
    return s;
}
bool aborted(void *data) { return static_cast<Token *>(data)->canceled.load(std::memory_order_relaxed); }
whisper_context *load(const std::string &model) { return parla::load_context(model); }
// Mac parity: the model's weights stay loaded between recognitions; each recognition gets a fresh whisper_state
// (~2 ms), so no KV cache, cross-attention slot or result outlives the call that wrote it: output is identical to
// a cold load. Only touched under inferenceMutex. Kotlin (ResidentSpeech) unloads it when idle, on memory trim and
// on every model mutation; a failed load or decode drops it here too.
std::unique_ptr<whisper_context, decltype(&whisper_free)> resident(nullptr, whisper_free);
std::string residentModel;
void drop() { resident.reset(); residentModel.clear(); }  // caller holds inferenceMutex
void unload() noexcept { try { std::lock_guard<std::mutex> lock(inferenceMutex); drop(); } catch (...) {} }
whisper_context *acquire(const std::string &model) {
    if (resident && residentModel == model) return resident.get();
    drop();  // never two models in memory
    resident.reset(parla::load_context(model, false));
    if (resident) residentModel = model;
    return resident.get();
}
}
extern "C" JNIEXPORT jlong JNICALL Java_dev_parla_android_WhisperJni_createToken(JNIEnv *env, jobject) {
    try { std::lock_guard<std::mutex> lock(registryMutex); const auto id = nextID++; tokens.emplace(id, std::make_shared<Token>()); return id; }
    catch (...) { failure(env, "Could not allocate recognition token"); return 0; }
}
extern "C" JNIEXPORT void JNICALL Java_dev_parla_android_WhisperJni_cancel(JNIEnv *env, jobject, jlong id) {
    try { auto token = lookup(id); if (token) token->canceled.store(true, std::memory_order_relaxed); }
    catch (...) { failure(env, "Could not cancel recognition"); }
}
extern "C" JNIEXPORT void JNICALL Java_dev_parla_android_WhisperJni_release(JNIEnv *env, jobject, jlong id) {
    try { std::lock_guard<std::mutex> lock(registryMutex); tokens.erase(id); }
    catch (...) { failure(env, "Could not release recognition token"); }
}
namespace {
void put(std::string &out, uint64_t value, int bytes) { for (int i = 0; i < bytes; ++i) out.push_back(char((value >> (8 * i)) & 0xff)); }
// Timed payload (little-endian): u32 count, then per segment i64 t0, i64 t1, u32 length, raw UTF-8 bytes.
// Mac copyTimedResult bounds: at most 10000 segments and 1 MiB of text; each C string is scanned within the budget.
std::string timedPayload(whisper_state *state) {
    const int count = whisper_full_n_segments_from_state(state);
    if (count < 0 || count > 10000) throw std::runtime_error("The timed transcript is too large.");
    std::string out; put(out, uint64_t(count), 4);
    size_t total = 0;
    for (int i = 0; i < count; ++i) {
        const char *text = whisper_full_get_segment_text_from_state(state, i);
        if (!text) throw std::runtime_error("On-device transcription failed");
        const size_t remaining = 1048576 - total;
        size_t length = 0;
        while (length <= remaining && text[length] != 0) ++length;
        if (length > remaining) throw std::runtime_error("The timed transcript is too large.");
        total += length;
        put(out, uint64_t(whisper_full_get_segment_t0_from_state(state, i)), 8);
        put(out, uint64_t(whisper_full_get_segment_t1_from_state(state, i)), 8);
        put(out, uint64_t(length), 4);
        out.append(text, length);
    }
    return out;
}
jbyteArray recognize(JNIEnv *env, jlong id, jbyteArray modelBytes, jfloatArray sampleArray, jbyteArray promptBytes, jbyteArray languageBytes, bool timed) {
    try {
        auto token = lookup(id);
        if (!token) throw std::runtime_error("Unknown recognition token");
        // Native init/reuse, decode and unload are one serial lifecycle. Cancellation never takes this lock.
        std::lock_guard<std::mutex> lock(inferenceMutex);
        lastLoadMs = -1; lastDecodeMs = -1; lastFailedStage = 0;
        if (token->canceled.load()) return nullptr;
        const auto model = bytes(env, modelBytes, 8192);
        if (model != lastModel) { lastLanguage = "en"; lastModel = model; }
        const auto terms = bytes(env, promptBytes, 2048);
        const auto chosen = bytes(env, languageBytes, 32);
        if (!sampleArray) throw std::runtime_error("No samples");
        const auto count = env->GetArrayLength(sampleArray);
        if (count < 6400 || count > 16000 * 600) throw std::runtime_error("Invalid sample count");
        std::vector<float> samples(count);
        env->GetFloatArrayRegion(sampleArray, 0, count, samples.data());
        if (env->ExceptionCheck()) return nullptr;
        lastFailedStage = 1;
        whisper_context *ctx = nullptr;
        std::unique_ptr<whisper_state, decltype(&whisper_free_state)> state(nullptr, whisper_free_state);
        {  // ~0 ms when the weights are resident: only the per-call state is created
            StageTimer timer{lastLoadMs};
            ctx = acquire(model);
            if (ctx) state.reset(whisper_init_state(ctx));
        }
        if (!ctx || !state) throw std::runtime_error("Model could not be loaded. Verify the model or choose a smaller one.");
        lastFailedStage = 0;
        // Init cannot abort; token still invalidates delivery immediately and owns state until return.
        if (token->canceled.load()) return nullptr;
        const bool multi = whisper_is_multilingual(ctx);
        // The global registry has 100 ids; a 51865-vocabulary model has 99 (id 99 is its translate token).
        const int languages = parla::language_count(whisper_token_sot(ctx), whisper_token_translate(ctx));
        const int pinnedId = chosen == "auto" ? -1 : whisper_lang_id(chosen.c_str());
        const bool pinned = pinnedId >= 0 && pinnedId < languages;
        if (timed) {
            // Mac decodeTimed's exact pinned-implementation predicate, and a chosen language (one decode, no re-detection).
            if (whisper_model_n_text_layer(ctx) == 2 && whisper_model_n_vocab(ctx) != 51866) throw std::runtime_error("Timestamps aren't available for this speech model.");
            if (multi && !pinned) throw std::runtime_error("Choose a language to transcribe with timestamps.");
        }
        std::string language = !multi ? "en" : pinned ? chosen : lastLanguage;
        // whisper keeps only the last n_text_ctx/2 - 1 prompt tokens; select whole terms in priority order.
        const int capacity = std::max(0, whisper_n_text_ctx(ctx) / 2 - 1);
        const auto countTokens = [&](const std::string &s) {
            std::vector<whisper_token> buf(std::max<size_t>(1, s.size()));  // a token consumes at least one byte
            return std::max(0, whisper_tokenize(ctx, s.c_str(), buf.data(), int(buf.size())));
        };
        const std::string prompt = parla::select_prompt(parla::split_lines(terms), capacity, countTokens);
        // English-only untimed dictation: decode just the speech with a matching encoder window (bridge_policy.h).
        const auto window = !timed && !multi ? parla::window_for(samples.data(), count) : parla::Window{0, count, 0};
        const float *speech = samples.data() + window.begin;
        const int length = int(window.end - window.begin);
        auto decode = [&]() {
            auto p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
            p.n_threads = std::max(4, std::min(8, int(std::thread::hardware_concurrency()) - 2));
            p.no_timestamps = !parla::decode_timestamps(timed, length); p.print_progress = false; p.print_realtime = false;
            p.audio_ctx = window.audio_ctx;
            p.print_special = false; p.print_timestamps = false;
            if (timed) {
                p.offset_ms = 0; p.duration_ms = 0; p.single_segment = false; p.token_timestamps = false;
                p.translate = false; p.detect_language = false; p.max_len = 0; p.max_tokens = 0; p.tdrz_enable = false;
            }
            p.language = language.c_str(); p.initial_prompt = prompt.empty() ? nullptr : prompt.c_str();
            p.abort_callback = aborted; p.abort_callback_user_data = token.get();
            // Preserve native temperature fallback, as desktop does.
            const auto status = whisper_full_with_state(ctx, state.get(), p, speech, length);
            if (token->canceled.load()) return std::string();
            if (status != 0) throw std::runtime_error("On-device transcription failed");
            if (timed) return timedPayload(state.get());
            std::string text;
            for (int i = 0; i < whisper_full_n_segments_from_state(state.get()); ++i) {
                const auto segment = whisper_full_get_segment_text_from_state(state.get(), i); if (segment) text += segment;
            }
            return text;
        };
        lastFailedStage = 2;
        std::string text;
        {  // both passes when the language is re-detected
        StageTimer timer{lastDecodeMs};
        text = decode();
        if (!timed && multi && !pinned && languages > 0 && !token->canceled.load() && !text.empty()) {
            whisper_token sot = whisper_token_sot(ctx);
            const char *actual = nullptr;
            if (whisper_decode_with_state(ctx, state.get(), &sot, 1, 0, std::max(4, std::min(8, int(std::thread::hardware_concurrency()) - 2))) == 0) {
                const float *logits = whisper_get_logits_from_state(state.get());
                if (logits) {
                    int best = 0;
                    for (int i = 1; i < languages && i <= whisper_lang_max_id(); ++i)
                        if (logits[whisper_token_lang(ctx, i)] > logits[whisper_token_lang(ctx, best)]) best = i;
                    actual = whisper_lang_str(best);
                }
            }
            if (actual && language != actual) { language = actual; lastLanguage = language; text = decode(); }
        }
        }
        lastFailedStage = 0;
        if (token->canceled.load()) return nullptr;
        // Standard UTF-8 bytes, never JNI Modified UTF-8: emoji and Indic text survive unchanged.
        auto result = env->NewByteArray(static_cast<jsize>(text.size()));
        if (result) env->SetByteArrayRegion(result, 0, static_cast<jsize>(text.size()), reinterpret_cast<const jbyte *>(text.data()));
        return result;
    } catch (const std::exception &e) { unload(); failure(env, e.what()); return nullptr; }  // a failure never stays resident
    catch (...) { unload(); failure(env, "Native recognition failed"); return nullptr; }
}
}
extern "C" JNIEXPORT jbyteArray JNICALL Java_dev_parla_android_WhisperJni_recognize(JNIEnv *env, jobject, jlong id, jbyteArray modelBytes, jfloatArray sampleArray, jbyteArray promptBytes, jbyteArray languageBytes) {
    return recognize(env, id, modelBytes, sampleArray, promptBytes, languageBytes, false);
}
extern "C" JNIEXPORT jbyteArray JNICALL Java_dev_parla_android_WhisperJni_recognizeTimed(JNIEnv *env, jobject, jlong id, jbyteArray modelBytes, jfloatArray sampleArray, jbyteArray promptBytes, jbyteArray languageBytes) {
    return recognize(env, id, modelBytes, sampleArray, promptBytes, languageBytes, true);
}
extern "C" JNIEXPORT jlongArray JNICALL Java_dev_parla_android_WhisperJni_lastTimings(JNIEnv *env, jobject) {
    const jlong values[3] = {jlong(lastLoadMs.load()), jlong(lastDecodeMs.load()), jlong(lastFailedStage.load())};
    auto result = env->NewLongArray(3);
    if (result) env->SetLongArrayRegion(result, 0, 3, values);
    return result;
}
// Safe Start's explicit "Try loading once": init and free only, no audio. Same serial lifecycle lock as recognize.
extern "C" JNIEXPORT jboolean JNICALL Java_dev_parla_android_WhisperJni_prepare(JNIEnv *env, jobject, jbyteArray modelBytes) {
    try {
        std::lock_guard<std::mutex> lock(inferenceMutex);
        const auto model = bytes(env, modelBytes, 8192);
        drop();  // never two contexts in memory
        std::unique_ptr<whisper_context, decltype(&whisper_free)> ctx(load(model), whisper_free);
        return ctx ? JNI_TRUE : JNI_FALSE;
    } catch (const std::exception &e) { failure(env, e.what()); return JNI_FALSE; }
    catch (...) { failure(env, "Native model load failed"); return JNI_FALSE; }
}
// Load the resident context ahead of recognition (recording start), so init overlaps recording. False: refused.
extern "C" JNIEXPORT jboolean JNICALL Java_dev_parla_android_WhisperJni_warm(JNIEnv *env, jobject, jbyteArray modelBytes) {
    try {
        std::lock_guard<std::mutex> lock(inferenceMutex);
        return acquire(bytes(env, modelBytes, 8192)) ? JNI_TRUE : JNI_FALSE;
    } catch (const std::exception &e) { failure(env, e.what()); return JNI_FALSE; }
    catch (...) { failure(env, "Native model load failed"); return JNI_FALSE; }
}
extern "C" JNIEXPORT void JNICALL Java_dev_parla_android_WhisperJni_unload(JNIEnv *, jobject) {
    unload();
}
