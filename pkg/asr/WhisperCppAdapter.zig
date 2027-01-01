//! whisper.cpp backend for the ASR runtime package

const std = @import("std");

const WhisperCppAdapter = @This();
const builtin = @import("builtin");
const bridge = @import("whisper_bridge.zig");
pub const Recognition = @import("Recognition.zig");

fn getenvVar(name: [:0]const u8) ?[:0]const u8 {
    const value = getenv_c(name.ptr) orelse return null;
    return std.mem.span(value);
}

const getenv_c: *const fn ([*:0]const u8) callconv(.c) ?[*:0]const u8 = @extern(*const fn ([*:0]const u8) callconv(.c) ?[*:0]const u8, .{ .name = "getenv" });

allocator: std.mem.Allocator,
model_path: []const u8,
language: []const u8,
n_threads: u32,
ctx: ?*bridge.Context = null,
// VAD config
vad_enabled: bool,
vad_model_path: ?[:0]const u8,
vad_threshold: f32,
vad_min_speech_ms: i32,
vad_min_silence_ms: i32,
vad_speech_pad_ms: i32,
// Decoder bias prompt. Owned, sentinel-terminated, swapped via
// `setInitialPrompt`. Whisper.cpp accepts up to ~224 prompt tokens; callers
// are responsible for staying under that bound (see DictionaryStore).
initial_prompt: ?[:0]u8 = null,
// Optional cooperative cancellation flag, polled by whisper.cpp between compute
// steps. Owned by whoever set it; must outlive any transcribe call. Left null by
// the app, which has no cancel affordance; libwhisper points it at its handle.
cancel_flag: ?*const bool = null,

pub const default_vad_filenames = [_][:0]const u8{
    "silero-v6.2.0.bin",
    "ggml-silero-v6.2.0.bin",
};

pub const Config = struct {
    model_path: []const u8,
    language: []const u8 = "en",
    n_threads: u32 = 4,
    translate: bool = false,
    use_gpu: ?bool = null,
    // VAD: enabled by default on long/file audio whenever a Silero VAD `.bin`
    // model is explicitly provided or auto-discovered alongside `model_path`
    // (0.15 threshold / 300 ms silence & speech pad fixes punctuation collapse
    // and cuts pure-noise hallucinations 60% -> 0%).
    vad_enabled: bool = true,
    vad_model_path: ?[]const u8 = null,
    vad_threshold: f32 = 0.15,
    vad_min_speech_ms: i32 = 100,
    vad_min_silence_ms: i32 = 300,
    vad_speech_pad_ms: i32 = 300,
    // Optional initial prompt for decoder bias.
    initial_prompt: ?[]const u8 = null,
};

fn pathAccessible(path_z: [:0]const u8) bool {
    return std.c.access(path_z.ptr, std.c.F_OK) == 0;
}

/// Resolve Whisper's Silero VAD `.bin` model path: honors an accessible
/// explicit path, otherwise auto-discovers `silero-v6.2.0.bin` or
/// `ggml-silero-v6.2.0.bin` alongside `model_path`.
pub fn resolveVadModelPath(
    allocator: std.mem.Allocator,
    model_path: []const u8,
    explicit_path: ?[]const u8,
) !?[:0]u8 {
    if (explicit_path) |p| {
        if (p.len > 0) {
            const z = try allocator.dupeZ(u8, p);
            if (pathAccessible(z)) return z;
            allocator.free(z);
        }
    }
    const dir = std.fs.path.dirname(model_path) orelse ".";
    for (default_vad_filenames) |name| {
        const joined = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir, name }, 0);
        if (pathAccessible(joined)) return joined;
        allocator.free(joined);
    }
    return null;
}

fn shouldUseGpu() bool {
    if (builtin.os.tag == .ios and builtin.abi == .simulator) {
        return false;
    }
    if (getenvVar("GGML_METAL_DISABLE") != null) {
        return false;
    }
    return true;
}

