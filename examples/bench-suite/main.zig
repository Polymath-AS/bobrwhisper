//! Unified 4-Axis Benchmark Suite for Whispy:
//!   1. ASR Quality & Latency: 12 real AirPods snippets (normal vs whispered,
//!      before/after normalization + squared-threshold trim fix), ./recording.raw,
//!      and optional LibriVox speeches.
//!   2. Jarvis Short-Command Recall & Silence/Hum Hallucination Rejection:
//!      verifies 0% false drops on short commands and 0% hallucination leaks on
//!      silence / 60 Hz hum / mic noise.
//!   3. AI Prompting & Jarvis Postprocess + Head-to-Head LLM Comparison:
//!      benchmarks Qwen3.5-0.8B, Gemma-3-1B-IT, Qwen2.5-0.5B, and Llama-3.2-1B
//!      on entity retention, filler removal, validator accept rate, KV-prefix
//!      caching, latency (p50/p95), and RSS memory.
//!   4. Memory (RSS via mach_task_basic_info / getrusage) & Concurrency check.

const std = @import("std");
const builtin = @import("builtin");
const asr = @import("asr");
const core = @import("whispy_core");
const audio = core.audio;
const Sensibility = core.Sensibility;
const Postprocess = core.Postprocess;
const LlamaClient = core.LlamaClient;

const has_llm = builtin.os.tag == .macos;
const sample_rate: u32 = 16000;

const mach = if (builtin.os.tag == .macos) struct {
    const mach_port_t = u32;
    const kern_return_t = c_int;
    const task_flavor_t = u32;
    const mach_msg_type_number_t = u32;
    const MACH_TASK_BASIC_INFO: task_flavor_t = 20;
    const MACH_TASK_BASIC_INFO_COUNT: mach_msg_type_number_t = @sizeOf(MachTaskBasicInfo) / @sizeOf(u32);

    const TimeValue = extern struct {
        seconds: i32,
        microseconds: i32,
    };

    const MachTaskBasicInfo = extern struct {
        virtual_size: u64,
        resident_size: u64,
        resident_size_max: u64,
        user_time: TimeValue,
        system_time: TimeValue,
        policy: i32,
        suspend_count: i32,
    };

    extern "c" fn mach_task_self() mach_port_t;
    extern "c" fn task_info(
        target_task: mach_port_t,
        flavor: task_flavor_t,
        task_info_out: *MachTaskBasicInfo,
        task_info_outCnt: *mach_msg_type_number_t,
    ) kern_return_t;

    fn residentBytes() u64 {
        var info: MachTaskBasicInfo = std.mem.zeroes(MachTaskBasicInfo);
        var count: mach_msg_type_number_t = MACH_TASK_BASIC_INFO_COUNT;
        if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, &info, &count) != 0) return 0;
        return info.resident_size;
    }

    fn residentMaxBytes() u64 {
        var info: MachTaskBasicInfo = std.mem.zeroes(MachTaskBasicInfo);
        var count: mach_msg_type_number_t = MACH_TASK_BASIC_INFO_COUNT;
        if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, &info, &count) != 0) return 0;
        return info.resident_size_max;
    }
} else struct {
    fn residentBytes() u64 {
        return 0;
    }
    fn residentMaxBytes() u64 {
        return 0;
    }
};

fn rssMiB() f64 {
    return @as(f64, @floatFromInt(mach.residentBytes())) / (1024.0 * 1024.0);
}

fn peakRssMiB() f64 {
    return @as(f64, @floatFromInt(mach.residentMaxBytes())) / (1024.0 * 1024.0);
}

fn nowNs(io: std.Io) i128 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

fn getenv(name: [:0]const u8) ?[:0]const u8 {
    const c_getenv: *const fn ([*:0]const u8) callconv(.c) ?[*:0]const u8 =
        @extern(*const fn ([*:0]const u8) callconv(.c) ?[*:0]const u8, .{ .name = "getenv" });
    const ptr = c_getenv(name.ptr) orelse return null;
    return std.mem.span(ptr);
}

const Options = struct {
    models_dir: ?[]const u8 = null,
    snippets_dir: ?[]const u8 = null,
    whisper_model: ?[]const u8 = null,
    vad_model: ?[]const u8 = null,
    recording_raw: ?[]const u8 = null,
    jarvis_dir: ?[]const u8 = null,
    speeches_dir: ?[]const u8 = null,
    skip_asr: bool = false,
    skip_llm: bool = false,
    verbose: bool = false,
};

const SnippetMeta = struct {
    id: []const u8,
    label: []const u8,
    whisper: bool,
    audio_file: []const u8,
    duration_seconds: f64,
    sample_rate: u32,
    channels: u32,
    num_samples: usize,
    noise_floor_rms: f32,
    created_at_unix_ms: i64,
    device: ?[]const u8 = null,
    device_kind: ?[]const u8 = null,
    tags: ?[]const []const u8 = null,
};

