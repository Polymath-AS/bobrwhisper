//! Microphone capture, with one interface over per-OS backends.
//!
//! What a backend must hide: CoreAudio hands you buffers on its own thread via a
//! callback, ALSA wants you to block in a read loop on a thread you own, and
//! WASAPI does something else again. What a caller gets instead is a stream it
//! polls — `read` into your own buffer, whenever suits you.
//!
//! Polling rather than a callback is a deliberate choice for a library with a C
//! ABI. A callback would run on the audio thread, where an embedder that blocks
//! or allocates causes dropouts, and it would be awkward to bind from any
//! language with a runtime. The cost is a fixed-size ring and a bounded latency;
//! the benefit is that no embedder can break the audio thread.
//!
//! Depends on the audio library for format conversion, and on nothing else. The
//! ASR library is not involved: capture produces the 16 kHz mono float that
//! libwhisper consumes, but neither library knows about the other.

const std = @import("std");
const builtin = @import("builtin");
const audio = @import("audio");

pub const Ring = @import("Ring.zig");

/// The backend for this host, chosen at compile time. `unsupported` reports
/// UnsupportedPlatform from `open` rather than failing the build, so the library
/// still compiles and links everywhere — a Windows consumer gets a clear runtime
/// error instead of a missing symbol.
pub const backend = switch (builtin.os.tag) {
    .macos, .ios => @import("coreaudio.zig"),
    .linux => @import("alsa.zig"),
    else => @import("unsupported.zig"),
};

pub const Error = error{
    UnsupportedPlatform,
    DeviceNotFound,
    OpenFailed,
    AlreadyRunning,
    OutOfMemory,
};

pub const DeviceKind = enum {
    internal,
    bluetooth,
    usb,
    unknown,

    pub fn fromString(s: []const u8) ?DeviceKind {
        return std.meta.stringToEnum(DeviceKind, s);
    }
};

pub const Options = struct {
    /// Rate to request from the device. Backends that cannot honour it convert.
    sample_rate: u32 = audio.asr_sample_rate,
    channels: u16 = 1,
    /// How much audio the ring holds. Beyond this the oldest samples are
    /// dropped, which is the right failure for live capture: a consumer that
    /// stalls should lose old audio, not accumulate unbounded memory.
    buffer_ms: u32 = 5000,
    /// Backend-specific device identifier; null selects the default input.
    device_id: ?[]const u8 = null,
    /// When true, an unavailable or rejected `device_id` falls back to the
    /// system default input and reports `didFallbackToDefaultDevice() == true`
    /// instead of failing with `Error.DeviceNotFound`.
    fallback_to_default: bool = true,
};

/// A capture backend, behind a vtable so tests can substitute a fake and so a
/// file or loopback source stays possible without touching this file.
pub const Backend = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        start: *const fn (ptr: *anyopaque) Error!void,
        stop: *const fn (ptr: *anyopaque) void,
        destroy: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) void,
        currentLevel: ?*const fn (ptr: *anyopaque) f32 = null,
        consecutiveZeroSamples: ?*const fn (ptr: *anyopaque) usize = null,
        didFallbackToDefaultDevice: ?*const fn (ptr: *anyopaque) bool = null,
    };
};

