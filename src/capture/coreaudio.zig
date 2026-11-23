//! CoreAudio (AudioQueue) capture backend for macOS and iOS.
//!
//! Two behaviours here are load-bearing:
//!
//!   * The queue is created in `start` and disposed in `stop`, not held open for
//!     the life of the stream. A stopped AudioQueue stays bound to the device it
//!     was created with, so recreating it per run is what lets a device change
//!     take effect without touching the system-wide input selection.
//!   * `stop` is non-immediate, so CoreAudio delivers its final input buffer.
//!     Stopping immediately truncates the last word spoken before key release.
//!
//! The extern surface is narrow deliberately. Zig 0.16 deprecated @cImport in
//! favour of build-system translation, and Apple's AudioToolbox headers use
//! Clang blocks that translate-c cannot consume reliably, so declaring the dozen
//! entry points this needs is more robust than translating the SDK.

const std = @import("std");
const builtin = @import("builtin");
const audio = @import("audio");
const capture = @import("main.zig");

/// This host has a real backend.
pub const supported = true;

const c = struct {
    pub const OSStatus = i32;
    pub const UInt32 = u32;
    pub const Float64 = f64;
    pub const AudioFormatID = UInt32;
    pub const AudioFormatFlags = UInt32;
    pub const AudioQueueRef = ?*opaque {};
    pub const CFStringRef = ?*opaque {};

    pub const AudioStreamBasicDescription = extern struct {
        mSampleRate: Float64,
        mFormatID: AudioFormatID,
        mFormatFlags: AudioFormatFlags,
        mBytesPerPacket: UInt32,
        mFramesPerPacket: UInt32,
        mBytesPerFrame: UInt32,
        mChannelsPerFrame: UInt32,
        mBitsPerChannel: UInt32,
        mReserved: UInt32,
    };

    pub const AudioTimeStamp = opaque {};
    pub const AudioStreamPacketDescription = opaque {};

    pub const AudioQueueBuffer = extern struct {
        mAudioDataBytesCapacity: UInt32,
        mAudioData: ?*anyopaque,
        mAudioDataByteSize: UInt32,
        mUserData: ?*anyopaque,
        mPacketDescriptionCapacity: UInt32,
        mPacketDescriptions: ?*AudioStreamPacketDescription,
        mPacketDescriptionCount: UInt32,
    };
    pub const AudioQueueBufferRef = *AudioQueueBuffer;

    pub const AudioQueueInputCallback = *const fn (
        inUserData: ?*anyopaque,
        inAQ: AudioQueueRef,
        inBuffer: AudioQueueBufferRef,
        inStartTime: *const AudioTimeStamp,
        inNumberPacketDescriptions: UInt32,
        inPacketDescs: ?*const AudioStreamPacketDescription,
    ) callconv(.c) void;

    pub const noErr: OSStatus = 0;
    pub const kAudioFormatLinearPCM: AudioFormatID = 0x6c70636d;
    pub const kAudioFormatFlagIsFloat: AudioFormatFlags = 1 << 0;
    pub const kAudioFormatFlagIsPacked: AudioFormatFlags = 1 << 3;
    pub const kCFStringEncodingUTF8: UInt32 = 0x08000100;

    pub extern "c" fn AudioQueueNewInput(
        inFormat: *const AudioStreamBasicDescription,
        inCallbackProc: AudioQueueInputCallback,
        inUserData: ?*anyopaque,
        inCallbackRunLoop: ?*anyopaque,
        inCallbackRunLoopMode: ?*anyopaque,
        inFlags: UInt32,
        outAQ: *AudioQueueRef,
    ) OSStatus;
    pub extern "c" fn AudioQueueAllocateBuffer(
        inAQ: AudioQueueRef,
        inBufferByteSize: UInt32,
        outBuffer: *AudioQueueBufferRef,
    ) OSStatus;
    pub extern "c" fn AudioQueueEnqueueBuffer(
        inAQ: AudioQueueRef,
        inBuffer: AudioQueueBufferRef,
        inNumPacketDescs: UInt32,
        inPacketDescs: ?*const AudioStreamPacketDescription,
    ) OSStatus;
    pub extern "c" fn AudioQueueStart(inAQ: AudioQueueRef, inStartTime: ?*const AudioTimeStamp) OSStatus;
    pub extern "c" fn AudioQueueSetProperty(
        inAQ: AudioQueueRef,
        inID: UInt32,
        inDataSize: UInt32,
        inData: *const anyopaque,
    ) OSStatus;
    pub extern "c" fn AudioQueueStop(inAQ: AudioQueueRef, inImmediate: u8) OSStatus;
    pub extern "c" fn AudioQueueDispose(inAQ: AudioQueueRef, inImmediate: u8) OSStatus;
    pub extern "c" fn CFStringCreateWithBytes(
        alloc: ?*anyopaque,
        bytes: [*]const u8,
        numBytes: c_long,
        encoding: UInt32,
        isExternalRepresentation: u8,
    ) CFStringRef;
    pub extern "c" fn CFStringGetCString(
        theString: CFStringRef,
        buffer: [*]u8,
        bufferSize: c_long,
        encoding: UInt32,
    ) i32;
    pub extern "c" fn CFRelease(cf: *const anyopaque) void;
};

