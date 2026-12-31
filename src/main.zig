//! Whispy - Local-first voice-to-text
//! C ABI exports for Swift/GTK integration

const std = @import("std");
const builtin = @import("builtin");
const asr = @import("asr");
const c = @import("c_api.zig");
const App = @import("App.zig");

pub const Sensibility = @import("Sensibility.zig");
pub const Postprocess = @import("Postprocess.zig");
pub const LlamaClient = if (builtin.os.tag == .macos) @import("llm/LlamaClient.zig") else void;
pub const audio = @import("audio");

pub const version = "0.1.0";

const GPA = std.heap.DebugAllocator(.{});
const InitMutex = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *InitMutex) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *InitMutex) void {
        self.inner.unlock();
    }
};

var init_mutex: InitMutex = .{};
var init_refcount: usize = 0;
var gpa: ?GPA = null;
var global_allocator: ?std.mem.Allocator = null;

fn getGlobalAllocator() ?std.mem.Allocator {
    init_mutex.lock();
    defer init_mutex.unlock();
    return global_allocator;
}

fn getAllocatorLocked() std.mem.Allocator {
    // Release mode: use libc allocator (faster, thread-safe)
    if (comptime builtin.mode != .Debug) {
        if (comptime builtin.link_libc) {
            return std.heap.c_allocator;
        }
    }
    // Debug mode: use GPA for leak detection
    if (gpa) |*g| {
        return g.allocator();
    }
    return std.heap.c_allocator;
}

pub export fn whispy_init() c_int {
    init_mutex.lock();
    defer init_mutex.unlock();

    if (init_refcount == 0) {
        if (comptime builtin.mode == .Debug) {
            gpa = GPA{};
            std.log.info("whispy: using GPA allocator (debug mode)", .{});
        } else {
            std.log.info("whispy: using c_allocator (release mode)", .{});
        }
        global_allocator = getAllocatorLocked();
    }
    init_refcount += 1;
    return 0;
}

pub export fn whispy_deinit() void {
    init_mutex.lock();
    defer init_mutex.unlock();

    if (init_refcount == 0) return;
    init_refcount -= 1;
    if (init_refcount == 0) {
        global_allocator = null;
        if (gpa) |*g| {
            _ = g.deinit();
            gpa = null;
        }
    }
}

pub export fn whispy_version() c.String {
    return c.String.fromSlice(version);
}

pub export fn whispy_app_new(config: ?*const c.RuntimeConfig) ?*App {
    const alloc = getGlobalAllocator() orelse return null;
    const cfg = config orelse return null;

    const app = App.init(alloc, cfg.*) catch |err| {
        std.log.err("Failed to create app: {}", .{err});
        return null;
    };

    const ptr = alloc.create(App) catch return null;
    ptr.* = app;
    return ptr;
}

pub export fn whispy_app_free(app: ?*App) void {
    const a = app orelse return;
    const alloc = getGlobalAllocator() orelse return;
    a.deinit();
    alloc.destroy(a);
}

pub export fn whispy_start_recording(app: ?*App) bool {
    const a = app orelse return false;
    a.startRecording() catch return false;
    return true;
}

pub export fn whispy_start_recording_live(app: ?*App, language: ?[*:0]const u8) bool {
    const a = app orelse return false;
    const lang = if (language) |l| std.mem.span(l) else "en";
    a.startRecordingWithLiveTranscription(lang) catch return false;
    return true;
}

pub export fn whispy_stop_recording(app: ?*App) void {
    const a = app orelse return;
    a.stopRecording();
}

pub export fn whispy_stop_recording_live(app: ?*App, options: ?*const c.TranscribeOptions) bool {
    const a = app orelse return false;
    const opts = options orelse return false;
    a.stopRecordingAndTranscribe(opts.*) catch return false;
    return true;
}

pub export fn whispy_is_recording(app: ?*App) bool {
    const a = app orelse return false;
    return a.isRecording();
}

pub export fn whispy_recording_start(app: ?*App, options: ?*const c.RecordingOptions) u64 {
    const a = app orelse return 0;
    const opts = options orelse return 0;
    return a.startRecordingSession(opts.*) catch |err| {
        std.log.warn("Failed to start recording session: {}", .{err});
        return 0;
    };
}

pub export fn whispy_recording_stop(app: ?*App, session_id: u64) bool {
    const a = app orelse return false;
    a.stopRecordingSession(session_id) catch |err| {
        std.log.warn("Failed to stop recording session {d}: {}", .{ session_id, err });
        a.cancelRecordingSession(session_id);
        return false;
    };
    return true;
}

pub export fn whispy_recording_cancel(app: ?*App, session_id: u64) void {
    const a = app orelse return;
    a.cancelRecordingSession(session_id);
}

pub export fn whispy_get_status(app: ?*App) c.Status {
    const a = app orelse return .idle;
    return a.getStatus();
}

pub export fn whispy_get_audio_level(app: ?*App) f32 {
    const a = app orelse return 0;
    return a.getAudioLevel();
}

pub export fn whispy_audio_device_count(app: ?*App) usize {
    const a = app orelse return 0;
    return a.inputDeviceCount();
}

