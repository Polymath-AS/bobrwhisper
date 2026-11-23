//! CLI for testing BobrWhisper

const std = @import("std");
const compat = @import("compat.zig");
const builtin = @import("builtin");
const asr = @import("asr");
const audio_lib = @import("audio");
const Recorder = @import("Recorder.zig");
const LlmFormatter = @import("LlmFormatter.zig");
const Sensibility = @import("Sensibility.zig");
const snippet = @import("snippet.zig");
const tune = @import("tune.zig");

const has_llm = LlmFormatter.has_llm;
const LlamaClient = if (has_llm) @import("llm/LlamaClient.zig") else void;
const WhisperCppAdapter = asr.WhisperCppAdapter;

pub fn resolveWhisperModel(name: []const u8) ?asr.ModelDescriptor {
    const id = asr.ModelRegistry.resolveStoredID(name) orelse return null;
    return asr.ModelRegistry.findByID(id);
}

pub fn ensureWhisperModelDownloaded(
    allocator: std.mem.Allocator,
    descriptor: asr.ModelDescriptor,
) ![]u8 {
    const home = compat.getenv("HOME") orelse "/tmp";
    const path = try std.fmt.allocPrint(allocator, "{s}/.bobrwhisper/models/{s}", .{ home, descriptor.local_filename });
    errdefer allocator.free(path);

    compat.accessAbsolute(path) catch {
        const url = descriptor.download_url orelse return error.ModelNotDownloadable;
        std.debug.print("Model '{s}' not found. Downloading ({s})...\n", .{ descriptor.id, descriptor.display_name });
        try downloadFile(url, path);
    };
    return path;
}

fn ensureLlmModelDownloaded(
    allocator: std.mem.Allocator,
    spec: LlmFormatter.ModelSpec,
) ![]u8 {
    const home = compat.getenv("HOME") orelse "/tmp";
    const path = try std.fmt.allocPrint(allocator, "{s}/.bobrwhisper/models/{s}", .{ home, spec.filename });
    errdefer allocator.free(path);

    compat.accessAbsolute(path) catch {
        std.debug.print("LLM '{s}' not found. Downloading ({s})...\n", .{ spec.id, spec.size_desc });
        try downloadFile(spec.url, path);
    };
    return path;
}

pub fn getVadModelPath(allocator: std.mem.Allocator) ?[]const u8 {
    const home = compat.getenv("HOME") orelse return null;
    const path = std.fmt.allocPrint(allocator, "{s}/.bobrwhisper/models/silero-v6.2.0.bin", .{home}) catch return null;

    compat.accessAbsolute(path) catch {
        allocator.free(path);
        return null;
    };

    return path;
}

