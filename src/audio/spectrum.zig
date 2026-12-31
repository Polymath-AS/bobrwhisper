//! Small dependency-free FFT used by the live recording spectrogram.

const std = @import("std");
const simd = @import("simd.zig");

pub const fft_size = simd.spectrum_fft_size;
pub const bin_count = simd.spectrum_bin_count;
pub const hop_size = fft_size / 2;
pub const floor_db: f32 = -100.0;
pub const ceiling_db: f32 = -20.0;
pub const Column = [bin_count]u8;

/// Analyze one mono PCM window. Bin zero is DC and the final bin sits just
/// below Nyquist. Returned values map the fixed floor/ceiling range to 0...255.
pub fn analyze(samples: *const [fft_size]f32) Column {
    return simd.analyzeSpectrum1024(samples, floor_db, ceiling_db);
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

test "LUT SIMD FFT matches exact f64 radix-2 reference within 1 bin" {
    const Complex = struct { re: f64, im: f64 };
    var samples: [fft_size]f32 = undefined;
    for (&samples, 0..) |*sample, i| {
        const t = @as(f64, @floatFromInt(i)) / 16000.0;
        sample.* = @floatCast(0.3 * @sin(2.0 * std.math.pi * 440.0 * t) +
            0.15 * @cos(2.0 * std.math.pi * 2300.0 * t) +
            0.05 * @sin(2.0 * std.math.pi * 5100.0 * t));
    }

    const actual = analyze(&samples);

    // Exact f64 radix-2 FFT reference (avoids f32 iterative twiddle drift on -100 dB null bins).
    var values: [fft_size]Complex = undefined;
    for (&samples, 0..) |s, index| {
        const phase = 2.0 * std.math.pi * @as(f64, @floatFromInt(index)) /
            @as(f64, @floatFromInt(fft_size - 1));
        values[index] = .{ .re = @as(f64, s) * (0.5 - 0.5 * @cos(phase)), .im = 0 };
    }
    var swapped: usize = 0;
    for (1..fft_size) |index| {
        var bit: usize = fft_size >> 1;
        while (swapped & bit != 0) : (bit >>= 1) swapped ^= bit;
        swapped ^= bit;
        if (index < swapped) std.mem.swap(Complex, &values[index], &values[swapped]);
    }
    var span: usize = 2;
    while (span <= fft_size) : (span <<= 1) {
        const half = span / 2;
        const step = -2.0 * std.math.pi / @as(f64, @floatFromInt(span));
        var start: usize = 0;
        while (start < fft_size) : (start += span) {
            for (0..half) |offset| {
                const angle = step * @as(f64, @floatFromInt(offset));
                const tw = Complex{ .re = @cos(angle), .im = @sin(angle) };
                const even = values[start + offset];
                const os = values[start + offset + half];
                const odd = Complex{ .re = os.re * tw.re - os.im * tw.im, .im = os.re * tw.im + os.im * tw.re };
                values[start + offset] = .{ .re = even.re + odd.re, .im = even.im + odd.im };
                values[start + offset + half] = .{ .re = even.re - odd.re, .im = even.im - odd.im };
            }
        }
    }
    const amplitude_scale: f64 = 4.0 / @as(f64, @floatFromInt(fft_size));
    for (0..bin_count) |bin| {
        const v = values[bin];
        const mag = @sqrt(v.re * v.re + v.im * v.im) * amplitude_scale;
        const db = 20.0 * std.math.log10(@max(mag, 1.0e-10));
        const norm = std.math.clamp((db - floor_db) / (ceiling_db - floor_db), 0.0, 1.0);
        const expected: u8 = @intFromFloat(@round(norm * 255.0));
        const diff = if (actual[bin] >= expected) actual[bin] - expected else expected - actual[bin];
        try std.testing.expect(diff <= 1);
    }
}
