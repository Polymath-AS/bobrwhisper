//! CLI for testing BobrWhisper

const std = @import("std");
const compat = @import("compat.zig");
const builtin = @import("builtin");
const asr = @import("asr");
const AudioCapture = @import("audio/AudioCapture.zig");
const audio_inspector_ui = @import("audio_inspector_ui.zig");
const audio_level = @import("audio/level.zig");
const audio_spectrum = @import("audio/spectrum.zig");
const audio_wav = @import("audio/wav.zig");
const recording_ui = @import("recording_ui.zig");
const snippet = @import("snippet.zig");
const tune = @import("tune.zig");
const simd = @import("audio/simd.zig");

const has_llm = builtin.os.tag == .macos;
const LlamaClient = if (has_llm) @import("llm/LlamaClient.zig") else void;
const WhisperCppAdapter = asr.WhisperCppAdapter;

pub const WhisperModel = enum {
    tiny,
    base,
    small,
    medium,
    large,
    large_turbo,

    pub fn filename(self: WhisperModel) []const u8 {
        return switch (self) {
            .tiny => "ggml-tiny.bin",
            .base => "ggml-base.bin",
            .small => "ggml-small.bin",
            .medium => "ggml-medium.bin",
            .large => "ggml-large-v3.bin",
            .large_turbo => "ggml-large-v3-turbo.bin",
        };
    }

    pub fn url(self: WhisperModel) []const u8 {
        const base = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/";
        return switch (self) {
            .tiny => base ++ "ggml-tiny.bin",
            .base => base ++ "ggml-base.bin",
            .small => base ++ "ggml-small.bin",
            .medium => base ++ "ggml-medium.bin",
            .large => base ++ "ggml-large-v3.bin",
            .large_turbo => base ++ "ggml-large-v3-turbo.bin",
        };
    }

    pub fn sizeDesc(self: WhisperModel) []const u8 {
        return switch (self) {
            .tiny => "75 MB",
            .base => "142 MB",
            .small => "466 MB",
            .medium => "1.5 GB",
            .large => "3.1 GB",
            .large_turbo => "809 MB",
        };
    }

    pub fn fromString(s: []const u8) ?WhisperModel {
        return std.meta.stringToEnum(WhisperModel, s);
    }

    pub fn getPath(self: WhisperModel, allocator: std.mem.Allocator) ![]const u8 {
        const home = compat.getenv("HOME") orelse "/tmp";
        return std.fmt.allocPrint(allocator, "{s}/.bobrwhisper/models/{s}", .{ home, self.filename() });
    }

    pub fn ensureDownloaded(self: WhisperModel, allocator: std.mem.Allocator) ![]const u8 {
        const path = try self.getPath(allocator);
        errdefer allocator.free(path);

        compat.accessAbsolute(path) catch {
            std.debug.print("Model '{s}' not found. Downloading ({s})...\n", .{ @tagName(self), self.sizeDesc() });
            try downloadWhisperModel(self, path);
        };

        return path;
    }
};

pub fn getVadModelPath(allocator: std.mem.Allocator) ?[]const u8 {
    const home = compat.getenv("HOME") orelse return null;
    const path = std.fmt.allocPrint(allocator, "{s}/.bobrwhisper/models/silero-v6.2.0.bin", .{home}) catch return null;

    compat.accessAbsolute(path) catch {
        allocator.free(path);
        return null;
    };

    return path;
}

pub const LlamaModel = enum {
    @"llama3.2-1b",
    @"llama3.2-3b",
    @"qwen2.5-0.5b",
    @"qwen2.5-1.5b",

    pub fn filename(self: LlamaModel) []const u8 {
        return switch (self) {
            .@"llama3.2-1b" => "llama-3.2-1b-q4_k_m.gguf",
            .@"llama3.2-3b" => "llama-3.2-3b-q4_k_m.gguf",
            .@"qwen2.5-0.5b" => "qwen2.5-0.5b-instruct-q4_k_m.gguf",
            .@"qwen2.5-1.5b" => "qwen2.5-1.5b-instruct-q4_k_m.gguf",
        };
    }

    pub fn url(self: LlamaModel) []const u8 {
        return switch (self) {
            .@"llama3.2-1b" => "https://huggingface.co/bartowski/Llama-3.2-1B-Instruct-GGUF/resolve/main/Llama-3.2-1B-Instruct-Q4_K_M.gguf",
            .@"llama3.2-3b" => "https://huggingface.co/bartowski/Llama-3.2-3B-Instruct-GGUF/resolve/main/Llama-3.2-3B-Instruct-Q4_K_M.gguf",
            .@"qwen2.5-0.5b" => "https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/main/qwen2.5-0.5b-instruct-q4_k_m.gguf",
            .@"qwen2.5-1.5b" => "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/main/qwen2.5-1.5b-instruct-q4_k_m.gguf",
        };
    }

    pub fn sizeDesc(self: LlamaModel) []const u8 {
        return switch (self) {
            .@"llama3.2-1b" => "700 MB",
            .@"llama3.2-3b" => "2.0 GB",
            .@"qwen2.5-0.5b" => "400 MB",
            .@"qwen2.5-1.5b" => "1.1 GB",
        };
    }

    pub fn fromString(s: []const u8) ?LlamaModel {
        return std.meta.stringToEnum(LlamaModel, s);
    }

    pub fn getPath(self: LlamaModel, allocator: std.mem.Allocator) ![]const u8 {
        const home = compat.getenv("HOME") orelse "/tmp";
        return std.fmt.allocPrint(allocator, "{s}/.bobrwhisper/models/{s}", .{ home, self.filename() });
    }

    pub fn ensureDownloaded(self: LlamaModel, allocator: std.mem.Allocator) ![]const u8 {
        const path = try self.getPath(allocator);
        errdefer allocator.free(path);

        compat.accessAbsolute(path) catch {
            std.debug.print("LLM '{s}' not found. Downloading ({s})...\n", .{ @tagName(self), self.sizeDesc() });
            try downloadLlamaModel(self, path);
        };

        return path;
    }
};