fn setupMetalResources(allocator: std.mem.Allocator) void {
    if (compat.getenv("GGML_METAL_PATH_RESOURCES") != null) return;

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_path = buf[0..(std.process.executablePath(compat.io(), &buf) catch return)];

    const exe_dir = std.fs.path.dirname(exe_path) orelse return;
    const share_path_slice = std.fmt.allocPrint(allocator, "{s}/../share\x00", .{exe_dir}) catch return;
    defer allocator.free(share_path_slice);
    const share_path: [*:0]const u8 = @ptrCast(share_path_slice.ptr);

    const metal_path = std.fmt.allocPrint(allocator, "{s}/ggml-metal.metal", .{share_path_slice[0 .. share_path_slice.len - 1]}) catch return;
    defer allocator.free(metal_path);

    compat.accessAbsolute(metal_path) catch return;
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
            "-fsSL",
            "--progress-bar",
            "-o",
            dest_path,
            url,
        },
    });
    const term = try child.wait(compat.io());
    switch (term) {
        .exited => |code| if (code != 0) return error.DownloadFailed,
        else => return error.DownloadFailed,
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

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
        try recordCommand(allocator, args[2..]);
    } else if (std.mem.eql(u8, command, "snippet")) {
        try snippet.run(allocator, args[2..]);
    } else if (std.mem.eql(u8, command, "tune")) {
        try tune.run(allocator, args[2..]);
    } else if (std.mem.eql(u8, command, "live")) {
        try liveCommand(allocator, args[2..]);
    } else if (std.mem.eql(u8, command, "models")) {
        modelsCommand();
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
        \\  live [--format [llm]] [model]   Live transcription (auto-downloads model)
        \\  transcribe <model> <audio.wav>  Transcribe a WAV file
        \\  transcribe-raw <model> <file>   Transcribe raw f32 audio
        \\  record <duration_secs>          Record audio from microphone
        \\  snippet [options]               Record a labeled snippet for the test corpus (no transcription)
        \\  tune [options]                  Run snippets through VAD presets, report WER vs. ground truth
        \\  test-whisper [model] [--whisper-mode]  Record until 'q', then transcribe (debug)
        \\  models                          List available Whisper and LLM models
        \\  languages                       List supported languages
        \\  help                            Show this help
        \\
        \\Options:
        \\  --format [llm-model]            Clean up transcription with local LLM
        \\
        \\Examples:
        \\  bobrwhisper-cli live                          # Uses whisper-small
        \\  bobrwhisper-cli live tiny                     # Short alias or canonical ID (whisper-tiny)
        \\  bobrwhisper-cli live --format                 # With LLM formatting (llama3.2-1b)
        \\  bobrwhisper-cli live --format qwen2.5-0.5b    # Faster LLM
        \\  bobrwhisper-cli models                        # List all model IDs & download URLs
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

fn recordCommand(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const duration_secs: u64 = if (args.len > 0)
        std.fmt.parseInt(u64, args[0], 10) catch 5
    else
        5;

    std.debug.print("Recording for {d} seconds...\n", .{duration_secs});
    std.debug.print("(Press Ctrl+C to stop early)\n", .{});

    var rec = try Recorder.init(allocator);
    defer rec.deinit();

    try rec.start();
    compat.sleepNanoseconds(duration_secs * std.time.ns_per_s);
    rec.stop();

    const samples = rec.getSamples();
    std.debug.print("Recorded {d} samples ({d:.2}s)\n", .{
        samples.len,
        @as(f64, @floatFromInt(samples.len)) / 16000.0,
    });

    const output_path = "recording.raw";
    const file = try std.Io.Dir.cwd().createFile(compat.io(), output_path, .{});
    defer file.close(compat.io());

    try file.writeStreamingAll(compat.io(), std.mem.sliceAsBytes(samples));
    std.debug.print("Saved raw audio to: {s}\n", .{output_path});
}

fn liveCommand(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var use_format = false;
    var selected_whisper = asr.ModelRegistry.findByID(asr.ModelRegistry.defaultModelID()).?;
    var selected_llm = LlmFormatter.defaultCliModel();
    var expect_llm_model = false;

    for (args) |arg| {
        if (expect_llm_model) {
            if (LlmFormatter.findModel(arg)) |spec| {
                selected_llm = spec;
                expect_llm_model = false;
                continue;
            }
            if (resolveWhisperModel(arg)) |whisper_desc| {
                selected_whisper = whisper_desc;
                expect_llm_model = false;
                continue;
            }
            std.debug.print("Unknown LLM model: {s}\nRun `bobrwhisper-cli models` to list available models.\n", .{arg});
            return;
        } else if (std.mem.eql(u8, arg, "--format")) {
            use_format = true;
            expect_llm_model = true;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            selected_whisper = resolveWhisperModel(arg) orelse {
                std.debug.print("Unknown model: {s}\nRun `bobrwhisper-cli models` to list available models.\n", .{arg});
                return;
            };
        }
    }

    std.debug.print("Live transcription mode\n", .{});
    if (use_format) {
        std.debug.print("LLM formatting: enabled ({s})\n", .{selected_llm.id});
    }

    const model_path = ensureWhisperModelDownloaded(allocator, selected_whisper) catch |err| {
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

    var llama: if (has_llm) ?LlamaClient else void = if (has_llm) null else {};
    if (has_llm and use_format) {
        const llm_model_path = ensureLlmModelDownloaded(allocator, selected_llm) catch |err| {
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

    var rec = try Recorder.init(allocator);
    defer rec.deinit();
    try rec.start();

    const sample_rate: usize = audio_lib.asr_sample_rate;
    const chunk_samples: usize = sample_rate * 2; // 2s chunks
    const overlap_samples: usize = sample_rate / 2; // 0.5s overlap for context
    const stdout_file = std.Io.File.stdout();
    const io = compat.io();

    var last_end: usize = 0;

    while (true) {
        compat.sleepNanoseconds(100 * std.time.ns_per_ms);

        const sample_count = rec.getSampleCount();
        if (sample_count < last_end + chunk_samples) continue;

        const copy_from = if (last_end > overlap_samples) last_end - overlap_samples else 0;
        const result = rec.copySamplesFrom(allocator, copy_from) catch continue;
        defer allocator.free(result.samples);

        const text = transcriber.transcribe(result.samples) catch |err| {
            std.debug.print("\rError: {}\n", .{err});
            last_end = result.total;
            continue;
        };
        defer allocator.free(text);

        const trimmed = std.mem.trim(u8, text, " \t\n");
        if (trimmed.len > 0 and !Sensibility.shouldDrop(trimmed, null)) {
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
    var selected_model = asr.ModelRegistry.findByID(asr.ModelRegistry.defaultModelID()).?;
    var whisper_mode = false;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--whisper-mode")) {
            whisper_mode = true;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            selected_model = resolveWhisperModel(arg) orelse {
                std.debug.print("Unknown model: {s}\nRun `bobrwhisper-cli models` to list available models.\n", .{arg});
                return;
            };
        }
    }

    std.debug.print("test-whisper: model={s}, whisper_mode={}\n", .{ selected_model.id, whisper_mode });

    const model_path = ensureWhisperModelDownloaded(allocator, selected_model) catch |err| {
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

    var rec = try Recorder.init(allocator);
    defer rec.deinit();

    try rec.start();
    try snippet.recordUntilQ(&rec);

    std.debug.print("\n\nStopping recording...\n", .{});
    rec.stop();

    const samples_mut = rec.getSamplesMut();
    const duration_s = @as(f64, @floatFromInt(samples_mut.len)) / 16000.0;
    std.debug.print("Recorded {d} samples ({d:.2}s)\n", .{ samples_mut.len, duration_s });

    if (samples_mut.len == 0) {
        std.debug.print("No audio recorded.\n", .{});
        return;
    }

    const prepared = audio_lib.prepareForAsr(samples_mut, .{ .normalize = false });
    const samples: []const f32 = samples_mut;
    const trimmed = prepared.samples;
    const trimmed_pct = @as(f32, @floatFromInt(samples.len - trimmed.len)) / @as(f32, @floatFromInt(samples.len)) * 100.0;
    std.debug.print("\nDiagnostics:\n", .{});
    std.debug.print("  noise floor (RMS of first 0.5s): {d:.6}\n", .{prepared.noise_floor});
    std.debug.print("  trim threshold (mean-square, 3x amplitude floor): {d:.6}\n", .{prepared.threshold});
    std.debug.print("  whisper_mode: {}\n", .{whisper_mode});
    std.debug.print("  trim bounds: [{d}..{d}] of {d} ({d:.1}% trimmed)\n", .{ prepared.bounds.start, prepared.bounds.end, samples.len, trimmed_pct });

    const segment = if (trimmed.len > 0) trimmed else samples;
    std.debug.print("  transcribing {d} samples ({d:.2}s)\n\n", .{
        segment.len,
        @as(f64, @floatFromInt(segment.len)) / 16000.0,
    });

    const output_path = "test-whisper.raw";
    const file = try std.Io.Dir.cwd().createFile(compat.io(), output_path, .{});
    defer file.close(compat.io());
    try file.writeStreamingAll(compat.io(), std.mem.sliceAsBytes(samples));
    std.debug.print("Raw audio saved to: {s} (replay with: bobrwhisper-cli transcribe-raw <model> {s})\n\n", .{ output_path, output_path });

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

fn modelsCommand() void {
    std.debug.print("Whisper Models (stored in ~/.bobrwhisper/models/):\n\n", .{});
    for (asr.ModelRegistry.list()) |desc| {
        if (desc.legacy_storage_key) |alias| {
            std.debug.print("  {s:<24} (alias: {s:<11}) {s}\n", .{ desc.id, alias, desc.display_name });
        } else {
            std.debug.print("  {s:<24}                      {s}\n", .{ desc.id, desc.display_name });
        }
        if (desc.download_url) |url| {
            std.debug.print("    {s}\n", .{url});
        }
    }

    std.debug.print("\nLLM Models (for --format, stored in ~/.bobrwhisper/models/):\n\n", .{});
    for (LlmFormatter.models) |spec| {
        std.debug.print("  {s:<16} ({s})\n    {s}\n", .{ spec.id, spec.size_desc, spec.url });
    }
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
    const bytes = try std.Io.Dir.cwd().readFileAlloc(compat.io(), path, allocator, .limited(512 * 1024 * 1024));
    defer allocator.free(bytes);

    const decoded = try audio_lib.wav.decode(allocator, bytes, audio_lib.asr_sample_rate);
    std.debug.print("WAV: {d}Hz, {d}ch, {d}bit\n", .{
        decoded.source.sample_rate,
        decoded.source.channels,
        decoded.source.bits_per_sample,
    });
    if (decoded.source.sample_rate != audio_lib.asr_sample_rate) {
        std.debug.print("Resampled from {d}Hz to {d}Hz\n", .{ decoded.source.sample_rate, audio_lib.asr_sample_rate });
    }
    return decoded.samples;
}
