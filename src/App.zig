//! Main application state and recording-session orchestrator.

const std = @import("std");
const compat = @import("compat.zig");
const asr = @import("asr");
const audio_lib = @import("audio");
const capture = @import("capture");
const c_api = @import("c_api.zig");
const Recorder = @import("Recorder.zig");
const LlmFormatter = @import("LlmFormatter.zig");
const TextStitch = @import("TextStitch.zig");
const SettingsStore = @import("SettingsStore.zig");
const LogStore = @import("LogStore.zig");
const DictionaryStore = @import("DictionaryStore.zig");
const Sensibility = @import("Sensibility.zig");
const TranscriptSession = @import("TranscriptSession.zig");
const ContextPack = @import("ContextPack.zig");
const Postprocess = @import("Postprocess.zig");

const RuntimeAdapter = asr.RuntimeAdapter;
const RuntimeLoadConfig = asr.RuntimeLoadConfig;

const App = @This();

const VadTuning = struct {
    threshold: f32,
    min_speech_ms: i32,
    min_silence_ms: i32,
    speech_pad_ms: i32,
};

const default_vad_tuning: VadTuning = .{
    .threshold = 0.5,
    // A word such as "I", "yes", or "no" can be comfortably shorter than
    // Silero's 250 ms default. Requiring that much speech drops the whole
    // utterance before Whisper gets a chance to decode it.
    .min_speech_ms = 100,
    .min_silence_ms = 100,
    .speech_pad_ms = 150,
};

const whisper_vad_tuning: VadTuning = .{
    .threshold = 0.3,
    .min_speech_ms = 100,
    .min_silence_ms = 200,
    .speech_pad_ms = 150,
};

const bluetooth_vad_tuning: VadTuning = .{
    .threshold = 0.25,
    .min_speech_ms = 100,
    .min_silence_ms = 300,
    .speech_pad_ms = 150,
};

const PreparedSegment = struct {
    samples: []const f32,
    bounds: audio_lib.TrimBounds,
    gain: f32,
    threshold: f32,
    noise_floor: f32,
};

const SessionFinalizeOptions = struct {
    language: []const u8,
    tone: c_api.Tone,
    mode: Postprocess.Mode,
    whisper_mode: bool,
};

const ClauseCleanupTask = struct {
    app: *App,
    session_id: u64,
    input_revision: u64,
    source_text: []u8,
    tail_start: usize,
    prompt: []u8,
    mode: Postprocess.Mode,
};

const ClauseCleanupResult = struct {
    session_id: u64,
    input_revision: u64,
    source_text: []u8,
    cleaned_text: []u8,
};

const SpinMutex = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *SpinMutex) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *SpinMutex) void {
        self.inner.unlock();
    }
};

allocator: std.mem.Allocator,
config: c_api.RuntimeConfig,
status: c_api.Status,

transcriber: ?RuntimeAdapter,
live_transcriber: ?RuntimeAdapter,
recorder: ?Recorder,
llm: LlmFormatter,
log_store: LogStore,
dictionary: DictionaryStore,
loaded_model_id: ?[:0]const u8 = null,
selected_input_device: ?[]u8 = null,
current_session: ?TranscriptSession = null,
next_session_id: u64 = 1,
session_language: ?[:0]u8 = null,
session_tone: c_api.Tone = .neutral,
session_whisper_mode: bool = false,

// Live transcription state
live_thread: ?std.Thread = null,
live_stop: std.atomic.Value(bool) = .init(false),
last_transcribed_len: usize = 0,
frozen_transcript: std.ArrayListUnmanaged(u8) = .empty,
frozen_sample_count: usize = 0,
last_live_hypothesis: std.ArrayListUnmanaged(u8) = .empty,
last_clause_cleanup_input: std.ArrayListUnmanaged(u8) = .empty,
cached_clause_source: std.ArrayListUnmanaged(u8) = .empty,
cached_clause_result: std.ArrayListUnmanaged(u8) = .empty,
clause_cleanup_thread: ?std.Thread = null,
clause_cleanup_done: std.atomic.Value(bool) = .init(false),
clause_cleanup_mutex: SpinMutex = .{},
clause_cleanup_result: ?ClauseCleanupResult = null,

// Stuck-mic warning latch: resets on every recording start.
stuck_mic_warned: bool = false,
// Bluetooth-mic warning latch: fires at most once per process lifetime.
bluetooth_mic_warned: bool = false,

/// 5 seconds of consecutive bit-exact zero samples at 16 kHz.
const stuck_mic_threshold_samples: usize = 16000 * 5;

pub fn init(allocator: std.mem.Allocator, config: c_api.RuntimeConfig) !App {
    const log_store = try LogStore.init(allocator, config.getModelsDir());
    const dictionary = try DictionaryStore.loadFromModelsDir(allocator, config.getModelsDir());
    return .{
        .allocator = allocator,
        .config = config,
        .status = .idle,
        .transcriber = null,
        .live_transcriber = null,
        .recorder = null,
        .llm = LlmFormatter.init(allocator),
        .log_store = log_store,
        .dictionary = dictionary,
    };
}