fn downloadWhisperModel(model: WhisperModel, dest_path: []const u8) !void {
    try downloadFile(model.url(), dest_path);
}

fn downloadLlamaModel(model: LlamaModel, dest_path: []const u8) !void {
    try downloadFile(model.url(), dest_path);
}

fn setupMetalResources(allocator: std.mem.Allocator) void {
    // Skip if already set
    if (compat.getenv("GGML_METAL_PATH_RESOURCES") != null) return;

    // Get executable path and derive ../share from it
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_path = buf[0..(std.process.executablePath(compat.io(), &buf) catch return)];

    const exe_dir = std.fs.path.dirname(exe_path) orelse return;
    const share_path_slice = std.fmt.allocPrint(allocator, "{s}/../share\x00", .{exe_dir}) catch return;
    defer allocator.free(share_path_slice);
    const share_path: [*:0]const u8 = @ptrCast(share_path_slice.ptr);

    // Verify the shader file exists
    const metal_path = std.fmt.allocPrint(allocator, "{s}/ggml-metal.metal", .{share_path_slice[0 .. share_path_slice.len - 1]}) catch return;
    defer allocator.free(metal_path);

    compat.accessAbsolute(metal_path) catch return;

    // Set env var for ggml via extern C
    _ = setenv("GGML_METAL_PATH_RESOURCES", share_path, 0);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

fn readFileAll(file: std.Io.File, buffer: []u8) !void {
    var io_buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(compat.io(), &io_buffer);
    try reader.interface.readSliceAll(buffer);
}

fn downloadFile(url: []const u8, dest_path: []const u8) !void {
    const dir_path = std.fs.path.dirname(dest_path) orelse return error.InvalidPath;
    std.Io.Dir.createDirAbsolute(compat.io(), dir_path, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    var child = try std.process.spawn(compat.io(), .{
        .argv = &.{
            "curl",
            "-L",
            "--progress-bar",
            "-o",
            dest_path,
            url,
        },
    });
    _ = try child.wait(compat.io());
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    // Auto-detect Metal shader path if not set
    setupMetalResources(allocator);

    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);

    if (args.len < 2) {
        printUsage();
        return;
    }

    const command = args[1];

    if (std.mem.eql(u8, command, "transcribe")) {
        try transcribeCommand(allocator, args[2..]);
    } else if (std.mem.eql(u8, command, "transcribe-raw")) {
        try transcribeRawCommand(allocator, args[2..]);
    } else if (std.mem.eql(u8, command, "record")) {
        try recordCommand(init, args[2..]);
    } else if (std.mem.eql(u8, command, "inspect-audio")) {
        try inspectAudioCommand(init, args[2..]);
    } else if (std.mem.eql(u8, command, "snippet")) {
        try snippet.run(init, args[2..]);
    } else if (std.mem.eql(u8, command, "tune")) {
        try tune.run(allocator, args[2..]);
    } else if (std.mem.eql(u8, command, "live")) {
        try liveCommand(allocator, args[2..]);
    } else if (std.mem.eql(u8, command, "models")) {
        try modelsCommand(allocator);
    } else if (std.mem.eql(u8, command, "languages")) {
        languagesCommand();
    } else if (std.mem.eql(u8, command, "test-whisper")) {
        try testWhisperCommand(allocator, args[2..]);
    } else if (std.mem.eql(u8, command, "help")) {
        printUsage();
    } else {
        std.debug.print("Unknown command: {s}\n", .{command});
        printUsage();
    }
}

fn printUsage() void {
    const usage =
        \\BobrWhisper CLI - Local voice-to-text
        \\
        \\Usage: bobrwhisper-cli <command> [options]
        \\
        \\Commands:
        \\  live [--format] [model]         Live transcription (auto-downloads model)
        \\  transcribe <model> <audio.wav>  Transcribe a WAV file
        \\  transcribe-raw <model> <file>   Transcribe raw f32 audio
        \\  record [secs] [--no-inspect]    Record raw audio, then review pipeline stages
        \\  inspect-audio <wav|raw>         Compare raw, normalized, and Whisper-input spectrograms
        \\  snippet [options]               Record a labeled snippet with a live spectrogram
        \\  tune [options]                  Run snippets through VAD presets, report WER vs. ground truth
        \\  test-whisper [model] [--whisper-mode]  Record until 'q', then transcribe (debug)
        \\  models                          List available models
        \\  languages                       List supported languages
        \\  help                            Show this help
        \\
        \\Whisper Models (auto-downloaded on first use):
        \\  tiny   (75 MB)   - Fastest, lower accuracy
        \\  base   (142 MB)  - Fast, decent accuracy
        \\  small  (466 MB)  - Good balance (default, recommended)
        \\  medium (1.5 GB)  - High accuracy
        \\  large       (3.1 GB)  - Best accuracy
        \\  large_turbo (809 MB)  - Near-large accuracy, ~4x faster
        \\
        \\LLM Models (for --format, auto-downloaded):
        \\  llama3.2-1b  (700 MB)  - Fast, good quality (default, recommended)
        \\  llama3.2-3b  (2.0 GB)  - Better quality
        \\  qwen2.5-0.5b (400 MB)  - Fastest, basic formatting
        \\  qwen2.5-1.5b (1.1 GB)  - Balanced
        \\
        \\Options:
        \\  --format [llm-model]            Clean up transcription with local LLM
        \\  --no-inspect                    Skip the post-recording spectrogram review
        \\
        \\Examples:
        \\  bobrwhisper-cli live            # Uses small whisper model
        \\  bobrwhisper-cli live tiny       # Uses tiny model (faster, less accurate)
        \\  bobrwhisper-cli live --format   # With LLM formatting (llama3.2-1b)
        \\  bobrwhisper-cli live --format qwen2.5-0.5b  # Faster LLM
        \\
    ;
    std.debug.print("{s}", .{usage});
}

fn transcribeCommand(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 2) {
        std.debug.print("Usage: bobrwhisper-cli transcribe <model_path> <audio.wav>\n", .{});
        return;
    }

    const model_path = args[0];
    const audio_path = args[1];

    const vad_path = getVadModelPath(allocator);
    defer if (vad_path) |p| allocator.free(p);

    std.debug.print("Loading model: {s}\n", .{model_path});
    if (vad_path != null) std.debug.print("VAD: enabled\n", .{});

    var transcriber = try WhisperCppAdapter.init(allocator, .{
        .model_path = model_path,
        .language = "en",
        .n_threads = 4,
        .vad_enabled = vad_path != null,
        .vad_model_path = vad_path,
    });
    defer transcriber.deinit();

    std.debug.print("Loading audio: {s}\n", .{audio_path});

    // Load WAV file
    const samples = try loadWavFile(allocator, audio_path);
    defer allocator.free(samples);

    std.debug.print("Transcribing {d} samples...\n", .{samples.len});

    const text = try transcriber.transcribe(samples);
    defer allocator.free(text);

    std.debug.print("\n--- Transcription ---\n{s}\n", .{text});
}

