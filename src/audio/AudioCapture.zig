//! Consumer-side audio recorder backed by `libwhispy-capture`.
//!
//! Real-time audio callbacks (CoreAudio AudioQueue on macOS/iOS, ALSA reader
//! thread on Linux) push samples into `capture.Stream`'s lock-free SPSC ring
//! with zero allocations and zero locks. This wrapper drains that ring on a
//! regular consumer thread (and on demand for live queries) into a growable
//! recording buffer, shrinking oversized high-water-mark buffers after long
//! sessions so idle RAM stays small.

const std = @import("std");
const audio = @import("audio");
const capture = @import("capture");

const simd = audio.simd;
const vad = audio.vad;
const level = audio.level;

const AudioCapture = @This();

/// Initial recording capacity (10 s @ 16 kHz ≈ 640 KB). Covers typical short
/// dictations without reallocation while keeping baseline RAM low.
pub const initial_buffer_capacity: usize = 16000 * 10;

/// Maximum retained buffer capacity across idle gaps (60 s @ 16 kHz ≈ 3.84 MB).
/// Sessions longer than this free their high-water-mark slack on stop and
/// shrink back down on the next session or clearBuffer().
pub const max_retained_capacity: usize = 16000 * 60;

/// Lock-free RT ring headroom in milliseconds. The consumer drain thread polls
/// every 20 ms, so 5 s gives ~250x headroom against OS scheduling jitter.
const ring_buffer_ms: u32 = 5000;

/// Consumer drain cadence while recording.
const drain_interval_ns: i96 = 20 * std.time.ns_per_ms;

const SpinMutex = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *SpinMutex) void {
        while (!self.inner.tryLock()) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *SpinMutex) void {
        self.inner.unlock();
    }
};

allocator: std.mem.Allocator,
is_recording: bool = false,
sample_rate: f64 = 16000.0,
channels: u32 = 1,
buffer_duration_ms: u32 = 30,
device_uid: ?[]const u8 = null,
device_name: ?[]const u8 = null,
device_selection_fell_back: bool = false,

stream: ?*capture.Stream = null,
drain_thread: ?std.Thread = null,
drain_stop: std.atomic.Value(bool) = .init(false),

// Consumer-side recording buffer and telemetry, protected by `mutex`.
// The real-time audio thread NEVER acquires this mutex and NEVER allocates;
// only consumer threads (the drain thread + App/CLI readers) touch it, which
// also guarantees single-consumer access to `capture.Stream.read()`.
buffer: std.ArrayListUnmanaged(f32),
mutex: SpinMutex = .{},
/// Lock-free atomic f32 bitcast updated by the drain loop and lifecycle
/// transitions so UI level polling (`getAudioLevel()`) never contends on `mutex`.
audio_level_bits: std.atomic.Value(u32) = .init(0),
capture_peak: f32 = 0,
noise_floor_sum_squares: f32 = 0,
noise_floor_sample_count: usize = 0,
consecutive_zero_samples: usize = 0,

pub const Config = struct {
    sample_rate: f64 = 16000.0,
    channels: u32 = 1,
    buffer_duration_ms: u32 = 30,
    device_uid: ?[]const u8 = null,
    device_name: ?[]const u8 = null,
};

pub fn init(allocator: std.mem.Allocator) !AudioCapture {
    return initWithConfig(allocator, .{});
}

pub fn initWithConfig(allocator: std.mem.Allocator, config: Config) !AudioCapture {
    return .{
        .allocator = allocator,
        .sample_rate = config.sample_rate,
        .channels = config.channels,
        .buffer_duration_ms = config.buffer_duration_ms,
        .device_uid = config.device_uid,
        .device_name = config.device_name,
        .buffer = .empty,
    };
}

pub fn deinit(self: *AudioCapture) void {
    if (self.is_recording) {
        self.stop();
    }
    if (self.stream) |stream| {
        stream.close();
        self.stream = null;
    }
    self.buffer.deinit(self.allocator);
}