pub export fn whispy_audio_device_at(
    app: ?*App,
    index: usize,
    out_device: ?*c.AudioDeviceDescriptor,
) bool {
    const a = app orelse return false;
    const out = out_device orelse return false;
    const info = a.inputDeviceAt(index) orelse return false;
    const kind_text: []const u8 = switch (info.kind) {
        .internal => "internal",
        .bluetooth => "bluetooth",
        .usb => "usb",
        .unknown => "unknown",
    };
    const kind = a.allocator.dupe(u8, kind_text) catch {
        a.allocator.free(info.id);
        a.allocator.free(info.name);
        return false;
    };
    out.* = .{
        .id = c.String.fromSlice(info.id),
        .name = c.String.fromSlice(info.name),
        .kind = c.String.fromSlice(kind),
    };
    return true;
}

pub export fn whispy_audio_device_descriptor_free(device: ?*c.AudioDeviceDescriptor) void {
    const d = device orelse return;
    const alloc = getGlobalAllocator() orelse return;
    d.id.deinit(alloc);
    d.name.deinit(alloc);
    d.kind.deinit(alloc);
    d.* = undefined;
}

pub export fn whispy_set_input_device(app: ?*App, device_id: ?[*:0]const u8) bool {
    const a = app orelse return false;
    const id = device_id orelse return false;
    a.setInputDevice(std.mem.span(id)) catch return false;
    return true;
}

pub export fn whispy_model_count(app: ?*App) usize {
    _ = app;
    return asr.ModelRegistry.count();
}

pub export fn whispy_model_descriptor_at(
    app: ?*App,
    index: usize,
    out_descriptor: ?*c.ModelDescriptor,
) bool {
    _ = app;
    const descriptor_out = out_descriptor orelse return false;
    const descriptor = asr.ModelRegistry.descriptorAt(index) orelse return false;
    descriptor_out.* = c.ModelDescriptor.fromAsrDescriptor(descriptor);
    return true;
}

pub export fn whispy_model_exists_id(app: ?*App, model_id: ?[*:0]const u8) bool {
    const a = app orelse return false;
    const id = model_id orelse return false;
    return a.modelExistsByID(std.mem.span(id));
}

pub export fn whispy_model_path_id(app: ?*App, model_id: ?[*:0]const u8) c.String {
    const a = app orelse return c.String.fromSlice("");
    const id = model_id orelse return c.String.fromSlice("");
    return a.getModelPathByID(std.mem.span(id)) catch return c.String.fromSlice("");
}

pub export fn whispy_model_load_id(app: ?*App, model_id: ?[*:0]const u8) bool {
    const a = app orelse return false;
    const id = model_id orelse return false;
    a.loadModelByID(std.mem.span(id)) catch return false;
    return true;
}

pub export fn whispy_model_exists(app: ?*App, size: c.ModelSize) bool {
    const a = app orelse return false;
    return a.modelExists(size);
}

pub export fn whispy_model_path(app: ?*App, size: c.ModelSize) c.String {
    const a = app orelse return c.String.fromSlice("");
    return a.getModelPath(size) catch return c.String.fromSlice("");
}

pub export fn whispy_model_load(app: ?*App, size: c.ModelSize) bool {
    const a = app orelse return false;
    a.loadModel(size) catch return false;
    return true;
}

pub export fn whispy_model_unload(app: ?*App) void {
    const a = app orelse return;
    a.unloadModel();
}

pub export fn whispy_llm_model_set_path(app: ?*App, model_path: ?[*:0]const u8) bool {
    const a = app orelse return false;
    const path = model_path orelse return false;
    a.setLlmModelPath(std.mem.span(path)) catch return false;
    return true;
}

pub export fn whispy_settings_write(app: ?*App, settings: ?*const c.Settings) bool {
    const a = app orelse return false;
    const s = settings orelse return false;
    a.writeSettings(s.*) catch return false;
    return true;
}

pub export fn whispy_transcribe(
    app: ?*App,
    options: ?*const c.TranscribeOptions,
) bool {
    const a = app orelse return false;
    const opts = options orelse return false;
    a.transcribe(opts.*) catch return false;
    return true;
}

pub export fn whispy_format_text(
    app: ?*App,
    input: c.String,
    tone: c.Tone,
    callback: c.TranscriptCallback,
    userdata: ?*anyopaque,
) bool {
    const a = app orelse return false;
    a.formatText(input.toSlice(), tone, callback, userdata) catch return false;
    return true;
}

pub export fn whispy_log_transcript(app: ?*App, transcript: c.String) bool {
    const a = app orelse return false;
    a.appendTranscriptLog(transcript.toSlice(), null) catch return false;
    return true;
}

pub export fn whispy_log_recent_json(app: ?*App, limit: usize) c.String {
    const a = app orelse return c.String.fromSlice("[]");
    return a.getTranscriptLogRecentJson(limit) catch c.String.fromSlice("[]");
}

pub export fn whispy_log_clear(app: ?*App) bool {
    const a = app orelse return false;
    a.clearTranscriptLog() catch return false;
    return true;
}

pub export fn whispy_string_free(str: c.String) void {
    str.deinit(getGlobalAllocator() orelse return);
}

test "init and deinit" {
    const result = whispy_init();
    try std.testing.expectEqual(@as(c_int, 0), result);
    whispy_deinit();
}

test "version" {
    const v = whispy_version();
    try std.testing.expectEqualStrings("0.1.0", v.toSlice());
}