const PromptCase = struct {
    name: []const u8,
    mode: Postprocess.Mode,
    is_code: bool,
    input: []const u8,
    expected_entities: []const []const u8,
    has_fillers: bool,
};

const prompt_cases = [_]PromptCase{
    .{
        .name = "code-conservative-fillers",
        .mode = .conservative,
        .is_code = true,
        .input = "Can you, like, refactor src/App.zig, you know, with --dry-run and foo-bar?",
        .expected_entities = &.{ "src/App.zig", "--dry-run", "foo-bar" },
        .has_fillers = true,
    },
    .{
        .name = "code-polish-api",
        .mode = .polish,
        .is_code = true,
        .input = "um update AuthController.swift to handle HTTP 429 and check user_id in https://api.example.com/v2/users",
        .expected_entities = &.{ "AuthController.swift", "HTTP", "429", "user_id", "https://api.example.com/v2/users" },
        .has_fillers = true,
    },
    .{
        .name = "code-backticks-flags",
        .mode = .polish,
        .is_code = true,
        .input = "uh run `zig` build with --optimize=ReleaseFast on bench-suite and check std::vector",
        .expected_entities = &.{ "zig", "--optimize=ReleaseFast", "bench-suite", "std::vector" },
        .has_fillers = true,
    },
    .{
        .name = "long-prompt-over-24-words",
        .mode = .conservative,
        .is_code = true,
        .input = "Please inspect src/Sensibility.zig and src/Postprocess.zig, like, carefully so that short Jarvis commands such as okay and thank you are never dropped while, you know, keeping --dry-run, apiURL, and v1.9.2 intact across long prompts that exceed twenty four words.",
        .expected_entities = &.{ "src/Sensibility.zig", "src/Postprocess.zig", "Jarvis", "--dry-run", "apiURL", "v1.9.2" },
        .has_fillers = true,
    },
    .{
        .name = "correction-multiword-date",
        .mode = .conservative,
        .is_code = false,
        .input = "Schedule the design review for next week? Sorry, next month.",
        .expected_entities = &.{ "next", "month" },
        .has_fillers = false,
    },
    .{
        .name = "correction-multiword-deploy",
        .mode = .conservative,
        .is_code = true,
        .input = "Deploy Whispy to staging server. Scratch that, production server.",
        .expected_entities = &.{ "Whispy", "production", "server" },
        .has_fillers = false,
    },
    .{
        .name = "jarvis-open-settings",
        .mode = .conservative,
        .is_code = false,
        .input = "open settings",
        .expected_entities = &.{ "open", "settings" },
        .has_fillers = false,
    },
    .{
        .name = "jarvis-stop-recording",
        .mode = .conservative,
        .is_code = false,
        .input = "um stop recording",
        .expected_entities = &.{ "stop", "recording" },
        .has_fillers = true,
    },
    .{
        .name = "prompt-camel-snake-url",
        .mode = .polish,
        .is_code = true,
        .input = "like add a unit test in LlamaClient.zig for llama_memory_seq_rm and check https://huggingface.co/unsloth/Qwen3.5-0.8B-GGUF",
        .expected_entities = &.{ "LlamaClient.zig", "llama_memory_seq_rm", "https://huggingface.co/unsloth/Qwen3.5-0.8B-GGUF" },
        .has_fillers = true,
    },
    .{
        .name = "general-question-fillers",
        .mode = .conservative,
        .is_code = false,
        .input = "uh what time is it in Tokyo right now",
        .expected_entities = &.{"Tokyo"},
        .has_fillers = true,
    },
};

const llm_candidates = [_][]const u8{
    "Qwen3.5-0.8B-Q4_K_M.gguf",
    "gemma-3-1b-it-Q4_K_M.gguf",
    "qwen2.5-0.5b-instruct-q4_k_m.gguf",
    "llama-3.2-1b-q4_k_m.gguf",
};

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
        } else if (std.mem.eql(u8, arg, "--vad-model") and i + 1 < args.len) {
            i += 1;
            opts.vad_model = args[i];
        } else if (std.mem.eql(u8, arg, "--recording-raw") and i + 1 < args.len) {
            i += 1;
            opts.recording_raw = args[i];
        } else if (std.mem.eql(u8, arg, "--jarvis-dir") and i + 1 < args.len) {
            i += 1;
            opts.jarvis_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--speeches-dir") and i + 1 < args.len) {
            i += 1;
            opts.speeches_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--skip-asr")) {
            opts.skip_asr = true;
        } else if (std.mem.eql(u8, arg, "--skip-llm")) {
            opts.skip_llm = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            opts.verbose = true;
        }
    }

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

    std.debug.print("=================================================================\n", .{});
    std.debug.print("Whispy 4-Axis Benchmark Suite\n", .{});
    std.debug.print("Startup RSS: {d:.1} MiB (peak {d:.1} MiB)\n", .{ rssMiB(), peakRssMiB() });
    std.debug.print("=================================================================\n\n", .{});

    if (!opts.skip_asr) {
        try runAsrAxis(gpa, io, whisper_model, opts.vad_model, snippets_dir, opts.recording_raw, opts.jarvis_dir, opts.speeches_dir);
    }

    if (!opts.skip_llm and has_llm) {
        try runLlmAxis(gpa, io, models_dir, opts.verbose);
    }

    try runConcurrencyAxis(gpa, io);

    std.debug.print("\nFinal RSS: {d:.1} MiB (peak {d:.1} MiB)\n", .{ rssMiB(), peakRssMiB() });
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
    var io_buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &io_buf);
    try reader.interface.readSliceAll(buf);
    return buf;
}

