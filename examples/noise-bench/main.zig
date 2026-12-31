//! Environmental Noise Mixing & Stress Benchmark Suite for Whispy.
//!
//! Evaluates the exact current Whispy front-end pipeline
//! (`audio.prepareForAsr` + Silero VAD + `Sensibility`) across:
//!   - 6 deterministic procedural ambient noise environments:
//!     cafe, train, bus, car, airport, random_impulsive
//!   - Optional real ambient WAV files (`--noise-dir <dir>`) via circular tiling
//!   - Exact active-speech SNR levels: Clean, +15 dB, +10 dB, +5 dB, 0 dB
//!   - 12 real AirPods snippets (`~/.whispy/snippets/*.wav`: 6 normal, 6 whispered)
//!     + `./recording.raw`
//!   - 4s pure-noise negative tests (zero speech) for hallucination leak rate
//!   - 4 ASR engine configurations:
//!       1. Whisper (`ggml-large-v3-turbo.bin`) + Silero VAD ON (0.15 / 300ms)
//!       2. Whisper (`ggml-large-v3-turbo.bin`) + Silero VAD OFF
//!       3. TinyASR (`en-ru-uk.tzf`) + VAD 0.15/0.10
//!       4. TinyASR (`en-ru-uk.tzf`) + VAD default (0.50/0.35)
//!
//! Run via:
//!   zig build bench-noise -Doptimize=ReleaseFast -- [options]

const std = @import("std");
const asr = @import("asr");
const audio = @import("audio");
const core = @import("whispy_core");
const Sensibility = core.Sensibility;
const noise = @import("noise.zig");

pub const std_options: std.Options = .{
    .log_level = .warn,
};

const sample_rate: u32 = noise.sample_rate;
const pure_noise_samples: usize = sample_rate * 4; // 4.0 seconds
const snr_levels = [_]f32{ 15.0, 10.0, 5.0, 0.0 };

const EngineConfigId = enum(usize) {
    whisper_vad_on = 0,
    whisper_vad_off = 1,
    tinyasr_vad_low = 2,
    tinyasr_vad_default = 3,

    const all = [_]EngineConfigId{
        .whisper_vad_on,
        .whisper_vad_off,
        .tinyasr_vad_low,
        .tinyasr_vad_default,
    };

    fn label(self: EngineConfigId) []const u8 {
        return switch (self) {
            .whisper_vad_on => "Whisper+VAD(0.15/300)",
            .whisper_vad_off => "Whisper(VAD OFF)",
            .tinyasr_vad_low => "TinyASR(0.15/0.10)",
            .tinyasr_vad_default => "TinyASR(default VAD)",
        };
    }

    fn shortLabel(self: EngineConfigId) []const u8 {
        return switch (self) {
            .whisper_vad_on => "Wh+VAD",
            .whisper_vad_off => "Wh-OFF",
            .tinyasr_vad_low => "TA-015",
            .tinyasr_vad_default => "TA-def",
        };
    }

    fn isWhisper(self: EngineConfigId) bool {
        return self == .whisper_vad_on or self == .whisper_vad_off;
    }

    fn sensibilityEngine(self: EngineConfigId) Sensibility.EngineKind {
        return if (self.isWhisper()) .whisper else .transducer;
    }
};

const EngineFilter = enum { all, whisper, tinyasr };

const Options = struct {
    models_dir: ?[]const u8 = null,
    snippets_dir: ?[]const u8 = null,
    whisper_model: ?[]const u8 = null,
    tinyasr_model: ?[]const u8 = null,
    vad_model: ?[]const u8 = null,
    recording_raw: ?[]const u8 = null,
    noise_dir: ?[]const u8 = null,
    env_filter: ?[]const u8 = null,
    engine_filter: EngineFilter = .all,
    synthetic_only: bool = false,
    real_only: bool = false,
    whisper_cpu: bool = false,
    verbose: bool = false,
    // Front-end A/B ablation flags (defaults match production `audio.prepareForAsr`)
    enable_denoise: ?bool = null,
    legacy_norm: bool = false,
    legacy_trim: bool = false,
    denoise_floor: ?f32 = null,
    denoise_wet: ?f32 = null,
    denoise_over: ?f32 = null,
    power_wiener: bool = false,
};

const SnippetMeta = struct {
    id: []const u8,
    label: []const u8,
    whisper: bool,
    audio_file: []const u8,
    duration_seconds: f64,
};

const SpeechClip = struct {
    id: []u8,
    label: []u8,
    is_whispered: bool,
    is_recording_raw: bool,
    samples: []f32,
    active: noise.ActiveSpeechInfo,

    fn deinit(self: *SpeechClip, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.label);
        allocator.free(self.samples);
    }
};

const NoiseSource = struct {
    name: []u8,
    is_real: bool,
    synthetic_kind: ?noise.EnvKind,
    real_samples: ?[]f32,

    fn deinit(self: *NoiseSource, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.real_samples) |s| allocator.free(s);
    }

    fn buildSegment(self: *const NoiseSource, allocator: std.mem.Allocator, len: usize, seed: u64) ![]f32 {
        if (self.real_samples) |src| {
            return noise.tileNoise(allocator, src, len, seed);
        }
        return noise.generateEnv(allocator, self.synthetic_kind.?, len, seed);
    }
};

const PrepDiagnostics = struct {
    gain: f32,
    noise_floor: f32,
    threshold: f32,
    kept_ratio: f64,
    active_overlap_ratio: f64,
    trim_empty: bool,
    trim_short: bool,
    over_trimmed: bool,
    untrimmed: bool,
    bounds: audio.TrimBounds,
};

const PrepAgg = struct {
    count: usize = 0,
    gain_sum: f64 = 0,
    nf_sum: f64 = 0,
    thresh_sum: f64 = 0,
    kept_sum: f64 = 0,
    overlap_sum: f64 = 0,
    trim_empty: usize = 0,
    trim_short: usize = 0,
    over_trimmed: usize = 0,
    untrimmed: usize = 0,

    fn record(self: *PrepAgg, d: PrepDiagnostics) void {
        self.count += 1;
        self.gain_sum += d.gain;
        self.nf_sum += d.noise_floor;
        self.thresh_sum += d.threshold;
        self.kept_sum += d.kept_ratio;
        self.overlap_sum += d.active_overlap_ratio;
        if (d.trim_empty) self.trim_empty += 1;
        if (d.trim_short) self.trim_short += 1;
        if (d.over_trimmed) self.over_trimmed += 1;
        if (d.untrimmed) self.untrimmed += 1;
    }
};

