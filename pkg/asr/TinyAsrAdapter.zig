//! TinyASR (INT4 Zipformer / Zapformer + Silero VAD + EOU) backend for `pkg/asr`.
//!
//! Thread-safety & concurrency model:
//!   * `TinyAsrAdapter` holds one immutable `tinyasr_models*` instance after
//!     `init()` configures parallelism (Apple GCD `dispatch_apply_f` on Darwin).
//!   * Any number of threads may call `transcribeDetailedShared()` or
//!     `openSession()` concurrently on the same `*const TinyAsrAdapter` with
//!     zero weight duplication (1x model RAM across N streams).
//!   * Individual `StreamingSession` objects are not thread-safe across calls;
//!     each stream owns its own `tinyasr_session*` and mutable event state.

const std = @import("std");
const asr_options = @import("asr_options");
const bridge = @import("tinyasr_bridge.zig");
const WhisperCppAdapter = @import("WhisperCppAdapter.zig");
pub const Recognition = @import("Recognition.zig");

const TinyAsrAdapter = @This();

pub const DecodeOptions = WhisperCppAdapter.DecodeOptions;

pub const default_vad_filename: [:0]const u8 = "silero_vad.onnx";
pub const default_para_filename: [:0]const u8 = "tinypar.tpar";

pub const Config = struct {
    /// Path to uncompressed `.tzf` model file (e.g. `en-ru-uk.tzf`).
    model_path: []const u8,
    /// Optional path to `silero_vad.onnx` (v5 or v6). When null or pointing to
    /// a non-ONNX file (e.g. Whisper's `.bin` VAD), auto-discovers
    /// `silero_vad.onnx` alongside `model_path`.
    vad_model_path: ?[]const u8 = null,
    /// Optional path to `tinypar.tpar`. When null, auto-discovers
    /// `tinypar.tpar` alongside `model_path` if present.
    para_model_path: ?[]const u8 = null,
    /// Single language code recognized by this model (e.g. `"en"`).
    language: []const u8 = "en",
    /// Max parallel threads per decode step (0 = Apple performance cores / auto,
    /// 1 = single-threaded per stream for maximum multi-stream throughput).
    n_threads: u32 = 0,
    /// Beam width for full-context passes (0 = TinyASR default 4, 1 = greedy).
    beam: u32 = 0,
    /// Low-CPU streaming mode for constrained mobile devices.
    low_cpu: bool = false,
    /// Optional hotword / context biasing text passed to TinyASR's BPE
    /// shallow-fusion context graph.
    initial_prompt: ?[]const u8 = null,
    /// Optional Silero VAD speech-onset threshold override (default 0.15 for
    /// built-in quiet/whisper speech sensitivity; <= 0 uses model default 0.50).
    vad_on: f32 = 0.15,
    /// Optional Silero VAD speech-offset threshold override (default 0.10;
    /// <= 0 derives from `vad_on`).
    vad_off: f32 = 0.10,
};

pub const SessionOptions = struct {
    language: ?[]const u8 = null,
    beam: u32 = 0,
    low_cpu: bool = false,
    /// Optional BPE shallow-fusion context biasing sources.
    context_title: ?[]const u8 = null,
    context_description: ?[]const u8 = null,
    context_caption: ?[]const u8 = null,
    /// Optional explicit hotword phrases (e.g. from `DictionaryStore`). Takes
    /// priority over raw-text `context_title` when non-empty.
    context_phrases: ?[]const []const u8 = null,
    context_score: f32 = 0.0,
    /// Optional per-session Silero VAD threshold overrides (0 = inherit adapter).
    vad_on: f32 = 0.0,
    vad_off: f32 = 0.0,
};

pub const TimedWord = struct {
    text: []u8,
    start_ms: i64,
    end_ms: i64,
    join: bool,
};

pub const EouEvent = struct {
    at_ms: i64,
    probability: f32,
    turn_ended: bool,
};

pub const StreamUpdate = struct {
    /// Finalized committed text so far (never rewrites except on `tinypar`
    /// paragraph `replace` at `finish()`).
    committed_text: []const u8,
    /// Full-context re-decoded unstable hypothesis after committed text.
    open_text: []const u8,
    /// Lowest-latency greedy streaming tail after `open_text`.
    tail_text: []const u8,
    /// Most recent end-of-turn signal emitted in this call (or session).
    latest_eou: ?EouEvent,
    had_commit: bool,
    had_replace: bool,
    had_partial: bool,
    had_eou: bool,
};

allocator: std.mem.Allocator,
model_path: []u8,
vad_model_path: []u8,
para_model_path: ?[]u8,
language: []u8,
n_threads: u32,
beam: u32,
low_cpu: bool,
initial_prompt: ?[:0]u8 = null,
/// Owned exact hotword phrases for `tinyasr_*_set_context_phrases`.
context_phrases: std.ArrayListUnmanaged([:0]u8) = .empty,
context_score: f32 = 0.0,
vad_on: f32 = 0.0,
vad_off: f32 = 0.0,
models: ?*bridge.Models = null,

pub fn isCompiledIn() bool {
    return asr_options.enable_tinyasr;
}