pub fn deinit(self: *App) void {
    self.stopLiveTranscription();
    self.frozen_transcript.deinit(self.allocator);
    self.last_live_hypothesis.deinit(self.allocator);
    self.last_clause_cleanup_input.deinit(self.allocator);
    self.cached_clause_source.deinit(self.allocator);
    self.cached_clause_result.deinit(self.allocator);
    if (self.clause_cleanup_result) |result| {
        self.allocator.free(result.source_text);
        self.allocator.free(result.cleaned_text);
    }
    if (self.current_session) |*session| session.deinit();
    if (self.session_language) |language| self.allocator.free(language);
    if (self.transcriber) |*t| t.deinit();
    if (self.live_transcriber) |*t| t.deinit();
    if (self.recorder) |*r| r.deinit();
    if (self.selected_input_device) |device_id| self.allocator.free(device_id);
    self.llm.deinit();
    if (self.loaded_model_id) |id| self.allocator.free(id);
    self.dictionary.deinit();
    self.log_store.deinit();
}

fn resolveModelDescriptorByID(model_id: []const u8) !asr.ModelDescriptor {
    return asr.ModelRegistry.findByID(model_id) orelse error.UnknownModel;
}

fn getModelPathForDescriptor(
    self: *App,
    descriptor: asr.ModelDescriptor,
    path_buf: *[std.fs.max_path_bytes]u8,
) ![:0]const u8 {
    const models_dir = self.config.getModelsDir();
    return std.fmt.bufPrintZ(path_buf, "{s}/{s}", .{ models_dir, descriptor.local_filename }) catch {
        self.notifyError("Model path too long");
        return error.PathTooLong;
    };
}

fn vadTuningForWhisperMode(enabled: bool) VadTuning {
    return if (enabled) whisper_vad_tuning else default_vad_tuning;
}

fn makeLoadConfig(model_path: []const u8, n_threads: u32, vad_path: ?[]const u8, tuning: VadTuning) RuntimeLoadConfig {
    return .{
        .model_path = model_path,
        .language = "en",
        .n_threads = n_threads,
        .vad_enabled = vad_path != null,
        .vad_model_path = vad_path,
        .vad_threshold = tuning.threshold,
        .vad_min_speech_ms = tuning.min_speech_ms,
        .vad_min_silence_ms = tuning.min_silence_ms,
        .vad_speech_pad_ms = tuning.speech_pad_ms,
    };
}

fn prepareSegment(samples: []f32, normalize: bool) PreparedSegment {
    std.debug.assert(samples.len > 0);
    const prepared = audio_lib.prepareForAsr(samples, .{ .normalize = normalize });
    return .{
        .samples = if (prepared.samples.len > 0) prepared.samples else samples,
        .bounds = prepared.bounds,
        .gain = prepared.gain,
        .threshold = prepared.threshold,
        .noise_floor = prepared.noise_floor,
    };
}

pub fn setLlmModelPath(self: *App, model_path: []const u8) !void {
    if (self.current_session != null or self.live_thread != null) return error.Busy;
    try self.llm.setModelPath(model_path);
}

pub fn loadModelByID(self: *App, model_id: []const u8) !void {
    const descriptor = try resolveModelDescriptorByID(model_id);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const model_path = try self.getModelPathForDescriptor(descriptor, &path_buf);

    compat.accessAbsolute(model_path) catch {
        std.log.err("Model not found: {s}", .{model_path});
        self.notifyError("Model not found. Please download it first.");
        return error.ModelNotFound;
    };

    std.log.info("Loading model: {s}", .{model_path});
    self.setStatus(.transcribing);

    self.unloadModel();

    const vad_path = self.config.getVadModelPath();
    const cpu_count = std.Thread.getCpuCount() catch 4;
    const n_threads: u32 = @intCast(@max(4, cpu_count / 2));
    const load_config = makeLoadConfig(
        model_path,
        n_threads,
        vad_path,
        vadTuningForWhisperMode(self.config.whisper_mode),
    );

    self.transcriber = RuntimeAdapter.init(self.allocator, descriptor, load_config) catch |err| {
        std.log.err("Failed to load model: {}", .{err});
        self.notifyError("Failed to load model");
        self.setStatus(.@"error");
        return err;
    };

    if (self.loaded_model_id) |old_id| self.allocator.free(old_id);
    self.loaded_model_id = self.allocator.dupeZ(u8, descriptor.id) catch null;

    if (asr.ModelRegistry.preferredLiveModel(descriptor)) |live_descriptor| {
        var live_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (self.getModelPathForDescriptor(live_descriptor, &live_path_buf)) |live_model_path| {
            if (compat.accessAbsolute(live_model_path)) |_| {
                self.live_transcriber = RuntimeAdapter.init(self.allocator, live_descriptor, makeLoadConfig(
                    live_model_path,
                    n_threads,
                    vad_path,
                    vadTuningForWhisperMode(self.config.whisper_mode),
                )) catch |err| blk: {
                    std.log.info("Live model not available for faster transcription, using main model: {}", .{err});
                    break :blk null;
                };
            } else |_| {}
        } else |_| {}
    }

    std.log.info("Model loaded successfully", .{});
    self.setStatus(.idle);
}

pub fn unloadModel(self: *App) void {
    if (self.live_transcriber) |*t| {
        t.deinit();
        self.live_transcriber = null;
    }
    if (self.transcriber) |*t| {
        t.deinit();
        self.transcriber = null;
    }
    if (self.loaded_model_id) |id| {
        self.allocator.free(id);
        self.loaded_model_id = null;
    }
}

pub fn modelExistsByID(self: *App, model_id: []const u8) bool {
    const descriptor = resolveModelDescriptorByID(model_id) catch return false;

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const model_path = self.getModelPathForDescriptor(descriptor, &path_buf) catch return false;

    compat.accessAbsolute(model_path) catch return false;
    return true;
}