fn runAsrAxis(
    allocator: std.mem.Allocator,
    io: std.Io,
    whisper_model: []const u8,
    vad_model: ?[]const u8,
    snippets_dir: []const u8,
    recording_raw_opt: ?[]const u8,
    jarvis_dir: ?[]const u8,
    speeches_dir: ?[]const u8,
) !void {
    if (!fileExists(io, whisper_model)) {
        std.debug.print("[Axis 1/2] Whisper model not found at {s}; skipping ASR axis.\n\n", .{whisper_model});
        return;
    }

    const rss_before = rssMiB();
    const load_start = nowNs(io);
    var adapter = try asr.WhisperCppAdapter.init(allocator, .{
        .model_path = whisper_model,
        .language = "en",
        .n_threads = 4,
        .vad_enabled = vad_model != null,
        .vad_model_path = vad_model,
        .vad_threshold = 0.15, // Bluetooth/whisper-friendly bucket for AirPods snippets
        .vad_min_speech_ms = 100,
        .vad_min_silence_ms = 300,
        .vad_speech_pad_ms = 300,
    });
    defer adapter.deinit();
    const load_ms = @as(f64, @floatFromInt(nowNs(io) - load_start)) / 1e6;
    const rss_after = rssMiB();

    std.debug.print("### Axis 1: ASR Quality, Latency & RSS ({s})\n", .{std.fs.path.basename(whisper_model)});
    std.debug.print("Model load: {d:.1} ms | VAD: {s} | RSS: {d:.1} -> {d:.1} MiB (+{d:.1} MiB)\n\n", .{
        load_ms,
        if (vad_model != null) "Silero (BT 0.15/pad300)" else "off",
        rss_before,
        rss_after,
        rss_after - rss_before,
    });

    // 1A. Snippets before vs after preprocessing fix
    var dir = std.Io.Dir.openDirAbsolute(io, snippets_dir, .{ .iterate = true }) catch |err| {
        std.debug.print("Snippets dir unavailable ({s}): {}\n", .{ snippets_dir, err });
        return;
    };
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

    const ModeStats = struct {
        normal_wer_sum: f64 = 0,
        normal_n: usize = 0,
        whisper_wer_sum: f64 = 0,
        whisper_n: usize = 0,
        dropped: usize = 0,
        total_audio_s: f64 = 0,
        total_decode_ms: f64 = 0,
        latencies_ms: std.ArrayListUnmanaged(f64) = .empty,

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            self.latencies_ms.deinit(alloc);
        }
    };

    var before_stats: ModeStats = .{};
    defer before_stats.deinit(allocator);
    var after_stats: ModeStats = .{};
    defer after_stats.deinit(allocator);

    std.debug.print("{s:<20} {s:<9} {s:<18} | {s:<18} {s:<6} | {s:<18} {s:<6} {s:<7} {s:<6}\n", .{
        "Snippet", "Mode", "Ground Truth", "BEFORE (buggy)", "WER", "AFTER (fixed)", "WER", "logP", "ms",
    });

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
        defer decoded.deinit(allocator);

        // BEFORE: un-normalized + un-squared threshold (noise_floor * 3.0)
        const before_copy = try allocator.dupe(f32, decoded.samples);
        defer allocator.free(before_copy);
        const nf_before = audio.computeNoiseFloor(before_copy);
        const thresh_before = @max(nf_before * 3.0, 0.0005);
        const bounds_before = audio.trimSilenceBounds(before_copy, thresh_before);
        const seg_before = if (bounds_before.end > bounds_before.start) before_copy[bounds_before.start..bounds_before.end] else before_copy;

        const t0 = nowNs(io);
        var rec_before = try adapter.transcribeDetailed(seg_before, .{ .language = "en" });
        defer rec_before.deinit();
        const ms_before = @as(f64, @floatFromInt(nowNs(io) - t0)) / 1e6;
        const before_dropped = Sensibility.shouldDropForEngine(rec_before.text, .{
            .average_log_probability = rec_before.metrics.average_log_probability,
            .minimum_token_probability = rec_before.metrics.minimum_token_probability,
        }, .whisper);
        const before_text = if (before_dropped) "" else std.mem.trim(u8, rec_before.text, " \t\r\n");
        const wer_before = try computeWer(allocator, meta.label, before_text);

        if (meta.whisper) {
            before_stats.whisper_wer_sum += wer_before;
            before_stats.whisper_n += 1;
        } else {
            before_stats.normal_wer_sum += wer_before;
            before_stats.normal_n += 1;
        }
        if (before_dropped) before_stats.dropped += 1;
        before_stats.total_audio_s += meta.duration_seconds;
        before_stats.total_decode_ms += ms_before;
        try before_stats.latencies_ms.append(allocator, ms_before);

        // AFTER: 80 Hz HPF + capped peakNormalize(0.95) + 15th-pct noise floor + squared threshold (noise_floor^2 * 9.0)
        const after_copy = try allocator.dupe(f32, decoded.samples);
        defer allocator.free(after_copy);
        const prepared = audio.prepareForAsr(after_copy, .{ .min_threshold = 0.0005 });
        const seg_after = if (prepared.samples.len > 0) prepared.samples else after_copy;

        const t1 = nowNs(io);
        var rec_after = try adapter.transcribeDetailed(seg_after, .{ .language = "en" });
        defer rec_after.deinit();
        const ms_after = @as(f64, @floatFromInt(nowNs(io) - t1)) / 1e6;
        const after_dropped = Sensibility.shouldDropForEngine(rec_after.text, .{
            .average_log_probability = rec_after.metrics.average_log_probability,
            .minimum_token_probability = rec_after.metrics.minimum_token_probability,
        }, .whisper);
        const after_text = if (after_dropped) "" else std.mem.trim(u8, rec_after.text, " \t\r\n");
        const wer_after = try computeWer(allocator, meta.label, after_text);

        if (meta.whisper) {
            after_stats.whisper_wer_sum += wer_after;
            after_stats.whisper_n += 1;
        } else {
            after_stats.normal_wer_sum += wer_after;
            after_stats.normal_n += 1;
        }
        if (after_dropped) after_stats.dropped += 1;
        after_stats.total_audio_s += meta.duration_seconds;
        after_stats.total_decode_ms += ms_after;
        try after_stats.latencies_ms.append(allocator, ms_after);

        std.debug.print("{s:<20} {s:<9} {s:<18} | {s:<18} {d:>5.2} | {s:<18} {d:>5.2} {d:>6.2} {d:>5.0}\n", .{
            meta.id,
            if (meta.whisper) "whispered" else "normal",
            truncate(meta.label, 18),
            truncate(before_text, 18),
            wer_before,
            truncate(after_text, 18),
            wer_after,
            rec_after.metrics.average_log_probability orelse -9.99,
            ms_after,
        });
    }

    const n_total = after_stats.normal_n + after_stats.whisper_n;
    if (n_total > 0) {
        const before_norm = before_stats.normal_wer_sum / @as(f64, @floatFromInt(@max(1, before_stats.normal_n)));
        const before_whisp = before_stats.whisper_wer_sum / @as(f64, @floatFromInt(@max(1, before_stats.whisper_n)));
        const before_all = (before_stats.normal_wer_sum + before_stats.whisper_wer_sum) / @as(f64, @floatFromInt(n_total));

        const after_norm = after_stats.normal_wer_sum / @as(f64, @floatFromInt(@max(1, after_stats.normal_n)));
        const after_whisp = after_stats.whisper_wer_sum / @as(f64, @floatFromInt(@max(1, after_stats.whisper_n)));
        const after_all = (after_stats.normal_wer_sum + after_stats.whisper_wer_sum) / @as(f64, @floatFromInt(n_total));

        const p50 = percentile(after_stats.latencies_ms.items, 0.50);
        const p95 = percentile(after_stats.latencies_ms.items, 0.95);
        const rtf = (after_stats.total_decode_ms / 1000.0) / after_stats.total_audio_s;

        std.debug.print("\nSnippets Summary ({d} clips, AirPods Max):\n", .{n_total});
        std.debug.print("  BEFORE (no norm + buggy RMS*3):  normal WER={d:.3} | whispered WER={d:.3} | overall WER={d:.3} | drops={d}\n", .{
            before_norm, before_whisp, before_all, before_stats.dropped,
        });
        std.debug.print("  AFTER  (norm + squared RMS^2*9): normal WER={d:.3} | whispered WER={d:.3} | overall WER={d:.3} | drops={d}\n", .{
            after_norm, after_whisp, after_all, after_stats.dropped,
        });
        std.debug.print("  Latency: p50={d:.1} ms | p95={d:.1} ms | RTF={d:.3}x ({d:.1}x realtime)\n\n", .{
            p50, p95, rtf, 1.0 / @max(rtf, 1e-6),
        });
    }

    // 1B. ./recording.raw
    const raw_candidates = [_]?[]const u8{ recording_raw_opt, "recording.raw", "../../recording.raw" };
    for (raw_candidates) |cand_opt| {
        const cand = cand_opt orelse continue;
        if (!fileExists(io, cand)) continue;
        const raw_bytes = try readAllBytes(allocator, io, cand);
        defer allocator.free(raw_bytes);
        const n_samples = raw_bytes.len / @sizeOf(f32);
        const samples = try allocator.alloc(f32, n_samples);
        defer allocator.free(samples);
        @memcpy(std.mem.sliceAsBytes(samples), raw_bytes[0 .. n_samples * @sizeOf(f32)]);
        const prepared = audio.prepareForAsr(samples, .{ .min_threshold = 0.0005 });
        const seg = if (prepared.samples.len > 0) prepared.samples else samples;

        const t0 = nowNs(io);
        var rec = try adapter.transcribeDetailed(seg, .{ .language = "en" });
        defer rec.deinit();
        const ms = @as(f64, @floatFromInt(nowNs(io) - t0)) / 1e6;
        const dur_s = @as(f64, @floatFromInt(n_samples)) / @as(f64, @floatFromInt(sample_rate));
        std.debug.print("recording.raw ({d:.2}s): decode={d:.1} ms | RTF={d:.3}x | avgLogP={?d:.3} | minP={?d:.3}\n  text: \"{s}\"\n\n", .{
            dur_s,
            ms,
            (ms / 1000.0) / dur_s,
            rec.metrics.average_log_probability,
            rec.metrics.minimum_token_probability,
            std.mem.trim(u8, rec.text, " \t\r\n"),
        });
        break;
    }

    // 1C. Optional LibriVox speeches
    if (speeches_dir) |sdir| {
        if (std.Io.Dir.cwd().openDir(io, sdir, .{ .iterate = true })) |opened| {
            var dir_s = opened;
            defer dir_s.close(io);
            std.debug.print("LibriVox Long-Form ({s}):\n", .{sdir});
            var sit = dir_s.iterate();
            while (try sit.next(io)) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".wav")) continue;
                const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ sdir, entry.name });
                defer allocator.free(path);
                const bytes = try readAllBytes(allocator, io, path);
                defer allocator.free(bytes);
                const decoded = try audio.wav.decode(allocator, bytes, sample_rate);
                defer decoded.deinit(allocator);
                const t0 = nowNs(io);
                var rec = try adapter.transcribeDetailed(decoded.samples, .{ .language = "en" });
                defer rec.deinit();
                const ms = @as(f64, @floatFromInt(nowNs(io) - t0)) / 1e6;
                const dur = decoded.source.seconds();
                std.debug.print("  {s:<32} {d:>5.1}s | decode={d:>6.1} ms | RTF={d:.3}x | {d} chars\n", .{
                    truncate(entry.name, 32), dur, ms, (ms / 1000.0) / @max(dur, 0.01), rec.text.len,
                });
            }
            std.debug.print("\n", .{});
        } else |_| {}
    }

    // Axis 2: Silence/Hum negative tests & Jarvis positive recall tests
    std.debug.print("### Axis 2: Jarvis Short-Command Recall & Silence/Hum Hallucination Rejection\n", .{});
    const NegCase = struct { name: []const u8, samples: []f32 };
    const n3s = sample_rate * 3;
    const silence = try allocator.alloc(f32, n3s);
    defer allocator.free(silence);
    @memset(silence, 0.0);

    const hum = try allocator.alloc(f32, n3s);
    defer allocator.free(hum);
    for (hum, 0..) |*s, idx| {
        const t = @as(f32, @floatFromInt(idx)) / @as(f32, @floatFromInt(sample_rate));
        s.* = 0.015 * @sin(2.0 * std.math.pi * 60.0 * t);
    }

    const noise = try allocator.alloc(f32, n3s);
    defer allocator.free(noise);
    var prng = std.Random.DefaultPrng.init(0x5eed1234);
    const rand = prng.random();
    for (noise) |*s| {
        s.* = (rand.float(f32) * 2.0 - 1.0) * 0.008;
    }

    const clicks = try allocator.alloc(f32, sample_rate * 2);
    defer allocator.free(clicks);
    @memset(clicks, 0.0);
    clicks[4000] = 0.25;
    clicks[4001] = -0.20;
    clicks[16000] = 0.30;

    const neg_cases = [_]NegCase{
        .{ .name = "3s digital silence", .samples = silence },
        .{ .name = "3s 60Hz hum (0.015)", .samples = hum },
        .{ .name = "3s white noise (0.008)", .samples = noise },
        .{ .name = "2s keyboard clicks", .samples = clicks },
    };

    var leaks: usize = 0;
    for (neg_cases) |nc| {
        var rec = try adapter.transcribeDetailed(nc.samples, .{ .language = "en" });
        defer rec.deinit();
        const raw = std.mem.trim(u8, rec.text, " \t\r\n");
        const dropped = Sensibility.shouldDropForEngine(raw, .{
            .average_log_probability = rec.metrics.average_log_probability,
            .minimum_token_probability = rec.metrics.minimum_token_probability,
        }, .whisper);
        const leaked = raw.len > 0 and !dropped;
        if (leaked) leaks += 1;
        std.debug.print("  [NEG] {s:<24} raw=\"{s}\" | logP={?d:.3} minP={?d:.3} | dropped={}\n", .{
            nc.name,
            truncate(raw, 24),
            rec.metrics.average_log_probability,
            rec.metrics.minimum_token_probability,
            dropped or raw.len == 0,
        });
    }
    std.debug.print("  Negative hallucination leaks: {d}/{d} ({d:.1}%)\n", .{
        leaks, neg_cases.len, @as(f64, @floatFromInt(leaks)) * 100.0 / @as(f64, @floatFromInt(neg_cases.len)),
    });

    if (jarvis_dir) |jdir| {
        var j_opened = std.Io.Dir.openDirAbsolute(io, jdir, .{ .iterate = true }) catch |err| {
            std.debug.print("  Jarvis dir unavailable ({s}): {}\n\n", .{ jdir, err });
            return;
        };
        defer j_opened.close(io);
        var files: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (files.items) |f| allocator.free(f);
            files.deinit(allocator);
        }
        var jit = j_opened.iterate();
        while (try jit.next(io)) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".wav")) {
                try files.append(allocator, try allocator.dupe(u8, entry.name));
            }
        }
        std.mem.sort([]u8, files.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);

        var false_drops_whisper: usize = 0;
        var false_drops_transducer: usize = 0;
        for (files.items) |fname| {
            const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ jdir, fname });
            defer allocator.free(path);
            const bytes = try readAllBytes(allocator, io, path);
            defer allocator.free(bytes);
            const decoded = try audio.wav.decode(allocator, bytes, sample_rate);
            defer decoded.deinit(allocator);
            audio.highPass80Hz(decoded.samples);
            _ = audio.peakNormalize(decoded.samples, 0.95);
            var rec = try adapter.transcribeDetailed(decoded.samples, .{ .language = "en" });
            defer rec.deinit();
            const raw = std.mem.trim(u8, rec.text, " \t\r\n");
            const conf: Sensibility.Confidence = .{
                .average_log_probability = rec.metrics.average_log_probability,
                .minimum_token_probability = rec.metrics.minimum_token_probability,
            };
            const drop_w = Sensibility.shouldDropForEngine(raw, conf, .whisper);
            const drop_t = Sensibility.shouldDropForEngine(raw, null, .transducer);
            if (drop_w) false_drops_whisper += 1;
            if (drop_t) false_drops_transducer += 1;
            std.debug.print("  [POS] {s:<16} text=\"{s:<16}\" | logP={?d:.3} minP={?d:.3} | drop(whisper)={} drop(rnnt)={}\n", .{
                fname, truncate(raw, 16), rec.metrics.average_log_probability, rec.metrics.minimum_token_probability, drop_w, drop_t,
            });
        }
        std.debug.print("  Short Jarvis false drops: whisper={d}/{d}, transducer={d}/{d}\n", .{
            false_drops_whisper, files.items.len, false_drops_transducer, files.items.len,
        });
    }
    std.debug.print("\n", .{});
}