pub fn init(allocator: std.mem.Allocator, config: Config) !WhisperCppAdapter {
    std.debug.assert(config.model_path.len > 0);
    std.debug.assert(config.language.len > 0);

    // Suppress whisper.cpp logs
    bridge.whispy_whisper_disable_logging();

    const model_path_z = try allocator.dupeZ(u8, config.model_path);
    defer allocator.free(model_path_z);

    if (std.c.access(model_path_z.ptr, std.c.F_OK) != 0) {
        std.log.err("Model file not found: {s}", .{model_path_z});
        return error.ModelNotFound;
    }

    const ctx = bridge.whispy_whisper_init(model_path_z.ptr, config.use_gpu orelse shouldUseGpu());
    if (ctx == null) {
        std.log.err("Failed to initialize whisper context", .{});
        return error.WhisperInitFailed;
    }
    std.debug.assert(ctx != null);

    const resolved_vad = try resolveVadModelPath(allocator, config.model_path, config.vad_model_path);
    errdefer if (resolved_vad) |p| allocator.free(p);

    const owned_model_path = try allocator.dupe(u8, config.model_path);
    errdefer allocator.free(owned_model_path);
    const owned_language = try allocator.dupe(u8, config.language);
    errdefer allocator.free(owned_language);
    const owned_prompt = if (config.initial_prompt) |p| try allocator.dupeZ(u8, p) else null;
    errdefer if (owned_prompt) |p| allocator.free(p);

    return .{
        .allocator = allocator,
        .model_path = owned_model_path,
        .language = owned_language,
        .n_threads = config.n_threads,
        .ctx = ctx,
        .vad_enabled = config.vad_enabled and resolved_vad != null,
        .vad_model_path = resolved_vad,
        .vad_threshold = config.vad_threshold,
        .vad_min_speech_ms = config.vad_min_speech_ms,
        .vad_min_silence_ms = config.vad_min_silence_ms,
        .vad_speech_pad_ms = config.vad_speech_pad_ms,
        .initial_prompt = owned_prompt,
    };
}

pub fn deinit(self: *WhisperCppAdapter) void {
    if (self.ctx) |ctx| {
        bridge.whispy_whisper_free(ctx);
    }
    self.allocator.free(self.model_path);
    self.allocator.free(self.language);
    if (self.vad_model_path) |p| {
        self.allocator.free(p);
    }
    if (self.initial_prompt) |p| {
        self.allocator.free(p);
    }
}

/// Override the VAD parameters used by subsequent transcribe calls. Used
/// by the App to push device-specific tunings (e.g. lower threshold for
/// Bluetooth mics whose codec compression smears speech onsets). Same
/// concurrency contract as `setInitialPrompt` — caller must not be
/// transcribing.
pub fn setVadParams(
    self: *WhisperCppAdapter,
    enabled: bool,
    threshold: f32,
    min_speech_ms: i32,
    min_silence_ms: i32,
    speech_pad_ms: i32,
) void {
    std.debug.assert(threshold >= 0.0 and threshold <= 1.0);
    std.debug.assert(min_speech_ms >= 0);
    std.debug.assert(min_silence_ms >= 0);
    std.debug.assert(speech_pad_ms >= 0);
    self.vad_enabled = enabled;
    self.vad_threshold = threshold;
    self.vad_min_speech_ms = min_speech_ms;
    self.vad_min_silence_ms = min_silence_ms;
    self.vad_speech_pad_ms = speech_pad_ms;
}

/// Replace the decoder bias prompt. Pass `null` (or empty) to clear. Caller
/// must NOT hold a transcribe call concurrently — the adapter is single-
/// threaded; App.zig drives all calls from the live-transcription thread or
/// the synchronous transcribe path.
pub fn setInitialPrompt(self: *WhisperCppAdapter, prompt: ?[]const u8) !void {
    if (self.initial_prompt) |old| {
        self.allocator.free(old);
        self.initial_prompt = null;
    }
    const new_prompt = prompt orelse return;
    if (new_prompt.len == 0) return;
    self.initial_prompt = try self.allocator.dupeZ(u8, new_prompt);
}

/// Transcribe audio samples (16kHz, mono, f32)
pub fn transcribe(self: *WhisperCppAdapter, samples: []const f32) ![]u8 {
    return self.transcribeWithLanguage(samples, self.language);
}

/// Transcribe with language override
pub fn transcribeWithLanguage(self: *WhisperCppAdapter, samples: []const f32, language: []const u8) ![]u8 {
    return self.transcribeInternal(samples, language, false);
}

/// Transcribe optimized for live/streaming: single segment, no cross-segment context.
pub fn transcribeLive(self: *WhisperCppAdapter, samples: []const f32, language: []const u8) ![]u8 {
    return self.transcribeInternal(samples, language, true);
}

