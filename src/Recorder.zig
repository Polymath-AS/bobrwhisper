//! Session-scoped microphone recorder built on `capture.Stream`.
//!
//! The underlying `capture` backend fills a fixed-size ring on its real-time
//! audio thread without ever allocating or taking a blocking lock. `Recorder`
//! runs a lightweight background drain thread that pulls samples out of that
//! ring into a growable `ArrayListUnmanaged(f32)` so `App`, `cli`, and
//! `snippet` can read arbitrary-length utterances without blocking the audio
//! callback.

const std = @import("std");
const audio = @import("audio");
const capture = @import("capture");
const compat = @import("compat.zig");

const Recorder = @This();

const SpinMutex = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *SpinMutex) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *SpinMutex) void {
        self.inner.unlock();
    }
};

pub const BackendFactory = *const fn (
    std.mem.Allocator,
    capture.Options,
    *capture.Ring,
) capture.Error!capture.Backend;

pub const Config = struct {
    sample_rate: u32 = audio.asr_sample_rate,
    channels: u16 = 1,
    buffer_ms: u32 = 5000,
    device_id: ?[]const u8 = null,
    allow_default_fallback: bool = true,
};

allocator: std.mem.Allocator,
sample_rate: u32,
channels: u16,
buffer_ms: u32,
device_id: ?[]const u8,
allow_default_fallback: bool,
backend_factory: ?BackendFactory = null,

is_recording: bool = false,
fell_back_to_default: bool = false,
dropped_samples: u64 = 0,
stream: ?*capture.Stream = null,
drain_thread: ?std.Thread = null,
stop_drain: std.atomic.Value(bool) = .init(false),

buffer: std.ArrayListUnmanaged(f32) = .empty,
mutex: SpinMutex = .{},

// Mirrored atomically from `stream` by the drain thread so callers (UI level
// meter, stuck-mic detector) never race against `stream.close()`.
latest_level: std.atomic.Value(u32) = .init(0),
consecutive_zero_samples: std.atomic.Value(usize) = .init(0),

pub fn init(allocator: std.mem.Allocator) !Recorder {
    return initWithConfig(allocator, .{});
}

pub fn initWithConfig(allocator: std.mem.Allocator, config: Config) !Recorder {
    return .{
        .allocator = allocator,
        .sample_rate = config.sample_rate,
        .channels = config.channels,
        .buffer_ms = config.buffer_ms,
        .device_id = config.device_id,
        .allow_default_fallback = config.allow_default_fallback,
    };
}

pub fn deinit(self: *Recorder) void {
    if (self.is_recording) {
        self.stop();
    }
    if (self.stream) |stream| {
        stream.close();
        self.stream = null;
    }
    self.buffer.deinit(self.allocator);
}

pub fn start(self: *Recorder) !void {
    if (self.is_recording) return;

    self.buffer.clearRetainingCapacity();
    self.fell_back_to_default = false;
    self.dropped_samples = 0;
    self.latest_level.store(0, .release);
    self.consecutive_zero_samples.store(0, .release);
    try self.buffer.ensureTotalCapacity(self.allocator, @as(usize, self.sample_rate) * 30);

    const opts: capture.Options = .{
        .sample_rate = self.sample_rate,
        .channels = self.channels,
        .buffer_ms = self.buffer_ms,
        .device_id = self.device_id,
        .allow_default_fallback = self.allow_default_fallback,
    };

    const stream = if (self.backend_factory) |make|
        try capture.Stream.openWithBackend(self.allocator, opts, make)
    else
        try capture.Stream.open(self.allocator, opts);
    errdefer stream.close();

    try stream.start();
    errdefer stream.stop();

    self.fell_back_to_default = stream.didFallbackToDefault();
    self.stream = stream;
    self.stop_drain.store(false, .release);
    self.drain_thread = try std.Thread.spawn(.{}, drainLoop, .{self});
    self.is_recording = true;
}

pub fn stop(self: *Recorder) void {
    if (!self.is_recording) return;

    // Stop the capture backend first (non-immediate on CoreAudio, so the final
    // input buffer is flushed into the ring before `stop` returns).
    if (self.stream) |stream| {
        stream.stop();
    }

    self.stop_drain.store(true, .release);
    if (self.drain_thread) |thread| {
        thread.join();
        self.drain_thread = null;
    }

    // Drain any final samples delivered while stopping.
    self.drainAvailable();

    if (self.stream) |stream| {
        self.dropped_samples = stream.dropped();
        if (self.dropped_samples > 0) {
            std.log.warn("Recorder dropped {d} samples from capture ring", .{self.dropped_samples});
        }
        stream.close();
        self.stream = null;
    }

    self.is_recording = false;
    self.latest_level.store(0, .release);
}

pub fn isRecording(self: *const Recorder) bool {
    return self.is_recording;
}

