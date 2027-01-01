#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

#ifndef _WIN32
#include <pthread.h>
#endif

#include "whisper.h"

_Static_assert(sizeof(_Atomic bool) == sizeof(bool),
               "Zig bool abort flag must match C11 _Atomic bool size");

// Per-token evidence, written through an out-pointer rather than returned by
// value: a 12-byte POD lands in registers under the C ABI, and getting that
// classification wrong on the Zig side is a silent miscompile, not a link error.
typedef struct {
    int32_t identifier;
    float probability;
    float log_probability;
} whispy_token_s;

static void whispy_whisper_null_log_callback(enum ggml_log_level level, const char * text, void * user_data) {
    (void) level;
    (void) text;
    (void) user_data;
}

static void whispy_whisper_disable_logging_once_impl(void) {
    whisper_log_set(whispy_whisper_null_log_callback, NULL);
}

#ifndef _WIN32
static pthread_once_t whispy_whisper_log_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t whispy_whisper_log_mutex = PTHREAD_MUTEX_INITIALIZER;
#else
static atomic_flag whispy_whisper_log_once = ATOMIC_FLAG_INIT;
static atomic_flag whispy_whisper_log_mutex = ATOMIC_FLAG_INIT;
#endif

void whispy_whisper_log_lock(void) {
#ifndef _WIN32
    pthread_mutex_lock(&whispy_whisper_log_mutex);
#else
    while (atomic_flag_test_and_set_explicit(&whispy_whisper_log_mutex, memory_order_acquire)) {}
#endif
}

void whispy_whisper_log_unlock(void) {
#ifndef _WIN32
    pthread_mutex_unlock(&whispy_whisper_log_mutex);
#else
    atomic_flag_clear_explicit(&whispy_whisper_log_mutex, memory_order_release);
#endif
}

void whispy_whisper_disable_logging(void) {
#ifndef _WIN32
    pthread_once(&whispy_whisper_log_once, whispy_whisper_disable_logging_once_impl);
#else
    if (!atomic_flag_test_and_set_explicit(&whispy_whisper_log_once, memory_order_acq_rel)) {
        whispy_whisper_disable_logging_once_impl();
    }
#endif
}

struct whisper_context * whispy_whisper_init(const char * model_path, bool use_gpu) {
    struct whisper_context_params params = whisper_context_default_params();
    params.use_gpu = use_gpu;
    params.flash_attn = true;
    return whisper_init_from_file_with_params(model_path, params);
}

void whispy_whisper_free(struct whisper_context * ctx) {
    whisper_free(ctx);
}

struct whisper_state * whispy_whisper_state_init(struct whisper_context * ctx) {
    return whisper_init_state(ctx);
}

void whispy_whisper_state_free(struct whisper_state * state) {
    whisper_free_state(state);
}

// Polled by ggml between compute steps. The flag is written by another thread
// with release semantics (`std.atomic.Value(bool).store(..., .release)`), so
// acquire-load via C11 _Atomic bool avoids data-race UB.
static bool whispy_whisper_abort_callback(void * user_data) {
    const _Atomic bool * abort_flag = (const _Atomic bool *) user_data;
    return abort_flag != NULL && atomic_load_explicit(abort_flag, memory_order_acquire);
}

static struct whisper_full_params whispy_whisper_make_params(
    const char * language,
    int32_t n_threads,
    bool live,
    bool timestamps,
    bool vad_enabled,
    const char * vad_model_path,
    float vad_threshold,
    int32_t vad_min_speech_ms,
    int32_t vad_min_silence_ms,
    int32_t vad_speech_pad_ms,
    const char * initial_prompt,
    const bool * abort_flag
) {
    struct whisper_full_params params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    params.print_realtime = false;
    params.print_progress = false;
    params.print_timestamps = false;
    params.print_special = false;
    params.translate = false;
    params.suppress_nst = true;
    params.carry_initial_prompt = true;
    // Timestamp tokens change where whisper.cpp splits segments, and therefore
    // the concatenated transcript text. Off unless asked for, so the plain text
    // path costs and returns exactly what it did before.
    params.no_timestamps = !timestamps;
    params.n_threads = n_threads;

    if (live) {
        params.single_segment = true;
        params.no_context = true;
        params.greedy.best_of = 1;
        params.temperature_inc = 0.0f;
        params.max_tokens = 128;
    }

    params.vad = vad_enabled && vad_model_path != NULL && vad_model_path[0] != '\0';
    params.vad_model_path = vad_model_path;
    params.vad_params.threshold = vad_threshold;
    params.vad_params.min_speech_duration_ms = vad_min_speech_ms;
    params.vad_params.min_silence_duration_ms = vad_min_silence_ms;
    params.vad_params.speech_pad_ms = vad_speech_pad_ms;

    if (language != NULL && language[0] != '\0') {
        params.language = language;
    }

    // Initial prompt biases decoding toward proper nouns and domain vocabulary.
    // Whisper allows up to ~224 tokens of prompt; the caller is responsible for
    // staying under that bound. Pointer must outlive the whisper_full() call,
    // which it does because the Zig adapter holds it for the call duration.
    if (initial_prompt != NULL && initial_prompt[0] != '\0') {
        params.initial_prompt = initial_prompt;
    }

    // Optional cooperative cancellation. The pointer must outlive this call,
    // which it does: callers keep the flag alongside the context or session.
    if (abort_flag != NULL) {
        params.abort_callback = whispy_whisper_abort_callback;
        params.abort_callback_user_data = (void *) (uintptr_t) abort_flag;
    }

    return params;
}