pub fn start(self: *AudioCapture) !void {
    if (self.is_recording) return;

    try self.prepareForStart();

    const stream = try capture.Stream.open(self.allocator, self.streamOptions());
    errdefer stream.close();

    try self.activateStream(stream);
}

/// Start capturing from a caller-supplied capture backend (used by tests to
/// exercise draining, live metrics, and buffer shrinking without a microphone).
pub fn startWithBackend(
    self: *AudioCapture,
    make: *const fn (std.mem.Allocator, capture.Options, *capture.Ring) capture.Error!capture.Backend,
) !void {
    if (self.is_recording) return;

    try self.prepareForStart();

    const stream = try capture.Stream.openWithBackend(self.allocator, self.streamOptions(), make);
    errdefer stream.close();

    try self.activateStream(stream);
}

fn streamOptions(self: *const AudioCapture) capture.Options {
    const raw_id = self.device_uid orelse self.device_name;
    const device_id = if (raw_id) |id|
        if (id.len > 0) id else null
    else
        null;
    const rate: u32 = if (self.sample_rate > 0) @intFromFloat(self.sample_rate) else 16000;
    const ch: u16 = if (self.channels > 0 and self.channels <= std.math.maxInt(u16))
        @intCast(self.channels)
    else
        1;
    return .{
        .sample_rate = rate,
        .channels = ch,
        .buffer_ms = ring_buffer_ms,
        .device_id = device_id,
        .fallback_to_default = true,
    };
}

fn prepareForStart(self: *AudioCapture) !void {
    self.mutex.lock();
    defer self.mutex.unlock();

    self.shrinkOversizedBufferLocked();
    self.buffer.clearRetainingCapacity();
    self.consecutive_zero_samples = 0;
    self.audio_level_bits.store(0, .release);
    self.capture_peak = 0;
    self.noise_floor_sum_squares = 0;
    self.noise_floor_sample_count = 0;
    self.device_selection_fell_back = false;
    try self.buffer.ensureTotalCapacity(self.allocator, initial_buffer_capacity);
}

fn activateStream(self: *AudioCapture, stream: *capture.Stream) !void {
    try stream.start();
    errdefer stream.stop();

    self.audio_level_bits.store(@bitCast(stream.currentLevel()), .release);
    self.device_selection_fell_back = stream.didFallbackToDefaultDevice();
    self.drain_stop.store(false, .release);

    {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.stream = stream;
    }

    self.drain_thread = std.Thread.spawn(.{}, drainLoop, .{self}) catch |err| {
        self.mutex.lock();
        self.stream = null;
        self.mutex.unlock();
        return err;
    };
    self.is_recording = true;
}

/// True when an explicitly selected input device could not be applied and
/// capture safely fell back to the system-default input.
pub fn didFallbackToDefaultDevice(self: *AudioCapture) bool {
    return self.device_selection_fell_back;
}

pub fn stop(self: *AudioCapture) void {
    if (!self.is_recording) return;

    // Stop the backend first (CoreAudio stop is non-immediate so the final
    // input buffer is still pushed into the lock-free ring).
    if (self.stream) |stream| {
        stream.stop();
    }

    // Join the consumer drain thread so no concurrent drain touches `stream`.
    self.drain_stop.store(true, .release);
    if (self.drain_thread) |thread| {
        thread.join();
        self.drain_thread = null;
    }

    // Final drain and teardown under the consumer mutex so concurrent readers
    // (e.g. a UI thread polling getAudioLevel) never race on `self.stream`.
    self.mutex.lock();
    defer self.mutex.unlock();

    self.drainStreamLocked();
    if (self.stream) |stream| {
        self.consecutive_zero_samples = stream.consecutiveZeroSamples();
        stream.close();
        self.stream = null;
    }
    self.audio_level_bits.store(0, .release);

    // Trim exponential growth slack after long recordings while preserving all
    // captured samples for `getSamples()` / `getSamplesMut()`.
    if (self.buffer.capacity > max_retained_capacity and self.buffer.capacity > self.buffer.items.len) {
        self.buffer.shrinkAndFree(self.allocator, self.buffer.items.len);
    }

    self.is_recording = false;
}

