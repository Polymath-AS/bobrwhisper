//! CoreAudio (AudioQueue + macOS HAL) capture backend for macOS and iOS.
//!
//! Two behaviours are load-bearing:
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
    pub extern "c" fn CFRelease(cf: *const anyopaque) void;
};

/// CoreAudio HAL surface for macOS device enumeration. iOS does not ship the
/// CoreAudio HAL (`AudioHardware.h`), so these externs are compiled on macOS only.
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

    pub extern "c" fn AudioObjectHasProperty(
        inObjectID: AudioObjectID,
        inAddress: *const AudioObjectPropertyAddress,
    ) u8;

    pub extern "c" fn AudioObjectIsPropertySettable(
        inObjectID: AudioObjectID,
        inAddress: *const AudioObjectPropertyAddress,
        outIsSettable: *u8,
    ) OSStatus;

    pub extern "c" fn AudioObjectGetPropertyData(
        inObjectID: AudioObjectID,
        inAddress: *const AudioObjectPropertyAddress,
        inQualifierDataSize: UInt32,
        inQualifierData: ?*const anyopaque,
        ioDataSize: *UInt32,
        outData: *anyopaque,
    ) OSStatus;

    pub extern "c" fn AudioObjectSetPropertyData(
        inObjectID: AudioObjectID,
        inAddress: *const AudioObjectPropertyAddress,
        inQualifierDataSize: UInt32,
        inQualifierData: ?*const anyopaque,
        inDataSize: UInt32,
        inData: *const anyopaque,
    ) OSStatus;

    pub extern "c" fn AudioObjectGetPropertyDataSize(
        inObjectID: AudioObjectID,
        inAddress: *const AudioObjectPropertyAddress,
        inQualifierDataSize: UInt32,
        inQualifierData: ?*const anyopaque,
        outDataSize: *UInt32,
    ) OSStatus;

    pub extern "c" fn CFStringGetCString(
        theString: c.CFStringRef,
        buffer: [*]u8,
        bufferSize: c_long,
        encoding: u32,
    ) u8;
} else struct {};

pub const MuteGuardStatus = enum {
    unsupported,
    not_muted,
    unmuted,
    muted_readonly,
    unmute_failed,
};

const MutePropertyAddress = extern struct {
    mSelector: u32,
    mScope: u32,
    mElement: u32,
};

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
    fallback_to_default: bool,
    /// Set when `device_uid` was rejected by AudioQueue and capture stayed on
    /// macOS's system-default input.
    fell_back_to_default: std.atomic.Value(bool) = .init(false),
    /// Trailing count of samples that arrived bit-exactly zero. A quiet
    /// microphone still jitters below 1e-6; exact zero means a dead route,
    /// a suspended driver, or permission denied at the system level.
    consecutive_zero_samples: std.atomic.Value(usize) = .init(0),
    /// RMS of the most recent buffer, for a level meter.
    level: std.atomic.Value(u32) = .init(0),
    /// Outcome of the macOS muted-mic guard on the most recent `start`.
    last_mute_guard_status: std.atomic.Value(u8) = .init(@intFromEnum(MuteGuardStatus.unsupported)),
};