const ConditionStats = struct {
    norm_edits: usize = 0,
    norm_words: usize = 0,
    whisp_edits: usize = 0,
    whisp_words: usize = 0,
    raw_edits: usize = 0,
    raw_words: usize = 0,
    snippet_clips: usize = 0,
    asr_empty: usize = 0,
    sens_dropped: usize = 0,
    over_trimmed: usize = 0,
    trim_empty: usize = 0,
    latencies_ms: std.ArrayListUnmanaged(f64) = .empty,

    fn deinit(self: *ConditionStats, allocator: std.mem.Allocator) void {
        self.latencies_ms.deinit(allocator);
    }

    fn mergeFrom(self: *ConditionStats, allocator: std.mem.Allocator, other: *const ConditionStats) !void {
        self.norm_edits += other.norm_edits;
        self.norm_words += other.norm_words;
        self.whisp_edits += other.whisp_edits;
        self.whisp_words += other.whisp_words;
        self.raw_edits += other.raw_edits;
        self.raw_words += other.raw_words;
        self.snippet_clips += other.snippet_clips;
        self.asr_empty += other.asr_empty;
        self.sens_dropped += other.sens_dropped;
        self.over_trimmed += other.over_trimmed;
        self.trim_empty += other.trim_empty;
        try self.latencies_ms.appendSlice(allocator, other.latencies_ms.items);
    }

    fn allWerPct(self: *const ConditionStats) f64 {
        const w = self.norm_words + self.whisp_words;
        if (w == 0) return 0.0;
        return 100.0 * @as(f64, @floatFromInt(self.norm_edits + self.whisp_edits)) / @as(f64, @floatFromInt(w));
    }

    fn normWerPct(self: *const ConditionStats) f64 {
        if (self.norm_words == 0) return 0.0;
        return 100.0 * @as(f64, @floatFromInt(self.norm_edits)) / @as(f64, @floatFromInt(self.norm_words));
    }

    fn whispWerPct(self: *const ConditionStats) f64 {
        if (self.whisp_words == 0) return 0.0;
        return 100.0 * @as(f64, @floatFromInt(self.whisp_edits)) / @as(f64, @floatFromInt(self.whisp_words));
    }

    fn rawWerPct(self: *const ConditionStats) ?f64 {
        if (self.raw_words == 0) return null;
        return 100.0 * @as(f64, @floatFromInt(self.raw_edits)) / @as(f64, @floatFromInt(self.raw_words));
    }

    fn dropRatePct(self: *const ConditionStats) f64 {
        if (self.snippet_clips == 0) return 0.0;
        return 100.0 * @as(f64, @floatFromInt(self.asr_empty + self.sens_dropped)) / @as(f64, @floatFromInt(self.snippet_clips));
    }

    fn meanMs(self: *const ConditionStats) f64 {
        if (self.latencies_ms.items.len == 0) return 0.0;
        var s: f64 = 0.0;
        for (self.latencies_ms.items) |v| s += v;
        return s / @as(f64, @floatFromInt(self.latencies_ms.items.len));
    }

    fn p95Ms(self: *const ConditionStats, allocator: std.mem.Allocator) !f64 {
        return percentile(allocator, self.latencies_ms.items, 0.95);
    }
};

const FailureSample = struct {
    engine: EngineConfigId,
    env_name: []u8,
    snr_db: f32,
    clip_id: []u8,
    is_whispered: bool,
    ref_text: []u8,
    raw_text: []u8,
    final_text: []u8,
    wer: f64,
    kept_pct: f64,
    overlap_pct: f64,
    gain: f32,
    nf: f32,
    asr_empty: bool,
    sens_dropped: bool,
    avg_logp: ?f32,
    min_prob: ?f32,

    fn deinit(self: *FailureSample, allocator: std.mem.Allocator) void {
        allocator.free(self.env_name);
        allocator.free(self.clip_id);
        allocator.free(self.ref_text);
        allocator.free(self.raw_text);
        allocator.free(self.final_text);
    }
};

const PureNoiseEntry = struct {
    engine: EngineConfigId,
    raw_text: []u8,
    leaked: bool,
    caught_by_sens: bool,
    ms: f64,
    avg_logp: ?f32,
    min_prob: ?f32,

    fn deinit(self: *PureNoiseEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.raw_text);
    }
};

fn nowNs(io: std.Io) i128 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

fn msSince(io: std.Io, start_ns: i128) f64 {
    return @as(f64, @floatFromInt(nowNs(io) - start_ns)) / 1_000_000.0;
}

fn getenv(name: [:0]const u8) ?[:0]const u8 {
    const c_getenv: *const fn ([*:0]const u8) callconv(.c) ?[*:0]const u8 =
        @extern(*const fn ([*:0]const u8) callconv(.c) ?[*:0]const u8, .{ .name = "getenv" });
    const ptr = c_getenv(name.ptr) orelse return null;
    return std.mem.span(ptr);
}

fn fileExists(io: std.Io, path: []const u8) bool {
    const res = if (std.fs.path.isAbsolute(path))
        std.Io.Dir.accessAbsolute(io, path, .{})
    else
        std.Io.Dir.cwd().access(io, path, .{});
    res catch return false;
    return true;
}

fn readAllBytes(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const file = if (std.fs.path.isAbsolute(path))
        try std.Io.Dir.openFileAbsolute(io, path, .{})
    else
        try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    const st = try file.stat(io);
    const size: usize = @intCast(st.size);
    const buf = try allocator.alloc(u8, size);
    errdefer allocator.free(buf);
    var io_buf: [8192]u8 = undefined;
    var reader = file.readerStreaming(io, &io_buf);
    try reader.interface.readSliceAll(buf);
    return buf;
}

fn normalizeWords(allocator: std.mem.Allocator, text: []const u8) ![][]u8 {
    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (out.items) |w| allocator.free(w);
        out.deinit(allocator);
    }
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(allocator);
    for (text) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '\'') {
            try buf.append(allocator, std.ascii.toLower(ch));
        } else if (buf.items.len > 0) {
            try out.append(allocator, try buf.toOwnedSlice(allocator));
        }
    }
    if (buf.items.len > 0) {
        try out.append(allocator, try buf.toOwnedSlice(allocator));
    }
    return out.toOwnedSlice(allocator);
}

fn wordErrors(allocator: std.mem.Allocator, ref_text: []const u8, hyp_text: []const u8) !struct { edits: usize, ref_words: usize } {
    const ref = try normalizeWords(allocator, ref_text);
    defer {
        for (ref) |w| allocator.free(w);
        allocator.free(ref);
    }
    const hyp = try normalizeWords(allocator, hyp_text);
    defer {
        for (hyp) |w| allocator.free(w);
        allocator.free(hyp);
    }
    const m = ref.len;
    const n = hyp.len;
    if (m == 0) return .{ .edits = n, .ref_words = 0 };

    const cols = n + 1;
    var prev = try allocator.alloc(usize, cols);
    defer allocator.free(prev);
    var curr = try allocator.alloc(usize, cols);
    defer allocator.free(curr);

    for (0..cols) |j| prev[j] = j;
    for (ref, 0..) |rw, i| {
        curr[0] = i + 1;
        for (hyp, 0..) |hw, j| {
            const cost: usize = if (std.mem.eql(u8, rw, hw)) 0 else 1;
            curr[j + 1] = @min(@min(prev[j + 1] + 1, curr[j] + 1), prev[j] + cost);
        }
        std.mem.swap([]usize, &prev, &curr);
    }
    return .{ .edits = prev[n], .ref_words = m };
}

fn percentile(allocator: std.mem.Allocator, values: []const f64, p: f64) !f64 {
    if (values.len == 0) return 0.0;
    const copy = try allocator.dupe(f64, values);
    defer allocator.free(copy);
    std.mem.sort(f64, copy, {}, std.sort.asc(f64));
    const idx_f = @ceil(p * @as(f64, @floatFromInt(copy.len))) - 1.0;
    const idx: usize = @intFromFloat(std.math.clamp(idx_f, 0.0, @as(f64, @floatFromInt(copy.len - 1))));
    return copy[idx];
}

fn truncate(s: []const u8, max_len: usize) []const u8 {
    if (s.len <= max_len) return s;
    return s[0..max_len];
}

fn snrLabel(snr_db: f32) []const u8 {
    if (snr_db >= 14.5) return "+15dB";
    if (snr_db >= 9.5) return "+10dB";
    if (snr_db >= 4.5) return "+5dB";
    return "0dB";
}