pub fn isRecording(self: *AudioCapture) bool {
    return self.is_recording;
}

/// Returns a slice into the internal buffer. Only safe to call when recording
/// is stopped.
pub fn getSamples(self: *AudioCapture) []const f32 {
    std.debug.assert(!self.is_recording);
    return self.buffer.items;
}

/// Mutable view into the captured samples. Same lifetime constraints as
/// `getSamples`; only safe when recording is stopped.
pub fn getSamplesMut(self: *AudioCapture) []f32 {
    std.debug.assert(!self.is_recording);
    return self.buffer.items;
}

pub fn copySamples(self: *AudioCapture, allocator: std.mem.Allocator) ![]f32 {
    self.mutex.lock();
    defer self.mutex.unlock();
    self.drainStreamLocked();
    return allocator.dupe(f32, self.buffer.items);
}

/// Copy only samples from the given offset onward, avoiding full-buffer
/// duplication. Returns a tuple of the copied slice and the total sample count
/// at time of copy.
pub fn copySamplesFrom(self: *AudioCapture, allocator: std.mem.Allocator, offset: usize) !struct { samples: []f32, total: usize } {
    self.mutex.lock();
    defer self.mutex.unlock();
    self.drainStreamLocked();
    const total = self.buffer.items.len;
    const from = @min(offset, total);
    return .{
        .samples = try allocator.dupe(f32, self.buffer.items[from..]),
        .total = total,
    };
}

pub fn getAudioLevel(self: *AudioCapture) f32 {
    return @bitCast(self.audio_level_bits.load(.acquire));
}

pub fn getSampleCount(self: *AudioCapture) usize {
    self.mutex.lock();
    defer self.mutex.unlock();
    self.drainStreamLocked();
    return self.buffer.items.len;
}

pub const LiveSnapshot = struct {
    rms: f32,
    peak: f32,
    noise_floor: f32,
    sample_count: usize,
    copied_samples: usize,
};

/// Copy the newest captured samples into the end of `destination`, padding the
/// beginning with silence until a full analysis window is available.
pub fn readLatestSamples(self: *AudioCapture, destination: []f32) LiveSnapshot {
    @memset(destination, 0);

    self.mutex.lock();
    defer self.mutex.unlock();

    self.drainStreamLocked();

    const copied = @min(destination.len, self.buffer.items.len);
    if (copied > 0) {
        @memcpy(
            destination[destination.len - copied ..],
            self.buffer.items[self.buffer.items.len - copied ..],
        );
    }
    return .{
        .rms = self.getAudioLevel(),
        .peak = self.capture_peak,
        .noise_floor = if (self.noise_floor_sample_count == 0)
            0
        else
            @sqrt(self.noise_floor_sum_squares / @as(f32, @floatFromInt(self.noise_floor_sample_count))),
        .sample_count = self.buffer.items.len,
        .copied_samples = copied,
    };
}

/// Trailing run of bit-exact-zero samples reported by the backend. Crosses the
/// stuck-mic threshold (~5 s = 80000 samples at 16 kHz) when the input device
/// stops delivering real audio. Resets to 0 on any non-zero sample.
pub fn getConsecutiveZeroSamples(self: *AudioCapture) usize {
    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.stream) |stream| {
        self.consecutive_zero_samples = stream.consecutiveZeroSamples();
    }
    return self.consecutive_zero_samples;
}

pub fn clearBuffer(self: *AudioCapture) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    self.shrinkOversizedBufferLocked();
    self.buffer.clearRetainingCapacity();
}