pub fn getModelPathByID(self: *App, model_id: []const u8) !c_api.String {
    const descriptor = try resolveModelDescriptorByID(model_id);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const model_path = try self.getModelPathForDescriptor(descriptor, &path_buf);

    const duped = try self.allocator.dupe(u8, model_path);
    return c_api.String.fromSlice(duped);
}

pub fn inputDeviceCount(self: *App) usize {
    const devices = capture.listDevices(self.allocator) catch return 0;
    capture.freeDevices(self.allocator, devices);
    return devices.len;
}

pub fn inputDeviceAt(self: *App, index: usize) ?capture.Device {
    const devices = capture.listDevices(self.allocator) catch return null;
    defer capture.freeDevices(self.allocator, devices);
    if (index >= devices.len) return null;

    const selected = devices[index];
    const name = self.allocator.dupe(u8, selected.name) catch return null;
    const id = self.allocator.dupe(u8, selected.id) catch {
        self.allocator.free(name);
        return null;
    };
    return .{
        .name = name,
        .id = id,
        .is_default = selected.is_default,
        .kind = selected.kind,
    };
}

pub fn setInputDevice(self: *App, device_id: []const u8) !void {
    if (self.isRecording()) return error.RecordingInProgress;
    const copy = if (device_id.len == 0)
        null
    else
        try self.allocator.dupe(u8, device_id);
    if (self.selected_input_device) |old| self.allocator.free(old);
    self.selected_input_device = copy;
    if (self.recorder) |*rec| {
        rec.device_id = self.selected_input_device;
    }
}

pub fn startRecordingSession(self: *App, options: c_api.RecordingOptions) !u64 {
    if (self.current_session != null or self.live_thread != null) return error.RecordingInProgress;
    if (self.recorder) |*rec| if (rec.isRecording()) return error.RecordingInProgress;
    if (self.transcriber == null) {
        self.notifyError("No model loaded");
        return error.ModelNotLoaded;
    }

    const context_value = options.context orelse &c_api.RecordingContext{
        .bundle_id = null,
        .window_title = null,
        .text_before_cursor = null,
        .text_after_cursor = null,
        .selected_text = null,
        .is_secure = false,
    };
    const input: ContextPack.Input = if (context_value.is_secure) .{} else .{
        .bundle_id = c_api.RecordingContext.span(context_value.bundle_id),
        .window_title = c_api.RecordingContext.span(context_value.window_title),
        .text_before_cursor = c_api.RecordingContext.span(context_value.text_before_cursor),
        .text_after_cursor = c_api.RecordingContext.span(context_value.text_after_cursor),
        .selected_text = c_api.RecordingContext.span(context_value.selected_text),
    };
    const id = self.next_session_id;
    self.next_session_id +%= 1;
    if (self.next_session_id == 0) self.next_session_id = 1;

    self.current_session = try TranscriptSession.init(
        self.allocator,
        id,
        @enumFromInt(@intFromEnum(options.postprocess_mode)),
        input,
    );
    errdefer {
        self.current_session.?.deinit();
        self.current_session = null;
    }
    self.session_language = try self.allocator.dupeZ(u8, options.getLanguage());
    errdefer {
        if (self.session_language) |language| self.allocator.free(language);
        self.session_language = null;
    }
    self.session_tone = options.tone;
    self.session_whisper_mode = options.whisper_mode;

    self.startLiveCapture(options.getLanguage()) catch |err| {
        if (self.recorder) |*rec| rec.stop();
        self.setStatus(.idle);
        return err;
    };
    return id;
}

fn startLiveCapture(self: *App, language: []const u8) !void {
    if (self.recorder == null) {
        self.recorder = try Recorder.initWithConfig(self.allocator, .{
            .device_id = self.selected_input_device,
            .allow_default_fallback = true,
        });
    } else {
        self.recorder.?.device_id = self.selected_input_device;
    }

    self.last_transcribed_len = 0;
    self.frozen_transcript.clearRetainingCapacity();
    self.frozen_sample_count = 0;
    self.last_live_hypothesis.clearRetainingCapacity();
    self.last_clause_cleanup_input.clearRetainingCapacity();
    self.cached_clause_source.clearRetainingCapacity();
    self.cached_clause_result.clearRetainingCapacity();
    self.stuck_mic_warned = false;
    self.live_stop.store(false, .seq_cst);

    self.checkInputDevice();
    const context = if (self.current_session) |*session| &session.context else null;
    self.refreshDictionaryPrompt(context);
    try self.recorder.?.start();
    self.reportInputFallback();
    self.setStatus(.recording);

    const lang_copy = try self.allocator.dupeZ(u8, language);
    self.live_thread = std.Thread.spawn(.{}, liveTranscriptionLoop, .{ self, lang_copy }) catch |err| {
        self.allocator.free(lang_copy);
        return err;
    };
}

fn reportInputFallback(self: *App) void {
    const rec = if (self.recorder) |*value| value else return;
    if (!rec.didFallbackToDefaultDevice()) return;
    self.notifyWarning("Selected microphone was unavailable. Using the system default input.");
}

fn rememberLiveHypothesis(self: *App, text: []const u8) !bool {
    const repeated = std.mem.eql(u8, self.last_live_hypothesis.items, text);
    self.last_live_hypothesis.clearRetainingCapacity();
    try self.last_live_hypothesis.appendSlice(self.allocator, text);
    return repeated;
}