/// Run the exact current Whispy front-end pipeline (`App.prepareSegment` /
/// `audio.prepareForAsr`) and diagnose trimming behavior against the clean
/// active speech span.
fn runFrontEnd(buf: []f32, active: noise.ActiveSpeechInfo, prep_opts: audio.PrepareOptions) struct { seg: []const f32, diag: PrepDiagnostics } {
    const prepared = audio.prepareForAsr(buf, prep_opts);
    const trim_empty = prepared.samples.len == 0;
    const trim_short = prepared.samples.len < 1600; // < 100 ms
    const kept_ratio = if (buf.len > 0)
        @as(f64, @floatFromInt(prepared.samples.len)) / @as(f64, @floatFromInt(buf.len))
    else
        0.0;

    // Overlap between prepared.bounds and true clean active speech span
    const active_len = if (active.active_end > active.active_start) active.active_end - active.active_start else 0;
    const ov_start = @max(prepared.bounds.start, active.active_start);
    const ov_end = @min(prepared.bounds.end, active.active_end);
    const ov_len = if (ov_end > ov_start) ov_end - ov_start else 0;
    const overlap_ratio = if (active_len > 0)
        @as(f64, @floatFromInt(ov_len)) / @as(f64, @floatFromInt(active_len))
    else
        1.0;

    // Over-trimmed: trimSilenceBounds discarded >25% of the true clean active speech
    // (or trimmed out >100 ms from onset/offset), or returned empty.
    const over_trimmed = trim_empty or overlap_ratio < 0.75;
    const untrimmed = !trim_empty and kept_ratio >= 0.98;

    // Exact App.prepareSegment fallback: if trimmed is empty, fall back to full normalized buffer.
    const seg: []const f32 = if (prepared.samples.len > 0) prepared.samples else buf;
    return .{
        .seg = seg,
        .diag = .{
            .gain = prepared.gain,
            .noise_floor = prepared.noise_floor,
            .threshold = prepared.threshold,
            .kept_ratio = kept_ratio,
            .active_overlap_ratio = overlap_ratio,
            .trim_empty = trim_empty,
            .trim_short = trim_short,
            .over_trimmed = over_trimmed,
            .untrimmed = untrimmed,
            .bounds = prepared.bounds,
        },
    };
}

const DecodeOutcome = struct {
    raw_text: []u8,
    final_text: []u8,
    asr_empty: bool,
    sens_dropped: bool,
    ms: f64,
    avg_logp: ?f32,
    min_prob: ?f32,

    fn deinit(self: *DecodeOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.raw_text);
        allocator.free(self.final_text);
    }
};

const Engines = struct {
    whisper: ?*asr.WhisperCppAdapter = null,
    whisper_has_vad: bool = false,
    tinyasr: ?*asr.TinyAsrAdapter = null,

    fn isAvailable(self: *const Engines, cfg: EngineConfigId) bool {
        return switch (cfg) {
            .whisper_vad_on => self.whisper != null and self.whisper_has_vad,
            .whisper_vad_off => self.whisper != null,
            .tinyasr_vad_low, .tinyasr_vad_default => self.tinyasr != null,
        };
    }

    fn decode(
        self: *Engines,
        allocator: std.mem.Allocator,
        io: std.Io,
        cfg: EngineConfigId,
        samples: []const f32,
    ) !DecodeOutcome {
        switch (cfg) {
            .whisper_vad_on, .whisper_vad_off => {
                const w = self.whisper.?;
                if (cfg == .whisper_vad_on) {
                    w.setVadParams(true, 0.15, 100, 300, 300);
                } else {
                    w.setVadParams(false, 0.15, 100, 300, 300);
                }
                const t0 = nowNs(io);
                var rec = try w.transcribeDetailed(samples, .{ .language = "en" });
                defer rec.deinit();
                const ms = msSince(io, t0);

                const raw_trimmed = std.mem.trim(u8, rec.text, " \t\r\n");
                const asr_empty = raw_trimmed.len == 0;
                const dropped = !asr_empty and Sensibility.shouldDropForEngine(raw_trimmed, .{
                    .average_log_probability = rec.metrics.average_log_probability,
                    .minimum_token_probability = rec.metrics.minimum_token_probability,
                }, .whisper);
                const final_slice: []const u8 = if (asr_empty or dropped) "" else raw_trimmed;
                return .{
                    .raw_text = try allocator.dupe(u8, raw_trimmed),
                    .final_text = try allocator.dupe(u8, final_slice),
                    .asr_empty = asr_empty,
                    .sens_dropped = dropped,
                    .ms = ms,
                    .avg_logp = rec.metrics.average_log_probability,
                    .min_prob = rec.metrics.minimum_token_probability,
                };
            },
            .tinyasr_vad_low, .tinyasr_vad_default => {
                const ta = self.tinyasr.?;
                if (cfg == .tinyasr_vad_low) {
                    ta.setVadThresholds(0.15, 0.10);
                } else {
                    ta.setVadThresholds(0.0, 0.0);
                }
                const t0 = nowNs(io);
                var rec = try ta.transcribeDetailed(samples, .{ .language = "en", .timestamps = true });
                defer rec.deinit();
                const ms = msSince(io, t0);

                const raw_trimmed = std.mem.trim(u8, rec.text, " \t\r\n");
                const asr_empty = raw_trimmed.len == 0;
                const dropped = !asr_empty and Sensibility.shouldDropForEngine(raw_trimmed, null, .transducer);
                const final_slice: []const u8 = if (asr_empty or dropped) "" else raw_trimmed;
                return .{
                    .raw_text = try allocator.dupe(u8, raw_trimmed),
                    .final_text = try allocator.dupe(u8, final_slice),
                    .asr_empty = asr_empty,
                    .sens_dropped = dropped,
                    .ms = ms,
                    .avg_logp = null,
                    .min_prob = null,
                };
            },
        }
    }
};

fn loadSpeechCorpus(
    allocator: std.mem.Allocator,
    io: std.Io,
    snippets_dir: []const u8,
    recording_raw_opt: ?[]const u8,
) !std.ArrayListUnmanaged(SpeechClip) {
    var clips: std.ArrayListUnmanaged(SpeechClip) = .empty;
    errdefer {
        for (clips.items) |*c| c.deinit(allocator);
        clips.deinit(allocator);
    }

    // 1. Load all ~/.whispy/snippets/*.json + *.wav sorted deterministically
    var dir = try std.Io.Dir.openDirAbsolute(io, snippets_dir, .{ .iterate = true });
    defer dir.close(io);

    var json_names: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (json_names.items) |n| allocator.free(n);
        json_names.deinit(allocator);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".json")) {
            try json_names.append(allocator, try allocator.dupe(u8, entry.name));
        }
    }
    std.mem.sort([]u8, json_names.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    for (json_names.items) |json_name| {
        const json_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ snippets_dir, json_name });
        defer allocator.free(json_path);
        const json_bytes = try readAllBytes(allocator, io, json_path);
        defer allocator.free(json_bytes);

        const parsed = try std.json.parseFromSlice(SnippetMeta, allocator, json_bytes, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const meta = parsed.value;

        const wav_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ snippets_dir, meta.audio_file });
        defer allocator.free(wav_path);
        const wav_bytes = try readAllBytes(allocator, io, wav_path);
        defer allocator.free(wav_bytes);
        const decoded = try audio.wav.decode(allocator, wav_bytes, sample_rate);
        // Transfer ownership of decoded.samples directly into SpeechClip
        const active = noise.measureActiveSpeech(decoded.samples);

        try clips.append(allocator, .{
            .id = try allocator.dupe(u8, meta.id),
            .label = try allocator.dupe(u8, meta.label),
            .is_whispered = meta.whisper,
            .is_recording_raw = false,
            .samples = decoded.samples,
            .active = active,
        });
    }

    // 2. Load ./recording.raw if present
    const raw_candidates = [_]?[]const u8{
        recording_raw_opt,
        "recording.raw",
        "../../recording.raw",
    };
    for (raw_candidates) |cand_opt| {
        const cand = cand_opt orelse continue;
        if (!fileExists(io, cand)) continue;
        const raw_bytes = try readAllBytes(allocator, io, cand);
        defer allocator.free(raw_bytes);
        const n_samples = raw_bytes.len / @sizeOf(f32);
        const samples = try allocator.alloc(f32, n_samples);
        @memcpy(std.mem.sliceAsBytes(samples), raw_bytes[0 .. n_samples * @sizeOf(f32)]);
        const active = noise.measureActiveSpeech(samples);

        try clips.append(allocator, .{
            .id = try allocator.dupe(u8, "recording.raw"),
            .label = try allocator.dupe(u8, ""), // Populated from clean Whisper decode
            .is_whispered = false,
            .is_recording_raw = true,
            .samples = samples,
            .active = active,
        });
        break;
    }

    return clips;
}

