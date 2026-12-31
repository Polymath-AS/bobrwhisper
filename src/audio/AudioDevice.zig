//! Input-device discovery shared by the core and its frontends.
//!
//! Delegates platform device enumeration (CoreAudio HAL on macOS, ALSA default
//! on Linux) to `libwhispy-capture` so there is one source of truth for device
//! IDs, names, and hardware transport kinds.

const std = @import("std");
const builtin = @import("builtin");
const capture = @import("capture");

pub const Kind = capture.DeviceKind;

pub const Info = struct {
    /// Heap-allocated. Caller owns; free with `deinit`.
    name: []u8,
    kind: Kind,
    /// Stable native device identifier: a CoreAudio device UID on macOS and
    /// an ALSA device name on Linux.
    id: []u8,

    pub fn deinit(self: Info, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.id);
    }
};

pub fn listInputDevices(allocator: std.mem.Allocator) ![]Info {
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) {
        return allocator.alloc(Info, 0);
    }

    const devices = try capture.listDevices(allocator);
    defer capture.freeDevices(allocator, devices);

    var result = std.ArrayListUnmanaged(Info).empty;
    errdefer {
        for (result.items) |device| device.deinit(allocator);
        result.deinit(allocator);
    }

    for (devices) |device| {
        // Ignore the synthetic empty-id fallback entry when HAL returned no real hardware.
        if (device.id.len == 0) continue;
        const name = try allocator.dupe(u8, device.name);
        errdefer allocator.free(name);
        const id = try allocator.dupe(u8, device.id);
        errdefer allocator.free(id);
        try result.append(allocator, .{
            .name = name,
            .kind = device.kind,
            .id = id,
        });
    }
    return result.toOwnedSlice(allocator);
}

pub fn freeList(allocator: std.mem.Allocator, devices: []Info) void {
    for (devices) |device| device.deinit(allocator);
    allocator.free(devices);
}

/// Best-effort default-input device label. Returns null when we are not on
/// macOS or CoreAudio refuses to cooperate (e.g. no input device, headless
/// CI). Caller owns the returned `Info.name` and `Info.id`.
pub fn detectDefaultInput(allocator: std.mem.Allocator) ?Info {
    if (comptime builtin.os.tag != .macos) return null;
    const devices = capture.listDevices(allocator) catch return null;
    defer capture.freeDevices(allocator, devices);

    for (devices) |device| {
        if (!device.is_default or device.id.len == 0) continue;
        const name = allocator.dupe(u8, device.name) catch return null;
        const id = allocator.dupe(u8, device.id) catch {
            allocator.free(name);
            return null;
        };
        return .{ .name = name, .kind = device.kind, .id = id };
    }
    return null;
}

/// Resolves an app-selected input device without changing the system default.
/// A null or empty identifier follows the current system default.
pub fn detectInput(allocator: std.mem.Allocator, selected_id: ?[]const u8) ?Info {
    const id = selected_id orelse return detectDefaultInput(allocator);
    if (id.len == 0) return detectDefaultInput(allocator);

    const devices = listInputDevices(allocator) catch return null;
    defer freeList(allocator, devices);
    for (devices) |device| {
        if (!std.mem.eql(u8, device.id, id)) continue;
        const name = allocator.dupe(u8, device.name) catch return null;
        const id_copy = allocator.dupe(u8, device.id) catch {
            allocator.free(name);
            return null;
        };
        return .{ .name = name, .kind = device.kind, .id = id_copy };
    }
    return null;
}

test "Kind.fromString round-trip" {
    try std.testing.expectEqual(Kind.internal, Kind.fromString("internal").?);
    try std.testing.expectEqual(Kind.bluetooth, Kind.fromString("bluetooth").?);
    try std.testing.expectEqual(Kind.usb, Kind.fromString("usb").?);
    try std.testing.expectEqual(Kind.unknown, Kind.fromString("unknown").?);
    try std.testing.expectEqual(@as(?Kind, null), Kind.fromString("nope"));
}