pub fn init(allocator: std.mem.Allocator, config: Config) !TinyAsrAdapter {
    if (!asr_options.enable_tinyasr) return error.UnsupportedRuntime;

    std.debug.assert(config.model_path.len > 0);
    std.debug.assert(config.language.len > 0);

    const model_path_z = try allocator.dupeZ(u8, config.model_path);
    defer allocator.free(model_path_z);

    if (!pathAccessible(model_path_z)) {
        std.log.err("TinyASR model file not found: {s}", .{model_path_z});
        return error.ModelNotFound;
    }

    const vad_path_z = try resolveCompanionPath(
        allocator,
        config.model_path,
        config.vad_model_path,
        ".onnx",
        default_vad_filename,
    ) orelse {
        std.log.err("TinyASR requires silero_vad.onnx alongside {s}", .{config.model_path});
        return error.ModelNotFound;
    };
    errdefer allocator.free(vad_path_z);

    const para_path_z = try resolveCompanionPath(
        allocator,
        config.model_path,
        config.para_model_path,
        ".tpar",
        default_para_filename,
    );
    errdefer if (para_path_z) |p| allocator.free(p);

    var err_buf: [512]u8 = [_]u8{0} ** 512;
    const models = bridge.whispy_tinyasr_load_file(
        model_path_z.ptr,
        vad_path_z.ptr,
        &err_buf,
        err_buf.len,
    ) orelse {
        const msg = std.mem.sliceTo(&err_buf, 0);
        std.log.err("TinyASR load failed: {s}", .{msg});
        return error.TinyAsrInitFailed;
    };
    errdefer bridge.whispy_tinyasr_free(models);

    if (para_path_z) |p| {
        err_buf[0] = 0;
        if (bridge.whispy_tinyasr_set_para_file(models, p.ptr, &err_buf, err_buf.len) == 0) {
            const msg = std.mem.sliceTo(&err_buf, 0);
            std.log.warn("TinyASR optional tinypar load skipped ({s}): {s}", .{ p, msg });
        }
    }

    const configured_threads = bridge.whispy_tinyasr_configure_parallelism(models, config.n_threads);

    const owned_model_path = try allocator.dupe(u8, config.model_path);
    errdefer allocator.free(owned_model_path);
    const owned_vad_path = try allocator.dupe(u8, vad_path_z);
    errdefer allocator.free(owned_vad_path);
    const owned_para_path = if (para_path_z) |p| try allocator.dupe(u8, p) else null;
    errdefer if (owned_para_path) |p| allocator.free(p);
    const owned_language = try allocator.dupe(u8, normalizeLanguage(config.language));
    errdefer allocator.free(owned_language);
    const owned_prompt = if (config.initial_prompt) |p|
        if (p.len > 0) try allocator.dupeZ(u8, p) else null
    else
        null;
    errdefer if (owned_prompt) |p| allocator.free(p);

    allocator.free(vad_path_z);
    if (para_path_z) |p| allocator.free(p);

    const init_vad = normalizeVadThresholds(config.vad_on, config.vad_off);

    return .{
        .allocator = allocator,
        .model_path = owned_model_path,
        .vad_model_path = owned_vad_path,
        .para_model_path = owned_para_path,
        .language = owned_language,
        .n_threads = configured_threads,
        .beam = config.beam,
        .low_cpu = config.low_cpu,
        .initial_prompt = owned_prompt,
        .vad_on = init_vad.on,
        .vad_off = init_vad.off,
        .models = models,
    };
}

pub fn deinit(self: *TinyAsrAdapter) void {
    if (asr_options.enable_tinyasr) {
        if (self.models) |m| {
            bridge.whispy_tinyasr_free(m);
            self.models = null;
        }
    }
    self.allocator.free(self.model_path);
    self.allocator.free(self.vad_model_path);
    if (self.para_model_path) |p| self.allocator.free(p);
    self.allocator.free(self.language);
    if (self.initial_prompt) |p| self.allocator.free(p);
    self.clearContextPhrases();
    self.context_phrases.deinit(self.allocator);
}

fn clearContextPhrases(self: *TinyAsrAdapter) void {
    for (self.context_phrases.items) |p| {
        self.allocator.free(p);
    }
    self.context_phrases.clearRetainingCapacity();
}

/// Replace the explicit hotword phrase list fed into TinyASR's exact
/// `tinyasr_*_set_context_phrases` shallow-fusion biasing API. Passing an
/// empty slice clears phrase biasing. `score <= 0` uses TinyASR's default (1.3).
pub fn setContextPhrases(self: *TinyAsrAdapter, phrases: []const []const u8, score: f32) !void {
    self.clearContextPhrases();
    self.context_score = if (std.math.isFinite(score) and score > 0.0) score else 0.0;
    for (phrases) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) continue;
        try self.context_phrases.ensureUnusedCapacity(self.allocator, 1);
        const duped = try self.allocator.dupeZ(u8, trimmed);
        self.context_phrases.appendAssumeCapacity(duped);
    }
}

pub fn setInitialPrompt(self: *TinyAsrAdapter, prompt: ?[]const u8) !void {
    if (self.initial_prompt) |old| {
        self.allocator.free(old);
        self.initial_prompt = null;
    }
    const new_prompt = prompt orelse return;
    if (new_prompt.len == 0) return;
    self.initial_prompt = try self.allocator.dupeZ(u8, new_prompt);
}

pub const VadThresholds = struct {
    on: f32,
    off: f32,
};

