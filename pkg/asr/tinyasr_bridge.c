#include <stddef.h>
#include <stdint.h>

#ifdef __APPLE__
#include <dispatch/dispatch.h>
#include <sys/sysctl.h>
#endif

#include "tinyasr.h"

uint32_t whispy_tinyasr_version(void) {
    return tinyasr_version();
}

tinyasr_models * whispy_tinyasr_load_file(
    const char * asr_path,
    const char * vad_path,
    char * err,
    size_t err_len
) {
    return tinyasr_load_file(asr_path, vad_path, err, err_len);
}

int whispy_tinyasr_set_para_file(
    tinyasr_models * m,
    const char * para_path,
    char * err,
    size_t err_len
) {
    return tinyasr_set_para_file(m, para_path, err, err_len);
}

void whispy_tinyasr_free(tinyasr_models * m) {
    tinyasr_free(m);
}

uint32_t whispy_tinyasr_chunk_ms(const tinyasr_models * m) {
    return tinyasr_chunk_ms(m);
}

uint32_t whispy_tinyasr_lang_count(const tinyasr_models * m) {
    return tinyasr_lang_count(m);
}

const char * whispy_tinyasr_lang(const tinyasr_models * m, uint32_t index) {
    return tinyasr_lang(m, index);
}

#ifdef __APPLE__
static void whispy_tinyasr_gcd_parallel_for(
    void * user,
    size_t n,
    tinyasr_task task,
    void * ctx
) {
    (void) user;
    dispatch_apply_f(n, DISPATCH_APPLY_AUTO, ctx, task);
}

static uint32_t whispy_apple_perf_cores(void) {
    int32_t cores = 0;
    size_t size = sizeof(cores);
    if (sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, NULL, 0) == 0 && cores > 0) {
        return (uint32_t) cores;
    }
    cores = 0;
    size = sizeof(cores);
    if (sysctlbyname("hw.physicalcpu", &cores, &size, NULL, 0) == 0 && cores > 0) {
        return (uint32_t) cores;
    }
    return 4;
}
#endif

// Configure parallelism on a loaded model before any sessions start.
// On Apple platforms, wire GCD (`dispatch_apply_f`) instead of TinyASR's
// internal thread pool: zero idle background threads and true multi-session
// concurrent scaling (TinyASR's built-in pool serializes concurrent steps via
// `busy.try_lock()`).
//
// `requested_threads == 0` picks `min(4, hw.perflevel0.physicalcpu)`: empirical
// profiling showed >4 GCD workers oversubscribe short Zipformer layers, slowing
// single-stream decode (44 ms -> 28 ms at 4t) and inflating multi-stream RSS
// without improving throughput.
// `requested_threads == 1` forces single-threaded execution (useful for
// multi-stream throughput where external concurrency saturates cores).
uint32_t whispy_tinyasr_configure_parallelism(tinyasr_models * m, uint32_t requested_threads) {
    if (m == NULL) return 0;
#ifdef __APPLE__
    uint32_t perf_cores = whispy_apple_perf_cores();
    uint32_t max_gcd_threads = perf_cores < 4 ? perf_cores : 4;
    uint32_t threads = requested_threads == 0 ? max_gcd_threads : requested_threads;
    if (threads > max_gcd_threads) threads = max_gcd_threads;
    if (threads <= 1) {
        tinyasr_set_parallel_for(m, NULL, NULL, 1);
        return 1;
    }
    tinyasr_set_parallel_for(m, whispy_tinyasr_gcd_parallel_for, NULL, threads);
    return threads;
#else
    uint32_t threads = requested_threads == 0 ? 4 : requested_threads;
    tinyasr_set_threads(m, threads);
    return threads;
#endif
}

tinyasr_session * whispy_tinyasr_session_new(
    const tinyasr_models * m,
    const char * lang,
    uint32_t beam,
    int low_cpu,
    char * err,
    size_t err_len
) {
    return tinyasr_session_new(m, lang, NULL, beam, low_cpu, err, err_len);
}

void whispy_tinyasr_session_set_context(
    tinyasr_session * s,
    const char * title,
    const char * description,
    const char * caption,
    float score
) {
    tinyasr_session_set_context(s, title, description, caption, score);
}

void whispy_tinyasr_session_set_context_phrases(
    tinyasr_session * s,
    const char * const * phrases,
    size_t phrase_count,
    float score
) {
    tinyasr_session_set_context_phrases(s, phrases, phrase_count, score);
}

void whispy_tinyasr_session_set_vad(tinyasr_session * s, float vad_on, float vad_off) {
    tinyasr_session_set_vad(s, vad_on, vad_off);
}

const char * whispy_tinyasr_session_push(tinyasr_session * s, const float * pcm, size_t n) {
    return tinyasr_session_push(s, pcm, n);
}

const char * whispy_tinyasr_session_finish(tinyasr_session * s) {
    return tinyasr_session_finish(s);
}

const char * whispy_tinyasr_session_lang(const tinyasr_session * s) {
    return tinyasr_session_lang(s);
}

void whispy_tinyasr_session_free(tinyasr_session * s) {
    tinyasr_session_free(s);
}

tinyasr_file * whispy_tinyasr_file_new(
    const tinyasr_models * m,
    const char * lang,
    uint32_t beam,
    char * err,
    size_t err_len
) {
    return tinyasr_file_new(m, lang, beam, err, err_len);
}

void whispy_tinyasr_file_set_context(
    tinyasr_file * f,
    const char * title,
    const char * description,
    const char * caption,
    float score
) {
    tinyasr_file_set_context(f, title, description, caption, score);
}

void whispy_tinyasr_file_set_context_phrases(
    tinyasr_file * f,
    const char * const * phrases,
    size_t phrase_count,
    float score
) {
    tinyasr_file_set_context_phrases(f, phrases, phrase_count, score);
}

void whispy_tinyasr_file_set_vad(tinyasr_file * f, float vad_on, float vad_off) {
    tinyasr_file_set_vad(f, vad_on, vad_off);
}

void whispy_tinyasr_file_push(tinyasr_file * f, const float * pcm, size_t n) {
    tinyasr_file_push(f, pcm, n);
}

void whispy_tinyasr_file_finish(tinyasr_file * f) {
    tinyasr_file_finish(f);
}

const char * whispy_tinyasr_file_next(tinyasr_file * f) {
    return tinyasr_file_next(f);
}

const char * whispy_tinyasr_file_lang(const tinyasr_file * f) {
    return tinyasr_file_lang(f);
}

float whispy_tinyasr_file_progress(const tinyasr_file * f) {
    return tinyasr_file_progress(f);
}

float whispy_tinyasr_file_position(const tinyasr_file * f) {
    return tinyasr_file_position(f);
}

void whispy_tinyasr_file_free(tinyasr_file * f) {
    tinyasr_file_free(f);
}