/// What the decoder should do, as opposed to what the caller wants reported.
/// Only options that change decoding belong here; anything derived from a
/// finished context is free and always collected.
pub const DecodeOptions = struct {
    language: []const u8,
    /// Single segment, no cross-segment context. For live/streaming chunks.
    live: bool = false,
    /// Let the decoder emit timestamp tokens. This is the one reporting-shaped
    /// option that is really a decoding option: it costs decode time and moves
    /// the segment boundaries, so the transcript text itself differs from a run
    /// without it.
    timestamps: bool = false,
};

/// Transcribe and return the full evidence the decoder produced, not just text.
/// Caller owns the result and must `deinit` it. The result borrows nothing from
/// this adapter, so the next transcribe call cannot invalidate it.
pub fn transcribeDetailed(
    self: *WhisperCppAdapter,
    samples: []const f32,
    options: DecodeOptions,
) !Recognition {
    return self.transcribeDetailedWithOverrides(samples, options, self.initial_prompt, self.cancel_flag);
}

/// Variant allowing callers (such as `libwhisper`) to pass per-handle prompt
/// and cancellation pointers without mutating shared adapter fields.
pub fn transcribeDetailedWithOverrides(
    self: *const WhisperCppAdapter,
    samples: []const f32,
    options: DecodeOptions,
    initial_prompt: ?[:0]const u8,
    cancel_flag: ?*const bool,
) !Recognition {
    const ctx = try self.runWhisperWithOverrides(samples, options, initial_prompt, cancel_flag);
    return collect(self.allocator, ctx, options.timestamps);
}

/// Independent per-stream decoder state (`whisper_state*`) sharing an immutable
/// `whisper_context*` (1x model weight RAM across N concurrent streams).
///
/// The parent `WhisperCppAdapter` must outlive every `SharedSession` created
/// from it, and must not have its configuration mutated while sessions run.
/// Distinct `SharedSession` instances may transcribe concurrently on different
/// threads; a single `SharedSession` is not re-entrant (except `cancel_flag`).
/// Each `SharedSession` owns its own independent `initial_prompt` (clearing it
/// via `setInitialPrompt(null)` disables prompting rather than reading the
/// parent's prompt, eliminating cross-handle data races).
pub const SharedSession = struct {
    allocator: std.mem.Allocator,
    parent: *const WhisperCppAdapter,
    state: *bridge.State,
    n_threads: u32,
    initial_prompt: ?[:0]u8 = null,
    cancel_flag: ?*const bool = null,

    pub fn deinit(self: *SharedSession) void {
        bridge.whispy_whisper_state_free(self.state);
        if (self.initial_prompt) |p| self.allocator.free(p);
    }

    pub fn setInitialPrompt(self: *SharedSession, prompt: ?[]const u8) !void {
        if (self.initial_prompt) |old| {
            self.allocator.free(old);
            self.initial_prompt = null;
        }
        const new_prompt = prompt orelse return;
        if (new_prompt.len == 0) return;
        self.initial_prompt = try self.allocator.dupeZ(u8, new_prompt);
    }

    pub fn transcribeDetailed(
        self: *SharedSession,
        samples: []const f32,
        options: DecodeOptions,
    ) !Recognition {
        const ctx = self.parent.ctx orelse return error.NoContext;
        if (samples.len == 0) return error.NoAudioData;

        var lang_buf: [8:0]u8 = [_:0]u8{0} ** 8;
        const lang_len = @min(options.language.len, lang_buf.len - 1);
        @memcpy(lang_buf[0..lang_len], options.language[0..lang_len]);

        const effective_vad = self.parent.vad_enabled and self.parent.vad_model_path != null;
        const result = bridge.whispy_whisper_transcribe_with_state(
            ctx,
            self.state,
            samples.ptr,
            @intCast(samples.len),
            lang_buf[0..].ptr,
            @intCast(self.n_threads),
            options.live,
            options.timestamps,
            effective_vad,
            if (self.parent.vad_model_path) |vad_path| vad_path.ptr else null,
            self.parent.vad_threshold,
            self.parent.vad_min_speech_ms,
            self.parent.vad_min_silence_ms,
            self.parent.vad_speech_pad_ms,
            if (self.initial_prompt) |p| p.ptr else null,
            self.cancel_flag,
        );
        if (result != 0) {
            std.log.err("whisper_full_with_state failed: {}", .{result});
            return error.TranscriptionFailed;
        }
        return collectFromState(self.allocator, ctx, self.state, options.timestamps);
    }

    pub fn transcribe(self: *SharedSession, samples: []const f32) ![]u8 {
        var rec = try self.transcribeDetailed(samples, .{ .language = self.parent.language });
        defer rec.deinit();
        return try self.allocator.dupe(u8, rec.text);
    }
};