/// Derive a Silero VAD offset threshold (`vad_off <= vad_on`) from an onset
/// threshold, matching TinyASR's canonical 0.50/0.35 (0.70x) for normal speech
/// and 0.15/0.10 (2/3x) for whispered/Bluetooth speech.
pub fn deriveVadOff(vad_on: f32) f32 {
    if (!std.math.isFinite(vad_on) or vad_on <= 0.0) return 0.0;
    const on = std.math.clamp(vad_on, 0.01, 0.99);
    const ratio: f32 = if (on <= 0.20) (2.0 / 3.0) else 0.70;
    return std.math.clamp(on * ratio, 0.005, on);
}

pub fn normalizeVadThresholds(vad_on: f32, vad_off: f32) VadThresholds {
    if (!std.math.isFinite(vad_on) or vad_on <= 0.0) {
        return .{ .on = 0.0, .off = 0.0 };
    }
    const on = std.math.clamp(vad_on, 0.01, 0.99);
    const off = if (!std.math.isFinite(vad_off) or vad_off <= 0.0)
        deriveVadOff(on)
    else
        std.math.clamp(vad_off, 0.005, on);
    return .{ .on = on, .off = off };
}

/// Explicitly configure TinyASR's Silero VAD hysteresis thresholds (`<= 0`
/// restores the model's built-in defaults). Same concurrency contract as
/// `setInitialPrompt` — caller must not be transcribing concurrently.
pub fn setVadThresholds(self: *TinyAsrAdapter, vad_on: f32, vad_off: f32) void {
    const t = normalizeVadThresholds(vad_on, vad_off);
    self.vad_on = t.on;
    self.vad_off = t.off;
}

/// Apply runtime VAD tuning (interface parity with `WhisperCppAdapter`).
/// TinyASR always runs its companion `silero_vad.onnx`, so `threshold` is
/// honored even when `enabled` is false (e.g. when the host did not configure
/// Whisper's separate `.bin` VAD path).
pub fn setVadParams(
    self: *TinyAsrAdapter,
    enabled: bool,
    threshold: f32,
    min_speech_ms: i32,
    min_silence_ms: i32,
    speech_pad_ms: i32,
) void {
    _ = .{ enabled, min_speech_ms, min_silence_ms, speech_pad_ms };
    std.debug.assert(threshold >= 0.0 and threshold <= 1.0);
    self.setVadThresholds(threshold, 0.0);
}

pub fn chunkMs(self: *const TinyAsrAdapter) u32 {
    if (!asr_options.enable_tinyasr) return 0;
    const m = self.models orelse return 0;
    return bridge.whispy_tinyasr_chunk_ms(m);
}

pub fn libraryVersion() u32 {
    if (!asr_options.enable_tinyasr) return 0;
    return bridge.whispy_tinyasr_version();
}

pub fn transcribe(self: *TinyAsrAdapter, samples: []const f32) ![]u8 {
    return self.transcribeWithLanguage(samples, self.language);
}

pub fn transcribeWithLanguage(self: *TinyAsrAdapter, samples: []const f32, language: []const u8) ![]u8 {
    var rec = try self.transcribeDetailed(samples, .{ .language = language });
    defer rec.deinit();
    return try self.allocator.dupe(u8, rec.text);
}

pub fn transcribeLive(self: *TinyAsrAdapter, samples: []const f32, language: []const u8) ![]u8 {
    var rec = try self.transcribeDetailed(samples, .{ .language = language, .live = true });
    defer rec.deinit();
    return try self.allocator.dupe(u8, rec.text);
}

pub fn transcribeDetailed(
    self: *TinyAsrAdapter,
    samples: []const f32,
    options: DecodeOptions,
) !Recognition {
    return self.transcribeDetailedShared(self.allocator, samples, options);
}

/// Thread-safe shared-weight batch/utterance transcription. Multiple threads
/// may invoke this concurrently on the same `*const TinyAsrAdapter` with zero
/// weight duplication and no mutex around inference.
pub fn transcribeDetailedShared(
    self: *const TinyAsrAdapter,
    gpa: std.mem.Allocator,
    samples: []const f32,
    options: DecodeOptions,
) !Recognition {
    if (!asr_options.enable_tinyasr) return error.UnsupportedRuntime;
    const m = self.models orelse return error.NoContext;
    if (samples.len == 0) return error.NoAudioData;

    const lang = normalizeLanguage(if (options.language.len > 0) options.language else self.language);
    const lang_z = try gpa.dupeZ(u8, lang);
    defer gpa.free(lang_z);

    // Live chunks can use greedy beam=1 for minimal latency; full passes use
    // configured beam (0 -> TinyASR default beam=4).
    const beam: u32 = if (options.live) 1 else self.beam;

    var err_buf: [512]u8 = [_]u8{0} ** 512;
    const file = bridge.whispy_tinyasr_file_new(m, lang_z.ptr, beam, &err_buf, err_buf.len) orelse {
        const msg = std.mem.sliceTo(&err_buf, 0);
        std.log.err("tinyasr_file_new failed (lang={s}): {s}", .{ lang, msg });
        return error.TranscriptionFailed;
    };
    defer bridge.whispy_tinyasr_file_free(file);

    if (self.context_phrases.items.len > 0) {
        const ptrs = try gpa.alloc(?[*:0]const u8, self.context_phrases.items.len);
        defer gpa.free(ptrs);
        for (self.context_phrases.items, 0..) |p, idx| {
            ptrs[idx] = p.ptr;
        }
        bridge.whispy_tinyasr_file_set_context_phrases(file, ptrs.ptr, ptrs.len, self.context_score);
    } else if (self.initial_prompt) |prompt_z| {
        bridge.whispy_tinyasr_file_set_context(file, prompt_z.ptr, null, null, 0.0);
    }
    if (self.vad_on > 0.0) {
        bridge.whispy_tinyasr_file_set_vad(file, self.vad_on, self.vad_off);
    }

    bridge.whispy_tinyasr_file_push(file, samples.ptr, samples.len);
    bridge.whispy_tinyasr_file_finish(file);

    var builder: Recognition.Builder = .init(gpa);
    defer builder.deinit();

    var has_any_word = false;
    while (bridge.whispy_tinyasr_file_next(file)) |json_ptr| {
        const json_slice = std.mem.span(json_ptr);
        try appendWordArrayJsonToBuilder(gpa, &builder, json_slice, &has_any_word);
    }

    const resolved_lang = if (bridge.whispy_tinyasr_file_lang(file)) |ptr|
        std.mem.span(ptr)
    else
        lang;

    return builder.toOwned(resolved_lang);
}