fn endsAtClauseBoundary(text: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, text, " \t\r\n\"'`");
    if (trimmed.len == 0) return false;
    return std.mem.indexOfScalar(u8, ".!?;", trimmed[trimmed.len - 1]) != null;
}

fn scheduleClauseCleanup(self: *App, repeated_hypothesis: bool) void {
    if (!LlmFormatter.has_llm or self.clause_cleanup_thread != null) return;
    const session = if (self.current_session) |*value| value else return;
    if (session.lifecycle != .capturing or session.mode == .literal) return;

    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(self.allocator);
    source.appendSlice(self.allocator, session.stable.items) catch return;
    source.appendSlice(self.allocator, session.unstable.items) catch return;
    if (!repeated_hypothesis and !endsAtClauseBoundary(source.items)) return;
    if (source.items.len == 0 or std.mem.eql(u8, source.items, self.last_clause_cleanup_input.items)) return;

    const tail_start = LlmFormatter.boundedTailStart(source.items, 24);
    const prompt = self.llm.buildContextualPrompt(
        &session.context,
        source.items[tail_start..],
        self.session_tone.toPromptSuffix(),
    ) catch return;
    const owned_source = source.toOwnedSlice(self.allocator) catch {
        self.allocator.free(prompt);
        return;
    };
    const task = self.allocator.create(ClauseCleanupTask) catch {
        self.allocator.free(prompt);
        self.allocator.free(owned_source);
        return;
    };
    task.* = .{
        .app = self,
        .session_id = session.id,
        .input_revision = session.revision,
        .source_text = owned_source,
        .tail_start = tail_start,
        .prompt = prompt,
        .mode = session.mode,
    };

    self.last_clause_cleanup_input.clearRetainingCapacity();
    self.last_clause_cleanup_input.appendSlice(self.allocator, task.source_text) catch {
        self.allocator.free(task.prompt);
        self.allocator.free(task.source_text);
        self.allocator.destroy(task);
        return;
    };
    self.clause_cleanup_done.store(false, .release);
    self.clause_cleanup_thread = std.Thread.spawn(.{}, clauseCleanupWorker, .{task}) catch {
        self.last_clause_cleanup_input.clearRetainingCapacity();
        self.allocator.free(task.prompt);
        self.allocator.free(task.source_text);
        self.allocator.destroy(task);
        return;
    };
}

fn clauseCleanupWorker(task: *ClauseCleanupTask) void {
    const self = task.app;
    defer self.clause_cleanup_done.store(true, .release);
    defer self.allocator.free(task.prompt);
    defer self.allocator.free(task.source_text);
    defer self.allocator.destroy(task);

    const started = compat.nanoTimestamp();
    const formatted = self.llm.generateWithin(
        self.config.getModelsDir(),
        self.config.getLlmModelPath(),
        task.prompt,
        256,
        Postprocess.clause_llm_deadline_ms,
    ) catch |err| {
        std.log.info("Clause cleanup fallback: {}", .{err});
        return;
    };
    defer self.allocator.free(formatted);

    const elapsed_ms = @divTrunc(compat.nanoTimestamp() - started, std.time.ns_per_ms);
    const input_tail = task.source_text[task.tail_start..];
    const output_is_valid = Postprocess.validateLlmOutputForMode(input_tail, formatted, task.mode);
    const outcome = Postprocess.evaluateLlmWithDeadline(
        elapsed_ms,
        Postprocess.clause_llm_deadline_ms,
        true,
        output_is_valid,
    );
    if (outcome != .accepted) {
        std.log.info("Clause cleanup: outcome={s}, latency_ms={d}", .{ @tagName(outcome), elapsed_ms });
        return;
    }

    const formatted_tail = std.mem.trim(u8, formatted, " \t\r\n\"`");
    const cleaned = std.fmt.allocPrint(
        self.allocator,
        "{s}{s}",
        .{ task.source_text[0..task.tail_start], formatted_tail },
    ) catch return;
    const source_copy = self.allocator.dupe(u8, task.source_text) catch {
        self.allocator.free(cleaned);
        return;
    };

    self.clause_cleanup_mutex.lock();
    defer self.clause_cleanup_mutex.unlock();
    if (self.clause_cleanup_result) |old| {
        self.allocator.free(old.source_text);
        self.allocator.free(old.cleaned_text);
    }
    self.clause_cleanup_result = .{
        .session_id = task.session_id,
        .input_revision = task.input_revision,
        .source_text = source_copy,
        .cleaned_text = cleaned,
    };
    std.log.info("Clause cleanup: outcome=accepted, latency_ms={d}", .{elapsed_ms});
}

fn finishClauseCleanup(self: *App, wait_for_completion: bool) void {
    const thread = self.clause_cleanup_thread orelse return;
    if (!wait_for_completion and !self.clause_cleanup_done.load(.acquire)) return;
    thread.join();
    self.clause_cleanup_thread = null;
    self.clause_cleanup_done.store(false, .release);

    self.clause_cleanup_mutex.lock();
    const result = self.clause_cleanup_result;
    self.clause_cleanup_result = null;
    self.clause_cleanup_mutex.unlock();
    const completed = result orelse return;
    defer self.allocator.free(completed.source_text);
    defer self.allocator.free(completed.cleaned_text);

    const session = if (self.current_session) |*value| value else return;
    if (session.id != completed.session_id or session.revision != completed.input_revision) {
        std.log.info("Clause cleanup: outcome=stale_revision", .{});
        return;
    }
    const snapshot = session.updateCleaningAtRevision(
        completed.input_revision,
        completed.cleaned_text,
    ) catch return;

    self.cached_clause_source.clearRetainingCapacity();
    self.cached_clause_result.clearRetainingCapacity();
    self.cached_clause_source.appendSlice(self.allocator, completed.source_text) catch return;
    self.cached_clause_result.appendSlice(self.allocator, completed.cleaned_text) catch {
        self.cached_clause_source.clearRetainingCapacity();
        return;
    };
    if (snapshot) |update| self.emitTranscriptSnapshot(update);
}

