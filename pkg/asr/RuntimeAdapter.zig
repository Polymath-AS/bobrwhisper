const std = @import("std");
const types = @import("types.zig");
const TinyAsrAdapter = @import("TinyAsrAdapter.zig");
const WhisperCppAdapter = @import("WhisperCppAdapter.zig");

pub const ModelDescriptor = types.ModelDescriptor;
pub const Recognition = @import("Recognition.zig");
pub const DecodeOptions = WhisperCppAdapter.DecodeOptions;
pub const ModelCapability = types.ModelCapability;

pub const LoadConfig = struct {
    model_path: []const u8,
    language: []const u8 = "en",
    n_threads: u32 = 4,
    translate: bool = false,
    vad_enabled: bool = true,
    vad_model_path: ?[]const u8 = null,
    vad_threshold: f32 = 0.15,
    vad_min_speech_ms: i32 = 100,
    vad_min_silence_ms: i32 = 300,
    vad_speech_pad_ms: i32 = 300,
    /// Optional decoder bias prompt (proper nouns, vocabulary). Whisper caps
    /// this at ~224 tokens; TinyASR compiles rare terms into a BPE context graph.
    initial_prompt: ?[]const u8 = null,
    /// Optional path to TinyASR `tinypar.tpar` paragraphing model.
    para_model_path: ?[]const u8 = null,
    /// Optional TinyASR beam width (0 = default 4, 1 = greedy).
    beam: u32 = 0,
    /// Optional TinyASR low-CPU live streaming mode.
    low_cpu: bool = false,
};

pub const RuntimeAdapter = union(enum) {
    whisper_cpp: WhisperCppAdapter,
    tinyasr: TinyAsrAdapter,

    pub fn init(
        allocator: std.mem.Allocator,
        descriptor: ModelDescriptor,
        config: LoadConfig,
    ) !RuntimeAdapter {
        std.debug.assert(config.model_path.len > 0);

        return switch (descriptor.runtime) {
            .whisper_cpp => .{ .whisper_cpp = try WhisperCppAdapter.init(allocator, .{
                .model_path = config.model_path,
                .language = config.language,
                .n_threads = config.n_threads,
                .translate = config.translate,
                .vad_enabled = config.vad_enabled,
                .vad_model_path = config.vad_model_path,
                .vad_threshold = config.vad_threshold,
                .vad_min_speech_ms = config.vad_min_speech_ms,
                .vad_min_silence_ms = config.vad_min_silence_ms,
                .vad_speech_pad_ms = config.vad_speech_pad_ms,
                .initial_prompt = config.initial_prompt,
            }) },
            .tinyasr => .{ .tinyasr = try TinyAsrAdapter.init(allocator, .{
                .model_path = config.model_path,
                .vad_model_path = config.vad_model_path,
                .para_model_path = config.para_model_path,
                .language = config.language,
                .n_threads = config.n_threads,
                .beam = config.beam,
                .low_cpu = config.low_cpu,
                .initial_prompt = config.initial_prompt,
                .vad_on = config.vad_threshold,
            }) },
            else => error.UnsupportedRuntime,
        };
    }

    /// Replace the decoder bias prompt. Routes to the underlying adapter.
    /// Pass `null` or empty to clear.
    pub fn setInitialPrompt(self: *RuntimeAdapter, prompt: ?[]const u8) !void {
        switch (self.*) {
            inline else => |*adapter| try adapter.setInitialPrompt(prompt),
        }
    }

    /// Replace exact hotword biasing phrases (used by TinyASR's BPE context
    /// graph via `tinyasr_*_set_context_phrases`). No-op for Whisper, which
    /// uses `setInitialPrompt`.
    pub fn setContextPhrases(self: *RuntimeAdapter, phrases: []const []const u8, score: f32) !void {
        switch (self.*) {
            .tinyasr => |*adapter| try adapter.setContextPhrases(phrases, score),
            .whisper_cpp => {},
        }
    }

    /// Override VAD parameters at runtime. Used to apply device-specific
    /// tunings (e.g. relaxed thresholds for Bluetooth mics) at recording
    /// start without reloading the model.
    pub fn setVadParams(
        self: *RuntimeAdapter,
        enabled: bool,
        threshold: f32,
        min_speech_ms: i32,
        min_silence_ms: i32,
        speech_pad_ms: i32,
    ) void {
        switch (self.*) {
            inline else => |*adapter| adapter.setVadParams(
                enabled,
                threshold,
                min_speech_ms,
                min_silence_ms,
                speech_pad_ms,
            ),
        }
    }

    pub fn deinit(self: *RuntimeAdapter) void {
        switch (self.*) {
            inline else => |*adapter| adapter.deinit(),
        }
    }

    pub fn transcribe(self: *RuntimeAdapter, samples: []const f32) ![]u8 {
        return switch (self.*) {
            inline else => |*adapter| adapter.transcribe(samples),
        };
    }

    pub fn transcribeWithLanguage(
        self: *RuntimeAdapter,
        samples: []const f32,
        language: []const u8,
    ) ![]u8 {
        return switch (self.*) {
            inline else => |*adapter| adapter.transcribeWithLanguage(samples, language),
        };
    }

    pub fn transcribeLive(
        self: *RuntimeAdapter,
        samples: []const f32,
        language: []const u8,
    ) ![]u8 {
        return switch (self.*) {
            inline else => |*adapter| adapter.transcribeLive(samples, language),
        };
    }

    /// Transcribe and keep the evidence the decoder produced alongside the
    /// text. Caller owns the result and must `deinit` it. Use this instead of
    /// the text-only calls when a decision depends on how sure the model was —
    /// the text alone cannot distinguish a user saying "okay" from the model
    /// filling silence with it.
    pub fn transcribeDetailed(
        self: *RuntimeAdapter,
        samples: []const f32,
        options: DecodeOptions,
    ) !Recognition {
        return switch (self.*) {
            inline else => |*adapter| adapter.transcribeDetailed(samples, options),
        };
    }

    /// Open a native streaming session when the underlying runtime supports it
    /// (currently TinyASR). Returns `error.UnsupportedRuntime` for Whisper.
    pub fn openStreamingSession(
        self: *const RuntimeAdapter,
        gpa: std.mem.Allocator,
        options: TinyAsrAdapter.SessionOptions,
    ) !TinyAsrAdapter.StreamingSession {
        return switch (self.*) {
            .tinyasr => |*adapter| adapter.openSession(gpa, options),
            .whisper_cpp => error.UnsupportedRuntime,
        };
    }

    pub fn supports(self: RuntimeAdapter, capability: ModelCapability) bool {
        return switch (self) {
            .whisper_cpp => switch (capability) {
                .transcribe, .stream_partial => true,
                else => false,
            },
            .tinyasr => switch (capability) {
                .transcribe, .stream_partial, .segment_timestamps, .word_timestamps, .end_of_turn => true,
                else => false,
            },
        };
    }
};