/// Open an independent streaming session sharing this adapter's immutable
/// model weights (`tinyasr_models*`). Safe to call concurrently from multiple
/// threads; each returned `StreamingSession` is owned by its caller.
pub fn openSession(
    self: *const TinyAsrAdapter,
    gpa: std.mem.Allocator,
    options: SessionOptions,
) !StreamingSession {
    if (!asr_options.enable_tinyasr) return error.UnsupportedRuntime;
    const m = self.models orelse return error.NoContext;

    const raw_lang = options.language orelse self.language;
    const lang = normalizeLanguage(raw_lang);
    const lang_z = try gpa.dupeZ(u8, lang);
    defer gpa.free(lang_z);

    const beam: u32 = if (options.beam > 0) options.beam else self.beam;
    const low_cpu: c_int = if (options.low_cpu or self.low_cpu) 1 else 0;

    var err_buf: [512]u8 = [_]u8{0} ** 512;
    const handle = bridge.whispy_tinyasr_session_new(
        m,
        lang_z.ptr,
        beam,
        low_cpu,
        &err_buf,
        err_buf.len,
    ) orelse {
        const msg = std.mem.sliceTo(&err_buf, 0);
        std.log.err("tinyasr_session_new failed (lang={s}): {s}", .{ lang, msg });
        return error.TranscriptionFailed;
    };
    var raw_handle: ?*bridge.Session = handle;
    errdefer if (raw_handle) |h| bridge.whispy_tinyasr_session_free(h);

    const resolved_lang = if (bridge.whispy_tinyasr_session_lang(handle)) |ptr|
        std.mem.span(ptr)
    else
        lang;

    const owned_lang = try gpa.dupe(u8, resolved_lang);
    raw_handle = null;
    var session: StreamingSession = .{
        .allocator = gpa,
        .handle = handle,
        .language = owned_lang,
    };
    errdefer session.deinit();

    const eff_score = if (options.context_score > 0.0) options.context_score else self.context_score;
    if (options.context_phrases) |explicit_phrases| {
        if (explicit_phrases.len > 0) {
            try session.setContextPhrases(explicit_phrases, eff_score);
        }
    } else if (self.context_phrases.items.len > 0) {
        try session.setContextPhrasesZ(self.context_phrases.items, eff_score);
    } else {
        const title = options.context_title orelse if (self.initial_prompt) |p| std.mem.sliceTo(p, 0) else null;
        if (title != null or options.context_description != null or options.context_caption != null) {
            try session.setContext(
                title,
                options.context_description,
                options.context_caption,
                eff_score,
            );
        }
    }

    const eff_vad = if (options.vad_on > 0.0)
        normalizeVadThresholds(options.vad_on, options.vad_off)
    else
        VadThresholds{ .on = self.vad_on, .off = self.vad_off };
    if (eff_vad.on > 0.0) {
        session.setVadThresholds(eff_vad.on, eff_vad.off);
    }

    return session;
}

