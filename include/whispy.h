#ifndef WHISPY_H
#define WHISPY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void* whispy_app_t;
typedef void* whispy_config_t;
typedef void* whispy_transcriber_t;

typedef struct {
    const char* ptr;
    size_t len;
} whispy_string_s;

typedef enum {
    WHISPY_MODEL_RUNTIME_WHISPER_CPP = 0,
    WHISPY_MODEL_RUNTIME_COREML = 1,
    WHISPY_MODEL_RUNTIME_ONNX = 2,
    WHISPY_MODEL_RUNTIME_SERVER = 3,
    WHISPY_MODEL_RUNTIME_TINYASR = 4,
} whispy_model_runtime_e;

typedef uint64_t whispy_model_capabilities_t;

typedef struct {
    const char* id;
    const char* display_name;
    const char* family;
    whispy_model_runtime_e runtime;
    const char* local_filename;
    const char* download_url;
    uint64_t size_bytes;
    whispy_model_capabilities_t capabilities;
    bool available_on_this_device;
} whispy_model_descriptor_s;

typedef struct {
    whispy_string_s id;
    whispy_string_s name;
    whispy_string_s kind;
} whispy_audio_device_descriptor_s;

typedef enum {
    WHISPY_MODEL_TINY = 0,
    WHISPY_MODEL_BASE = 1,
    WHISPY_MODEL_SMALL = 2,
    WHISPY_MODEL_MEDIUM = 3,
    WHISPY_MODEL_LARGE = 4,
    WHISPY_MODEL_LARGE_TURBO = 5,
} whispy_model_size_e;

typedef enum {
    WHISPY_STATUS_IDLE = 0,
    WHISPY_STATUS_RECORDING = 1,
    WHISPY_STATUS_TRANSCRIBING = 2,
    WHISPY_STATUS_FORMATTING = 3,
    WHISPY_STATUS_READY = 4,
    WHISPY_STATUS_ERROR = 5,
} whispy_status_e;

typedef enum {
    WHISPY_TONE_NEUTRAL = 0,
    WHISPY_TONE_FORMAL = 1,
    WHISPY_TONE_CASUAL = 2,
    WHISPY_TONE_CODE = 3,
} whispy_tone_e;

typedef enum {
    WHISPY_POSTPROCESS_LITERAL = 0,
    WHISPY_POSTPROCESS_CONSERVATIVE = 1,
    WHISPY_POSTPROCESS_POLISH = 2,
} whispy_postprocess_mode_e;

typedef enum {
    WHISPY_TRANSCRIPT_RECOGNIZING = 0,
    WHISPY_TRANSCRIPT_CLEANING = 1,
    WHISPY_TRANSCRIPT_FINAL = 2,
} whispy_transcript_phase_e;

typedef struct {
    const char* bundle_id;
    const char* window_title;
    const char* text_before_cursor;
    const char* text_after_cursor;
    const char* selected_text;
    bool is_secure;
} whispy_recording_context_s;

typedef struct {
    const char* language;
    whispy_postprocess_mode_e postprocess_mode;
    whispy_tone_e tone;
    bool whisper_mode;
    const whispy_recording_context_s* context;
} whispy_recording_options_s;

typedef struct {
    uint64_t session_id;
    uint64_t revision;
    whispy_string_s stable_text;
    whispy_string_s unstable_text;
    whispy_transcript_phase_e phase;
} whispy_transcript_update_s;

typedef void (*whispy_status_cb)(void* userdata, whispy_status_e status);
typedef void (*whispy_transcript_cb)(void* userdata, whispy_string_s text, bool is_final);
typedef void (*whispy_transcript_update_cb)(void* userdata, whispy_transcript_update_s update);
typedef void (*whispy_error_cb)(void* userdata, whispy_string_s error);
/// Non-fatal warning channel. Runtime issues that the user should know about
/// but that do not stop work in progress (stuck microphone, suboptimal input
/// device, ...) flow through this callback instead of `on_error`. The status
/// is NOT changed to ERROR when a warning fires.
typedef void (*whispy_warning_cb)(void* userdata, whispy_string_s warning);