pub fn open(
    allocator: std.mem.Allocator,
    options: capture.Options,
    ring: *capture.Ring,
) capture.Error!capture.Backend {
    const self = allocator.create(CoreAudio) catch return capture.Error.OutOfMemory;
    errdefer allocator.destroy(self);

    const uid = if (options.device_id) |id|
        if (id.len > 0)
            allocator.dupe(u8, id) catch return capture.Error.OutOfMemory
        else
            null
    else
        null;

    self.* = .{
        .allocator = allocator,
        .ring = ring,
        .sample_rate = @floatFromInt(options.sample_rate),
        .channels = options.channels,
        .device_uid = uid,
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

fn start(ptr: *anyopaque) capture.Error!void {
    const self: *CoreAudio = @ptrCast(@alignCast(ptr));
    if (self.queue != null) return capture.Error.AlreadyRunning;

    self.consecutive_zero_samples.store(0, .release);
    self.level.store(0, .release);
    self.fell_back_to_default.store(false, .release);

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
                if (self.fallback_to_default) {
                    // AudioQueueNewInput creates a usable queue already following
                    // the system default. Some devices and macOS versions reject
                    // CurrentDevice (notably with kAudioQueueErr_InvalidPropertySize).
                    self.fell_back_to_default.store(true, .release);
                    std.log.warn(
                        "AudioQueue rejected selected input UID (status {}); using system default",
                        .{status},
                    );
                } else {
                    return capture.Error.DeviceNotFound;
                }
            }
        } else if (self.fallback_to_default) {
            self.fell_back_to_default.store(true, .release);
        } else {
            return capture.Error.DeviceNotFound;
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

    // Best-effort macOS HAL guard: if the active input device is muted and
    // writable, unmute it before starting AudioQueue so we never silently
    // capture flat zeros.
    if (comptime builtin.os.tag == .macos) {
        const target_uid = if (self.fell_back_to_default.load(.acquire)) null else self.device_uid;
        const guard_status = ensureActiveInputUnmuted(self.allocator, target_uid);
        self.last_mute_guard_status.store(@intFromEnum(guard_status), .release);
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
    self.level.store(0, .release);
}

fn destroy(ptr: *anyopaque, allocator: std.mem.Allocator) void {
    const self: *CoreAudio = @ptrCast(@alignCast(ptr));
    stop(ptr);
    if (self.device_uid) |uid| allocator.free(uid);
    allocator.destroy(self);
}

/// Runs on CoreAudio's audio thread. No allocation, no blocking, no mutex: it
/// writes into the lock-free ring (which drops rather than grows) and
/// re-enqueues the buffer.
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
            const frames = num_packets;
            const incoming = samples[0..frames];

            // One pass for RMS and exact-zero detection, vectorized because this
            // is the real-time thread running for every buffer the device hands
            // us. Reuses the audio library rather than open-coding it.
            const energy = audio.simd.energy(incoming);
            const rms = @sqrt(energy.sum_of_squares / @as(f32, @floatFromInt(frames)));
            self.level.store(@bitCast(rms), .release);
            if (energy.all_zero) {
                _ = self.consecutive_zero_samples.fetchAdd(frames, .monotonic);
            } else {
                self.consecutive_zero_samples.store(0, .release);
            }

            self.ring.write(incoming);
        }
    }

    _ = c.AudioQueueEnqueueBuffer(queue, buffer, 0, null);
}

pub fn listDevices(allocator: std.mem.Allocator) capture.Error![]capture.Device {
    if (comptime builtin.os.tag == .macos) {
        const enumerated = listMacosInputDevices(allocator) catch |err| switch (err) {
            error.OutOfMemory => return capture.Error.OutOfMemory,
            else => null,
        };
        if (enumerated) |devices| {
            if (devices.len > 0) return devices;
            allocator.free(devices);
        }
    }
    return fallbackDefaultDevice(allocator);
}

fn fallbackDefaultDevice(allocator: std.mem.Allocator) capture.Error![]capture.Device {
    const devices = allocator.alloc(capture.Device, 1) catch return capture.Error.OutOfMemory;
    errdefer allocator.free(devices);

    const id = allocator.dupe(u8, "") catch return capture.Error.OutOfMemory;
    errdefer allocator.free(id);
    const name = allocator.dupe(u8, "System default input") catch return capture.Error.OutOfMemory;

    devices[0] = .{ .id = id, .name = name, .is_default = true, .kind = .unknown };
    return devices;
}