/// Allocate an independent `whisper_state*` bound to this adapter's immutable
/// model weights (`whisper_context*`). Copies `self.initial_prompt` (if set)
/// into the session's own allocation so subsequent prompt changes are strictly
/// per-session. Safe to call concurrently from multiple threads once `init()`
/// has returned and `self` is no longer mutated.
pub fn createSharedSession(
    self: *const WhisperCppAdapter,
    gpa: std.mem.Allocator,
    n_threads_override: ?u32,
) !SharedSession {
    return self.createSharedSessionWithPrompt(
        gpa,
        n_threads_override,
        if (self.initial_prompt) |p| std.mem.sliceTo(p, 0) else null,
    );
}

pub fn createSharedSessionWithPrompt(
    self: *const WhisperCppAdapter,
    gpa: std.mem.Allocator,
    n_threads_override: ?u32,
    initial_prompt: ?[]const u8,
) !SharedSession {
    const ctx = self.ctx orelse return error.NoContext;
    const owned_prompt: ?[:0]u8 = if (initial_prompt) |p|
        if (p.len > 0) try gpa.dupeZ(u8, p) else null
    else
        null;
    errdefer if (owned_prompt) |p| gpa.free(p);

    const state = bridge.whispy_whisper_state_init(ctx) orelse return error.OutOfMemory;
    return .{
        .allocator = gpa,
        .parent = self,
        .state = state,
        .n_threads = n_threads_override orelse self.n_threads,
        .initial_prompt = owned_prompt,
    };
}

fn collectFromState(
    gpa: std.mem.Allocator,
    ctx: *bridge.Context,
    state: *bridge.State,
    timestamps: bool,
) !Recognition {
    const raw_segment_count = bridge.whispy_whisper_state_segment_count(state);
    const segment_count: usize = if (raw_segment_count > 0) @intCast(raw_segment_count) else 0;
    const special_floor = bridge.whispy_whisper_special_token_floor(ctx);

    var builder: Recognition.Builder = .init(gpa);
    defer builder.deinit();
    try builder.reserveSegments(segment_count);

    for (0..segment_count) |index| {
        const segment_index: i32 = @intCast(index);

        if (bridge.whispy_whisper_state_segment_text(state, segment_index)) |text_ptr| {
            try builder.appendText(std.mem.span(text_ptr));
        }

        const raw_token_count = bridge.whispy_whisper_state_segment_token_count(state, segment_index);
        const token_count: usize = if (raw_token_count > 0) @intCast(raw_token_count) else 0;
        for (0..token_count) |token_index| {
            var token: bridge.TokenData = undefined;
            bridge.whispy_whisper_state_segment_token(state, segment_index, @intCast(token_index), &token);
            if (token.identifier >= special_floor) continue;
            builder.addToken(token.probability, token.log_probability);
        }

        try builder.finishSegment(.{
            .start_ms = if (timestamps)
                Recognition.centisecondsToMilliseconds(
                    bridge.whispy_whisper_state_segment_start_cs(state, segment_index),
                )
            else
                null,
            .end_ms = if (timestamps)
                Recognition.centisecondsToMilliseconds(
                    bridge.whispy_whisper_state_segment_end_cs(state, segment_index),
                )
            else
                null,
            .no_speech_probability = Recognition.validProbability(
                bridge.whispy_whisper_state_segment_no_speech_probability(state, segment_index),
            ),
        });
    }

    const language = if (bridge.whispy_whisper_state_detected_language(state)) |ptr|
        std.mem.span(ptr)
    else
        "";

    return builder.toOwned(language);
}