/// CoreAudio HAL property APIs for input-device discovery (macOS only;
/// AudioObject* APIs do not exist on iOS).
const hal = if (builtin.os.tag == .macos) struct {
    pub const OSStatus = i32;
    pub const UInt32 = u32;
    pub const AudioObjectID = UInt32;

    pub const AudioObjectPropertyAddress = extern struct {
        mSelector: UInt32,
        mScope: UInt32,
        mElement: UInt32,
    };

    pub const kAudioObjectSystemObject: AudioObjectID = 1;
    pub const kAudioObjectPropertyElementMain: UInt32 = 0;

    pub extern "c" fn AudioObjectGetPropertyData(
        inObjectID: AudioObjectID,
        inAddress: *const AudioObjectPropertyAddress,
        inQualifierDataSize: UInt32,
        inQualifierData: ?*const anyopaque,
        ioDataSize: *UInt32,
        outData: *anyopaque,
    ) OSStatus;

    pub extern "c" fn AudioObjectGetPropertyDataSize(
        inObjectID: AudioObjectID,
        inAddress: *const AudioObjectPropertyAddress,
        inQualifierDataSize: UInt32,
        inQualifierData: ?*const anyopaque,
        outDataSize: *UInt32,
    ) OSStatus;
} else struct {};

inline fn fourCC(comptime s: *const [4]u8) u32 {
    return (@as(u32, s[0]) << 24) | (@as(u32, s[1]) << 16) | (@as(u32, s[2]) << 8) | @as(u32, s[3]);
}

/// Three buffers in flight is enough to keep the device fed while one is being
/// drained, without adding latency.
const buffer_count = 3;

/// Milliseconds of audio per AudioQueue buffer.
const buffer_duration_ms = 30;

const CoreAudio = struct {
    allocator: std.mem.Allocator,
    ring: *capture.Ring,
    queue: c.AudioQueueRef = null,
    sample_rate: f64,
    channels: u16,
    /// Owned copy of the device UID, since Options borrows it.
    device_uid: ?[]const u8,
    allow_default_fallback: bool,
    fell_back_to_default: bool = false,
};

pub fn open(
    allocator: std.mem.Allocator,
    options: capture.Options,
    ring: *capture.Ring,
) capture.Error!capture.Backend {
    const self = allocator.create(CoreAudio) catch return capture.Error.OutOfMemory;
    errdefer allocator.destroy(self);

    const uid = if (options.device_id) |id|
        if (id.len > 0) allocator.dupe(u8, id) catch return capture.Error.OutOfMemory else null
    else
        null;

    self.* = .{
        .allocator = allocator,
        .ring = ring,
        .sample_rate = @floatFromInt(options.sample_rate),
        .channels = options.channels,
        .device_uid = uid,
        .allow_default_fallback = options.allow_default_fallback,
    };

    return .{
        .ptr = self,
        .vtable = &.{
            .start = start,
            .stop = stop,
            .destroy = destroy,
            .fell_back_to_default = fellBackToDefault,
        },
    };
}

fn fellBackToDefault(ptr: *anyopaque) bool {
    const self: *const CoreAudio = @ptrCast(@alignCast(ptr));
    return self.fell_back_to_default;
}