fn liveTranscriptionLoop(self: *App, language: [:0]const u8) void {
    defer self.allocator.free(language);

    const interval_ms: u64 = 200;
    const min_new_samples: usize = 8000; // 0.5s at 16 kHz
    const chunk_duration: usize = 16000 * 5; // 5s per chunk
    const overlap: usize = 16000 / 2; // 500 ms overlap across frozen boundaries
    const chunk_advance = chunk_duration - overlap;

    while (!self.live_stop.load(.seq_cst)) {
        compat.sleepNanoseconds(interval_ms * std.time.ns_per_ms);

        self.finishClauseCleanup(false);

        if (self.live_stop.load(.seq_cst)) break;

        const rec: *Recorder = if (self.recorder) |*r| r else continue;

        self.checkStuckMic(rec);

        const total_samples = rec.getSampleCount();
        if (total_samples < self.last_transcribed_len + min_new_samples) continue;

        const result = rec.copySamplesFrom(self.allocator, self.frozen_sample_count) catch continue;
        defer self.allocator.free(result.samples);
        const tail_samples = result.samples;

        var transcriber = if (self.transcriber) |*loaded_transcriber| loaded_transcriber else continue;

        var local_offset: usize = 0;
        while (tail_samples.len - local_offset > chunk_duration) {
            const chunk_end = local_offset + chunk_duration;
            const chunk_text = transcriber.transcribeWithLanguage(
                tail_samples[local_offset..chunk_end],
                language,
            ) catch |err| {
                std.log.warn("Chunk transcription failed: {}", .{err});
                break;
            };
            defer self.allocator.free(chunk_text);

            TextStitch.appendDeduplicated(&self.frozen_transcript, self.allocator, chunk_text) catch break;
            local_offset += chunk_advance;
            self.frozen_sample_count += chunk_advance;
        }

        self.last_transcribed_len = result.total;

        const tail = tail_samples[local_offset..];
        if (tail.len == 0) {
            if (self.frozen_transcript.items.len > 0) {
                const repeated = self.rememberLiveHypothesis(self.frozen_transcript.items) catch false;
                self.notifyTranscript(self.frozen_transcript.items, false) catch |err| {
                    std.log.warn("Transcript update failed: {}", .{err});
                };
                self.scheduleClauseCleanup(repeated);
            }
            continue;
        }

        var live_t = if (self.live_transcriber) |*live_transcriber| live_transcriber else if (self.transcriber) |*loaded_transcriber| loaded_transcriber else continue;
        const tail_text = live_t.transcribeLive(tail, language) catch |err| {
            std.log.warn("Live transcription failed: {}", .{err});
            continue;
        };
        defer self.allocator.free(tail_text);

        var combined: std.ArrayListUnmanaged(u8) = .empty;
        defer combined.deinit(self.allocator);
        combined.appendSlice(self.allocator, self.frozen_transcript.items) catch continue;
        TextStitch.appendDeduplicated(&combined, self.allocator, tail_text) catch continue;
        const repeated = self.rememberLiveHypothesis(combined.items) catch false;
        self.notifyTranscript(combined.items, false) catch |err| {
            std.log.warn("Transcript update failed: {}", .{err});
        };
        self.scheduleClauseCleanup(repeated);
    }
}

fn stopLiveTranscription(self: *App) void {
    self.live_stop.store(true, .seq_cst);
    if (self.live_thread) |thread| {
        thread.join();
        self.live_thread = null;
    }
    self.finishClauseCleanup(true);
}

pub fn stopRecordingSession(self: *App, session_id: u64) !void {
    const session = if (self.current_session) |*value| value else return error.NoActiveSession;
    if (session.id != session_id or !session.isActive()) return error.StaleSession;
    const options: SessionFinalizeOptions = .{
        .language = if (self.session_language) |language| language else "en",
        .tone = self.session_tone,
        .mode = session.mode,
        .whisper_mode = self.session_whisper_mode,
    };

    // Join every producer before transitioning lifecycle so live/clause workers
    // cannot race with `beginDraining`.
    self.stopLiveTranscription();
    const draining_session = if (self.current_session) |*value| value else return error.NoActiveSession;
    if (draining_session.id != session_id) return error.StaleSession;
    draining_session.beginDraining();
    if (self.recorder) |*rec| rec.stop();

    if (self.frozen_transcript.items.len > 0) {
        try self.transcribeTail(options);
    } else {
        try self.transcribeFull(options);
    }
}

pub fn cancelRecordingSession(self: *App, session_id: u64) void {
    if (self.current_session) |*session| {
        if (session.id != session_id) return;
    } else return;
    self.stopLiveTranscription();
    if (self.recorder) |*rec| rec.stop();
    if (self.current_session) |*session| {
        session.cancel();
        session.deinit();
        self.current_session = null;
    }
    if (self.session_language) |language| self.allocator.free(language);
    self.session_language = null;
    self.setStatus(.idle);
}