pub const Stream = struct {
    allocator: std.mem.Allocator,
    ring: Ring,
    impl: Backend,
    options: Options,
    running: bool = false,

    /// Open the device without starting it. Call `start` to begin capture.
    pub fn open(allocator: std.mem.Allocator, options: Options) Error!*Stream {
        std.debug.assert(options.sample_rate > 0);
        std.debug.assert(options.channels > 0);

        const stream = allocator.create(Stream) catch return Error.OutOfMemory;
        errdefer allocator.destroy(stream);

        const capacity = ringCapacity(options);
        var ring = Ring.init(allocator, capacity) catch return Error.OutOfMemory;
        errdefer ring.deinit();

        stream.* = .{
            .allocator = allocator,
            .ring = ring,
            .impl = undefined,
            .options = options,
        };
        stream.impl = try backend.open(allocator, options, &stream.ring);
        return stream;
    }

    /// Open with a caller-supplied backend. This is how the tests drive a stream
    /// without a microphone, and how a non-device source would plug in.
    pub fn openWithBackend(
        allocator: std.mem.Allocator,
        options: Options,
        make: *const fn (std.mem.Allocator, Options, *Ring) Error!Backend,
    ) Error!*Stream {
        const stream = allocator.create(Stream) catch return Error.OutOfMemory;
        errdefer allocator.destroy(stream);

        var ring = Ring.init(allocator, ringCapacity(options)) catch return Error.OutOfMemory;
        errdefer ring.deinit();

        stream.* = .{
            .allocator = allocator,
            .ring = ring,
            .impl = undefined,
            .options = options,
        };
        stream.impl = try make(allocator, options, &stream.ring);
        return stream;
    }

    pub fn close(self: *Stream) void {
        if (self.running) self.stop();
        self.impl.vtable.destroy(self.impl.ptr, self.allocator);
        self.ring.deinit();
        self.allocator.destroy(self);
    }

    pub fn start(self: *Stream) Error!void {
        if (self.running) return Error.AlreadyRunning;
        self.ring.clear();
        try self.impl.vtable.start(self.impl.ptr);
        self.running = true;
    }

    pub fn stop(self: *Stream) void {
        if (!self.running) return;
        self.impl.vtable.stop(self.impl.ptr);
        self.running = false;
    }

    pub fn isRunning(self: *const Stream) bool {
        return self.running;
    }

    /// Copy out up to `out.len` captured samples, oldest first. Returns how many
    /// were written; zero simply means nothing has arrived yet.
    pub fn read(self: *Stream, out: []f32) usize {
        return self.ring.read(out);
    }

    pub fn available(self: *Stream) usize {
        return self.ring.available();
    }

    /// Samples lost because the consumer did not keep up. Non-zero means `read`
    /// is being called too slowly, or `buffer_ms` is too small.
    pub fn dropped(self: *Stream) u64 {
        return self.ring.droppedCount();
    }

    /// RMS level of the most recent captured buffer, or 0 when stopped.
    pub fn currentLevel(self: *const Stream) f32 {
        if (self.impl.vtable.currentLevel) |func| {
            return func(self.impl.ptr);
        }
        return 0;
    }

    /// Trailing count of bit-exact-zero samples from the input device, used for
    /// stuck-microphone detection. Resets to 0 on any non-zero sample.
    pub fn consecutiveZeroSamples(self: *const Stream) usize {
        if (self.impl.vtable.consecutiveZeroSamples) |func| {
            return func(self.impl.ptr);
        }
        return 0;
    }

    /// True when an explicitly requested `device_id` was unavailable or rejected
    /// and the backend fell back to the system default input.
    pub fn didFallbackToDefaultDevice(self: *const Stream) bool {
        if (self.impl.vtable.didFallbackToDefaultDevice) |func| {
            return func(self.impl.ptr);
        }
        return false;
    }

    fn ringCapacity(options: Options) usize {
        const per_ms = @as(usize, options.sample_rate) / 1000;
        return @max(1024, per_ms * @max(1, options.buffer_ms));
    }
};

/// Enumerate input devices. The caller owns the returned slice and each name;
/// release with `freeDevices`.
pub fn listDevices(allocator: std.mem.Allocator) Error![]Device {
    return backend.listDevices(allocator);
}

pub fn freeDevices(allocator: std.mem.Allocator, devices: []Device) void {
    for (devices) |device| {
        allocator.free(device.id);
        allocator.free(device.name);
    }
    allocator.free(devices);
}

pub const Device = struct {
    /// Opaque to the caller; pass back as `Options.device_id`.
    id: []const u8,
    name: []const u8,
    is_default: bool,
    kind: DeviceKind = .unknown,
};

test {
    _ = Ring;
    _ = backend;
}