fn transcribeRawCommand(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 2) {
        std.debug.print("Usage: bobrwhisper-cli transcribe-raw <model_path> <audio.raw>\n", .{});
        return;
    }

    const model_path = args[0];
    const audio_path = args[1];

    const vad_path = getVadModelPath(allocator);
    defer if (vad_path) |p| allocator.free(p);

    std.debug.print("Loading model: {s}\n", .{model_path});
    if (vad_path != null) std.debug.print("VAD: enabled\n", .{});

    var transcriber = try WhisperCppAdapter.init(allocator, .{
        .model_path = model_path,
        .language = "en",
        .n_threads = 4,
        .vad_enabled = vad_path != null,
        .vad_model_path = vad_path,
    });
    defer transcriber.deinit();

    std.debug.print("Loading raw audio: {s}\n", .{audio_path});

    const file = try std.Io.Dir.cwd().openFile(compat.io(), audio_path, .{});
    defer file.close(compat.io());

    const stat = try file.stat(compat.io());
    const num_samples = stat.size / @sizeOf(f32);

    const samples = try allocator.alloc(f32, num_samples);
    defer allocator.free(samples);

    const bytes = std.mem.sliceAsBytes(samples);
    try readFileAll(file, bytes);

    std.debug.print("Transcribing {d} samples ({d:.2}s)...\n", .{
        samples.len,
        @as(f64, @floatFromInt(samples.len)) / 16000.0,
    });

    const text = try transcriber.transcribe(samples);
    defer allocator.free(text);

    std.debug.print("\n--- Transcription ---\n{s}\n", .{text});
}