/// Stateful per-stream TinyASR session supporting incremental 16 kHz PCM
/// pushes, low-latency live partials (`open` + `tail`), committed sentences,
/// end-of-turn (`eou`) events, and BPE shallow-fusion context biasing.
pub const StreamingSession = struct {
    allocator: std.mem.Allocator,
    handle: ?*bridge.Session = null,
    language: []u8,
    committed_words: std.ArrayListUnmanaged(TimedWord) = .empty,
    committed_text: std.ArrayListUnmanaged(u8) = .empty,
    open_text: std.ArrayListUnmanaged(u8) = .empty,
    tail_text: std.ArrayListUnmanaged(u8) = .empty,
    latest_eou: ?EouEvent = null,

    pub fn deinit(self: *StreamingSession) void {
        if (asr_options.enable_tinyasr) {
            if (self.handle) |h| {
                bridge.whispy_tinyasr_session_free(h);
                self.handle = null;
            }
        }
        self.clearCommittedWords();
        self.committed_words.deinit(self.allocator);
        self.committed_text.deinit(self.allocator);
        self.open_text.deinit(self.allocator);
        self.tail_text.deinit(self.allocator);
        self.allocator.free(self.language);
    }

    pub fn setContext(
        self: *StreamingSession,
        title: ?[]const u8,
        description: ?[]const u8,
        caption: ?[]const u8,
        score: f32,
    ) !void {
        if (!asr_options.enable_tinyasr) return error.UnsupportedRuntime;
        const h = self.handle orelse return error.NoContext;
        const t_z = if (title) |t| try self.allocator.dupeZ(u8, t) else null;
        defer if (t_z) |z| self.allocator.free(z);
        const d_z = if (description) |d| try self.allocator.dupeZ(u8, d) else null;
        defer if (d_z) |z| self.allocator.free(z);
        const c_z = if (caption) |cap| try self.allocator.dupeZ(u8, cap) else null;
        defer if (c_z) |z| self.allocator.free(z);

        bridge.whispy_tinyasr_session_set_context(
            h,
            if (t_z) |z| z.ptr else null,
            if (d_z) |z| z.ptr else null,
            if (c_z) |z| z.ptr else null,
            score,
        );
    }

    pub fn setContextPhrases(
        self: *StreamingSession,
        phrases: []const []const u8,
        score: f32,
    ) !void {
        if (!asr_options.enable_tinyasr) return error.UnsupportedRuntime;
        const h = self.handle orelse return error.NoContext;
        if (phrases.len == 0) {
            bridge.whispy_tinyasr_session_set_context_phrases(h, null, 0, score);
            return;
        }
        var owned: std.ArrayListUnmanaged([:0]u8) = .empty;
        defer {
            for (owned.items) |p| self.allocator.free(p);
            owned.deinit(self.allocator);
        }
        for (phrases) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) continue;
            try owned.ensureUnusedCapacity(self.allocator, 1);
            owned.appendAssumeCapacity(try self.allocator.dupeZ(u8, trimmed));
        }
        try self.setContextPhrasesZ(owned.items, score);
    }

    fn setContextPhrasesZ(
        self: *StreamingSession,
        phrases_z: []const [:0]u8,
        score: f32,
    ) !void {
        if (!asr_options.enable_tinyasr) return error.UnsupportedRuntime;
        const h = self.handle orelse return error.NoContext;
        if (phrases_z.len == 0) {
            bridge.whispy_tinyasr_session_set_context_phrases(h, null, 0, score);
            return;
        }
        const ptrs = try self.allocator.alloc(?[*:0]const u8, phrases_z.len);
        defer self.allocator.free(ptrs);
        for (phrases_z, 0..) |p, idx| {
            ptrs[idx] = p.ptr;
        }
        bridge.whispy_tinyasr_session_set_context_phrases(h, ptrs.ptr, ptrs.len, score);
    }

    pub fn setVadThresholds(self: *StreamingSession, vad_on: f32, vad_off: f32) void {
        if (!asr_options.enable_tinyasr) return;
        const h = self.handle orelse return;
        const t = normalizeVadThresholds(vad_on, vad_off);
        bridge.whispy_tinyasr_session_set_vad(h, t.on, t.off);
    }

    pub fn pushPcm(self: *StreamingSession, samples: []const f32) !StreamUpdate {
        if (!asr_options.enable_tinyasr) return error.UnsupportedRuntime;
        const h = self.handle orelse return error.NoContext;
        if (samples.len == 0) return self.snapshot(false, false, false, false);
        const json_ptr = bridge.whispy_tinyasr_session_push(h, samples.ptr, samples.len) orelse
            return self.snapshot(false, false, false, false);
        return try self.applyEventsJson(std.mem.span(json_ptr));
    }

    pub fn finish(self: *StreamingSession) !StreamUpdate {
        if (!asr_options.enable_tinyasr) return error.UnsupportedRuntime;
        const h = self.handle orelse return error.NoContext;
        const json_ptr = bridge.whispy_tinyasr_session_finish(h) orelse
            return self.snapshot(false, false, false, false);
        return try self.applyEventsJson(std.mem.span(json_ptr));
    }

    /// Parse a TinyASR event JSON array (`commit`, `replace`, `partial`, `eou`)
    /// and update this session's state. Exposed for unit testing as well.
    pub fn applyEventsJson(self: *StreamingSession, json_bytes: []const u8) !StreamUpdate {
        var had_commit = false;
        var had_replace = false;
        var had_partial = false;
        var had_eou = false;

        const trimmed = std.mem.trim(u8, json_bytes, " \t\r\n");
        if (trimmed.len == 0) return self.snapshot(false, false, false, false);

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, trimmed, .{});
        defer parsed.deinit();

        if (parsed.value != .array) return error.InvalidTinyAsrJson;

        for (parsed.value.array.items) |ev_val| {
            if (ev_val != .object) continue;
            const obj = ev_val.object;
            const type_val = obj.get("type") orelse continue;
            if (type_val != .string) continue;
            const ev_type = type_val.string;

            if (std.mem.eql(u8, ev_type, "commit")) {
                if (obj.get("words")) |ws| {
                    if (ws == .array) {
                        try self.appendCommittedWords(ws.array.items);
                        had_commit = true;
                    }
                }
            } else if (std.mem.eql(u8, ev_type, "replace")) {
                if (obj.get("words")) |ws| {
                    if (ws == .array) {
                        self.clearCommittedWords();
                        self.committed_text.clearRetainingCapacity();
                        try self.appendCommittedWords(ws.array.items);
                        had_replace = true;
                    }
                }
            } else if (std.mem.eql(u8, ev_type, "partial")) {
                self.open_text.clearRetainingCapacity();
                self.tail_text.clearRetainingCapacity();
                if (obj.get("open")) |open_val| {
                    if (open_val == .array) {
                        try appendWordsToBuffer(self.allocator, &self.open_text, open_val.array.items);
                    }
                }
                if (obj.get("tail")) |tail_val| {
                    if (tail_val == .array) {
                        try appendWordsToBuffer(self.allocator, &self.tail_text, tail_val.array.items);
                    }
                }
                had_partial = true;
            } else if (std.mem.eql(u8, ev_type, "eou")) {
                const at_s = jsonNumber(obj.get("at")) orelse 0.0;
                const prob = jsonNumber(obj.get("p")) orelse 0.0;
                self.latest_eou = .{
                    .at_ms = secondsToMs(at_s),
                    .probability = @floatCast(prob),
                    .turn_ended = prob > 0.5,
                };
                had_eou = true;
            }
        }

        return self.snapshot(had_commit, had_replace, had_partial, had_eou);
    }

    pub fn toRecognition(self: *const StreamingSession, gpa: std.mem.Allocator) !Recognition {
        var builder: Recognition.Builder = .init(gpa);
        defer builder.deinit();
        try builder.reserveSegments(self.committed_words.items.len);

        var has_any = false;
        for (self.committed_words.items) |w| {
            if (needsLeadingSpace(has_any, builder.text.items, w.text, w.join)) {
                try builder.appendText(" ");
            }
            try builder.appendText(w.text);
            has_any = true;
            try builder.finishSegment(.{
                .start_ms = w.start_ms,
                .end_ms = w.end_ms,
                .no_speech_probability = null,
            });
        }
        return builder.toOwned(self.language);
    }

    fn snapshot(
        self: *const StreamingSession,
        had_commit: bool,
        had_replace: bool,
        had_partial: bool,
        had_eou: bool,
    ) StreamUpdate {
        return .{
            .committed_text = self.committed_text.items,
            .open_text = self.open_text.items,
            .tail_text = self.tail_text.items,
            .latest_eou = self.latest_eou,
            .had_commit = had_commit,
            .had_replace = had_replace,
            .had_partial = had_partial,
            .had_eou = had_eou,
        };
    }

    fn clearCommittedWords(self: *StreamingSession) void {
        for (self.committed_words.items) |w| {
            self.allocator.free(w.text);
        }
        self.committed_words.clearRetainingCapacity();
    }

    fn appendCommittedWords(self: *StreamingSession, items: []const std.json.Value) !void {
        for (items) |item| {
            const w = parseWordValue(item) orelse continue;
            const space_len: usize = if (needsLeadingSpace(self.committed_text.items.len > 0, self.committed_text.items, w.text, w.join)) 1 else 0;
            // Reserve both containers before duplicating `w.text` so appending
            // cannot fail after ownership transfers into `committed_words`.
            try self.committed_words.ensureUnusedCapacity(self.allocator, 1);
            try self.committed_text.ensureUnusedCapacity(self.allocator, space_len + w.text.len);
            const owned_text = try self.allocator.dupe(u8, w.text);
            self.committed_words.appendAssumeCapacity(.{
                .text = owned_text,
                .start_ms = w.start_ms,
                .end_ms = w.end_ms,
                .join = w.join,
            });
            if (space_len == 1) {
                self.committed_text.appendAssumeCapacity(' ');
            }
            self.committed_text.appendSliceAssumeCapacity(w.text);
        }
    }
};

