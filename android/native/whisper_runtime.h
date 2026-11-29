#pragma once
// Context creation shared by bridge.cpp and bench.cpp, so the device benchmark loads exactly what the app loads.
#include <whisper.h>
#include <ggml-backend.h>
#include <stdexcept>
#include <string>

namespace parla {
// CPU only; flash attention is whisper's own default and the faster CPU encoder. Weights only when !state: the
// caller then makes a fresh whisper_state per recognition (whisper_init_state zeroes its KV caches).
inline whisper_context *load_context(const std::string &model, bool state = true) {
#ifdef PARLA_CPU_VARIANTS
    // arm64 ships every ggml Android CPU variant. Best first: ggml refuses (score 0) one this CPU can't run,
    // so fp16/dotprod phones get those kernels and armv8.0 phones still get the baseline.
    static const bool cpu = [] {
        for (const char *v : {"android_armv9.2_2", "android_armv9.2_1", "android_armv9.0_1", "android_armv8.6_1",
                              "android_armv8.2_2", "android_armv8.2_1", "android_armv8.0_1"})
            if (ggml_backend_load((std::string("libggml-cpu-") + v + ".so").c_str())) return true;
        return false;
    }();
    if (!cpu) throw std::runtime_error("On-device speech isn't available on this processor.");
#endif
    auto cp = whisper_context_default_params(); cp.use_gpu = false; cp.flash_attn = true;
    return state ? whisper_init_from_file_with_params(model.c_str(), cp) : whisper_init_from_file_with_params_no_state(model.c_str(), cp);
}
}