fn recordCommand(init: std.process.Init, args: []const []const u8) !void {
    const allocator = init.gpa;
    var duration_secs: u64 = 5;
    var duration_set = false;
    var show_inspector = true;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--no-inspect")) {
            show_inspector = false;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            std.debug.print("Unknown record option: {s}\n", .{arg});
            return error.InvalidArgument;
        } else if (!duration_set) {
            duration_secs = try std.fmt.parseInt(u64, arg, 10);
            duration_set = true;
        } else {
            std.debug.print("Unexpected record argument: {s}\n", .{arg});
            return error.InvalidArgument;
        }
    }

    std.debug.print("Recording for {d} seconds...\n", .{duration_secs});
    std.debug.print("(Press Ctrl+C to stop early)\n", .{});

    var audio = try AudioCapture.init(allocator);
    defer audio.deinit();

    try audio.start();

    recording_ui.run(init, audioLevelSource(&audio), .{ .duration_secs = duration_secs }) catch |err| {
        std.debug.print("Live spectrogram unavailable ({}); using compact level meter.\n", .{err});
        try recordFixedFallback(&audio, duration_secs);
    };

    audio.stop();

    const samples = audio.getSamples();
    std.debug.print("Recorded {d} samples ({d:.2}s)\n", .{
        samples.len,
        @as(f64, @floatFromInt(samples.len)) / 16000.0,
    });

    const output_path = "recording.raw";
    {
        const file = try std.Io.Dir.cwd().createFile(compat.io(), output_path, .{});
        defer file.close(compat.io());
        try file.writeStreamingAll(compat.io(), std.mem.sliceAsBytes(samples));
    }

    std.debug.print("Saved raw audio to: {s}\n", .{output_path});
    if (show_inspector and samples.len > 0) {
        std.debug.print("Opening raw/normalized/Whisper-input review...\n", .{});
        inspectAudioData(init, output_path, samples, 16000, 16000, 1) catch |err| {
            // Recording and persistence have already succeeded. A missing TTY
            // should not turn a scripted capture into a failed command.
            std.debug.print("Post-recording spectrogram unavailable ({}). Reopen with `inspect-audio {s}`.\n", .{ err, output_path });
        };
    }
}

fn audioLevelSource(audio: *AudioCapture) recording_ui.Source {
    return .{ .context = audio, .readFn = readAudioLevel };
}

fn readAudioLevel(context: *anyopaque, samples: *[recording_ui.analysis_sample_count]f32) recording_ui.Reading {
    const audio: *AudioCapture = @ptrCast(@alignCast(context));
    const snapshot = audio.readLatestSamples(samples);
    return .{
        .rms = snapshot.rms,
        .peak = snapshot.peak,
        .noise_floor = snapshot.noise_floor,
        .sample_count = snapshot.sample_count,
        .copied_samples = snapshot.copied_samples,
        .sample_rate_hz = @floatCast(audio.sample_rate),
    };
}

fn recordFixedFallback(audio: *AudioCapture, duration_secs: u64) !void {
    const total_ns = std.math.mul(u64, duration_secs, std.time.ns_per_s) catch std.math.maxInt(u64);
    const tick_ns: u64 = 100 * std.time.ns_per_ms;
    var elapsed_ns: u64 = 0;
    while (elapsed_ns < total_ns) {
        compat.sleepNanoseconds(@min(tick_ns, total_ns - elapsed_ns));
        elapsed_ns += @min(tick_ns, total_ns - elapsed_ns);
        const rms = audio.getAudioLevel();
        const sample_count = audio.getSampleCount();
        const bar_len: usize = @intFromFloat(@min(rms * 200.0, 40.0));
        var bar: [40]u8 = [_]u8{'.'} ** 40;
        @memset(bar[0..bar_len], '#');
        std.debug.print("\r  level [{s}] {d:.4} samples={d}    ", .{ &bar, rms, sample_count });
    }
    std.debug.print("\n", .{});
}

const LoadedInspectionAudio = struct {
    samples: []f32,
    sample_rate: u32,
    source_sample_rate: u32,
    source_channels: u16,

    fn deinit(self: LoadedInspectionAudio, allocator: std.mem.Allocator) void {
        allocator.free(self.samples);
    }
};