fn transcribeTail(self: *App, options: SessionFinalizeOptions) !void {
    var transcriber = if (self.transcriber) |*loaded_transcriber| loaded_transcriber else {
        self.notifyError("No model loaded");
        return error.ModelNotLoaded;
    };
    const rec: *Recorder = if (self.recorder) |*r| r else {
        self.notifyError("No audio recorded");
        return error.NoAudioData;
    };

    self.setStatus(.transcribing);

    const samples = rec.getSamplesMut();
    if (samples.len == 0) {
        self.setStatus(.@"error");
        self.notifyError("No audio data recorded");
        return error.NoAudioData;
    }

    const tail = samples[self.frozen_sample_count..];
    if (tail.len > 0) {
        const segment = prepareSegment(tail, false);
        std.log.info("Tail trim threshold: {d:.6} (noise floor: {d:.6}, whisper_mode: {})", .{ segment.threshold, segment.noise_floor, options.whisper_mode });
        std.log.info("Tail trim bounds: start={d}, end={d}, total={d}", .{ segment.bounds.start, segment.bounds.end, tail.len });

        const tail_text = try transcriber.transcribeWithLanguage(segment.samples, options.language);
        defer self.allocator.free(tail_text);
        try TextStitch.appendDeduplicated(&self.frozen_transcript, self.allocator, tail_text);
    }

    const final_text = try self.allocator.dupe(u8, self.frozen_transcript.items);
    defer self.allocator.free(final_text);

    std.log.info("Transcription complete, text length: {d}", .{final_text.len});
    try self.finalizeTranscript(final_text, options, null);
}

fn transcribeFull(self: *App, options: SessionFinalizeOptions) !void {
    var transcriber = if (self.transcriber) |*loaded_transcriber| loaded_transcriber else {
        self.notifyError("No model loaded");
        return error.ModelNotLoaded;
    };
    const rec: *Recorder = if (self.recorder) |*r| r else {
        self.notifyError("No audio recorded");
        return error.NoAudioData;
    };

    self.setStatus(.transcribing);

    const samples_mut = rec.getSamplesMut();
    if (samples_mut.len == 0) {
        self.setStatus(.@"error");
        self.notifyError("No audio data recorded");
        return error.NoAudioData;
    }

    const segment = prepareSegment(samples_mut, true);
    const samples: []const f32 = samples_mut;
    std.log.info("Peak-normalize gain: {d:.2}x", .{segment.gain});
    std.log.info("Trim threshold: {d:.6} (noise floor: {d:.6}, whisper_mode: {})", .{ segment.threshold, segment.noise_floor, options.whisper_mode });
    std.log.info("Trim bounds: start={d}, end={d}, total={d}, trimmed_pct={d:.1}%", .{
        segment.bounds.start,
        segment.bounds.end,
        samples.len,
        @as(f32, @floatFromInt(samples.len - (segment.bounds.end - segment.bounds.start))) / @as(f32, @floatFromInt(samples.len)) * 100.0,
    });

    if (options.whisper_mode) {
        if (self.loaded_model_id) |model_id| {
            if (std.mem.eql(u8, model_id, "whisper-tiny") or std.mem.eql(u8, model_id, "whisper-base")) {
                std.log.warn("Whisper mode is enabled with a small model ({s}), consider using whisper-small or larger for better whisper detection", .{model_id});
            }
        }
    }

    var recognition = try transcriber.transcribeDetailed(segment.samples, .{
        .language = options.language,
    });
    defer recognition.deinit();
    const raw_text = recognition.text;

    std.log.info("Transcription complete, text length: {d}, avg logprob: {?d:.3}, min token p: {?d:.3}", .{
        raw_text.len,
        recognition.metrics.average_log_probability,
        recognition.metrics.minimum_token_probability,
    });

    try self.finalizeTranscript(raw_text, options, .{
        .average_log_probability = recognition.metrics.average_log_probability,
        .minimum_token_probability = recognition.metrics.minimum_token_probability,
    });
}