const ParsedWord = struct {
    text: []const u8,
    start_ms: i64,
    end_ms: i64,
    join: bool,
};

fn parseWordValue(val: std.json.Value) ?ParsedWord {
    if (val != .object) return null;
    const obj = val.object;
    const text_val = obj.get("text") orelse return null;
    if (text_val != .string) return null;
    const start_s = jsonNumber(obj.get("start")) orelse 0.0;
    const end_s = jsonNumber(obj.get("end")) orelse start_s;
    const join = if (obj.get("join")) |jv| (jv == .bool and jv.bool) else false;
    return .{
        .text = text_val.string,
        .start_ms = secondsToMs(start_s),
        .end_ms = secondsToMs(end_s),
        .join = join,
    };
}

fn appendWordArrayJsonToBuilder(
    gpa: std.mem.Allocator,
    builder: *Recognition.Builder,
    json_slice: []const u8,
    has_any_word: *bool,
) !void {
    const trimmed = std.mem.trim(u8, json_slice, " \t\r\n");
    if (trimmed.len == 0) return;

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return error.InvalidTinyAsrJson;

    for (parsed.value.array.items) |item| {
        const w = parseWordValue(item) orelse continue;
        if (needsLeadingSpace(has_any_word.*, builder.text.items, w.text, w.join)) {
            try builder.appendText(" ");
        }
        try builder.appendText(w.text);
        has_any_word.* = true;
        try builder.finishSegment(.{
            .start_ms = w.start_ms,
            .end_ms = w.end_ms,
            .no_speech_probability = null,
        });
    }
}

fn appendWordsToBuffer(
    allocator: std.mem.Allocator,
    buf: *std.ArrayListUnmanaged(u8),
    items: []const std.json.Value,
) !void {
    for (items) |item| {
        const w = parseWordValue(item) orelse continue;
        if (needsLeadingSpace(buf.items.len > 0, buf.items, w.text, w.join)) {
            try buf.append(allocator, ' ');
        }
        try buf.appendSlice(allocator, w.text);
    }
}