fn inspectAudioCommand(init: std.process.Init, args: []const []const u8) !void {
    const allocator = init.gpa;
    if (args.len == 0) {
        std.debug.print("Usage: bobrwhisper-cli inspect-audio <audio.wav|audio.raw> [--sample-rate <hz>]\n", .{});
        return;
    }

    const path = args[0];
    var raw_sample_rate: u32 = 16000;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--sample-rate")) {
            index += 1;
            if (index >= args.len) return error.MissingSampleRate;
            raw_sample_rate = try std.fmt.parseInt(u32, args[index], 10);
            if (raw_sample_rate == 0) return error.InvalidSampleRate;
        } else {
            std.debug.print("Unknown inspect-audio option: {s}\n", .{args[index]});
            return error.InvalidArgument;
        }
    }

    const loaded = try loadInspectionAudio(allocator, path, raw_sample_rate);
    defer loaded.deinit(allocator);
    try inspectAudioData(
        init,
        path,
        loaded.samples,
        loaded.sample_rate,
        loaded.source_sample_rate,
        loaded.source_channels,
    );
}

fn inspectAudioData(
    init: std.process.Init,
    path: []const u8,
    samples: []const f32,
    sample_rate: u32,
    source_sample_rate: u32,
    source_channels: u16,
) !void {
    const allocator = init.gpa;
    if (samples.len == 0) return error.NoAudioData;

    const raw_level = audio_level.measure(samples);
    const normalized = try allocator.dupe(f32, samples);
    defer allocator.free(normalized);
    const gain = audio_level.peakNormalize(normalized, 0.95);
    const normalized_level = audio_level.measure(normalized);

    // Keep this identical to App.prepareSegment: normalization happens first,
    // then edge silence is measured and removed before Whisper receives audio.
    const noise_floor = AudioCapture.computeNoiseFloor(normalized);
    const trim_threshold = @max(noise_floor * 3.0, 0.0005);
    const bounds = AudioCapture.trimSilenceBounds(normalized, trim_threshold);
    const bounded = normalized[bounds.start..bounds.end];
    const whisper_samples = if (bounded.len > 0) bounded else normalized;
    const whisper_offset = if (bounded.len > 0) bounds.start else 0;

    const raw_columns = try audio_spectrum.analyzeAlloc(allocator, samples);
    defer allocator.free(raw_columns);
    const normalized_columns = try audio_spectrum.analyzeAlloc(allocator, normalized);
    defer allocator.free(normalized_columns);
    const whisper_columns = try audio_spectrum.analyzeAlloc(allocator, whisper_samples);
    defer allocator.free(whisper_columns);

    const retained_percent = @as(f64, @floatFromInt(whisper_samples.len)) /
        @as(f64, @floatFromInt(samples.len)) * 100.0;
    const raw_detail = try std.fmt.allocPrint(allocator, "peak {d:.4}  rms {d:.4}", .{ raw_level.peak, raw_level.rms });
    defer allocator.free(raw_detail);
    const normalized_detail = try std.fmt.allocPrint(allocator, "gain {d:.2}x  peak {d:.4}  rms {d:.4}", .{
        gain,
        normalized_level.peak,
        normalized_level.rms,
    });
    defer allocator.free(normalized_detail);
    const whisper_detail = try std.fmt.allocPrint(allocator, "edge trim  retained {d:.1}%", .{retained_percent});
    defer allocator.free(whisper_detail);

    const inspection: audio_inspector_ui.Inspection = .{
        .path = path,
        .sample_rate = sample_rate,
        .source_sample_rate = source_sample_rate,
        .source_channels = source_channels,
        .total_samples = samples.len,
        .raw_level = .{ .peak = raw_level.peak, .rms = raw_level.rms },
        .normalized_level = .{ .peak = normalized_level.peak, .rms = normalized_level.rms },
        .gain = gain,
        .noise_floor = noise_floor,
        .trim_threshold = trim_threshold,
        .trim_start = bounds.start,
        .trim_end = bounds.end,
        .stages = .{
            .{
                .kind = .raw,
                .name = "RAW / PIPELINE INPUT",
                .detail = raw_detail,
                .columns = raw_columns,
                .offset_samples = 0,
                .sample_count = samples.len,
            },
            .{
                .kind = .normalized,
                .name = "PEAK NORMALIZED",
                .detail = normalized_detail,
                .columns = normalized_columns,
                .offset_samples = 0,
                .sample_count = normalized.len,
            },
            .{
                .kind = .whisper_input,
                .name = "WHISPER INPUT",
                .detail = whisper_detail,
                .columns = whisper_columns,
                .offset_samples = whisper_offset,
                .sample_count = whisper_samples.len,
            },
        },
    };

    try audio_inspector_ui.run(init, &inspection);
}