fn finalizeTranscript(
    self: *App,
    raw_text: []const u8,
    options: SessionFinalizeOptions,
    confidence: ?Sensibility.Confidence,
) !void {
    defer self.releaseCompletedSession();

    if (Sensibility.shouldDrop(raw_text, confidence)) {
        std.log.warn("Sensibility: dropping transcript ({d} bytes, verdict {t}, avg logprob {?d:.3})", .{
            raw_text.len,
            Sensibility.classify(raw_text),
            if (confidence) |value| value.average_log_probability else null,
        });
        self.notifyDroppedTranscript();
        self.setStatus(.ready);
        return;
    }

    const mode = options.mode;
    const cleanup = try Postprocess.deterministicDetailed(self.allocator, raw_text, mode);
    const deterministic = cleanup.text;
    defer self.allocator.free(deterministic);

    // Reuse revision-checked clause cleanup when the deterministic text matches.
    if (self.cached_clause_result.items.len != 0 and
        std.mem.eql(u8, deterministic, self.cached_clause_source.items))
    {
        try self.notifyTranscript(self.cached_clause_result.items, true);
        self.log_store.appendTranscript(
            self.allocator,
            raw_text,
            self.deliveredFinal(self.cached_clause_result.items),
        ) catch |err| std.log.warn("Failed to persist transcript: {}", .{err});
        self.setStatus(.ready);
        return;
    }

    if (mode == .literal or !LlmFormatter.has_llm) {
        try self.notifyTranscript(deterministic, true);
        self.log_store.appendTranscript(self.allocator, raw_text, self.deliveredFinal(deterministic)) catch |err| {
            std.log.warn("Failed to persist transcript: {}", .{err});
        };
        self.setStatus(.ready);
        return;
    }

    if (mode == .conservative and cleanup.resolved_correction) {
        try self.notifyTranscript(deterministic, true);
        self.log_store.appendTranscript(self.allocator, raw_text, self.deliveredFinal(deterministic)) catch |err| {
            std.log.warn("Failed to persist transcript: {}", .{err});
        };
        self.setStatus(.ready);
        return;
    }

    self.notifyCleaning(deterministic);
    self.setStatus(.formatting);

    const tail_start = LlmFormatter.boundedTailStart(deterministic, 24);
    const cleanup_tail = deterministic[tail_start..];
    const context = if (self.current_session) |*session| &session.context else null;
    const prompt = try self.llm.buildContextualPrompt(context, cleanup_tail, options.tone.toPromptSuffix());
    defer self.allocator.free(prompt);

    const input_revision = if (self.current_session) |session| session.revision else 0;
    const started = compat.nanoTimestamp();
    const formatted = self.llm.generateWithin(
        self.config.getModelsDir(),
        self.config.getLlmModelPath(),
        prompt,
        256,
        Postprocess.llm_deadline_ms,
    ) catch |err| blk: {
        std.log.info("Postprocess fallback: {}", .{err});
        break :blk null;
    } orelse {
        try self.notifyTranscript(deterministic, true);
        self.log_store.appendTranscript(self.allocator, raw_text, self.deliveredFinal(deterministic)) catch {};
        self.setStatus(.ready);
        return;
    };
    defer self.allocator.free(formatted);

    const elapsed_ms = @divTrunc(compat.nanoTimestamp() - started, std.time.ns_per_ms);
    const revision_is_current = if (self.current_session) |session| session.revision == input_revision else input_revision == 0;
    const output_is_valid = Postprocess.validateLlmOutputForMode(cleanup_tail, formatted, mode);
    const outcome = Postprocess.evaluateLlm(elapsed_ms, revision_is_current, output_is_valid);
    const formatted_tail = std.mem.trim(u8, formatted, " \t\r\n\"`");
    const final_text = if (outcome == .accepted)
        try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ deterministic[0..tail_start], formatted_tail })
    else
        try self.allocator.dupe(u8, deterministic);
    defer self.allocator.free(final_text);

    std.log.info("Postprocess: outcome={s}, latency_ms={d}", .{ @tagName(outcome), elapsed_ms });
    try self.notifyTranscript(final_text, true);
    self.log_store.appendTranscript(self.allocator, raw_text, self.deliveredFinal(final_text)) catch |err| {
        std.log.warn("Failed to persist transcript: {}", .{err});
    };
    self.setStatus(.ready);
}

pub fn isRecording(self: *const App) bool {
    return self.status == .recording;
}

pub fn getStatus(self: *const App) c_api.Status {
    return self.status;
}

pub fn getAudioLevel(self: *const App) f32 {
    const rec = if (self.recorder) |*r| r else return 0;
    return rec.getAudioLevel();
}

pub fn writeSettings(self: *App, settings: c_api.Settings) !void {
    std.debug.assert(self.config.getConfigDomain().len > 0);
    try SettingsStore.write(self.config, settings);
    try self.llm.setCustomPrompt(settings.getCustomPrompt());
}

pub fn clearTranscriptLog(self: *App) !void {
    try self.log_store.clear();
}

pub fn getTranscriptLogRecentJson(self: *App, limit: usize) !c_api.String {
    const entries = try self.log_store.readRecent(self.allocator, limit);
    defer LogStore.freeEntries(self.allocator, entries);

    const JsonEntry = struct {
        created_at_unix_ms: i64,
        text: []const u8,
        formatted_text: ?[]const u8,
    };

    const json_entries = try self.allocator.alloc(JsonEntry, entries.len);
    defer self.allocator.free(json_entries);

    for (entries, 0..) |entry, i| {
        json_entries[i] = .{
            .created_at_unix_ms = entry.created_at_unix_ms,
            .text = entry.text,
            .formatted_text = entry.formatted_text,
        };
    }

    const json = try std.json.Stringify.valueAlloc(self.allocator, json_entries, .{});
    return c_api.String.fromSlice(json);
}

fn setStatus(self: *App, status: c_api.Status) void {
    self.status = status;
    if (self.config.on_status_change) |cb| {
        cb(self.config.userdata, status);
    }
}

fn notifyTranscript(self: *App, text: []const u8, is_final: bool) !void {
    const session = if (self.current_session) |*s| s else return;
    const update = if (is_final) blk: {
        session.beginFinalizing();
        break :blk try session.final(text);
    } else try session.updateHypothesis(text);
    if (update) |snapshot| {
        self.emitTranscriptSnapshot(snapshot);
    }
}

fn notifyDroppedTranscript(self: *App) void {
    const session = if (self.current_session) |*s| s else return;
    session.beginFinalizing();
    if (session.drop()) |snapshot| {
        self.emitTranscriptSnapshot(snapshot);
    }
}