/// A backend that produces a fixed tone (or silence / fallback on request), so
/// the stream lifecycle and telemetry are testable without a microphone.
const TestBackend = struct {
    ring: *Ring,
    started: bool = false,
    stopped: bool = false,
    device_id: ?[]const u8 = null,
    fallback_to_default: bool = true,
    fell_back: std.atomic.Value(bool) = .init(false),
    level: std.atomic.Value(u32) = .init(0),
    consecutive_zeros: std.atomic.Value(usize) = .init(0),

    fn make(allocator: std.mem.Allocator, options: Options, ring: *Ring) Error!Backend {
        const self = allocator.create(TestBackend) catch return Error.OutOfMemory;
        self.* = .{
            .ring = ring,
            .device_id = options.device_id,
            .fallback_to_default = options.fallback_to_default,
        };
        return .{
            .ptr = self,
            .vtable = &.{
                .start = start,
                .stop = stop,
                .destroy = destroy,
                .currentLevel = currentLevel,
                .consecutiveZeroSamples = consecutiveZeroSamples,
                .didFallbackToDefaultDevice = didFallbackToDefaultDevice,
            },
        };
    }

    fn pushSamples(self: *TestBackend, incoming: []const f32) void {
        const energy = audio.simd.energy(incoming);
        const rms = @sqrt(energy.sum_of_squares / @as(f32, @floatFromInt(incoming.len)));
        self.level.store(@bitCast(rms), .release);
        if (energy.all_zero) {
            _ = self.consecutive_zeros.fetchAdd(incoming.len, .monotonic);
        } else {
            self.consecutive_zeros.store(0, .release);
        }
        self.ring.write(incoming);
    }

    fn start(ptr: *anyopaque) Error!void {
        const self: *TestBackend = @ptrCast(@alignCast(ptr));
        self.fell_back.store(false, .release);
        self.consecutive_zeros.store(0, .release);

        if (self.device_id) |id| {
            if (std.mem.eql(u8, id, "missing-device")) {
                if (self.fallback_to_default) {
                    self.fell_back.store(true, .release);
                } else {
                    return Error.DeviceNotFound;
                }
            }
        }

        self.started = true;
        // Stand in for an audio callback delivering one buffer.
        var block: [256]f32 = undefined;
        if (self.device_id != null and std.mem.eql(u8, self.device_id.?, "stuck-zero-device")) {
            @memset(&block, 0.0);
        } else {
            @memset(&block, 0.25);
        }
        self.pushSamples(&block);
    }

    fn stop(ptr: *anyopaque) void {
        const self: *TestBackend = @ptrCast(@alignCast(ptr));
        self.stopped = true;
        self.level.store(0, .release);
    }

    fn destroy(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *TestBackend = @ptrCast(@alignCast(ptr));
        allocator.destroy(self);
    }

    fn currentLevel(ptr: *anyopaque) f32 {
        const self: *TestBackend = @ptrCast(@alignCast(ptr));
        return @bitCast(self.level.load(.acquire));
    }

    fn consecutiveZeroSamples(ptr: *anyopaque) usize {
        const self: *TestBackend = @ptrCast(@alignCast(ptr));
        return self.consecutive_zeros.load(.acquire);
    }

    fn didFallbackToDefaultDevice(ptr: *anyopaque) bool {
        const self: *TestBackend = @ptrCast(@alignCast(ptr));
        return self.fell_back.load(.acquire);
    }
};

test "DeviceKind.fromString round-trip" {
    try std.testing.expectEqual(DeviceKind.internal, DeviceKind.fromString("internal").?);
    try std.testing.expectEqual(DeviceKind.bluetooth, DeviceKind.fromString("bluetooth").?);
    try std.testing.expectEqual(DeviceKind.usb, DeviceKind.fromString("usb").?);
    try std.testing.expectEqual(DeviceKind.unknown, DeviceKind.fromString("unknown").?);
    try std.testing.expectEqual(@as(?DeviceKind, null), DeviceKind.fromString("nope"));
}

test "stream lifecycle delivers samples a caller can read" {
    const stream = try Stream.openWithBackend(std.testing.allocator, .{}, TestBackend.make);
    defer stream.close();

    try std.testing.expect(!stream.isRunning());
    try std.testing.expectEqual(@as(usize, 0), stream.available());
    try std.testing.expectEqual(@as(f32, 0), stream.currentLevel());

    try stream.start();
    try std.testing.expect(stream.isRunning());
    try std.testing.expectEqual(@as(usize, 256), stream.available());
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), stream.currentLevel(), 0.0001);
    try std.testing.expectEqual(@as(usize, 0), stream.consecutiveZeroSamples());
    try std.testing.expect(!stream.didFallbackToDefaultDevice());

    var out: [512]f32 = undefined;
    try std.testing.expectEqual(@as(usize, 256), stream.read(&out));
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), out[0], 0.0001);
    try std.testing.expectEqual(@as(u64, 0), stream.dropped());

    stream.stop();
    try std.testing.expect(!stream.isRunning());
    try std.testing.expectEqual(@as(f32, 0), stream.currentLevel());
}