fn loadInspectionAudio(
    allocator: std.mem.Allocator,
    path: []const u8,
    raw_sample_rate: u32,
) !LoadedInspectionAudio {
    const file = try std.Io.Dir.cwd().openFile(compat.io(), path, .{});
    defer file.close(compat.io());
    const stat = try file.stat(compat.io());
    const byte_count = std.math.cast(usize, stat.size) orelse return error.FileTooLarge;

    const extension = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(extension, ".wav")) {
        const bytes = try allocator.alloc(u8, byte_count);
        defer allocator.free(bytes);
        try readFileAll(file, bytes);

        const decoded = try audio_wav.decode(allocator, bytes, 16000);
        return .{
            .samples = decoded.samples,
            .sample_rate = decoded.sample_rate,
            .source_sample_rate = decoded.source.sample_rate,
            .source_channels = decoded.source.channels,
        };
    }

    if (byte_count % @sizeOf(f32) != 0) return error.InvalidRawAudioSize;
    const samples = try allocator.alloc(f32, byte_count / @sizeOf(f32));
    errdefer allocator.free(samples);
    try readFileAll(file, std.mem.sliceAsBytes(samples));
    return .{
        .samples = samples,
        .sample_rate = raw_sample_rate,
        .source_sample_rate = raw_sample_rate,
        .source_channels = 1,
    };
}

fn liveCommand(allocator: std.mem.Allocator, args: []const []const u8) !void {
    // Parse args - defaults match macOS app
    var use_format = false;
    var selected_whisper: WhisperModel = .small;
    var selected_llm: LlamaModel = .@"llama3.2-1b";
    var expect_llm_model = false;

    for (args) |arg| {
        if (expect_llm_model) {
            selected_llm = LlamaModel.fromString(arg) orelse {
                std.debug.print("Unknown LLM model: {s}\n", .{arg});
                std.debug.print("Available: llama3.2-1b, llama3.2-3b, qwen2.5-0.5b, qwen2.5-1.5b\n", .{});
                return;
            };
            expect_llm_model = false;
        } else if (std.mem.eql(u8, arg, "--format")) {
            use_format = true;
            expect_llm_model = true;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            selected_whisper = WhisperModel.fromString(arg) orelse {
                std.debug.print("Unknown model: {s}\n", .{arg});
                std.debug.print("Available: tiny, base, small, medium, large\n", .{});
                return;
            };
        }
    }

    std.debug.print("Live transcription mode\n", .{});
    if (use_format) {
        std.debug.print("LLM formatting: enabled ({s})\n", .{@tagName(selected_llm)});
    }

    const model_path = selected_whisper.ensureDownloaded(allocator) catch |err| {
        std.debug.print("Failed to get whisper model: {}\n", .{err});
        return;
    };
    defer allocator.free(model_path);

    const vad_path = getVadModelPath(allocator);
    defer if (vad_path) |p| allocator.free(p);

    std.debug.print("Loading whisper model: {s}\n", .{model_path});
    if (vad_path != null) std.debug.print("VAD: enabled\n", .{});

    var transcriber = WhisperCppAdapter.init(allocator, .{
        .model_path = model_path,
        .language = "en",
        .n_threads = 4,
        .vad_enabled = vad_path != null,
        .vad_model_path = vad_path,
    }) catch |err| {
        std.debug.print("Failed to load whisper model: {}\n", .{err});
        return;
    };
    defer transcriber.deinit();

    // Load LLM if formatting enabled
    var llama: ?if (has_llm) LlamaClient else void = if (has_llm) null else {};
    if (has_llm and use_format) {
        const llm_model_path = selected_llm.ensureDownloaded(allocator) catch |err| {
            std.debug.print("Failed to get LLM model: {} (continuing without formatting)\n", .{err});
            return;
        };
        defer allocator.free(llm_model_path);

        std.debug.print("Loading LLM: {s}\n", .{llm_model_path});
        if (LlamaClient.init(allocator, .{
            .model_path = llm_model_path,
            .n_ctx = 512,
            .n_threads = 4,
        })) |l| {
            llama = l;
        } else |err| {
            std.debug.print("Failed to load LLM: {} (continuing without formatting)\n", .{err});
        }
    }
    defer if (has_llm) {
        if (llama) |*l| l.deinit();
    };

    std.debug.print("Models loaded. Starting audio capture...\n", .{});
    std.debug.print("Speak now! (Ctrl+C to stop)\n\n", .{});

    var audio = try AudioCapture.init(allocator);
    defer audio.deinit();

    try audio.start();

    const sample_rate: usize = 16000;
    const chunk_samples: usize = sample_rate * 2; // 2s chunks
    const overlap_samples: usize = sample_rate / 2; // 0.5s overlap for context
    const stdout_file = std.Io.File.stdout();
    const io = compat.io();

    var last_end: usize = 0;

    while (true) {
        compat.sleepNanoseconds(100 * std.time.ns_per_ms);

        const sample_count = audio.getSampleCount();
        if (sample_count < last_end + chunk_samples) continue;

        // Copy only new samples (plus overlap) instead of the entire buffer
        const copy_from = if (last_end > overlap_samples) last_end - overlap_samples else 0;
        const result = audio.copySamplesFrom(allocator, copy_from) catch continue;
        defer allocator.free(result.samples);

        const text = transcriber.transcribe(result.samples) catch |err| {
            std.debug.print("\rError: {}\n", .{err});
            last_end = result.total;
            continue;
        };
        defer allocator.free(text);

        const trimmed = std.mem.trim(u8, text, " \t\n");
        if (trimmed.len > 0 and !isHallucination(trimmed)) {
            // Format with LLM if available
            if (has_llm) {
                if (llama) |*l| {
                    const formatted = l.formatTranscript(trimmed) catch {
                        stdout_file.writeStreamingAll(io, trimmed) catch {};
                        stdout_file.writeStreamingAll(io, "\n") catch {};
                        last_end = result.total;
                        continue;
                    };
                    defer allocator.free(formatted);
                    const fmt_trimmed = std.mem.trim(u8, formatted, " \t\n");
                    stdout_file.writeStreamingAll(io, fmt_trimmed) catch {};
                } else {
                    stdout_file.writeStreamingAll(io, trimmed) catch {};
                }
            } else {
                stdout_file.writeStreamingAll(io, trimmed) catch {};
            }
            stdout_file.writeStreamingAll(io, "\n") catch {};
        }

        last_end = result.total;
    }
}