typedef struct {
    void* userdata;
    whispy_status_cb on_status_change;
    whispy_transcript_cb on_transcript;
    whispy_error_cb on_error;
    whispy_warning_cb on_warning;
    const char* models_dir;
    const char* config_path;
    const char* llm_model_path;
    const char* vad_model_path;
    bool whisper_mode;
    whispy_transcript_update_cb on_transcript_update;
} whispy_runtime_config_s;

typedef struct {
    const char* language;
    whispy_tone_e tone;
    bool remove_filler_words;
    bool auto_punctuate;
    bool use_llm_formatting;
    bool whisper_mode;
} whispy_transcribe_options_s;

typedef struct {
    whispy_tone_e tone;
    bool remove_filler_words;
    bool auto_punctuate;
    bool use_llm_formatting;
    const char* custom_prompt;
    bool whisper_mode;
} whispy_settings_s;

int whispy_init(void);
void whispy_deinit(void);

whispy_app_t whispy_app_new(const whispy_runtime_config_s* config);
void whispy_app_free(whispy_app_t app);

size_t whispy_model_count(whispy_app_t app);
bool whispy_model_descriptor_at(
    whispy_app_t app,
    size_t index,
    whispy_model_descriptor_s* out_descriptor
);

bool whispy_model_exists_id(whispy_app_t app, const char* model_id);
whispy_string_s whispy_model_path_id(whispy_app_t app, const char* model_id);
bool whispy_model_load_id(whispy_app_t app, const char* model_id);

bool whispy_model_exists(whispy_app_t app, whispy_model_size_e size);
whispy_string_s whispy_model_path(whispy_app_t app, whispy_model_size_e size);
bool whispy_model_load(whispy_app_t app, whispy_model_size_e size);
void whispy_model_unload(whispy_app_t app);
/** Select an installed local GGUF for cleanup. The path is copied by the core. */
bool whispy_llm_model_set_path(whispy_app_t app, const char* model_path);
bool whispy_settings_write(whispy_app_t app, const whispy_settings_s* settings);

bool whispy_start_recording(whispy_app_t app);
bool whispy_start_recording_live(whispy_app_t app, const char* language);
void whispy_stop_recording(whispy_app_t app);
bool whispy_stop_recording_live(whispy_app_t app, const whispy_transcribe_options_s* options);
bool whispy_is_recording(whispy_app_t app);

/** Start a session. Returns a non-zero monotonic session id on success. */
uint64_t whispy_recording_start(
    whispy_app_t app,
    const whispy_recording_options_s* options
);
/** Drain and finalize the matching session. */
bool whispy_recording_stop(whispy_app_t app, uint64_t session_id);
/** Cancel the matching session; late updates are ignored. */
void whispy_recording_cancel(whispy_app_t app, uint64_t session_id);

bool whispy_transcribe(
    whispy_app_t app,
    const whispy_transcribe_options_s* options
);

bool whispy_format_text(
    whispy_app_t app,
    whispy_string_s input,
    whispy_tone_e tone,
    whispy_transcript_cb callback,
    void* userdata
);

bool whispy_log_transcript(
    whispy_app_t app,
    whispy_string_s transcript
);
whispy_string_s whispy_log_recent_json(
    whispy_app_t app,
    size_t limit
);
bool whispy_log_clear(whispy_app_t app);

// Status
whispy_status_e whispy_get_status(whispy_app_t app);

// Audio level (RMS) - returns 0.0 when not recording
float whispy_get_audio_level(whispy_app_t app);

size_t whispy_audio_device_count(whispy_app_t app);
bool whispy_audio_device_at(
    whispy_app_t app,
    size_t index,
    whispy_audio_device_descriptor_s* out_device
);
void whispy_audio_device_descriptor_free(whispy_audio_device_descriptor_s* device);
/** Select the app's recording device without changing the system default.
 * Pass an empty string to follow the system default input device. */
bool whispy_set_input_device(whispy_app_t app, const char* device_id);

// =============================================================================
// Utility
// =============================================================================

// Get version info
whispy_string_s whispy_version(void);

// Free a string returned by the library
void whispy_string_free(whispy_string_s str);

#ifdef __cplusplus
}
#endif

#endif // WHISPY_H