fn needsLeadingSpace(has_prev: bool, prev_buf: []const u8, next_text: []const u8, join: bool) bool {
    if (!has_prev or join or next_text.len == 0) return false;
    if (next_text[0] == '\n') return false;
    if (prev_buf.len > 0 and prev_buf[prev_buf.len - 1] == '\n') return false;
    return true;
}

fn jsonNumber(val: ?std.json.Value) ?f64 {
    const v = val orelse return null;
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

fn secondsToMs(sec: f64) i64 {
    if (!std.math.isFinite(sec) or sec <= 0.0) return 0;
    const ms = @round(sec * 1000.0);
    // Largest f64 strictly less than 2^63 (`maxInt(i64)` rounds up to 2^63 in f64).
    const max_safe_i64_f64: f64 = 9223372036854774784.0;
    if (!std.math.isFinite(ms) or ms >= max_safe_i64_f64) return std.math.maxInt(i64);
    return @intFromFloat(ms);
}

fn normalizeLanguage(lang: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, lang, " \t\r\n");
    // TinyASR requires exactly one language code; "auto" or empty defaults to "en".
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "auto")) return "en";
    if (std.mem.indexOfAny(u8, trimmed, ",;|+ ")) |sep| {
        return if (sep > 0) trimmed[0..sep] else "en";
    }
    return trimmed;
}

fn pathAccessible(path_z: [:0]const u8) bool {
    return std.c.access(path_z.ptr, std.c.F_OK) == 0;
}

fn resolveCompanionPath(
    allocator: std.mem.Allocator,
    model_path: []const u8,
    explicit_path: ?[]const u8,
    expected_ext: []const u8,
    default_filename: []const u8,
) !?[:0]u8 {
    if (explicit_path) |p| {
        if (p.len > 0 and std.mem.endsWith(u8, p, expected_ext)) {
            const z = try allocator.dupeZ(u8, p);
            if (pathAccessible(z)) return z;
            allocator.free(z);
        }
    }
    const dir = std.fs.path.dirname(model_path) orelse ".";
    const joined = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir, default_filename }, 0);
    if (pathAccessible(joined)) return joined;
    allocator.free(joined);
    return null;
}

// =============================================================================
// Unit tests (pure-Zig JSON/streaming/EOU/language/companion resolution)
// =============================================================================

test "tinyasr event parser handles commit, partial, eou, replace, and join" {
    var session: StreamingSession = .{
        .allocator = std.testing.allocator,
        .handle = null,
        .language = try std.testing.allocator.dupe(u8, "en"),
    };
    defer session.deinit();

    const upd1 = try session.applyEventsJson(
        \\[{"type":"partial","open":[{"text":"Hello","start":0.10,"end":0.40}],"tail":[{"text":"world","start":0.42,"end":0.70}]}]
    );
    try std.testing.expect(upd1.had_partial);
    try std.testing.expect(!upd1.had_commit);
    try std.testing.expectEqualStrings("", upd1.committed_text);
    try std.testing.expectEqualStrings("Hello", upd1.open_text);
    try std.testing.expectEqualStrings("world", upd1.tail_text);

    const upd2 = try session.applyEventsJson(
        \\[{"type":"commit","words":[{"text":"Hello,","start":0.10,"end":0.40},{"text":"world.","start":0.42,"end":0.72}]},{"type":"eou","at":0.96,"p":0.912},{"type":"partial","open":[],"tail":[]}]
    );
    try std.testing.expect(upd2.had_commit);
    try std.testing.expect(upd2.had_eou);
    try std.testing.expectEqualStrings("Hello, world.", upd2.committed_text);
    try std.testing.expectEqualStrings("", upd2.open_text);
    try std.testing.expectEqualStrings("", upd2.tail_text);
    try std.testing.expect(upd2.latest_eou != null);
    try std.testing.expectEqual(@as(i64, 960), upd2.latest_eou.?.at_ms);
    try std.testing.expect(upd2.latest_eou.?.turn_ended);
    try std.testing.expectApproxEqAbs(@as(f32, 0.912), upd2.latest_eou.?.probability, 1e-4);

    // Replace event with tinypar paragraph break (join=true).
    const upd3 = try session.applyEventsJson(
        \\[{"type":"replace","words":[{"text":"Hello,","start":0.10,"end":0.40},{"text":"world.","start":0.42,"end":0.72},{"text":"\n\n","start":0.72,"end":0.72,"join":true},{"text":"Next.","start":1.20,"end":1.50}]}]
    );
    try std.testing.expect(upd3.had_replace);
    try std.testing.expectEqualStrings("Hello, world.\n\nNext.", upd3.committed_text);

    var rec = try session.toRecognition(std.testing.allocator);
    defer rec.deinit();
    try std.testing.expectEqualStrings("Hello, world.\n\nNext.", rec.text);
    try std.testing.expectEqual(@as(usize, 4), rec.segments.len);
    try std.testing.expectEqual(@as(?i64, 100), rec.segments[0].start_ms);
    try std.testing.expectEqual(@as(?i64, 400), rec.segments[0].end_ms);
    try std.testing.expectEqual(@as(?i64, 1200), rec.segments[3].start_ms);
    try std.testing.expectEqual(@as(?i64, 1500), rec.segments[3].end_ms);
    try std.testing.expect(rec.metrics.average_log_probability == null);
    try std.testing.expectEqualStrings("en", rec.language);
}