fn testWhisperCommand(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var selected_model: WhisperModel = .small;
    var whisper_mode = false;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--whisper-mode")) {
            whisper_mode = true;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            selected_model = WhisperModel.fromString(arg) orelse {
                std.debug.print("Unknown model: {s}\n", .{arg});
                std.debug.print("Available: tiny, base, small, medium, large, large_turbo\n", .{});
                return;
            };
        }
    }

    std.debug.print("test-whisper: model={s}, whisper_mode={}\n", .{ @tagName(selected_model), whisper_mode });

    const model_path = selected_model.ensureDownloaded(allocator) catch |err| {
        std.debug.print("Failed to get model: {}\n", .{err});
        return;
    };
    defer allocator.free(model_path);

    const vad_path = getVadModelPath(allocator);
    defer if (vad_path) |p| allocator.free(p);

    std.debug.print("Loading model: {s}\n", .{model_path});
    if (vad_path != null) std.debug.print("VAD: enabled\n", .{});

    var transcriber = WhisperCppAdapter.init(allocator, .{
        .model_path = model_path,
        .language = "en",
        .n_threads = 4,
        .vad_enabled = vad_path != null,
        .vad_model_path = vad_path,
        .vad_threshold = if (whisper_mode) 0.3 else 0.5,
        .vad_min_speech_ms = 100,
        .vad_min_silence_ms = if (whisper_mode) 200 else 100,
        .vad_speech_pad_ms = 150,
    }) catch |err| {
        std.debug.print("Failed to load model: {}\n", .{err});
        return;
    };
    defer transcriber.deinit();

    std.debug.print("Model loaded. Starting recording...\n", .{});
    std.debug.print("Press 'q' then Enter to stop and transcribe.\n\n", .{});

    var audio = try AudioCapture.init(allocator);
    defer audio.deinit();

    try audio.start();
    try snippet.recordUntilQ(&audio);

    std.debug.print("\n\nStopping recording...\n", .{});
    audio.stop();

    const samples = audio.getSamples();
    const duration_s = @as(f64, @floatFromInt(samples.len)) / 16000.0;
    std.debug.print("Recorded {d} samples ({d:.2}s)\n", .{ samples.len, duration_s });

    if (samples.len == 0) {
        std.debug.print("No audio recorded.\n", .{});
        return;
    }

    // Compute and log noise floor + trim info
    const noise_floor = AudioCapture.computeNoiseFloor(samples);
    const trim_threshold = @max(noise_floor * 3.0, 0.0005);
    std.debug.print("\nDiagnostics:\n", .{});
    std.debug.print("  noise floor (RMS of first 0.5s): {d:.6}\n", .{noise_floor});
    std.debug.print("  trim threshold (3x floor, min 0.0005): {d:.6}\n", .{trim_threshold});
    std.debug.print("  whisper_mode: {}\n", .{whisper_mode});

    const bounds = AudioCapture.trimSilenceBounds(samples, trim_threshold);
    const trimmed = samples[bounds.start..bounds.end];
    const trimmed_pct = @as(f32, @floatFromInt(samples.len - trimmed.len)) / @as(f32, @floatFromInt(samples.len)) * 100.0;
    std.debug.print("  trim bounds: [{d}..{d}] of {d} ({d:.1}% trimmed)\n", .{ bounds.start, bounds.end, samples.len, trimmed_pct });

    const segment = if (trimmed.len > 0) trimmed else samples;
    std.debug.print("  transcribing {d} samples ({d:.2}s)\n\n", .{
        segment.len,
        @as(f64, @floatFromInt(segment.len)) / 16000.0,
    });

    // Also save raw audio for replay
    const output_path = "test-whisper.raw";
    const file = try std.Io.Dir.cwd().createFile(compat.io(), output_path, .{});
    defer file.close(compat.io());
    try file.writeStreamingAll(compat.io(), std.mem.sliceAsBytes(samples));
    std.debug.print("Raw audio saved to: {s} (replay with: bobrwhisper-cli transcribe-raw <model> {s})\n\n", .{ output_path, output_path });

    // Transcribe
    std.debug.print("Transcribing...\n", .{});
    const text = transcriber.transcribe(segment) catch |err| {
        std.debug.print("Transcription failed: {}\n", .{err});
        return;
    };
    defer allocator.free(text);

    const result = std.mem.trim(u8, text, " \t\n");
    std.debug.print("\n--- Transcription ---\n{s}\n", .{result});

    if (result.len == 0) {
        std.debug.print("\n(empty result - whisper returned nothing)\n", .{});
    }
}