/// Walk a finished whisper context into an owned, context-independent result.
///
/// Two whisper.cpp details drive the shape of this loop. Token text is *not*
/// what segment text is made of — `whisper_full_get_token_text` returns special
/// markers verbatim while segment text has them stripped — so text comes from
/// the segment and tokens contribute only probabilities. And there is no public
/// per-segment average log probability, so it has to be derived from the tokens,
/// which is why the walk happens unconditionally rather than on request.
fn collect(gpa: std.mem.Allocator, ctx: *bridge.Context, timestamps: bool) !Recognition {
    const raw_segment_count = bridge.whispy_whisper_segment_count(ctx);
    const segment_count: usize = if (raw_segment_count > 0) @intCast(raw_segment_count) else 0;
    const special_floor = bridge.whispy_whisper_special_token_floor(ctx);

    var builder: Recognition.Builder = .init(gpa);
    defer builder.deinit();
    try builder.reserveSegments(segment_count);

    for (0..segment_count) |index| {
        const segment_index: i32 = @intCast(index);

        if (bridge.whispy_whisper_segment_text(ctx, segment_index)) |text_ptr| {
            try builder.appendText(std.mem.span(text_ptr));
        }

        const raw_token_count = bridge.whispy_whisper_segment_token_count(ctx, segment_index);
        const token_count: usize = if (raw_token_count > 0) @intCast(raw_token_count) else 0;
        for (0..token_count) |token_index| {
            var token: bridge.TokenData = undefined;
            bridge.whispy_whisper_segment_token(ctx, segment_index, @intCast(token_index), &token);
            if (token.identifier >= special_floor) continue;
            builder.addToken(token.probability, token.log_probability);
        }

        try builder.finishSegment(.{
            .start_ms = if (timestamps)
                Recognition.centisecondsToMilliseconds(
                    bridge.whispy_whisper_segment_start_cs(ctx, segment_index),
                )
            else
                null,
            .end_ms = if (timestamps)
                Recognition.centisecondsToMilliseconds(
                    bridge.whispy_whisper_segment_end_cs(ctx, segment_index),
                )
            else
                null,
            .no_speech_probability = Recognition.validProbability(
                bridge.whispy_whisper_segment_no_speech_probability(ctx, segment_index),
            ),
        });
    }

    const language = if (bridge.whispy_whisper_detected_language(ctx)) |ptr|
        std.mem.span(ptr)
    else
        "";

    return builder.toOwned(language);
}

/// Marshal the adapter's configuration and run `whisper_full`. Shared by the
/// text-only and detailed paths so the parameter translation exists once.
fn runWhisper(
    self: *const WhisperCppAdapter,
    samples: []const f32,
    options: DecodeOptions,
) !*bridge.Context {
    return self.runWhisperWithOverrides(samples, options, self.initial_prompt, self.cancel_flag);
}

fn runWhisperWithOverrides(
    self: *const WhisperCppAdapter,
    samples: []const f32,
    options: DecodeOptions,
    initial_prompt: ?[:0]const u8,
    cancel_flag: ?*const bool,
) !*bridge.Context {
    const ctx = self.ctx orelse return error.NoContext;

    if (samples.len == 0) {
        return error.NoAudioData;
    }

    const effective_vad = self.vad_enabled and self.vad_model_path != null;
    std.log.info("Transcribing {d} samples, live={}, timestamps={}, vad_enabled={}, vad_threshold={d:.3}, min_speech_ms={d}, min_silence_ms={d}, speech_pad_ms={d}", .{
        samples.len,
        options.live,
        options.timestamps,
        effective_vad,
        self.vad_threshold,
        self.vad_min_speech_ms,
        self.vad_min_silence_ms,
        self.vad_speech_pad_ms,
    });

    var lang_buf: [8:0]u8 = [_:0]u8{0} ** 8;
    const lang_len = @min(options.language.len, lang_buf.len - 1);
    @memcpy(lang_buf[0..lang_len], options.language[0..lang_len]);

    const result = bridge.whispy_whisper_transcribe(
        ctx,
        samples.ptr,
        @intCast(samples.len),
        lang_buf[0..].ptr,
        @intCast(self.n_threads),
        options.live,
        options.timestamps,
        effective_vad,
        if (self.vad_model_path) |vad_path| vad_path.ptr else null,
        self.vad_threshold,
        self.vad_min_speech_ms,
        self.vad_min_silence_ms,
        self.vad_speech_pad_ms,
        if (initial_prompt) |p| p.ptr else null,
        cancel_flag,
    );
    if (result != 0) {
        std.log.err("whisper_full failed: {}", .{result});
        return error.TranscriptionFailed;
    }
    return ctx;
}