fn listMacosInputDevices(allocator: std.mem.Allocator) ![]capture.Device {
    if (comptime builtin.os.tag != .macos) return allocator.alloc(capture.Device, 0);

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
    const actual = @min(ids.len, size / @sizeOf(hal.AudioObjectID));

    const default_id: ?hal.AudioObjectID = defaultInputDeviceId() catch null;

    var result = std.ArrayListUnmanaged(capture.Device).empty;
    errdefer {
        for (result.items) |device| {
            allocator.free(device.id);
            allocator.free(device.name);
        }
        result.deinit(allocator);
    }

    for (ids[0..actual]) |device_id| {
        if (!hasInputChannels(device_id)) continue;
        const name = deviceName(allocator, device_id) catch continue;
        const id = deviceUid(allocator, device_id) catch {
            allocator.free(name);
            continue;
        };
        const is_default = if (default_id) |d| device_id == d else false;
        result.append(allocator, .{
            .id = id,
            .name = name,
            .is_default = is_default,
            .kind = transportKind(device_id),
        }) catch {
            allocator.free(name);
            allocator.free(id);
            return error.OutOfMemory;
        };
    }

    // Place the system default input at index 0 when present for predictable UI ordering.
    for (result.items, 0..) |device, idx| {
        if (device.is_default and idx != 0) {
            std.mem.swap(capture.Device, &result.items[0], &result.items[idx]);
            break;
        }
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
    if (hal.CFStringGetCString(name_ref, &buf, buf.len, c.kCFStringEncodingUTF8) == 0) {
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

fn resolveInputDeviceId(allocator: std.mem.Allocator, device_uid: ?[]const u8) ?hal.AudioObjectID {
    if (comptime builtin.os.tag != .macos) return null;
    if (device_uid) |target_uid| {
        if (target_uid.len > 0) {
            if (findInputDeviceByUid(allocator, target_uid)) |found| return found;
        }
    }
    return defaultInputDeviceId() catch null;
}

fn findInputDeviceByUid(allocator: std.mem.Allocator, target_uid: []const u8) ?hal.AudioObjectID {
    if (comptime builtin.os.tag != .macos) return null;

    const addr = hal.AudioObjectPropertyAddress{
        .mSelector = comptime fourCC("dev#"),
        .mScope = comptime fourCC("glob"),
        .mElement = hal.kAudioObjectPropertyElementMain,
    };
    var size: hal.UInt32 = 0;
    if (hal.AudioObjectGetPropertyDataSize(hal.kAudioObjectSystemObject, &addr, 0, null, &size) != 0) {
        return null;
    }
    const count = size / @sizeOf(hal.AudioObjectID);
    if (count == 0) return null;
    const ids = allocator.alloc(hal.AudioObjectID, count) catch return null;
    defer allocator.free(ids);
    if (hal.AudioObjectGetPropertyData(hal.kAudioObjectSystemObject, &addr, 0, null, &size, ids.ptr) != 0) {
        return null;
    }
    const actual = @min(ids.len, size / @sizeOf(hal.AudioObjectID));
    for (ids[0..actual]) |device_id| {
        if (!hasInputChannels(device_id)) continue;
        const uid = deviceUid(allocator, device_id) catch continue;
        defer allocator.free(uid);
        if (std.mem.eql(u8, uid, target_uid)) return device_id;
    }
    return null;
}

const MacosHalMuteOps = if (builtin.os.tag == .macos) struct {
    fn hasProperty(_: void, device_id: u32, addr: *const MutePropertyAddress) bool {
        const hal_addr: hal.AudioObjectPropertyAddress = .{
            .mSelector = addr.mSelector,
            .mScope = addr.mScope,
            .mElement = addr.mElement,
        };
        return hal.AudioObjectHasProperty(device_id, &hal_addr) != 0;
    }

    fn getPropertyU32(_: void, device_id: u32, addr: *const MutePropertyAddress) ?u32 {
        const hal_addr: hal.AudioObjectPropertyAddress = .{
            .mSelector = addr.mSelector,
            .mScope = addr.mScope,
            .mElement = addr.mElement,
        };
        var value: hal.UInt32 = 0;
        var size: hal.UInt32 = @sizeOf(hal.UInt32);
        const status = hal.AudioObjectGetPropertyData(
            device_id,
            &hal_addr,
            0,
            null,
            &size,
            @ptrCast(&value),
        );
        if (status != 0 or size < @sizeOf(hal.UInt32)) return null;
        return value;
    }

    fn isPropertySettable(_: void, device_id: u32, addr: *const MutePropertyAddress) bool {
        const hal_addr: hal.AudioObjectPropertyAddress = .{
            .mSelector = addr.mSelector,
            .mScope = addr.mScope,
            .mElement = addr.mElement,
        };
        var settable: u8 = 0;
        if (hal.AudioObjectIsPropertySettable(device_id, &hal_addr, &settable) != 0) return false;
        return settable != 0;
    }

    fn setPropertyU32(_: void, device_id: u32, addr: *const MutePropertyAddress, value: u32) i32 {
        const hal_addr: hal.AudioObjectPropertyAddress = .{
            .mSelector = addr.mSelector,
            .mScope = addr.mScope,
            .mElement = addr.mElement,
        };
        var raw: hal.UInt32 = value;
        return hal.AudioObjectSetPropertyData(
            device_id,
            &hal_addr,
            0,
            null,
            @sizeOf(hal.UInt32),
            @ptrCast(&raw),
        );
    }
} else struct {};

fn ensureActiveInputUnmuted(allocator: std.mem.Allocator, device_uid: ?[]const u8) MuteGuardStatus {
    if (comptime builtin.os.tag != .macos) return .unsupported;
    const device_id = resolveInputDeviceId(allocator, device_uid) orelse return .unsupported;
    return ensureInputDeviceUnmutedWith(MacosHalMuteOps, {}, device_id);
}

/// Query `kAudioDevicePropertyMute` (`'mute'`) on `kAudioDevicePropertyScopeInput`
/// (`'inpt'`) for the active input device (main element 0, plus channel 1 if
/// exposed) and unmute when settable so capture never silently records zeros.
fn ensureInputDeviceUnmutedWith(comptime Ops: type, ctx: anytype, device_id: u32) MuteGuardStatus {
    const mute_selector = comptime fourCC("mute");
    const input_scope = comptime fourCC("inpt");
    // Check main/master element (0) and channel 1 (some USB mics expose mute
    // only on per-channel elements rather than element 0).
    const elements = [_]u32{ 0, 1 };

    var saw_property = false;
    var any_unmuted = false;
    var any_readonly = false;
    var any_failed = false;

    for (elements) |element| {
        const addr: MutePropertyAddress = .{
            .mSelector = mute_selector,
            .mScope = input_scope,
            .mElement = element,
        };
        if (!Ops.hasProperty(ctx, device_id, &addr)) continue;
        const muted = Ops.getPropertyU32(ctx, device_id, &addr) orelse continue;
        saw_property = true;
        if (muted == 0) continue;

        if (!Ops.isPropertySettable(ctx, device_id, &addr)) {
            any_readonly = true;
            if (!builtin.is_test) {
                std.log.warn(
                    "CoreAudio input device {d} (element {d}) is muted and read-only; mic may record silence",
                    .{ device_id, element },
                );
            }
            continue;
        }

        const status = Ops.setPropertyU32(ctx, device_id, &addr, 0);
        if (status == 0) {
            any_unmuted = true;
            if (!builtin.is_test) {
                std.log.info(
                    "CoreAudio input device {d} (element {d}) was muted; unmuted before capture",
                    .{ device_id, element },
                );
            }
        } else {
            any_failed = true;
            if (!builtin.is_test) {
                std.log.warn(
                    "CoreAudio failed to unmute input device {d} (element {d}, status {d})",
                    .{ device_id, element, status },
                );
            }
        }
    }

    if (any_failed) return .unmute_failed;
    if (any_readonly) return .muted_readonly;
    if (any_unmuted) return .unmuted;
    if (saw_property) return .not_muted;
    return .unsupported;
}

/// Trailing bit-exact-zero sample count, for stuck-microphone detection.
pub fn consecutiveZeroSamples(backend_ptr: *anyopaque) usize {
    const self: *CoreAudio = @ptrCast(@alignCast(backend_ptr));
    return self.consecutive_zero_samples.load(.acquire);
}

/// RMS of the most recent buffer.
pub fn currentLevel(backend_ptr: *anyopaque) f32 {
    const self: *CoreAudio = @ptrCast(@alignCast(backend_ptr));
    return @bitCast(self.level.load(.acquire));
}

/// True when an explicitly selected UID was rejected and capture stayed on
/// the system default device.
pub fn didFallbackToDefaultDevice(backend_ptr: *anyopaque) bool {
    const self: *CoreAudio = @ptrCast(@alignCast(backend_ptr));
    return self.fell_back_to_default.load(.acquire);
}

/// Outcome of the muted-mic guard from the most recent `start`.
pub fn lastMuteGuardStatus(backend_ptr: *anyopaque) MuteGuardStatus {
    const self: *CoreAudio = @ptrCast(@alignCast(backend_ptr));
    return @enumFromInt(self.last_mute_guard_status.load(.acquire));
}

test "lists at least one input device with valid metadata" {
    const devices = try listDevices(std.testing.allocator);
    defer capture.freeDevices(std.testing.allocator, devices);
    try std.testing.expect(devices.len >= 1);
    for (devices) |device| {
        try std.testing.expect(device.name.len > 0);
    }
}

test "muted-mic guard queries kAudioDevicePropertyMute on input scope and unmutes when settable" {
    try std.testing.expectEqual(@as(u32, 0x6d757465), comptime fourCC("mute"));
    try std.testing.expectEqual(@as(u32, 0x696e7074), comptime fourCC("inpt"));

    const MockChannel = struct {
        present: bool = false,
        muted: u32 = 0,
        settable: bool = true,
        set_status: i32 = 0,
        set_calls: usize = 0,
    };

    const MockHal = struct {
        channels: [2]MockChannel = .{ .{}, .{} },

        fn hasProperty(self: *@This(), _: u32, addr: *const MutePropertyAddress) bool {
            const mute_selector = comptime fourCC("mute");
            const input_scope = comptime fourCC("inpt");
            if (addr.mSelector != mute_selector or addr.mScope != input_scope) {
                return false;
            }
            if (addr.mElement >= self.channels.len) return false;
            return self.channels[addr.mElement].present;
        }

        fn getPropertyU32(self: *@This(), _: u32, addr: *const MutePropertyAddress) ?u32 {
            if (!self.hasProperty(0, addr)) return null;
            return self.channels[addr.mElement].muted;
        }

        fn isPropertySettable(self: *@This(), _: u32, addr: *const MutePropertyAddress) bool {
            if (!self.hasProperty(0, addr)) return false;
            return self.channels[addr.mElement].settable;
        }

        fn setPropertyU32(self: *@This(), _: u32, addr: *const MutePropertyAddress, value: u32) i32 {
            if (!self.hasProperty(0, addr)) return -1;
            self.channels[addr.mElement].set_calls += 1;
            if (self.channels[addr.mElement].set_status == 0) {
                self.channels[addr.mElement].muted = value;
            }
            return self.channels[addr.mElement].set_status;
        }
    };

    // 1. Property unsupported on device -> .unsupported
    {
        var mock: MockHal = .{};
        try std.testing.expectEqual(MuteGuardStatus.unsupported, ensureInputDeviceUnmutedWith(MockHal, &mock, 42));
    }

    // 2. Device present and already unmuted -> .not_muted, no writes
    {
        var mock: MockHal = .{ .channels = .{ .{ .present = true, .muted = 0 }, .{} } };
        try std.testing.expectEqual(MuteGuardStatus.not_muted, ensureInputDeviceUnmutedWith(MockHal, &mock, 42));
        try std.testing.expectEqual(@as(usize, 0), mock.channels[0].set_calls);
    }

    // 3. Device muted and settable on element 0 -> .unmuted, value cleared to 0
    {
        var mock: MockHal = .{ .channels = .{ .{ .present = true, .muted = 1, .settable = true }, .{} } };
        try std.testing.expectEqual(MuteGuardStatus.unmuted, ensureInputDeviceUnmutedWith(MockHal, &mock, 42));
        try std.testing.expectEqual(@as(usize, 1), mock.channels[0].set_calls);
        try std.testing.expectEqual(@as(u32, 0), mock.channels[0].muted);
    }

    // 4. Device muted and read-only -> .muted_readonly, no writes attempted
    {
        var mock: MockHal = .{ .channels = .{ .{ .present = true, .muted = 1, .settable = false }, .{} } };
        try std.testing.expectEqual(MuteGuardStatus.muted_readonly, ensureInputDeviceUnmutedWith(MockHal, &mock, 42));
        try std.testing.expectEqual(@as(usize, 0), mock.channels[0].set_calls);
        try std.testing.expectEqual(@as(u32, 1), mock.channels[0].muted);
    }

    // 5. Device muted and settable, but HAL set fails -> .unmute_failed
    {
        var mock: MockHal = .{ .channels = .{ .{ .present = true, .muted = 1, .settable = true, .set_status = -50 }, .{} } };
        try std.testing.expectEqual(MuteGuardStatus.unmute_failed, ensureInputDeviceUnmutedWith(MockHal, &mock, 42));
        try std.testing.expectEqual(@as(usize, 1), mock.channels[0].set_calls);
    }

    // 6. Element 0 absent, channel 1 muted and settable -> .unmuted on element 1
    {
        var mock: MockHal = .{ .channels = .{ .{}, .{ .present = true, .muted = 1, .settable = true } } };
        try std.testing.expectEqual(MuteGuardStatus.unmuted, ensureInputDeviceUnmutedWith(MockHal, &mock, 42));
        try std.testing.expectEqual(@as(usize, 1), mock.channels[1].set_calls);
        try std.testing.expectEqual(@as(u32, 0), mock.channels[1].muted);
    }
}

// Opening an AudioQueue is not tested: it needs a real device and, on macOS, a
// granted microphone permission. The stream lifecycle around this backend is
// covered in main.zig through a substitute backend.