fn runLlmAxis(allocator: std.mem.Allocator, io: std.Io, models_dir: []const u8, verbose: bool) !void {
    if (!has_llm) return;

    std.debug.print("### Axis 3: AI Prompting & Jarvis Postprocess + Head-to-Head LLM Comparison\n", .{});
    std.debug.print("{s:<36} {s:>7} {s:>7} {s:>8} {s:>8} {s:>8} {s:>7} {s:>7} {s:>7} {s:>6}\n", .{
        "Model", "Load ms", "RSS +MB", "Entity%", "Filler%", "Accept%", "p50 ms", "p95 ms", "KV hits", "Think!",
    });

    const conservative_system = Postprocess.conservative_system_prompt;
    const code_polish_system = Postprocess.code_polish_system_prompt;

    for (llm_candidates) |filename| {
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ models_dir, filename });
        defer allocator.free(path);
        if (!fileExists(io, path)) continue;

        const rss_before = rssMiB();
        const t_load = nowNs(io);
        var client = LlamaClient.init(allocator, .{
            .model_path = path,
            .n_ctx = 1024,
            .n_threads = 4,
        }) catch |err| {
            std.debug.print("{s:<36} LOAD FAILED: {}\n", .{ filename, err });
            continue;
        };
        const load_ms = @as(f64, @floatFromInt(nowNs(io) - t_load)) / 1e6;
        const rss_after = rssMiB();

        var total_entities: usize = 0;
        var kept_entities: usize = 0;
        var filler_cases: usize = 0;
        var filler_cleaned: usize = 0;
        var llm_calls: usize = 0;
        var llm_accepted: usize = 0;
        var think_leaks: usize = 0;
        var latencies: std.ArrayListUnmanaged(f64) = .empty;
        defer latencies.deinit(allocator);

        for (prompt_cases, 0..) |pc, case_idx| {
            const det = try Postprocess.deterministicDetailed(allocator, pc.input, pc.mode);
            defer allocator.free(det.text);

            var final_owned: ?[]u8 = null;
            defer if (final_owned) |f| allocator.free(f);

            const skip_llm = pc.mode == .conservative and det.resolved_correction;
            var case_elapsed_ms: f64 = 0;
            var case_valid: bool = true;
            var case_raw_gen: ?[]u8 = null;
            defer if (case_raw_gen) |g| allocator.free(g);

            const final_text: []const u8 = if (skip_llm) det.text else blk: {
                llm_calls += 1;
                const sys = if (pc.mode == .conservative or !pc.is_code) conservative_system else code_polish_system;
                const wrapped_user = try Postprocess.wrapTranscriptUserPrompt(allocator, det.text);
                defer allocator.free(wrapped_user);
                const max_tokens = Postprocess.boundedMaxTokens(det.text);
                const t0 = nowNs(io);
                const generated = client.generateChatWithin(sys, wrapped_user, max_tokens, Postprocess.llm_deadline_ms, null) catch {
                    case_valid = false;
                    break :blk det.text;
                };
                case_elapsed_ms = @as(f64, @floatFromInt(nowNs(io) - t0)) / 1e6;
                try latencies.append(allocator, case_elapsed_ms);
                case_raw_gen = generated;

                if (std.mem.indexOf(u8, generated, "<think>") != null or
                    std.mem.indexOf(u8, generated, "</think>") != null)
                {
                    think_leaks += 1;
                }

                const restored = try Postprocess.restoreProtectedCasingAlloc(allocator, det.text, generated);
                final_owned = restored;

                const valid = Postprocess.validateLlmOutputForMode(det.text, restored, pc.mode);
                case_valid = valid;
                if (valid) {
                    llm_accepted += 1;
                    break :blk std.mem.trim(u8, restored, " \t\r\n\"`");
                }
                break :blk det.text;
            };

            var missed_ent: ?[]const u8 = null;
            for (pc.expected_entities) |ent| {
                total_entities += 1;
                if (containsEntity(final_text, ent)) {
                    kept_entities += 1;
                } else {
                    missed_ent = ent;
                }
            }
            var has_filler_rem = false;
            if (pc.has_fillers) {
                filler_cases += 1;
                if (!containsFillerWord(final_text)) {
                    filler_cleaned += 1;
                } else {
                    has_filler_rem = true;
                }
            }
            if (verbose) {
                std.debug.print("  [#{d} {s}] {d:.1}ms valid={} skip={} miss={?s} fillerRem={}\n    det=\"{s}\"\n    gen=\"{s}\"\n    out=\"{s}\"\n", .{
                    case_idx,
                    filename,
                    case_elapsed_ms,
                    case_valid,
                    skip_llm,
                    missed_ent,
                    has_filler_rem,
                    det.text,
                    case_raw_gen orelse "(skipped)",
                    final_text,
                });
            }
        }

        const kv_hits = client.kv_prefix_hits;
        const kv_tokens = client.kv_prefix_tokens_saved;
        client.deinit();

        const entity_pct = @as(f64, @floatFromInt(kept_entities)) * 100.0 / @as(f64, @floatFromInt(@max(1, total_entities)));
        const filler_pct = @as(f64, @floatFromInt(filler_cleaned)) * 100.0 / @as(f64, @floatFromInt(@max(1, filler_cases)));
        const accept_pct = @as(f64, @floatFromInt(llm_accepted)) * 100.0 / @as(f64, @floatFromInt(@max(1, llm_calls)));
        const p50 = percentile(latencies.items, 0.50);
        const p95 = percentile(latencies.items, 0.95);

        std.debug.print("{s:<36} {d:>7.0} {d:>7.1} {d:>7.1}% {d:>7.1}% {d:>7.1}% {d:>7.1} {d:>7.1} {d:>4}({d}) {d:>6}\n", .{
            truncate(filename, 36),
            load_ms,
            @max(0.0, rss_after - rss_before),
            entity_pct,
            filler_pct,
            accept_pct,
            p50,
            p95,
            kv_hits,
            kv_tokens,
            think_leaks,
        });
    }
    std.debug.print("\n", .{});
}