fn start(ptr: *anyopaque) capture.Error!void {
    const self: *CoreAudio = @ptrCast(@alignCast(ptr));
    if (self.queue != null) return capture.Error.AlreadyRunning;

    self.fell_back_to_default = false;

    var format: c.AudioStreamBasicDescription = .{
        .mSampleRate = self.sample_rate,
        .mFormatID = c.kAudioFormatLinearPCM,
        .mFormatFlags = c.kAudioFormatFlagIsFloat | c.kAudioFormatFlagIsPacked,
        .mBytesPerPacket = @sizeOf(f32) * self.channels,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = @sizeOf(f32) * self.channels,
        .mChannelsPerFrame = self.channels,
        .mBitsPerChannel = 32,
        .mReserved = 0,
    };

    var queue: c.AudioQueueRef = null;
    if (c.AudioQueueNewInput(&format, inputCallback, self, null, null, 0, &queue) != c.noErr) {
        return capture.Error.OpenFailed;
    }
    errdefer _ = c.AudioQueueDispose(queue, 1);

    if (self.device_uid) |uid| {
        const uid_ref = c.CFStringCreateWithBytes(
            null,
            uid.ptr,
            @intCast(uid.len),
            c.kCFStringEncodingUTF8,
            0,
        );
        if (uid_ref) |ref| {
            defer c.CFRelease(ref);
            var property: c.CFStringRef = ref;
            // 'aqcd' is kAudioQueueProperty_CurrentDevice.
            const status = c.AudioQueueSetProperty(
                queue,
                comptime fourCC("aqcd"),
                @sizeOf(c.CFStringRef),
                @ptrCast(&property),
            );
            if (status != c.noErr) {
                if (self.allow_default_fallback) {
                    self.fell_back_to_default = true;
                    std.log.warn(
                        "AudioQueue rejected selected input UID (status {}); using system default",
                        .{status},
                    );
                } else {
                    return capture.Error.DeviceNotFound;
                }
            }
        } else {
            if (self.allow_default_fallback) {
                self.fell_back_to_default = true;
            } else {
                return capture.Error.DeviceNotFound;
            }
        }
    }

    const bytes_per_buffer: u32 = @intFromFloat(
        self.sample_rate * (@as(f64, buffer_duration_ms) / 1000.0) *
            @as(f64, @floatFromInt(@sizeOf(f32) * self.channels)),
    );
    for (0..buffer_count) |_| {
        var buffer: c.AudioQueueBufferRef = undefined;
        if (c.AudioQueueAllocateBuffer(queue, bytes_per_buffer, &buffer) != c.noErr) {
            return capture.Error.OpenFailed;
        }
        if (c.AudioQueueEnqueueBuffer(queue, buffer, 0, null) != c.noErr) {
            return capture.Error.OpenFailed;
        }
    }

    // A failure here is usually a denied microphone permission.
    if (c.AudioQueueStart(queue, null) != c.noErr) return capture.Error.OpenFailed;

    self.queue = queue;
}

fn stop(ptr: *anyopaque) void {
    const self: *CoreAudio = @ptrCast(@alignCast(ptr));
    const queue = self.queue orelse return;
    // Non-immediate, so the last input buffer is still delivered.
    _ = c.AudioQueueStop(queue, 0);
    _ = c.AudioQueueDispose(queue, 1);
    self.queue = null;
}

fn destroy(ptr: *anyopaque, allocator: std.mem.Allocator) void {
    const self: *CoreAudio = @ptrCast(@alignCast(ptr));
    stop(ptr);
    if (self.device_uid) |uid| allocator.free(uid);
    allocator.destroy(self);
}

/// Downmix interleaved `channels`-channel frames into `out` without allocating,
/// suitable for the real-time AudioQueue callback thread.
fn downmixFramesToMono(interleaved: []const f32, channels: u16, out: []f32) void {
    const frames = out.len;
    std.debug.assert(channels > 0);
    std.debug.assert(interleaved.len >= frames * @as(usize, channels));

    if (channels == 1) {
        @memcpy(out, interleaved[0..frames]);
        return;
    }
    if (channels == 2) {
        audio.simd.downmixStereo(interleaved[0 .. frames * 2], out);
        return;
    }
    const ch: usize = channels;
    const inv_ch: f32 = 1.0 / @as(f32, @floatFromInt(channels));
    for (0..frames) |frame| {
        var sum: f32 = 0;
        const base = frame * ch;
        for (0..ch) |c_idx| sum += interleaved[base + c_idx];
        out[frame] = sum * inv_ch;
    }
}