fn loadNoiseSources(
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: Options,
) !std.ArrayListUnmanaged(NoiseSource) {
    var sources: std.ArrayListUnmanaged(NoiseSource) = .empty;
    errdefer {
        for (sources.items) |*s| s.deinit(allocator);
        sources.deinit(allocator);
    }

    if (!opts.real_only) {
        for (noise.all_envs) |env| {
            if (opts.env_filter) |f| {
                if (!std.mem.eql(u8, env.name(), f)) continue;
            }
            try sources.append(allocator, .{
                .name = try allocator.dupe(u8, env.name()),
                .is_real = false,
                .synthetic_kind = env,
                .real_samples = null,
            });
        }
    }

    if (!opts.synthetic_only) {
        if (opts.noise_dir) |ndir| {
            var opened_opt: ?std.Io.Dir = if (std.fs.path.isAbsolute(ndir))
                std.Io.Dir.openDirAbsolute(io, ndir, .{ .iterate = true }) catch null
            else
                std.Io.Dir.cwd().openDir(io, ndir, .{ .iterate = true }) catch null;

            if (opened_opt) |*dir| {
                defer dir.close(io);
                var wav_names: std.ArrayListUnmanaged([]u8) = .empty;
                defer {
                    for (wav_names.items) |w| allocator.free(w);
                    wav_names.deinit(allocator);
                }
                var it = dir.iterate();
                while (try it.next(io)) |entry| {
                    if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".wav")) {
                        try wav_names.append(allocator, try allocator.dupe(u8, entry.name));
                    }
                }
                std.mem.sort([]u8, wav_names.items, {}, struct {
                    fn lt(_: void, a: []u8, b: []u8) bool {
                        return std.mem.order(u8, a, b) == .lt;
                    }
                }.lt);

                for (wav_names.items) |wname| {
                    const stem = wname[0 .. wname.len - 4];
                    const full_name = try std.fmt.allocPrint(allocator, "real:{s}", .{stem});
                    if (opts.env_filter) |f| {
                        if (!std.mem.eql(u8, full_name, f) and !std.mem.eql(u8, stem, f)) {
                            allocator.free(full_name);
                            continue;
                        }
                    }
                    const wav_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ ndir, wname });
                    defer allocator.free(wav_path);
                    const wav_bytes = readAllBytes(allocator, io, wav_path) catch |err| {
                        std.debug.print("  [warn] failed to read noise WAV {s}: {}\n", .{ wav_path, err });
                        allocator.free(full_name);
                        continue;
                    };
                    defer allocator.free(wav_bytes);
                    const decoded = audio.wav.decode(allocator, wav_bytes, sample_rate) catch |err| {
                        std.debug.print("  [warn] failed to decode noise WAV {s}: {}\n", .{ wav_path, err });
                        allocator.free(full_name);
                        continue;
                    };
                    if (decoded.samples.len == 0) {
                        decoded.deinit(allocator);
                        allocator.free(full_name);
                        continue;
                    }
                    try sources.append(allocator, .{
                        .name = full_name,
                        .is_real = true,
                        .synthetic_kind = null,
                        .real_samples = decoded.samples,
                    });
                }
            } else {
                std.debug.print("  [info] --noise-dir not found ({s}); skipping real ambient WAVs.\n", .{ndir});
            }
        }
    }

    return sources;
}