int whispy_whisper_transcribe(
    struct whisper_context * ctx,
    const float * samples,
    int32_t sample_count,
    const char * language,
    int32_t n_threads,
    bool live,
    bool timestamps,
    bool vad_enabled,
    const char * vad_model_path,
    float vad_threshold,
    int32_t vad_min_speech_ms,
    int32_t vad_min_silence_ms,
    int32_t vad_speech_pad_ms,
    const char * initial_prompt,
    const bool * abort_flag
) {
    struct whisper_full_params params = whispy_whisper_make_params(
        language,
        n_threads,
        live,
        timestamps,
        vad_enabled,
        vad_model_path,
        vad_threshold,
        vad_min_speech_ms,
        vad_min_silence_ms,
        vad_speech_pad_ms,
        initial_prompt,
        abort_flag
    );
    return whisper_full(ctx, params, samples, sample_count);
}

int whispy_whisper_transcribe_with_state(
    struct whisper_context * ctx,
    struct whisper_state * state,
    const float * samples,
    int32_t sample_count,
    const char * language,
    int32_t n_threads,
    bool live,
    bool timestamps,
    bool vad_enabled,
    const char * vad_model_path,
    float vad_threshold,
    int32_t vad_min_speech_ms,
    int32_t vad_min_silence_ms,
    int32_t vad_speech_pad_ms,
    const char * initial_prompt,
    const bool * abort_flag
) {
    struct whisper_full_params params = whispy_whisper_make_params(
        language,
        n_threads,
        live,
        timestamps,
        vad_enabled,
        vad_model_path,
        vad_threshold,
        vad_min_speech_ms,
        vad_min_silence_ms,
        vad_speech_pad_ms,
        initial_prompt,
        abort_flag
    );
    return whisper_full_with_state(ctx, state, params, samples, sample_count);
}

int32_t whispy_whisper_segment_count(struct whisper_context * ctx) {
    return whisper_full_n_segments(ctx);
}

const char * whispy_whisper_segment_text(struct whisper_context * ctx, int32_t segment_index) {
    return whisper_full_get_segment_text(ctx, segment_index);
}

int64_t whispy_whisper_segment_start_cs(struct whisper_context * ctx, int32_t segment_index) {
    return whisper_full_get_segment_t0(ctx, segment_index);
}

int64_t whispy_whisper_segment_end_cs(struct whisper_context * ctx, int32_t segment_index) {
    return whisper_full_get_segment_t1(ctx, segment_index);
}

float whispy_whisper_segment_no_speech_probability(struct whisper_context * ctx, int32_t segment_index) {
    return whisper_full_get_segment_no_speech_prob(ctx, segment_index);
}

int32_t whispy_whisper_segment_token_count(struct whisper_context * ctx, int32_t segment_index) {
    return whisper_full_n_tokens(ctx, segment_index);
}

void whispy_whisper_segment_token(
    struct whisper_context * ctx,
    int32_t segment_index,
    int32_t token_index,
    whispy_token_s * out
) {
    const struct whisper_token_data data = whisper_full_get_token_data(ctx, segment_index, token_index);
    out->identifier = data.id;
    out->probability = data.p;
    out->log_probability = data.plog;
}

int32_t whispy_whisper_state_segment_count(struct whisper_state * state) {
    return whisper_full_n_segments_from_state(state);
}

const char * whispy_whisper_state_segment_text(struct whisper_state * state, int32_t segment_index) {
    return whisper_full_get_segment_text_from_state(state, segment_index);
}

int64_t whispy_whisper_state_segment_start_cs(struct whisper_state * state, int32_t segment_index) {
    return whisper_full_get_segment_t0_from_state(state, segment_index);
}

int64_t whispy_whisper_state_segment_end_cs(struct whisper_state * state, int32_t segment_index) {
    return whisper_full_get_segment_t1_from_state(state, segment_index);
}

float whispy_whisper_state_segment_no_speech_probability(struct whisper_state * state, int32_t segment_index) {
    return whisper_full_get_segment_no_speech_prob_from_state(state, segment_index);
}

int32_t whispy_whisper_state_segment_token_count(struct whisper_state * state, int32_t segment_index) {
    return whisper_full_n_tokens_from_state(state, segment_index);
}

void whispy_whisper_state_segment_token(
    struct whisper_state * state,
    int32_t segment_index,
    int32_t token_index,
    whispy_token_s * out
) {
    const struct whisper_token_data data = whisper_full_get_token_data_from_state(state, segment_index, token_index);
    out->identifier = data.id;
    out->probability = data.p;
    out->log_probability = data.plog;
}

int32_t whispy_whisper_special_token_floor(struct whisper_context * ctx) {
    return whisper_token_eot(ctx);
}

const char * whispy_whisper_detected_language(struct whisper_context * ctx) {
    const int lang_id = whisper_full_lang_id(ctx);
    if (lang_id < 0) {
        return NULL;
    }
    return whisper_lang_str(lang_id);
}

const char * whispy_whisper_state_detected_language(struct whisper_state * state) {
    const int lang_id = whisper_full_lang_id_from_state(state);
    if (lang_id < 0) {
        return NULL;
    }
    return whisper_lang_str(lang_id);
}
