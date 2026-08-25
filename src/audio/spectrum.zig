//! Small dependency-free FFT used by the live recording spectrogram.

const std = @import("std");

pub const fft_size = 1024;
pub const bin_count = fft_size / 2;
pub const hop_size = fft_size / 2;
pub const floor_db: f32 = -100.0;
pub const ceiling_db: f32 = -20.0;
pub const Column = [bin_count]u8;

const Complex = struct {
    re: f32,
    im: f32,
};

/// Analyze one mono PCM window. Bin zero is DC and the final bin sits just
/// below Nyquist. Returned values map the fixed floor/ceiling range to 0...255.
pub fn analyze(samples: *const [fft_size]f32) Column {
    var values: [fft_size]Complex = undefined;
    for (samples, 0..) |sample, index| {
        const phase = 2.0 * std.math.pi * @as(f32, @floatFromInt(index)) /
            @as(f32, @floatFromInt(fft_size - 1));
        const window = 0.5 - 0.5 * @cos(phase);
        values[index] = .{ .re = sample * window, .im = 0 };
    }

    fft(&values);

    var result: [bin_count]u8 = undefined;
    const amplitude_scale = 4.0 / @as(f32, @floatFromInt(fft_size));
    for (&result, 0..) |*intensity, bin| {
        const value = values[bin];
        const magnitude = @sqrt(value.re * value.re + value.im * value.im) * amplitude_scale;
        const db = 20.0 * std.math.log10(@max(magnitude, 1.0e-10));
        const normalized = std.math.clamp((db - floor_db) / (ceiling_db - floor_db), 0.0, 1.0);
        intensity.* = @intFromFloat(@round(normalized * 255.0));
    }
    return result;
}

/// Analyze a complete recording into overlapping FFT columns. The final frame
/// is zero-padded so the end of the recording is never omitted.
pub fn analyzeAlloc(allocator: std.mem.Allocator, samples: []const f32) std.mem.Allocator.Error![]Column {
    if (samples.len == 0) return allocator.alloc(Column, 0);

    const trailing = samples.len -| fft_size;
    const extra_frames = if (trailing == 0)
        0
    else
        std.math.divCeil(usize, trailing, hop_size) catch unreachable;
    const columns = try allocator.alloc(Column, 1 + extra_frames);
    errdefer allocator.free(columns);

    for (columns, 0..) |*column, frame| {
        const start = frame * hop_size;
        const available = @min(fft_size, samples.len -| start);
        var window = [_]f32{0} ** fft_size;
        if (available > 0) @memcpy(window[0..available], samples[start..][0..available]);
        column.* = analyze(&window);
    }
    return columns;
}

fn fft(values: *[fft_size]Complex) void {
    var swapped: usize = 0;
    for (1..fft_size) |index| {
        var bit: usize = fft_size >> 1;
        while (swapped & bit != 0) : (bit >>= 1) swapped ^= bit;
        swapped ^= bit;
        if (index < swapped) std.mem.swap(Complex, &values[index], &values[swapped]);
    }

    var span: usize = 2;
    while (span <= fft_size) : (span <<= 1) {
        const angle = -2.0 * std.math.pi / @as(f32, @floatFromInt(span));
        const step = Complex{ .re = @cos(angle), .im = @sin(angle) };
        const half = span / 2;
        var start: usize = 0;
        while (start < fft_size) : (start += span) {
            var twiddle = Complex{ .re = 1, .im = 0 };
            for (0..half) |offset| {
                const even = values[start + offset];
                const odd_source = values[start + offset + half];
                const odd = multiply(odd_source, twiddle);
                values[start + offset] = .{ .re = even.re + odd.re, .im = even.im + odd.im };
                values[start + offset + half] = .{ .re = even.re - odd.re, .im = even.im - odd.im };
                twiddle = multiply(twiddle, step);
            }
        }
    }
}

fn multiply(a: Complex, b: Complex) Complex {
    return .{
        .re = a.re * b.re - a.im * b.im,
        .im = a.re * b.im + a.im * b.re,
    };
}

fn strongestBin(values: []const u8) usize {
    var strongest: usize = 0;
    for (values[1..], 1..) |value, bin| {
        if (value > values[strongest]) strongest = bin;
    }
    return strongest;
}

test "silence produces an empty spectrum" {
    const samples = [_]f32{0} ** fft_size;
    const result = analyze(&samples);
    for (result) |value| try std.testing.expectEqual(@as(u8, 0), value);
}

test "spectrum locates a one kilohertz tone at 16 kHz" {
    var samples: [fft_size]f32 = undefined;
    for (&samples, 0..) |*sample, index| {
        const phase = 2.0 * std.math.pi * 1000.0 * @as(f32, @floatFromInt(index)) / 16000.0;
        sample.* = 0.25 * @sin(phase);
    }

    const result = analyze(&samples);
    const strongest = strongestBin(&result);
    try std.testing.expect(strongest >= 63 and strongest <= 65);
    try std.testing.expect(result[64] > 220);
}

test "whole-recording analysis overlaps and pads its final frame" {
    const samples = [_]f32{0} ** (fft_size + hop_size + 1);
    const columns = try analyzeAlloc(std.testing.allocator, &samples);
    defer std.testing.allocator.free(columns);
    try std.testing.expectEqual(@as(usize, 3), columns.len);
}