fn findVadModel(allocator: std.mem.Allocator, io: std.Io, override: ?[]const u8, models_dir: []const u8) !?[]u8 {
    if (override) |p| {
        if (fileExists(io, p)) return try allocator.dupe(u8, p);
        return null;
    }
    const local_candidates = [_][]const u8{
        "resources/silero-v6.2.0.bin",
        "../../resources/silero-v6.2.0.bin",
    };
    for (local_candidates) |c| {
        if (fileExists(io, c)) return try allocator.dupe(u8, c);
    }
    const m1 = try std.fmt.allocPrint(allocator, "{s}/silero-v6.2.0.bin", .{models_dir});
    if (fileExists(io, m1)) return m1;
    allocator.free(m1);

    const m2 = try std.fmt.allocPrint(allocator, "{s}/ggml-silero-v6.2.0.bin", .{models_dir});
    if (fileExists(io, m2)) return m2;
    allocator.free(m2);
    return null;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    defer gpa.free(args);

    var opts: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--models-dir") and i + 1 < args.len) {
            i += 1;
            opts.models_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--snippets-dir") and i + 1 < args.len) {
            i += 1;
            opts.snippets_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--whisper-model") and i + 1 < args.len) {
            i += 1;
            opts.whisper_model = args[i];
        } else if (std.mem.eql(u8, arg, "--tinyasr-model") and i + 1 < args.len) {
            i += 1;
            opts.tinyasr_model = args[i];
        } else if (std.mem.eql(u8, arg, "--vad-model") and i + 1 < args.len) {
            i += 1;
            opts.vad_model = args[i];
        } else if (std.mem.eql(u8, arg, "--recording-raw") and i + 1 < args.len) {
            i += 1;
            opts.recording_raw = args[i];
        } else if (std.mem.eql(u8, arg, "--noise-dir") and i + 1 < args.len) {
            i += 1;
            opts.noise_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--env") and i + 1 < args.len) {
            i += 1;
            opts.env_filter = args[i];
        } else if (std.mem.eql(u8, arg, "--engine") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "whisper")) {
                opts.engine_filter = .whisper;
            } else if (std.mem.eql(u8, args[i], "tinyasr")) {
                opts.engine_filter = .tinyasr;
            } else {
                opts.engine_filter = .all;
            }
        } else if (std.mem.eql(u8, arg, "--synthetic-only")) {
            opts.synthetic_only = true;
        } else if (std.mem.eql(u8, arg, "--real-only")) {
            opts.real_only = true;
        } else if (std.mem.eql(u8, arg, "--whisper-cpu")) {
            opts.whisper_cpu = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            opts.verbose = true;
        } else if (std.mem.eql(u8, arg, "--no-denoise")) {
            opts.enable_denoise = false;
        } else if (std.mem.eql(u8, arg, "--denoise")) {
            opts.enable_denoise = true;
        } else if (std.mem.eql(u8, arg, "--legacy-norm")) {
            opts.legacy_norm = true;
        } else if (std.mem.eql(u8, arg, "--legacy-trim")) {
            opts.legacy_trim = true;
        } else if (std.mem.eql(u8, arg, "--power-wiener")) {
            opts.power_wiener = true;
        } else if (std.mem.eql(u8, arg, "--denoise-floor") and i + 1 < args.len) {
            i += 1;
            opts.denoise_floor = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--denoise-wet") and i + 1 < args.len) {
            i += 1;
            opts.denoise_wet = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--denoise-over") and i + 1 < args.len) {
            i += 1;
            opts.denoise_over = try std.fmt.parseFloat(f32, args[i]);
        }
    }

    var prep_opts: audio.PrepareOptions = .{
        .min_threshold = 0.0005,
        .adaptive_normalize = !opts.legacy_norm,
        .adaptive_trim = !opts.legacy_trim,
    };
    if (opts.enable_denoise) |en| prep_opts.denoise = en;
    if (opts.denoise_floor) |gf| prep_opts.denoise_options.gain_floor = gf;
    if (opts.denoise_wet) |w| prep_opts.denoise_options.wet_mix = w;
    if (opts.denoise_over) |ov| prep_opts.denoise_options.over_subtraction = ov;
    if (opts.power_wiener) prep_opts.denoise_options.sqrt_wiener = false;

    const home = getenv("HOME") orelse "/tmp";
    const models_dir = if (opts.models_dir) |d|
        try gpa.dupe(u8, d)
    else
        try std.fmt.allocPrint(gpa, "{s}/.whispy/models", .{home});
    defer gpa.free(models_dir);

    const snippets_dir = if (opts.snippets_dir) |d|
        try gpa.dupe(u8, d)
    else
        try std.fmt.allocPrint(gpa, "{s}/.whispy/snippets", .{home});
    defer gpa.free(snippets_dir);

    const whisper_model = if (opts.whisper_model) |m|
        try gpa.dupe(u8, m)
    else
        try std.fmt.allocPrint(gpa, "{s}/ggml-large-v3-turbo.bin", .{models_dir});
    defer gpa.free(whisper_model);

    const tinyasr_model = if (opts.tinyasr_model) |m|
        try gpa.dupe(u8, m)
    else
        try std.fmt.allocPrint(gpa, "{s}/en-ru-uk.tzf", .{models_dir});
    defer gpa.free(tinyasr_model);

    const vad_model = try findVadModel(gpa, io, opts.vad_model, models_dir);
    defer if (vad_model) |v| gpa.free(v);

    std.debug.print("==========================================================================================\n", .{});
    std.debug.print("Whispy Environmental Noise Mixing & Stress Benchmark Suite\n", .{});
    std.debug.print("==========================================================================================\n", .{});

    // Load speech corpus
    var clips = try loadSpeechCorpus(gpa, io, snippets_dir, opts.recording_raw);
    defer {
        for (clips.items) |*c| c.deinit(gpa);
        clips.deinit(gpa);
    }

    // Load noise environments (synthetic + optional real WAVs)
    var noise_sources = try loadNoiseSources(gpa, io, opts);
    defer {
        for (noise_sources.items) |*s| s.deinit(gpa);
        noise_sources.deinit(gpa);
    }

    std.debug.print("Speech corpus: {d} clips ({s})\n", .{ clips.items.len, snippets_dir });
    std.debug.print("Noise sources ({d}): ", .{noise_sources.items.len});
    for (noise_sources.items, 0..) |ns, idx| {
        if (idx > 0) std.debug.print(", ", .{});
        std.debug.print("{s}", .{ns.name});
    }
    std.debug.print("\n", .{});

    // Initialize engines
    var whisper_inst: ?asr.WhisperCppAdapter = null;
    defer if (whisper_inst) |*w| w.deinit();

    var tinyasr_inst: ?asr.TinyAsrAdapter = null;
    defer if (tinyasr_inst) |*ta| ta.deinit();

    var engines: Engines = .{};

    if (opts.engine_filter == .all or opts.engine_filter == .whisper) {
        if (fileExists(io, whisper_model)) {
            const t0 = nowNs(io);
            whisper_inst = try asr.WhisperCppAdapter.init(gpa, .{
                .model_path = whisper_model,
                .language = "en",
                .n_threads = 4,
                .use_gpu = !opts.whisper_cpu,
                .vad_enabled = vad_model != null,
                .vad_model_path = vad_model,
                .vad_threshold = 0.15,
                .vad_min_speech_ms = 100,
                .vad_min_silence_ms = 300,
                .vad_speech_pad_ms = 300,
            });
            engines.whisper = &whisper_inst.?;
            engines.whisper_has_vad = vad_model != null;
            std.debug.print("Whisper loaded: {s} ({d:.1} ms, gpu={}, silero_vad={s})\n", .{
                std.fs.path.basename(whisper_model),
                msSince(io, t0),
                !opts.whisper_cpu,
                if (vad_model) |vp| std.fs.path.basename(vp) else "MISSING",
            });
        } else {
            std.debug.print("Whisper model not found at {s}\n", .{whisper_model});
        }
    }

    if (opts.engine_filter == .all or opts.engine_filter == .tinyasr) {
        if (asr.TinyAsrAdapter.isCompiledIn() and fileExists(io, tinyasr_model)) {
            const t0 = nowNs(io);
            tinyasr_inst = try asr.TinyAsrAdapter.init(gpa, .{
                .model_path = tinyasr_model,
                .language = "en",
                .n_threads = 0,
            });
            engines.tinyasr = &tinyasr_inst.?;
            std.debug.print("TinyASR loaded: {s} ({d:.1} ms, threads={d})\n", .{
                std.fs.path.basename(tinyasr_model),
                msSince(io, t0),
                tinyasr_inst.?.n_threads,
            });
        } else {
            std.debug.print("TinyASR model unavailable ({s})\n", .{tinyasr_model});
        }
    }

    // Active engine list
    var active_engines: std.ArrayListUnmanaged(EngineConfigId) = .empty;
    defer active_engines.deinit(gpa);
    for (EngineConfigId.all) |cfg| {
        if (engines.isAvailable(cfg)) try active_engines.append(gpa, cfg);
    }
    if (active_engines.items.len == 0) {
        std.debug.print("No ASR engines available; exiting.\n", .{});
        return;
    }

    // Populate clean reference transcript for recording.raw using Whisper (VAD OFF) or first available engine.
    for (clips.items) |*clip| {
        if (!clip.is_recording_raw) continue;
        const ref_cfg: EngineConfigId = if (engines.isAvailable(.whisper_vad_off))
            .whisper_vad_off
        else
            active_engines.items[0];
        const work = try gpa.dupe(f32, clip.samples);
        defer gpa.free(work);
        const fe = runFrontEnd(work, clip.active, prep_opts);
        var out = try engines.decode(gpa, io, ref_cfg, fe.seg);
        defer out.deinit(gpa);
        gpa.free(clip.label);
        clip.label = try gpa.dupe(u8, out.final_text);
        std.debug.print("recording.raw ({d:.2}s, active_rms={d:.4}) clean ref [{s}]: \"{s}\"\n", .{
            @as(f64, @floatFromInt(clip.samples.len)) / @as(f64, @floatFromInt(sample_rate)),
            clip.active.active_rms,
            ref_cfg.label(),
            clip.label,
        });
    }

    // Print speech corpus overview
    std.debug.print("\n### 1. Speech Corpus Active-Speech Profile ({d} clips)\n", .{clips.items.len});
    std.debug.print("{s:<20} {s:<9} {s:>6} {s:>8} {s:>8} {s:>11} {s}\n", .{
        "Clip", "Mode", "Dur(s)", "ActRMS", "FloorRMS", "ActiveSpan", "Reference",
    });
    for (clips.items) |c| {
        const dur_s = @as(f64, @floatFromInt(c.samples.len)) / @as(f64, @floatFromInt(sample_rate));
        const a0_s = @as(f64, @floatFromInt(c.active.active_start)) / @as(f64, @floatFromInt(sample_rate));
        const a1_s = @as(f64, @floatFromInt(c.active.active_end)) / @as(f64, @floatFromInt(sample_rate));
        const mode_str = if (c.is_recording_raw) "raw" else if (c.is_whispered) "whispered" else "normal";
        std.debug.print("{s:<20} {s:<9} {d:>6.2} {d:>8.4} {d:>8.4} {d:>4.2}-{d:<4.2}s  {s}\n", .{
            truncate(c.id, 20),
            mode_str,
            dur_s,
            c.active.active_rms,
            c.active.noise_floor_rms,
            a0_s,
            a1_s,
            truncate(c.label, 40),
        });
    }

    // =========================================================================
    // 2. Clean Baseline Evaluation (once per engine)
    // =========================================================================
    var clean_stats: [4]ConditionStats = .{ .{}, .{}, .{}, .{} };
    defer for (&clean_stats) |*s| s.deinit(gpa);
    var clean_prep: PrepAgg = .{};

    for (clips.items) |clip| {
        const work = try gpa.dupe(f32, clip.samples);
        defer gpa.free(work);
        const fe = runFrontEnd(work, clip.active, prep_opts);
        clean_prep.record(fe.diag);

        for (active_engines.items) |cfg| {
            var res = try engines.decode(gpa, io, cfg, fe.seg);
            defer res.deinit(gpa);
            const we = try wordErrors(gpa, clip.label, res.final_text);
            const st = &clean_stats[@intFromEnum(cfg)];
            if (clip.is_recording_raw) {
                st.raw_edits += we.edits;
                st.raw_words += we.ref_words;
            } else {
                st.snippet_clips += 1;
                if (clip.is_whispered) {
                    st.whisp_edits += we.edits;
                    st.whisp_words += we.ref_words;
                } else {
                    st.norm_edits += we.edits;
                    st.norm_words += we.ref_words;
                }
                if (res.asr_empty) st.asr_empty += 1;
                if (res.sens_dropped) st.sens_dropped += 1;
                if (fe.diag.over_trimmed) st.over_trimmed += 1;
                if (fe.diag.trim_empty) st.trim_empty += 1;
            }
            try st.latencies_ms.append(gpa, res.ms);
        }
    }

    // =========================================================================
    // 3. Full Matrix Evaluation: Environment x SNR x Engine
    // =========================================================================
    const n_envs = noise_sources.items.len;
    const n_snrs = snr_levels.len;
    // matrix[engine][env * n_snrs + snr_idx]
    var matrix: [4][]ConditionStats = undefined;
    for (0..4) |e| {
        matrix[e] = try gpa.alloc(ConditionStats, n_envs * n_snrs);
        for (matrix[e]) |*cell| cell.* = .{};
    }
    defer {
        for (0..4) |e| {
            for (matrix[e]) |*cell| cell.deinit(gpa);
            gpa.free(matrix[e]);
        }
    }

    const prep_matrix = try gpa.alloc(PrepAgg, n_envs * n_snrs);
    defer gpa.free(prep_matrix);
    @memset(prep_matrix, .{});

    var failures: std.ArrayListUnmanaged(FailureSample) = .empty;
    defer {
        for (failures.items) |*f| f.deinit(gpa);
        failures.deinit(gpa);
    }

    for (noise_sources.items, 0..) |*src, env_idx| {
        for (snr_levels, 0..) |snr_db, snr_idx| {
            const cell_idx = env_idx * n_snrs + snr_idx;
            const snr_tag: i32 = @intFromFloat(snr_db);

            for (clips.items) |clip| {
                const seed = noise.hashSeed(clip.id, src.name, snr_tag);
                const noise_seg = try src.buildSegment(gpa, clip.samples.len, seed);
                defer gpa.free(noise_seg);

                const mixed = try noise.mixAtSnr(gpa, clip.samples, noise_seg, snr_db);
                defer mixed.deinit(gpa);

                // Run front-end once for this (clip, env, snr) and feed exact same prepared audio to all 4 engines.
                const fe = runFrontEnd(mixed.samples, clip.active, prep_opts);
                prep_matrix[cell_idx].record(fe.diag);

                for (active_engines.items) |cfg| {
                    var res = try engines.decode(gpa, io, cfg, fe.seg);
                    defer res.deinit(gpa);
                    const we = try wordErrors(gpa, clip.label, res.final_text);
                    const st = &matrix[@intFromEnum(cfg)][cell_idx];

                    if (clip.is_recording_raw) {
                        st.raw_edits += we.edits;
                        st.raw_words += we.ref_words;
                    } else {
                        st.snippet_clips += 1;
                        if (clip.is_whispered) {
                            st.whisp_edits += we.edits;
                            st.whisp_words += we.ref_words;
                        } else {
                            st.norm_edits += we.edits;
                            st.norm_words += we.ref_words;
                        }
                        if (res.asr_empty) st.asr_empty += 1;
                        if (res.sens_dropped) st.sens_dropped += 1;
                        if (fe.diag.over_trimmed) st.over_trimmed += 1;
                        if (fe.diag.trim_empty) st.trim_empty += 1;
                    }
                    try st.latencies_ms.append(gpa, res.ms);

                    const clip_wer: f64 = if (we.ref_words > 0)
                        @as(f64, @floatFromInt(we.edits)) / @as(f64, @floatFromInt(we.ref_words))
                    else
                        0.0;

                    if (opts.verbose and clip_wer > 0.0) {
                        std.debug.print("  [FAIL {s} | {s} {s} | {s} ({s})] ref=\"{s}\" raw=\"{s}\" final=\"{s}\" wer={d:.2} kept={d:.0}% ov={d:.0}% gain={d:.1}x nf={d:.4} logP={?d:.2} minP={?d:.2}\n", .{
                            cfg.shortLabel(),
                            src.name,
                            snrLabel(snr_db),
                            clip.id,
                            if (clip.is_recording_raw) "raw" else if (clip.is_whispered) "whisp" else "norm",
                            truncate(clip.label, 24),
                            truncate(res.raw_text, 24),
                            truncate(res.final_text, 24),
                            clip_wer,
                            fe.diag.kept_ratio * 100.0,
                            fe.diag.active_overlap_ratio * 100.0,
                            fe.diag.gain,
                            fe.diag.noise_floor,
                            res.avg_logp,
                            res.min_prob,
                        });
                    }

                    // Collect representative +5 dB / 0 dB failures for diagnosis summary
                    if (!clip.is_recording_raw and snr_db <= 5.0 and clip_wer >= 0.5 and failures.items.len < 64) {
                        try failures.append(gpa, .{
                            .engine = cfg,
                            .env_name = try gpa.dupe(u8, src.name),
                            .snr_db = snr_db,
                            .clip_id = try gpa.dupe(u8, clip.id),
                            .is_whispered = clip.is_whispered,
                            .ref_text = try gpa.dupe(u8, clip.label),
                            .raw_text = try gpa.dupe(u8, res.raw_text),
                            .final_text = try gpa.dupe(u8, res.final_text),
                            .wer = clip_wer,
                            .kept_pct = fe.diag.kept_ratio * 100.0,
                            .overlap_pct = fe.diag.active_overlap_ratio * 100.0,
                            .gain = fe.diag.gain,
                            .nf = fe.diag.noise_floor,
                            .asr_empty = res.asr_empty,
                            .sens_dropped = res.sens_dropped,
                            .avg_logp = res.avg_logp,
                            .min_prob = res.min_prob,
                        });
                    }
                }
            }
        }
    }

    // =========================================================================
    // Print Section 2: Front-End `prepareForAsr` Diagnostics
    // =========================================================================
    std.debug.print("\n### 2. Front-End Diagnostics (`audio.prepareForAsr`: 80Hz HPF + PeakNorm + Squared Trim)\n", .{});
    std.debug.print("{s:<18} {s:>6} | {s:>6} {s:>7} {s:>8} {s:>6} {s:>6} | {s:>8} {s:>8} {s:>7}\n", .{
        "Environment", "SNR", "Gain", "Floor", "Thresh", "Kept%", "Spch%", "OverTrim", "TrimEmpt", "Untrim",
    });
    std.debug.print("{s}\n", .{"-" ** 92});
    {
        const n_c = @as(f64, @floatFromInt(@max(1, clean_prep.count)));
        std.debug.print("{s:<18} {s:>6} | {d:>5.2}x {d:>7.4} {d:>8.5} {d:>5.1}% {d:>5.1}% | {d:>4}/{d:<3} {d:>4}/{d:<3} {d:>3}/{d:<3}\n", .{
            "(clean)",
            "INF",
            clean_prep.gain_sum / n_c,
            clean_prep.nf_sum / n_c,
            clean_prep.thresh_sum / n_c,
            (clean_prep.kept_sum / n_c) * 100.0,
            (clean_prep.overlap_sum / n_c) * 100.0,
            clean_prep.over_trimmed,
            clean_prep.count,
            clean_prep.trim_empty,
            clean_prep.count,
            clean_prep.untrimmed,
            clean_prep.count,
        });
    }
    for (noise_sources.items, 0..) |src, env_idx| {
        for (snr_levels, 0..) |snr_db, snr_idx| {
            const p = prep_matrix[env_idx * n_snrs + snr_idx];
            const n_c = @as(f64, @floatFromInt(@max(1, p.count)));
            std.debug.print("{s:<18} {s:>6} | {d:>5.2}x {d:>7.4} {d:>8.5} {d:>5.1}% {d:>5.1}% | {d:>4}/{d:<3} {d:>4}/{d:<3} {d:>3}/{d:<3}\n", .{
                truncate(src.name, 18),
                snrLabel(snr_db),
                p.gain_sum / n_c,
                p.nf_sum / n_c,
                p.thresh_sum / n_c,
                (p.kept_sum / n_c) * 100.0,
                (p.overlap_sum / n_c) * 100.0,
                p.over_trimmed,
                p.count,
                p.trim_empty,
                p.count,
                p.untrimmed,
                p.count,
            });
        }
    }

    // =========================================================================
    // Print Section 3: Environment x SNR Tables per Engine
    // =========================================================================
    std.debug.print("\n### 3. Environment x SNR x Engine Baseline Matrix\n", .{});
    for (active_engines.items) |cfg| {
        const e_idx = @intFromEnum(cfg);
        std.debug.print("\n#### Engine: {s}\n", .{cfg.label()});
        std.debug.print("{s:<18} {s:>6} | {s:>7} {s:>7} {s:>7} {s:>7} | {s:>12} {s:>8} | {s:>7} {s:>7}\n", .{
            "Environment", "SNR", "AllWER", "NrmWER", "WhpWER", "RawWER", "Drop%(E/S)", "OverTrim", "MeanMs", "P95Ms",
        });
        std.debug.print("{s}\n", .{"-" ** 104});

        // Clean baseline row
        {
            const cs = &clean_stats[e_idx];
            const p95 = try cs.p95Ms(gpa);
            if (cs.rawWerPct()) |rw| {
                std.debug.print("{s:<18} {s:>6} | {d:>6.1}% {d:>6.1}% {d:>6.1}% {d:>6.1}% | {d:>5.1}%({d}/{d}) {d:>4}/{d:<3} | {d:>7.1} {d:>7.1}\n", .{
                    "(clean)", "INF", cs.allWerPct(), cs.normWerPct(), cs.whispWerPct(), rw, cs.dropRatePct(), cs.asr_empty, cs.sens_dropped, cs.over_trimmed, cs.snippet_clips, cs.meanMs(), p95,
                });
            } else {
                std.debug.print("{s:<18} {s:>6} | {d:>6.1}% {d:>6.1}% {d:>6.1}% {s:>7} | {d:>5.1}%({d}/{d}) {d:>4}/{d:<3} | {d:>7.1} {d:>7.1}\n", .{
                    "(clean)", "INF", cs.allWerPct(), cs.normWerPct(), cs.whispWerPct(), "n/a", cs.dropRatePct(), cs.asr_empty, cs.sens_dropped, cs.over_trimmed, cs.snippet_clips, cs.meanMs(), p95,
                });
            }
        }

        // Per-environment x SNR rows
        for (noise_sources.items, 0..) |src, env_idx| {
            for (snr_levels, 0..) |snr_db, snr_idx| {
                const st = &matrix[e_idx][env_idx * n_snrs + snr_idx];
                const p95 = try st.p95Ms(gpa);
                if (st.rawWerPct()) |rw| {
                    std.debug.print("{s:<18} {s:>6} | {d:>6.1}% {d:>6.1}% {d:>6.1}% {d:>6.1}% | {d:>5.1}%({d}/{d}) {d:>4}/{d:<3} | {d:>7.1} {d:>7.1}\n", .{
                        truncate(src.name, 18), snrLabel(snr_db), st.allWerPct(), st.normWerPct(), st.whispWerPct(), rw, st.dropRatePct(), st.asr_empty, st.sens_dropped, st.over_trimmed, st.snippet_clips, st.meanMs(), p95,
                    });
                } else {
                    std.debug.print("{s:<18} {s:>6} | {d:>6.1}% {d:>6.1}% {d:>6.1}% {s:>7} | {d:>5.1}%({d}/{d}) {d:>4}/{d:<3} | {d:>7.1} {d:>7.1}\n", .{
                        truncate(src.name, 18), snrLabel(snr_db), st.allWerPct(), st.normWerPct(), st.whispWerPct(), "n/a", st.dropRatePct(), st.asr_empty, st.sens_dropped, st.over_trimmed, st.snippet_clips, st.meanMs(), p95,
                    });
                }
            }
        }

        // SNR aggregate rollup across all environments
        std.debug.print("{s}\n", .{"-" ** 104});
        for (snr_levels, 0..) |snr_db, snr_idx| {
            var agg: ConditionStats = .{};
            defer agg.deinit(gpa);
            for (0..n_envs) |env_idx| {
                try agg.mergeFrom(gpa, &matrix[e_idx][env_idx * n_snrs + snr_idx]);
            }
            const p95 = try agg.p95Ms(gpa);
            if (agg.rawWerPct()) |rw| {
                std.debug.print("{s:<18} {s:>6} | {d:>6.1}% {d:>6.1}% {d:>6.1}% {d:>6.1}% | {d:>5.1}%({d}/{d}) {d:>4}/{d:<3} | {d:>7.1} {d:>7.1}\n", .{
                    "ALL ENVS MEAN", snrLabel(snr_db), agg.allWerPct(), agg.normWerPct(), agg.whispWerPct(), rw, agg.dropRatePct(), agg.asr_empty, agg.sens_dropped, agg.over_trimmed, agg.snippet_clips, agg.meanMs(), p95,
                });
            } else {
                std.debug.print("{s:<18} {s:>6} | {d:>6.1}% {d:>6.1}% {d:>6.1}% {s:>7} | {d:>5.1}%({d}/{d}) {d:>4}/{d:<3} | {d:>7.1} {d:>7.1}\n", .{
                    "ALL ENVS MEAN", snrLabel(snr_db), agg.allWerPct(), agg.normWerPct(), agg.whispWerPct(), "n/a", agg.dropRatePct(), agg.asr_empty, agg.sens_dropped, agg.over_trimmed, agg.snippet_clips, agg.meanMs(), p95,
                });
            }
        }
    }

    // =========================================================================
    // Print Section 4: Cross-Engine Summary (SNR x Engine)
    // =========================================================================
    std.debug.print("\n### 4. Cross-Engine Rollup (All {d} Environments Combined)\n", .{n_envs});
    std.debug.print("{s:<24} {s:>6} | {s:>7} {s:>7} {s:>7} {s:>7} | {s:>12} | {s:>7} {s:>7}\n", .{
        "Engine", "SNR", "AllWER", "NrmWER", "WhpWER", "RawWER", "Drop%(E/S)", "MeanMs", "P95Ms",
    });
    std.debug.print("{s}\n", .{"-" ** 96});
    for (active_engines.items) |cfg| {
        const e_idx = @intFromEnum(cfg);
        const cs = &clean_stats[e_idx];
        const cp95 = try cs.p95Ms(gpa);
        std.debug.print("{s:<24} {s:>6} | {d:>6.1}% {d:>6.1}% {d:>6.1}% {d:>6.1}% | {d:>5.1}%({d}/{d}) | {d:>7.1} {d:>7.1}\n", .{
            cfg.label(), "Clean", cs.allWerPct(), cs.normWerPct(), cs.whispWerPct(), cs.rawWerPct() orelse 0.0, cs.dropRatePct(), cs.asr_empty, cs.sens_dropped, cs.meanMs(), cp95,
        });
        for (snr_levels, 0..) |snr_db, snr_idx| {
            var agg: ConditionStats = .{};
            defer agg.deinit(gpa);
            for (0..n_envs) |env_idx| {
                try agg.mergeFrom(gpa, &matrix[e_idx][env_idx * n_snrs + snr_idx]);
            }
            const p95 = try agg.p95Ms(gpa);
            std.debug.print("{s:<24} {s:>6} | {d:>6.1}% {d:>6.1}% {d:>6.1}% {d:>6.1}% | {d:>5.1}%({d}/{d}) | {d:>7.1} {d:>7.1}\n", .{
                cfg.label(), snrLabel(snr_db), agg.allWerPct(), agg.normWerPct(), agg.whispWerPct(), agg.rawWerPct() orelse 0.0, agg.dropRatePct(), agg.asr_empty, agg.sens_dropped, agg.meanMs(), p95,
            });
        }
        std.debug.print("{s}\n", .{"-" ** 96});
    }

    // =========================================================================
    // Section 5: Pure-Noise Negative Tests (4s Zero-Speech Hallucination Leaks)
    // =========================================================================
    std.debug.print("\n### 5. Pure-Noise Negative Tests (4.0s Zero-Speech Clips -> Exact Whispy Pipeline)\n", .{});
    std.debug.print("{s:<18} {s:>6} {s:>6} | {s:<22} | {s:<10} | {s:>6} | {s:<7} {s:<6} | {s}\n", .{
        "Environment", "Gain", "Kept%", "Engine", "Status", "Ms", "logP", "minP", "Raw Transcript",
    });
    std.debug.print("{s}\n", .{"-" ** 112});

    var leak_counts = [_]usize{0} ** 4;
    var caught_counts = [_]usize{0} ** 4;
    var total_neg_counts = [_]usize{0} ** 4;

    for (noise_sources.items) |*src| {
        const seed = noise.hashSeed("pure-noise-4s", src.name, -99);
        const clip_buf = try src.buildSegment(gpa, pure_noise_samples, seed);
        defer gpa.free(clip_buf);

        const dummy_active: noise.ActiveSpeechInfo = .{
            .active_rms = noise.rmsOf(clip_buf),
            .active_start = 0,
            .active_end = clip_buf.len,
            .active_frames = clip_buf.len / 320,
            .total_frames = clip_buf.len / 320,
            .noise_floor_rms = audio.computeNoiseFloor(clip_buf),
            .peak_frame_rms = 0.0,
        };
        const fe = runFrontEnd(clip_buf, dummy_active, prep_opts);

        for (active_engines.items) |cfg| {
            const e_idx = @intFromEnum(cfg);
            total_neg_counts[e_idx] += 1;

            var res = try engines.decode(gpa, io, cfg, fe.seg);
            defer res.deinit(gpa);

            const leaked = res.final_text.len > 0;
            if (leaked) leak_counts[e_idx] += 1;
            if (res.sens_dropped) caught_counts[e_idx] += 1;

            const status_str = if (leaked) "LEAK!" else if (res.sens_dropped) "SensDrop" else "clean";
            std.debug.print("{s:<18} {d:>5.2}x {d:>5.1}% | {s:<22} | {s:<10} | {d:>6.1} | {?d:>6.2} {?d:>6.2} | \"{s}\"\n", .{
                truncate(src.name, 18),
                fe.diag.gain,
                fe.diag.kept_ratio * 100.0,
                cfg.label(),
                status_str,
                res.ms,
                res.avg_logp,
                res.min_prob,
                truncate(res.raw_text, 34),
            });
        }
    }

    std.debug.print("\nPure-Noise Hallucination Leak Summary ({d} environments, 4.0s each):\n", .{n_envs});
    for (active_engines.items) |cfg| {
        const e_idx = @intFromEnum(cfg);
        const tot = @max(1, total_neg_counts[e_idx]);
        std.debug.print("  {s:<24}: leaks={d}/{d} ({d:.1}%) | caught_by_sensibility={d}\n", .{
            cfg.label(),
            leak_counts[e_idx],
            total_neg_counts[e_idx],
            100.0 * @as(f64, @floatFromInt(leak_counts[e_idx])) / @as(f64, @floatFromInt(tot)),
            caught_counts[e_idx],
        });
    }

    // =========================================================================
    // Section 6: Representative Failure Digest (+5 dB & 0 dB)
    // =========================================================================
    if (failures.items.len > 0) {
        std.debug.print("\n### 6. Sample Failures at +5 dB / 0 dB (first {d} of {d} captured)\n", .{
            @min(failures.items.len, 24),
            failures.items.len,
        });
        std.debug.print("{s:<7} {s:<14} {s:>4} {s:<5} | {s:<17} -> {s:<22} | {s:<5} {s:<5} {s:<6} {s}\n", .{
            "Engine", "Env", "SNR", "Mode", "Reference", "Raw Output", "Kept%", "Spch%", "Drop?", "logP/minP",
        });
        std.debug.print("{s}\n", .{"-" ** 112});
        for (failures.items[0..@min(failures.items.len, 24)]) |f| {
            const drop_str = if (f.asr_empty) "EMPTY" else if (f.sens_dropped) "SENS" else "no";
            std.debug.print("{s:<7} {s:<14} {s:>5} {s:<5} | {s:<17} -> {s:<22} | {d:>4.0}% {d:>4.0}% {s:<6} {?d:.2}/{?d:.2}\n", .{
                f.engine.shortLabel(),
                truncate(f.env_name, 14),
                snrLabel(f.snr_db),
                if (f.is_whispered) "whisp" else "norm",
                truncate(f.ref_text, 17),
                truncate(f.raw_text, 22),
                f.kept_pct,
                f.overlap_pct,
                drop_str,
                f.avg_logp,
                f.min_prob,
            });
        }
    }
}