/// Runs on CoreAudio's audio thread. No allocation, no blocking: it writes into
/// the ring (which drops rather than grows) and re-enqueues the buffer.
fn inputCallback(
    userdata: ?*anyopaque,
    queue: c.AudioQueueRef,
    buffer: c.AudioQueueBufferRef,
    _: *const c.AudioTimeStamp,
    num_packets: u32,
    _: ?*const c.AudioStreamPacketDescription,
) callconv(.c) void {
    const self: *CoreAudio = @ptrCast(@alignCast(userdata orelse return));

    if (num_packets > 0) {
        if (buffer.*.mAudioData) |data| {
            const samples: [*]const f32 = @ptrCast(@alignCast(data));
            const frames: usize = num_packets;
            const channels: usize = self.channels;
            const interleaved = samples[0 .. frames * channels];

            if (channels == 1) {
                self.ring.write(interleaved);
            } else {
                var mono_chunk: [512]f32 = undefined;
                var offset: usize = 0;
                while (offset < frames) {
                    const n = @min(mono_chunk.len, frames - offset);
                    const chunk_in = interleaved[offset * channels .. (offset + n) * channels];
                    const chunk_out = mono_chunk[0..n];
                    downmixFramesToMono(chunk_in, self.channels, chunk_out);
                    self.ring.write(chunk_out);
                    offset += n;
                }
            }
        }
    }

    _ = c.AudioQueueEnqueueBuffer(queue, buffer, 0, null);
}

pub fn listDevices(allocator: std.mem.Allocator) capture.Error![]capture.Device {
    if (comptime builtin.os.tag == .macos) {
        if (listMacosInputDevices(allocator)) |devices| {
            if (devices.len > 0) return devices;
            allocator.free(devices);
        } else |_| {}
    }

    // Fallback for iOS (no CoreAudio HAL) or headless macOS hosts with no audio
    // devices attached: report the system default so unset device_id works.
    const devices = allocator.alloc(capture.Device, 1) catch return capture.Error.OutOfMemory;
    errdefer allocator.free(devices);

    const id = allocator.dupe(u8, "") catch return capture.Error.OutOfMemory;
    errdefer allocator.free(id);
    const name = allocator.dupe(u8, "System default input") catch return capture.Error.OutOfMemory;

    devices[0] = .{ .id = id, .name = name, .is_default = true, .kind = .unknown };
    return devices;
}

/// Best-effort probe of the macOS default input device (name, UID, transport
/// kind). Returns null on iOS or when CoreAudio has no default input.
pub fn detectDefaultInput(allocator: std.mem.Allocator) ?capture.Device {
    if (comptime builtin.os.tag != .macos) return null;
    const device_id = defaultInputDeviceId() catch return null;
    const name = deviceName(allocator, device_id) catch return null;
    errdefer allocator.free(name);
    const id = deviceUid(allocator, device_id) catch return null;
    return .{
        .id = id,
        .name = name,
        .is_default = true,
        .kind = transportKind(device_id),
    };
}

fn listMacosInputDevices(allocator: std.mem.Allocator) ![]capture.Device {
    if (comptime builtin.os.tag != .macos) return error.UnsupportedPlatform;

    const addr = hal.AudioObjectPropertyAddress{
        .mSelector = comptime fourCC("dev#"),
        .mScope = comptime fourCC("glob"),
        .mElement = hal.kAudioObjectPropertyElementMain,
    };
    var size: hal.UInt32 = 0;
    if (hal.AudioObjectGetPropertyDataSize(hal.kAudioObjectSystemObject, &addr, 0, null, &size) != 0) {
        return error.DeviceEnumerationFailed;
    }
    const count = size / @sizeOf(hal.AudioObjectID);
    const ids = try allocator.alloc(hal.AudioObjectID, count);
    defer allocator.free(ids);
    if (hal.AudioObjectGetPropertyData(hal.kAudioObjectSystemObject, &addr, 0, null, &size, ids.ptr) != 0) {
        return error.DeviceEnumerationFailed;
    }

    const default_id: ?hal.AudioObjectID = defaultInputDeviceId() catch null;

    var result = std.ArrayListUnmanaged(capture.Device).empty;
    errdefer {
        for (result.items) |device| device.deinit(allocator);
        result.deinit(allocator);
    }
    for (ids) |device_id| {
        if (!hasInputChannels(device_id)) continue;
        const name = deviceName(allocator, device_id) catch continue;
        const id = deviceUid(allocator, device_id) catch {
            allocator.free(name);
            continue;
        };
        result.append(allocator, .{
            .id = id,
            .name = name,
            .is_default = if (default_id) |d| d == device_id else false,
            .kind = transportKind(device_id),
        }) catch {
            allocator.free(name);
            allocator.free(id);
            return error.OutOfMemory;
        };
    }
    return result.toOwnedSlice(allocator);
}