test "stream exposes consecutiveZeroSamples and device fallback" {
    {
        const stream = try Stream.openWithBackend(
            std.testing.allocator,
            .{ .device_id = "stuck-zero-device" },
            TestBackend.make,
        );
        defer stream.close();
        try stream.start();
        try std.testing.expectEqual(@as(usize, 256), stream.consecutiveZeroSamples());
        try std.testing.expectEqual(@as(f32, 0), stream.currentLevel());
        const tb: *TestBackend = @ptrCast(@alignCast(stream.impl.ptr));
        const zeros = [_]f32{0.0} ** 128;
        tb.pushSamples(&zeros);
        try std.testing.expectEqual(@as(usize, 384), stream.consecutiveZeroSamples());
        const signal = [_]f32{0.5} ** 64;
        tb.pushSamples(&signal);
        try std.testing.expectEqual(@as(usize, 0), stream.consecutiveZeroSamples());
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), stream.currentLevel(), 0.0001);
    }

    {
        const stream = try Stream.openWithBackend(
            std.testing.allocator,
            .{ .device_id = "missing-device", .fallback_to_default = true },
            TestBackend.make,
        );
        defer stream.close();
        try stream.start();
        try std.testing.expect(stream.didFallbackToDefaultDevice());
    }

    {
        const stream = try Stream.openWithBackend(
            std.testing.allocator,
            .{ .device_id = "missing-device", .fallback_to_default = false },
            TestBackend.make,
        );
        defer stream.close();
        try std.testing.expectError(Error.DeviceNotFound, stream.start());
    }
}

test "starting twice is an error rather than a second device open" {
    const stream = try Stream.openWithBackend(std.testing.allocator, .{}, TestBackend.make);
    defer stream.close();

    try stream.start();
    try std.testing.expectError(Error.AlreadyRunning, stream.start());
}

test "stopping an idle stream is harmless" {
    const stream = try Stream.openWithBackend(std.testing.allocator, .{}, TestBackend.make);
    defer stream.close();
    stream.stop();
    stream.stop();
    try std.testing.expect(!stream.isRunning());
}

test "close stops a running stream" {
    const stream = try Stream.openWithBackend(std.testing.allocator, .{}, TestBackend.make);
    try stream.start();
    // close() must not leak the backend or leave the device open.
    stream.close();
}

test "restarting clears audio left from the previous run" {
    const stream = try Stream.openWithBackend(std.testing.allocator, .{}, TestBackend.make);
    defer stream.close();

    try stream.start();
    try std.testing.expectEqual(@as(usize, 256), stream.available());
    stream.stop();

    try stream.start();
    // Not 512: start() clears, so the second run contributes only its own audio.
    try std.testing.expectEqual(@as(usize, 256), stream.available());
}

test "ring capacity follows buffer_ms and has a floor" {
    try std.testing.expectEqual(@as(usize, 16000), Stream.ringCapacity(.{
        .sample_rate = 16000,
        .buffer_ms = 1000,
    }));
    // A tiny request still gets a usable buffer rather than a few samples.
    try std.testing.expectEqual(@as(usize, 1024), Stream.ringCapacity(.{
        .sample_rate = 16000,
        .buffer_ms = 1,
    }));
}

test "a slow consumer loses old audio and can tell" {
    const stream = try Stream.openWithBackend(
        std.testing.allocator,
        .{ .sample_rate = 16000, .buffer_ms = 1 }, // 1024-sample floor
        TestBackend.make,
    );
    defer stream.close();

    try stream.start();
    // Five 256-sample buffers exceed the 1024-sample ring.
    for (0..4) |_| try stream.impl.vtable.start(stream.impl.ptr);
    try std.testing.expect(stream.dropped() > 0);
    try std.testing.expectEqual(@as(usize, 1024), stream.available());
}