fn runConcurrencyAxis(allocator: std.mem.Allocator, io: std.Io) !void {
    std.debug.print("### Axis 4: Concurrency Stress (Postprocess + Sensibility across 8 threads)\n", .{});
    const thread_count = 8;
    const iters_per_thread = 500;

    const Worker = struct {
        alloc: std.mem.Allocator,
        failures: std.atomic.Value(usize) = .init(0),

        fn run(self: *@This()) void {
            for (0..iters_per_thread) |k| {
                const pc = prompt_cases[k % prompt_cases.len];
                const res = Postprocess.deterministicDetailed(self.alloc, pc.input, pc.mode) catch {
                    _ = self.failures.fetchAdd(1, .monotonic);
                    continue;
                };
                defer self.alloc.free(res.text);
                if (!Postprocess.validateLlmOutputForMode(res.text, res.text, pc.mode)) {
                    _ = self.failures.fetchAdd(1, .monotonic);
                }
                if (Sensibility.shouldDropForEngine("yes please", null, .whisper)) {
                    _ = self.failures.fetchAdd(1, .monotonic);
                }
                if (Sensibility.shouldDropForEngine("okay", null, .transducer)) {
                    _ = self.failures.fetchAdd(1, .monotonic);
                }
                if (!Sensibility.shouldDropForEngine("Thanks for watching!", null, .whisper)) {
                    _ = self.failures.fetchAdd(1, .monotonic);
                }
            }
        }
    };

    var worker: Worker = .{ .alloc = allocator };
    var threads: [thread_count]std.Thread = undefined;
    const t0 = nowNs(io);
    for (&threads) |*th| {
        th.* = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    }
    for (&threads) |th| th.join();
    const elapsed_ms = @as(f64, @floatFromInt(nowNs(io) - t0)) / 1e6;
    const total_ops = thread_count * iters_per_thread;
    std.debug.print("  {d} threads x {d} ops = {d} ops in {d:.2} ms ({d:.0} ops/s) | failures={d}\n", .{
        thread_count,
        iters_per_thread,
        total_ops,
        elapsed_ms,
        @as(f64, @floatFromInt(total_ops)) / @max(elapsed_ms / 1000.0, 1e-6),
        worker.failures.load(.acquire),
    });
    if (worker.failures.load(.acquire) != 0) return error.ConcurrencyCheckFailed;
}