fn transcribeInternal(self: *WhisperCppAdapter, samples: []const f32, language: []const u8, live: bool) ![]u8 {
    const ctx = try self.runWhisper(samples, .{ .language = language, .live = live });

    const n_segments = bridge.whispy_whisper_segment_count(ctx);
    if (n_segments == 0) {
        return try self.allocator.dupe(u8, "");
    }

    var output: std.ArrayListUnmanaged(u8) = .empty;
    errdefer output.deinit(self.allocator);

    for (0..@as(usize, @intCast(n_segments))) |i| {
        const segment_text = bridge.whispy_whisper_segment_text(ctx, @intCast(i));
        if (segment_text) |text_ptr| {
            const text_slice = std.mem.span(text_ptr);
            try output.appendSlice(self.allocator, text_slice[0..text_slice.len]);
        }
    }

    return try output.toOwnedSlice(self.allocator);
}

/// Get detected language after transcription
pub fn getDetectedLanguage(self: *WhisperCppAdapter) []const u8 {
    return self.language;
}

/// Check if model supports a language
pub fn supportsLanguage(language: []const u8) bool {
    for (getSupportedLanguages()) |lang| {
        if (std.mem.eql(u8, lang, language)) {
            return true;
        }
    }
    return false;
}

/// Get list of supported languages
pub fn getSupportedLanguages() []const []const u8 {
    return &.{
        "en", "zh", "de", "es",  "ru", "ko", "fr", "ja", "pt", "tr",
        "pl", "ca", "nl", "ar",  "sv", "it", "id", "hi", "fi", "vi",
        "he", "uk", "el", "ms",  "cs", "ro", "da", "hu", "ta", "no",
        "th", "ur", "hr", "bg",  "lt", "la", "mi", "ml", "cy", "sk",
        "te", "fa", "lv", "bn",  "sr", "az", "sl", "kn", "et", "mk",
        "br", "eu", "is", "hy",  "ne", "mn", "bs", "kk", "sq", "sw",
        "gl", "mr", "pa", "si",  "km", "sn", "yo", "so", "af", "oc",
        "ka", "be", "tg", "sd",  "gu", "am", "yi", "lo", "uz", "fo",
        "ht", "ps", "tk", "nn",  "mt", "sa", "lb", "my", "bo", "tl",
        "mg", "as", "tt", "haw", "ln", "ha", "ba", "jw", "su",
    };
}

pub const ModelInfo = struct {
    name: []const u8,
    size_mb: u32,
};

pub fn getModelInfo(self: *WhisperCppAdapter) ModelInfo {
    _ = self;
    return .{ .name = "whisper", .size_mb = 0 };
}

test "supported languages" {
    const langs = getSupportedLanguages();
    try std.testing.expect(langs.len > 50);
    try std.testing.expectEqualStrings("en", langs[0]);
}

test "language support check" {
    try std.testing.expect(supportsLanguage("en"));
    try std.testing.expect(!supportsLanguage("xyz"));
}

test "WhisperCppAdapter defaults to Silero VAD 0.15 / 300ms and auto-discovers companion model" {
    const cfg: Config = .{ .model_path = "/nonexistent/ggml-small.bin" };
    try std.testing.expect(cfg.vad_enabled);
    try std.testing.expectApproxEqAbs(@as(f32, 0.15), cfg.vad_threshold, 1e-6);
    try std.testing.expectEqual(@as(i32, 300), cfg.vad_min_silence_ms);
    try std.testing.expectEqual(@as(i32, 300), cfg.vad_speech_pad_ms);

    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const rel_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(rel_dir);
    const model_path = try std.fmt.allocPrint(allocator, "{s}/ggml-small.bin", .{rel_dir});
    defer allocator.free(model_path);

    // Absent VAD file resolves to null.
    const absent = try resolveVadModelPath(allocator, model_path, null);
    try std.testing.expect(absent == null);

    // Companion silero-v6.2.0.bin is auto-discovered alongside model_path.
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "silero-v6.2.0.bin", .data = "vad" });
    const found = (try resolveVadModelPath(allocator, model_path, null)) orelse return error.TestUnexpectedResult;
    defer allocator.free(found);
    try std.testing.expect(std.mem.endsWith(u8, found, "/silero-v6.2.0.bin"));
}