fn emitTranscriptSnapshot(self: *App, snapshot: TranscriptSession.Snapshot) void {
    if (self.config.on_transcript_update) |cb| cb(self.config.userdata, .{
        .session_id = snapshot.session_id,
        .revision = snapshot.revision,
        .stable_text = c_api.String.fromSlice(snapshot.stable_text),
        .unstable_text = c_api.String.fromSlice(snapshot.unstable_text),
        .phase = @enumFromInt(@intFromEnum(snapshot.phase)),
    });
}

fn deliveredFinal(self: *App, fallback: []const u8) []const u8 {
    if (self.current_session) |*session| {
        if (session.final_emitted) return session.stable.items;
    }
    return fallback;
}

fn releaseCompletedSession(self: *App) void {
    if (self.current_session) |*session| {
        if (!session.final_emitted) return;
        session.deinit();
        self.current_session = null;
    }
    if (self.session_language) |language| self.allocator.free(language);
    self.session_language = null;
}

fn notifyCleaning(self: *App, text: []const u8) void {
    const session = if (self.current_session) |*value| value else return;
    session.beginFinalizing();
    const maybe_snapshot = session.updateCleaning(text) catch return;
    const snapshot = maybe_snapshot orelse return;
    self.emitTranscriptSnapshot(snapshot);
}

fn refreshDictionaryPrompt(self: *App, context: ?*const ContextPack) void {
    const fresh = DictionaryStore.loadFromModelsDir(self.allocator, self.config.getModelsDir()) catch |err| {
        std.log.warn("DictionaryStore reload failed: {}", .{err});
        return;
    };
    self.dictionary.deinit();
    self.dictionary = fresh;

    const prompt = (if (context) |pack|
        pack.buildWhisperPrompt(self.allocator, self.dictionary)
    else
        self.dictionary.buildPrompt(self.allocator)) catch |err| {
        std.log.warn("DictionaryStore.buildPrompt failed: {}", .{err});
        return;
    };
    defer if (prompt) |p| self.allocator.free(p);

    if (prompt) |p| {
        std.log.info(
            "Initial prompt: {d} bytes, {d} dictionary phrases active",
            .{ p.len, self.dictionary.phrases.items.len },
        );
    }

    if (self.transcriber) |*t| {
        t.setInitialPrompt(prompt) catch |err| std.log.warn("setInitialPrompt (main) failed: {}", .{err});
    }
    if (self.live_transcriber) |*t| {
        t.setInitialPrompt(prompt) catch |err| std.log.warn("setInitialPrompt (live) failed: {}", .{err});
    }
}

fn checkInputDevice(self: *App) void {
    const base_tuning = vadTuningForWhisperMode(self.session_whisper_mode or self.config.whisper_mode);
    const info = capture.detectInput(self.allocator, self.selected_input_device) orelse {
        self.applyVadTuning(base_tuning, "default");
        return;
    };
    defer info.deinit(self.allocator);
    if (info.kind != .bluetooth) {
        self.applyVadTuning(base_tuning, "default");
        return;
    }

    if (!self.bluetooth_mic_warned) {
        self.bluetooth_mic_warned = true;
        std.log.warn(
            "App input is a Bluetooth device ({s}); BT mics add latency and degrade transcription quality",
            .{info.name},
        );
        self.notifyWarning(
            "Bluetooth mic detected. Built-in or USB mics give better dictation accuracy.",
        );
    }

    self.applyVadTuning(bluetooth_vad_tuning, "bluetooth");
}

fn applyVadTuning(self: *App, tuning: VadTuning, profile_name: []const u8) void {
    const vad_path = self.config.getVadModelPath();
    const enabled = vad_path != null;

    if (self.transcriber) |*t| {
        t.setVadParams(enabled, tuning.threshold, tuning.min_speech_ms, tuning.min_silence_ms, tuning.speech_pad_ms);
    }
    if (self.live_transcriber) |*t| {
        t.setVadParams(enabled, tuning.threshold, tuning.min_speech_ms, tuning.min_silence_ms, tuning.speech_pad_ms);
    }
    std.log.info(
        "VAD: applied {s} tuning (threshold={d:.2}, min_speech={d}ms, min_silence={d}ms, pad={d}ms)",
        .{ profile_name, tuning.threshold, tuning.min_speech_ms, tuning.min_silence_ms, tuning.speech_pad_ms },
    );
}

fn checkStuckMic(self: *App, rec: *const Recorder) void {
    if (self.stuck_mic_warned) return;
    const zero_run = rec.getConsecutiveZeroSamples();
    if (zero_run < stuck_mic_threshold_samples) return;
    self.stuck_mic_warned = true;
    std.log.warn(
        "Stuck microphone detected: {d} consecutive zero samples (>={d}s)",
        .{ zero_run, zero_run / 16000 },
    );
    self.notifyWarning(
        "Microphone is silent. Check input device and microphone permissions.",
    );
}

fn notifyWarning(self: *App, message: []const u8) void {
    std.debug.assert(message.len > 0);
    if (self.config.on_warning) |cb| {
        cb(self.config.userdata, c_api.String.fromSlice(message));
    } else if (self.config.on_error) |cb| {
        cb(self.config.userdata, c_api.String.fromSlice(message));
    }
}

fn notifyError(self: *App, message: []const u8) void {
    if (self.config.on_error) |cb| {
        cb(self.config.userdata, c_api.String.fromSlice(message));
    }
    self.status = .@"error";
}