fn containsFillerWord(text: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n,.;:!?()[]{}<>\"'`—");
    var prev: ?[]const u8 = null;
    while (words.next()) |w| {
        const single = [_][]const u8{ "um", "uh", "erm", "hmm", "like" };
        for (single) |f| if (std.ascii.eqlIgnoreCase(w, f)) return true;
        if (prev) |p| {
            if (std.ascii.eqlIgnoreCase(p, "you") and std.ascii.eqlIgnoreCase(w, "know")) return true;
        }
        prev = w;
    }
    return false;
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
        if (std.ascii.isAlphanumeric(ch)) {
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

fn computeWer(allocator: std.mem.Allocator, reference: []const u8, hypothesis: []const u8) !f64 {
    const ref = try normalizeWords(allocator, reference);
    defer {
        for (ref) |w| allocator.free(w);
        allocator.free(ref);
    }
    const hyp = try normalizeWords(allocator, hypothesis);
    defer {
        for (hyp) |w| allocator.free(w);
        allocator.free(hyp);
    }
    if (ref.len == 0) return if (hyp.len == 0) 0.0 else 1.0;

    const cols = hyp.len + 1;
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
    return @as(f64, @floatFromInt(prev[hyp.len])) / @as(f64, @floatFromInt(ref.len));
}

fn percentile(values: []const f64, p: f64) f64 {
    if (values.len == 0) return 0;
    var copy: [256]f64 = undefined;
    const n = @min(values.len, copy.len);
    @memcpy(copy[0..n], values[0..n]);
    std.mem.sort(f64, copy[0..n], {}, std.sort.asc(f64));
    const idx_f = @ceil(p * @as(f64, @floatFromInt(n))) - 1.0;
    const idx: usize = @intFromFloat(std.math.clamp(idx_f, 0.0, @as(f64, @floatFromInt(n - 1))));
    return copy[idx];
}

fn truncate(s: []const u8, max_len: usize) []const u8 {
    if (s.len <= max_len) return s;
    return s[0..max_len];
}

fn containsEntity(haystack: []const u8, entity: []const u8) bool {
    var needs_exact_case = false;
    for (entity) |ch| {
        if (!std.ascii.isLower(ch)) {
            needs_exact_case = true;
            break;
        }
    }
    if (needs_exact_case) {
        return std.mem.indexOf(u8, haystack, entity) != null;
    }
    if (entity.len == 0 or entity.len > haystack.len) return false;
    var i: usize = 0;
    while (i + entity.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + entity.len], entity)) return true;
    }
    return false;
}