pub fn didFallbackToDefaultDevice(self: *const Recorder) bool {
    return self.fell_back_to_default;
}

pub fn droppedSamples(self: *const Recorder) u64 {
    return self.dropped_samples;
}

/// Slice into the recorded buffer. Only safe when recording is stopped.
pub fn getSamples(self: *const Recorder) []const f32 {
    std.debug.assert(!self.is_recording);
    return self.buffer.items;
}

/// Mutable view into the recorded buffer. Only safe when recording is stopped.
pub fn getSamplesMut(self: *Recorder) []f32 {
    std.debug.assert(!self.is_recording);
    return self.buffer.items;
}

/// Copy samples from `offset` onward along with the total captured sample count.
pub fn copySamplesFrom(self: *Recorder, allocator: std.mem.Allocator, offset: usize) !struct { samples: []f32, total: usize } {
    self.mutex.lock();
    defer self.mutex.unlock();
    const total = self.buffer.items.len;
    const from = @min(offset, total);
    return .{
        .samples = try allocator.dupe(f32, self.buffer.items[from..]),
        .total = total,
    };
}

pub fn getSampleCount(self: *Recorder) usize {
    self.mutex.lock();
    defer self.mutex.unlock();
    return self.buffer.items.len;
}

pub fn getAudioLevel(self: *const Recorder) f32 {
    return @bitCast(self.latest_level.load(.acquire));
}

pub fn getConsecutiveZeroSamples(self: *const Recorder) usize {
    return self.consecutive_zero_samples.load(.acquire);
}

fn drainLoop(self: *Recorder) void {
    while (!self.stop_drain.load(.acquire)) {
        self.drainAvailable();
        compat.sleepNanoseconds(10 * std.time.ns_per_ms);
    }
}

fn drainAvailable(self: *Recorder) void {
    const stream = self.stream orelse return;
    var chunk: [2048]f32 = undefined;
    while (true) {
        const n = stream.read(&chunk);
        if (n == 0) break;
        self.mutex.lock();
        self.buffer.appendSlice(self.allocator, chunk[0..n]) catch {
            std.log.err("Recorder failed to append audio samples", .{});
        };
        self.mutex.unlock();
    }
    self.latest_level.store(@bitCast(stream.level()), .release);
    self.consecutive_zero_samples.store(stream.consecutiveZeroSamples(), .release);
}

test "Recorder drains samples from capture stream and exposes level/zero metrics" {
    const FakeBackend = struct {
        ring: *capture.Ring,

        fn make(allocator: std.mem.Allocator, _: capture.Options, ring: *capture.Ring) capture.Error!capture.Backend {
            const self = allocator.create(@This()) catch return capture.Error.OutOfMemory;
            self.* = .{ .ring = ring };
            return .{
                .ptr = self,
                .vtable = &.{
                    .start = startImpl,
                    .stop = stopImpl,
                    .destroy = destroyImpl,
                    .fell_back_to_default = fellBackImpl,
                },
            };
        }

        fn startImpl(ptr: *anyopaque) capture.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            var buf: [320]f32 = undefined;
            @memset(&buf, 0.25);
            self.ring.write(&buf);
        }

        fn stopImpl(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            // Simulate CoreAudio delivering one final buffer during non-immediate stop.
            var tail: [160]f32 = undefined;
            @memset(&tail, 0.5);
            self.ring.write(&tail);
        }

        fn destroyImpl(ptr: *anyopaque, allocator: std.mem.Allocator) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            allocator.destroy(self);
        }

        fn fellBackImpl(_: *anyopaque) bool {
            return true;
        }
    };

    var rec = try Recorder.init(std.testing.allocator);
    defer rec.deinit();
    rec.backend_factory = FakeBackend.make;

    try rec.start();
    try std.testing.expect(rec.isRecording());
    try std.testing.expect(rec.didFallbackToDefaultDevice());

    // Give the drain thread a moment to pull the initial buffer.
    compat.sleepNanoseconds(25 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 320), rec.getSampleCount());
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), rec.getAudioLevel(), 1e-5);
    try std.testing.expectEqual(@as(usize, 0), rec.getConsecutiveZeroSamples());

    const copied = try rec.copySamplesFrom(std.testing.allocator, 100);
    defer std.testing.allocator.free(copied.samples);
    try std.testing.expectEqual(@as(usize, 220), copied.samples.len);
    try std.testing.expectEqual(@as(usize, 320), copied.total);

    rec.stop();
    try std.testing.expect(!rec.isRecording());
    try std.testing.expectEqual(@as(f32, 0), rec.getAudioLevel());
    // Final buffer delivered during stop() must also have been drained.
    try std.testing.expectEqual(@as(usize, 480), rec.getSamples().len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), rec.getSamples()[479], 1e-5);
}