test "tinyasr file word array builder tiles text and timestamps contiguously" {
    var builder: Recognition.Builder = .init(std.testing.allocator);
    defer builder.deinit();
    var has_any = false;

    try appendWordArrayJsonToBuilder(
        std.testing.allocator,
        &builder,
        \\[{"text":"Yes,","start":0.12,"end":0.36},{"text":"please.","start":0.38,"end":0.84}]
    ,
        &has_any,
    );
    var rec = try builder.toOwned("en");
    defer rec.deinit();

    try std.testing.expectEqualStrings("Yes, please.", rec.text);
    try std.testing.expectEqual(@as(usize, 2), rec.segments.len);
    try std.testing.expectEqualStrings("Yes,", rec.segments[0].text_range.slice(rec.text));
    try std.testing.expectEqualStrings(" please.", rec.segments[1].text_range.slice(rec.text));
    try std.testing.expectEqual(@as(?i64, 120), rec.segments[0].start_ms);
    try std.testing.expectEqual(@as(?i64, 840), rec.segments[1].end_ms);
}

test "normalizeLanguage enforces single language code" {
    try std.testing.expectEqualStrings("en", normalizeLanguage("en"));
    try std.testing.expectEqualStrings("en", normalizeLanguage("auto"));
    try std.testing.expectEqualStrings("en", normalizeLanguage(""));
    try std.testing.expectEqualStrings("en", normalizeLanguage("en,ru"));
    try std.testing.expectEqualStrings("ru", normalizeLanguage("ru"));
}

test "secondsToMs clamps non-finite, negative, and overflowing values safely" {
    try std.testing.expectEqual(@as(i64, 0), secondsToMs(-1.5));
    try std.testing.expectEqual(@as(i64, 0), secondsToMs(std.math.nan(f64)));
    try std.testing.expectEqual(@as(i64, 0), secondsToMs(std.math.inf(f64)));
    try std.testing.expectEqual(@as(i64, 1235), secondsToMs(1.2346));
    try std.testing.expectEqual(std.math.maxInt(i64), secondsToMs(1e20));
    try std.testing.expectEqual(std.math.maxInt(i64), secondsToMs(1e308));

    // Also verify applyEventsJson survives extreme timestamps without panicking.
    var session: StreamingSession = .{
        .allocator = std.testing.allocator,
        .handle = null,
        .language = try std.testing.allocator.dupe(u8, "en"),
    };
    defer session.deinit();
    const upd = try session.applyEventsJson(
        \\[{"type":"commit","words":[{"text":"Hi","start":1e308,"end":1e20}]},{"type":"eou","at":1e308,"p":0.9}]
    );
    try std.testing.expect(upd.had_commit);
    try std.testing.expectEqual(std.math.maxInt(i64), upd.latest_eou.?.at_ms);
    try std.testing.expectEqual(std.math.maxInt(i64), session.committed_words.items[0].start_ms);
    try std.testing.expectEqual(std.math.maxInt(i64), session.committed_words.items[0].end_ms);
}

test "normalizeVadThresholds maps default, whisper/BT, and clamped values" {
    const cfg: Config = .{ .model_path = "en-ru-uk.tzf" };
    try std.testing.expectApproxEqAbs(@as(f32, 0.15), cfg.vad_on, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), cfg.vad_off, 1e-6);

    const def = normalizeVadThresholds(0.0, 0.0);
    try std.testing.expectEqual(@as(f32, 0.0), def.on);
    try std.testing.expectEqual(@as(f32, 0.0), def.off);

    const nan_def = normalizeVadThresholds(std.math.nan(f32), 0.1);
    try std.testing.expectEqual(@as(f32, 0.0), nan_def.on);

    const whisp = normalizeVadThresholds(0.15, 0.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.15), whisp.on, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), whisp.off, 1e-5);

    const norm = normalizeVadThresholds(0.50, 0.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.50), norm.on, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.35), norm.off, 1e-5);

    const clamped = normalizeVadThresholds(0.15, 0.80);
    try std.testing.expectApproxEqAbs(@as(f32, 0.15), clamped.on, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.15), clamped.off, 1e-6);
}

test "setContextPhrases trims, replaces, and clears exact hotword phrases" {
    var adapter: TinyAsrAdapter = .{
        .allocator = std.testing.allocator,
        .model_path = try std.testing.allocator.dupe(u8, "en-ru-uk.tzf"),
        .vad_model_path = try std.testing.allocator.dupe(u8, "silero_vad.onnx"),
        .para_model_path = null,
        .language = try std.testing.allocator.dupe(u8, "en"),
        .n_threads = 1,
        .beam = 0,
        .low_cpu = false,
        .models = null,
    };
    defer adapter.deinit();

    const terms = [_][]const u8{ " Whispy ", "   ", "TinyASR", "LlamaClient" };
    try adapter.setContextPhrases(&terms, 1.5);
    try std.testing.expectEqual(@as(usize, 3), adapter.context_phrases.items.len);
    try std.testing.expectEqualStrings("Whispy", adapter.context_phrases.items[0]);
    try std.testing.expectEqualStrings("TinyASR", adapter.context_phrases.items[1]);
    try std.testing.expectEqualStrings("LlamaClient", adapter.context_phrases.items[2]);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), adapter.context_score, 1e-6);

    try adapter.setContextPhrases(&.{}, 0.0);
    try std.testing.expectEqual(@as(usize, 0), adapter.context_phrases.items.len);
    try std.testing.expectEqual(@as(f32, 0.0), adapter.context_score);
}