fn isHallucination(text: []const u8) bool {
    const hallucinations = [_][]const u8{
        "you",
        "Thank you.",
        "Thanks for watching!",
        "Thanks for watching.",
        "Thank you for watching.",
        "Thank you for watching!",
        "Bye.",
        "Bye!",
        "[BLANK_AUDIO]",
        "(silence)",
        "...",
    };
    for (hallucinations) |h| {
        if (std.ascii.eqlIgnoreCase(text, h)) return true;
    }
    return false;
}

fn modelsCommand(allocator: std.mem.Allocator) !void {
    _ = allocator;

    const models =
        \\Whisper Models (download to ~/.bobrwhisper/models/):
        \\
        \\  tiny    (75 MB)   - Fastest, lower accuracy
        \\  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny.bin
        \\
        \\  base    (142 MB)  - Fast, decent accuracy
        \\  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.bin
        \\
        \\  small   (466 MB)  - Good balance (recommended)
        \\  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.bin
        \\
        \\  medium  (1.5 GB)  - High accuracy
        \\  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-medium.bin
        \\
        \\  large       (3.1 GB)  - Best accuracy
        \\  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3.bin
        \\
        \\  large_turbo (809 MB)  - Near-large accuracy, ~4x faster
        \\  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin
        \\
        \\Download example:
        \\  mkdir -p ~/.bobrwhisper/models
        \\  curl -L -o ~/.bobrwhisper/models/ggml-small.bin \
        \\    https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.bin
        \\
    ;
    std.debug.print("{s}", .{models});
}

fn languagesCommand() void {
    std.debug.print("Supported languages ({d}):\n\n", .{WhisperCppAdapter.getSupportedLanguages().len});

    for (WhisperCppAdapter.getSupportedLanguages(), 0..) |lang, i| {
        std.debug.print("{s:>4}", .{lang});
        if ((i + 1) % 10 == 0) {
            std.debug.print("\n", .{});
        } else {
            std.debug.print(" ", .{});
        }
    }
    std.debug.print("\n", .{});
}

fn loadWavFile(allocator: std.mem.Allocator, path: []const u8) ![]f32 {
    const file = try std.Io.Dir.cwd().openFile(compat.io(), path, .{});
    defer file.close(compat.io());

    var header: [44]u8 = undefined;
    try readFileAll(file, &header);

    if (!std.mem.eql(u8, header[0..4], "RIFF") or !std.mem.eql(u8, header[8..12], "WAVE")) {
        return error.InvalidWavFile;
    }

    const channels: u16 = std.mem.readInt(u16, header[22..24], .little);
    const sample_rate: u32 = std.mem.readInt(u32, header[24..28], .little);
    const bits_per_sample: u16 = std.mem.readInt(u16, header[34..36], .little);

    std.debug.print("WAV: {d}Hz, {d}ch, {d}bit\n", .{ sample_rate, channels, bits_per_sample });

    if (bits_per_sample != 16) {
        std.debug.print("Warning: Only 16-bit WAV supported, got {d}-bit\n", .{bits_per_sample});
        return error.UnsupportedBitDepth;
    }

    const data_size: u32 = std.mem.readInt(u32, header[40..44], .little);
    const num_samples = data_size / (@as(u32, channels) * 2);
    const frame_bytes = @as(usize, channels) * 2;

    // Read entire audio data block at once instead of per-sample
    const raw = try allocator.alloc(u8, data_size);
    defer allocator.free(raw);
    try readFileAll(file, raw);

    const samples = try allocator.alloc(f32, num_samples);
    errdefer allocator.free(samples);

    simd.dequantizeFromI16(raw, frame_bytes, samples);

    if (sample_rate != 16000) {
        std.debug.print("Resampling from {d}Hz to 16000Hz\n", .{sample_rate});
        const resampled = try AudioCapture.resample(allocator, samples, @floatFromInt(sample_rate), 16000.0);
        allocator.free(samples);
        return resampled;
    }

    return samples;
}