fn hasInputChannels(device_id: hal.AudioObjectID) bool {
    const addr = hal.AudioObjectPropertyAddress{
        .mSelector = comptime fourCC("stm#"),
        .mScope = comptime fourCC("inpt"),
        .mElement = hal.kAudioObjectPropertyElementMain,
    };
    var size: hal.UInt32 = 0;
    if (hal.AudioObjectGetPropertyDataSize(device_id, &addr, 0, null, &size) != 0) return false;
    return size != 0;
}

fn defaultInputDeviceId() !hal.AudioObjectID {
    const addr = hal.AudioObjectPropertyAddress{
        .mSelector = comptime fourCC("dIn "),
        .mScope = comptime fourCC("glob"),
        .mElement = hal.kAudioObjectPropertyElementMain,
    };
    var device_id: hal.AudioObjectID = 0;
    var size: hal.UInt32 = @sizeOf(hal.AudioObjectID);
    const status = hal.AudioObjectGetPropertyData(
        hal.kAudioObjectSystemObject,
        &addr,
        0,
        null,
        &size,
        @ptrCast(&device_id),
    );
    if (status != 0 or device_id == 0) return error.NoDefaultInput;
    return device_id;
}

fn deviceName(allocator: std.mem.Allocator, device_id: hal.AudioObjectID) ![]u8 {
    return stringProperty(allocator, device_id, comptime fourCC("lnam"));
}

fn deviceUid(allocator: std.mem.Allocator, device_id: hal.AudioObjectID) ![]u8 {
    return stringProperty(allocator, device_id, comptime fourCC("uid "));
}

fn stringProperty(allocator: std.mem.Allocator, device_id: hal.AudioObjectID, selector: u32) ![]u8 {
    const addr = hal.AudioObjectPropertyAddress{
        .mSelector = selector,
        .mScope = comptime fourCC("glob"),
        .mElement = hal.kAudioObjectPropertyElementMain,
    };
    var name_ref: c.CFStringRef = null;
    var size: hal.UInt32 = @sizeOf(c.CFStringRef);
    const status = hal.AudioObjectGetPropertyData(
        device_id,
        &addr,
        0,
        null,
        &size,
        @ptrCast(&name_ref),
    );
    if (status != 0 or name_ref == null) return error.NoStringProperty;
    defer c.CFRelease(name_ref.?);

    var buf: [256]u8 = undefined;
    if (c.CFStringGetCString(name_ref, &buf, buf.len, c.kCFStringEncodingUTF8) == 0) {
        return error.NameDecode;
    }
    const slice = std.mem.sliceTo(&buf, 0);
    return allocator.dupe(u8, slice);
}

fn transportKind(device_id: hal.AudioObjectID) capture.DeviceKind {
    const addr = hal.AudioObjectPropertyAddress{
        .mSelector = comptime fourCC("tran"),
        .mScope = comptime fourCC("glob"),
        .mElement = hal.kAudioObjectPropertyElementMain,
    };
    var transport: hal.UInt32 = 0;
    var size: hal.UInt32 = @sizeOf(hal.UInt32);
    const status = hal.AudioObjectGetPropertyData(
        device_id,
        &addr,
        0,
        null,
        &size,
        @ptrCast(&transport),
    );
    if (status != 0) return .unknown;

    return switch (transport) {
        comptime fourCC("bltn") => .internal,
        comptime fourCC("blue"), comptime fourCC("blea") => .bluetooth,
        comptime fourCC("usb ") => .usb,
        else => .unknown,
    };
}

test "lists at least one input device" {
    const devices = try listDevices(std.testing.allocator);
    defer capture.freeDevices(std.testing.allocator, devices);
    try std.testing.expect(devices.len >= 1);
    for (devices) |device| {
        try std.testing.expect(device.name.len > 0);
    }
}

test "downmixFramesToMono handles stereo and multi-channel input" {
    const stereo = [_]f32{ 1.0, 0.0, 0.5, 0.5, -1.0, 1.0 };
    var mono: [3]f32 = undefined;
    downmixFramesToMono(&stereo, 2, &mono);
    try std.testing.expectEqualSlices(f32, &[_]f32{ 0.5, 0.5, 0.0 }, &mono);

    const quad = [_]f32{ 0.2, 0.4, 0.6, 0.8, 1.0, 1.0, -1.0, -1.0 };
    var mono2: [2]f32 = undefined;
    downmixFramesToMono(&quad, 4, &mono2);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), mono2[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), mono2[1], 1e-6);
}

// Opening an AudioQueue is not tested: it needs a real device and, on macOS, a
// granted microphone permission. The stream lifecycle around this backend is
// covered in main.zig through a substitute backend.