fn shrinkOversizedBufferLocked(self: *AudioCapture) void {
    if (self.buffer.capacity > max_retained_capacity) {
        self.buffer.shrinkAndFree(self.allocator, 0);
    }
}

fn drainLoop(self: *AudioCapture) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    while (!self.drain_stop.load(.acquire)) {
        self.mutex.lock();
        self.drainStreamLocked();
        self.mutex.unlock();

        std.Io.sleep(io, .fromNanoseconds(drain_interval_ns), .awake) catch {};
    }
}

fn drainStreamLocked(self: *AudioCapture) void {
    const stream = self.stream orelse return;
    var scratch: [2048]f32 = undefined;
    while (true) {
        const count = stream.read(&scratch);
        if (count == 0) break;
        const chunk = scratch[0..count];
        self.buffer.appendSlice(self.allocator, chunk) catch {
            std.log.err("Failed to append drained audio samples", .{});
            break;
        };
        self.updateLiveMetrics(chunk);
    }
    self.audio_level_bits.store(@bitCast(stream.currentLevel()), .release);
}

fn updateLiveMetrics(self: *AudioCapture, samples: []const f32) void {
    self.capture_peak = @max(self.capture_peak, simd.maxAbs(samples));

    const noise_window_samples: usize = 8000;
    const remaining = noise_window_samples -| self.noise_floor_sample_count;
    const count = @min(remaining, samples.len);
    if (count == 0) return;
    self.noise_floor_sum_squares += simd.energy(samples[0..count]).sum_of_squares;
    self.noise_floor_sample_count += count;
}

// Signal processing lives in the pure audio library (`zig build test-audio`).
// Re-exported here so existing callers keep working with a single implementation.
pub const detectVoiceActivity = vad.detectVoiceActivity;
pub const TrimBounds = vad.TrimBounds;
pub const trimSilenceBounds = vad.trimSilenceBounds;
pub const computeNoiseFloor = vad.computeNoiseFloor;
pub const peakNormalize = level.peakNormalize;
pub const peakNormalizeWithMaxGain = level.peakNormalizeWithMaxGain;
pub const normalizeAdaptive = level.normalizeAdaptive;
pub const normalizeAdaptiveWithMaxGain = level.normalizeAdaptiveWithMaxGain;
pub const default_max_gain = level.default_max_gain;
pub const StreamingAgc = level.StreamingAgc;
pub const Biquad = audio.Biquad;
pub const hpf_80hz_16k = audio.hpf_80hz_16k;
pub const highPass80Hz = audio.highPass80Hz;
pub const removeDcAndRumble = audio.removeDcAndRumble;
pub const denoiseInPlace = audio.denoiseInPlace;
pub const prepareForAsr = audio.prepareForAsr;
pub const PrepareOptions = audio.PrepareOptions;
pub const resample = audio.resample;

const FakeBackend = struct {
    ring: *capture.Ring,
    device_id: ?[]const u8 = null,
    fell_back: std.atomic.Value(bool) = .init(false),
    level: std.atomic.Value(u32) = .init(0),
    zeros: std.atomic.Value(usize) = .init(0),

    fn make(allocator: std.mem.Allocator, options: capture.Options, ring: *capture.Ring) capture.Error!capture.Backend {
        const self = allocator.create(FakeBackend) catch return capture.Error.OutOfMemory;
        self.* = .{ .ring = ring, .device_id = options.device_id };
        return .{
            .ptr = self,
            .vtable = &.{
                .start = startImpl,
                .stop = stopImpl,
                .destroy = destroyImpl,
                .currentLevel = currentLevelImpl,
                .consecutiveZeroSamples = consecutiveZeroSamplesImpl,
                .didFallbackToDefaultDevice = didFallbackImpl,
            },
        };
    }

    fn startImpl(ptr: *anyopaque) capture.Error!void {
        const self: *FakeBackend = @ptrCast(@alignCast(ptr));
        if (self.device_id) |id| {
            if (std.mem.eql(u8, id, "missing-uid")) {
                self.fell_back.store(true, .release);
            }
        }
        var block: [512]f32 = undefined;
        @memset(&block, 0.25);
        self.level.store(@bitCast(@as(f32, 0.25)), .release);
        self.zeros.store(0, .release);
        self.ring.write(&block);
    }

    fn stopImpl(ptr: *anyopaque) void {
        const self: *FakeBackend = @ptrCast(@alignCast(ptr));
        // Deliver a final trailing buffer during non-immediate stop.
        var tail: [128]f32 = undefined;
        @memset(&tail, 0.5);
        self.ring.write(&tail);
        self.level.store(0, .release);
    }

    fn destroyImpl(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *FakeBackend = @ptrCast(@alignCast(ptr));
        allocator.destroy(self);
    }

    fn currentLevelImpl(ptr: *anyopaque) f32 {
        const self: *FakeBackend = @ptrCast(@alignCast(ptr));
        return @bitCast(self.level.load(.acquire));
    }

    fn consecutiveZeroSamplesImpl(ptr: *anyopaque) usize {
        const self: *FakeBackend = @ptrCast(@alignCast(ptr));
        return self.zeros.load(.acquire);
    }

    fn didFallbackImpl(ptr: *anyopaque) bool {
        const self: *FakeBackend = @ptrCast(@alignCast(ptr));
        return self.fell_back.load(.acquire);
    }
};

test "AudioCapture drains lock-free stream, reports fallback, and preserves stop tail" {
    var rec = try AudioCapture.initWithConfig(std.testing.allocator, .{
        .device_uid = "missing-uid",
    });
    defer rec.deinit();

    try rec.startWithBackend(FakeBackend.make);
    try std.testing.expect(rec.isRecording());
    try std.testing.expect(rec.didFallbackToDefaultDevice());
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), rec.getAudioLevel(), 0.0001);
    try std.testing.expectEqual(@as(usize, 512), rec.getSampleCount());

    var latest: [256]f32 = undefined;
    const snap = rec.readLatestSamples(&latest);
    try std.testing.expectEqual(@as(usize, 512), snap.sample_count);
    try std.testing.expectEqual(@as(usize, 256), snap.copied_samples);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), snap.peak, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), snap.noise_floor, 0.0001);

    const copied = try rec.copySamplesFrom(std.testing.allocator, 400);
    defer std.testing.allocator.free(copied.samples);
    try std.testing.expectEqual(@as(usize, 112), copied.samples.len);
    try std.testing.expectEqual(@as(usize, 512), copied.total);

    rec.stop();
    try std.testing.expect(!rec.isRecording());
    try std.testing.expectEqual(@as(f32, 0), rec.getAudioLevel());

    // Final 128-sample tail written during stop() must have been drained.
    const samples = rec.getSamples();
    try std.testing.expectEqual(@as(usize, 640), samples.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), samples[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), samples[639], 0.0001);
}

test "AudioCapture shrinks retained high-water-mark buffer after long sessions" {
    var rec = try AudioCapture.init(std.testing.allocator);
    defer rec.deinit();

    // Simulate a long session exceeding max_retained_capacity (>60s).
    try rec.buffer.ensureTotalCapacity(std.testing.allocator, max_retained_capacity + 16000 * 30);
    try std.testing.expect(rec.buffer.capacity > max_retained_capacity);

    // clearBuffer() must shrink oversized buffers back to 0.
    rec.clearBuffer();
    try std.testing.expectEqual(@as(usize, 0), rec.buffer.capacity);

    // Starting a new session after an oversized buffer must shrink back to initial capacity.
    try rec.buffer.ensureTotalCapacity(std.testing.allocator, max_retained_capacity + 16000 * 30);
    try rec.startWithBackend(FakeBackend.make);
    try std.testing.expect(rec.buffer.capacity <= max_retained_capacity);
    rec.stop();
}
