//! Sample-rate conversion and channel downmixing.
//!
//! Whisper wants 16 kHz mono float. Capture devices hand you 44.1 or 48 kHz,
//! often stereo, so something has to bridge the two — this is that something,
//! and it is the reason an audio library exists separately from the ASR one.

const std = @import("std");
const simd = @import("simd.zig");

/// The rate every ASR path in this project expects.
pub const asr_sample_rate: u32 = 16000;

/// Resample mono f32 audio from `from_rate` to `to_rate`.
/// Uses a SIMD 3:1 anti-aliased decimator fast path for 48 kHz -> 16 kHz (or
/// any exact 3× downsampling) and a branch-free SIMD linear resampler otherwise.
pub fn resample(
    allocator: std.mem.Allocator,
    samples: []const f32,
    from_rate: f64,
    to_rate: f64,
) ![]f32 {
    std.debug.assert(from_rate > 0);
    std.debug.assert(to_rate > 0);
    if (from_rate == to_rate) {
        return allocator.dupe(f32, samples);
    }

    const ratio = from_rate / to_rate;
    const new_len: usize = @intFromFloat(@as(f64, @floatFromInt(samples.len)) / ratio);
    const output = try allocator.alloc(f32, new_len);
    if (new_len == 0) return output;

    if (from_rate == to_rate * 3.0 and samples.len >= new_len * 3) {
        simd.decimate3x(samples, output);
    } else {
        simd.resampleLinear(samples, output, ratio);
    }

    return output;
}

/// Average interleaved channels down to mono. `channels` of 1 is a plain copy.
pub fn downmix(allocator: std.mem.Allocator, interleaved: []const f32, channels: u16) ![]f32 {
    std.debug.assert(channels > 0);
    if (channels == 1) return allocator.dupe(f32, interleaved);
    if (interleaved.len % channels != 0) return error.TruncatedFrame;

    const frames = interleaved.len / channels;
    const output = try allocator.alloc(f32, frames);
    if (channels == 2) {
        simd.downmixStereo(interleaved, output);
        return output;
    }

    for (output, 0..) |*sample, frame| {
        var sum: f64 = 0;
        for (0..channels) |channel| sum += interleaved[frame * channels + channel];
        sample.* = @floatCast(sum / @as(f64, @floatFromInt(channels)));
    }
    return output;
}

/// Downmix then resample to `asr_sample_rate`, the one call a capture backend
/// actually needs. Returns a fresh buffer the caller owns.
pub fn toAsrFormat(
    allocator: std.mem.Allocator,
    interleaved: []const f32,
    channels: u16,
    from_rate: f64,
) ![]f32 {
    const mono = try downmix(allocator, interleaved, channels);
    if (from_rate == @as(f64, @floatFromInt(asr_sample_rate))) return mono;
    defer allocator.free(mono);
    return resample(allocator, mono, from_rate, @floatFromInt(asr_sample_rate));
}

test "resample at the same rate copies" {
    const input = [_]f32{ 0.1, 0.2, 0.3 };
    const output = try resample(std.testing.allocator, &input, 16000, 16000);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualSlices(f32, &input, output);
}

test "resample halving the rate halves the length" {
    const input = [_]f32{ 0, 1, 0, 1, 0, 1, 0, 1 };
    const output = try resample(std.testing.allocator, &input, 32000, 16000);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqual(@as(usize, 4), output.len);
}

test "resample 48k to 16k keeps a constant signal constant" {
    const input = [_]f32{0.25} ** 480;
    const output = try resample(std.testing.allocator, &input, 48000, 16000);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqual(@as(usize, 160), output.len);
    for (output) |sample| try std.testing.expectApproxEqAbs(@as(f32, 0.25), sample, 0.0001);
}

test "resample interpolates rather than dropping samples" {
    // Upsampling 2x must place a midpoint between neighbours.
    const input = [_]f32{ 0.0, 1.0 };
    const output = try resample(std.testing.allocator, &input, 16000, 32000);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqual(@as(usize, 4), output.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), output[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), output[1], 0.0001);
}

test "resample of an empty buffer is empty" {
    const output = try resample(std.testing.allocator, &[_]f32{}, 48000, 16000);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqual(@as(usize, 0), output.len);
}

test "downmix averages stereo" {
    const stereo = [_]f32{ 1.0, 0.0, 0.5, 0.5, -1.0, 1.0 };
    const mono = try downmix(std.testing.allocator, &stereo, 2);
    defer std.testing.allocator.free(mono);
    try std.testing.expectEqualSlices(f32, &[_]f32{ 0.5, 0.5, 0.0 }, mono);
}

test "downmix of mono copies" {
    const input = [_]f32{ 0.1, 0.2 };
    const mono = try downmix(std.testing.allocator, &input, 1);
    defer std.testing.allocator.free(mono);
    try std.testing.expectEqualSlices(f32, &input, mono);
}

test "downmix rejects a truncated frame" {
    const stereo = [_]f32{ 1.0, 0.0, 0.5 };
    try std.testing.expectError(error.TruncatedFrame, downmix(std.testing.allocator, &stereo, 2));
}

test "toAsrFormat converts 48 kHz stereo in one step" {
    const stereo = [_]f32{ 0.5, 0.5 } ** 480;
    const out = try toAsrFormat(std.testing.allocator, &stereo, 2, 48000);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqual(@as(usize, 160), out.len);
    for (out) |sample| try std.testing.expectApproxEqAbs(@as(f32, 0.5), sample, 0.0001);
}

test "toAsrFormat at 16 kHz mono still returns an owned buffer" {
    const input = [_]f32{ 0.1, 0.2, 0.3 };
    const out = try toAsrFormat(std.testing.allocator, &input, 1, 16000);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualSlices(f32, &input, out);
}

test "SIMD 3:1 decimator matches scalar box average across tail lengths and rejects 16 kHz aliasing" {
    // 1. Exact match against scalar 3-tap average across all tail lengths 0..31.
    for (0..32) |out_len| {
        const in_len = out_len * 3;
        const input = try std.testing.allocator.alloc(f32, in_len);
        defer std.testing.allocator.free(input);
        for (input, 0..) |*s, idx| {
            s.* = @sin(@as(f32, @floatFromInt(idx)) * 0.17) * 0.7;
        }
        const got = try resample(std.testing.allocator, input, 48000, 16000);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqual(out_len, got.len);
        for (got, 0..) |sample, i| {
            const want = (input[i * 3] + input[i * 3 + 1] + input[i * 3 + 2]) / 3.0;
            try std.testing.expectApproxEqAbs(want, sample, 1e-6);
        }
    }

    // 2. Anti-aliasing: a 16 kHz sine at 48 kHz (period 3 samples) sums to 0 per triple.
    var alias_tone: [480]f32 = undefined;
    for (&alias_tone, 0..) |*s, i| {
        const phase = 2.0 * std.math.pi * 16000.0 * @as(f64, @floatFromInt(i)) / 48000.0;
        s.* = @floatCast(@sin(phase));
    }
    const decimated = try resample(std.testing.allocator, &alias_tone, 48000, 16000);
    defer std.testing.allocator.free(decimated);
    for (decimated) |sample| {
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), sample, 1e-5);
    }
}

test "SIMD linear resampler matches f64 reference across non-integer ratios" {
    const cases = [_]struct { from: f64, to: f64 }{
        .{ .from = 44100.0, .to = 16000.0 },
        .{ .from = 22050.0, .to = 16000.0 },
        .{ .from = 16000.0, .to = 44100.0 },
        .{ .from = 32000.0, .to = 16000.0 },
    };

    var src: [4410]f32 = undefined;
    for (&src, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / 44100.0;
        s.* = 0.6 * @sin(2.0 * std.math.pi * 650.0 * t) + 0.25 * @cos(2.0 * std.math.pi * 1850.0 * t);
    }

    for (cases) |tc| {
        const got = try resample(std.testing.allocator, &src, tc.from, tc.to);
        defer std.testing.allocator.free(got);

        const ratio = tc.from / tc.to;
        const expected_len: usize = @intFromFloat(@as(f64, @floatFromInt(src.len)) / ratio);
        try std.testing.expectEqual(expected_len, got.len);

        for (got, 0..) |sample, i| {
            const src_idx = @as(f64, @floatFromInt(i)) * ratio;
            const idx: usize = @intFromFloat(src_idx);
            const frac = src_idx - @as(f64, @floatFromInt(idx));
            const expected: f32 = if (idx + 1 < src.len)
                src[idx] * @as(f32, @floatCast(1.0 - frac)) + src[idx + 1] * @as(f32, @floatCast(frac))
            else
                src[idx];
            try std.testing.expectApproxEqAbs(expected, sample, 1e-5);
        }
    }
}

test "SIMD linear resampler handles near-integer clock-drift ratios without OOB" {
    // Regression: fixed-point step rounding up by <= 0.5 ULP/step must never
    // advance `idx + 1` past `src.len` on either the 4-wide SIMD or scalar tail
    // paths, including across 4096-sample chunk boundaries.
    const lengths = [_]usize{ 1, 2, 4, 8, 9, 10, 12, 13, 16, 4096, 4097, 8192 };
    const rate_pairs = [_]struct { from: f64, to: f64 }{
        .{ .from = 48000.0, .to = 48000.000005 },
        .{ .from = 48000.000005, .to = 48000.0 },
        .{ .from = 16000.0, .to = 16000.000001 },
        .{ .from = 48000.0, .to = 16000.00001 },
        .{ .from = 16000.0, .to = 48000.00001 },
    };

    for (lengths) |len| {
        const src = try std.testing.allocator.alloc(f32, len);
        defer std.testing.allocator.free(src);
        for (src, 0..) |*s, i| {
            s.* = @sin(@as(f32, @floatFromInt(i)) * 0.13) * 0.5;
        }
        for (rate_pairs) |rp| {
            const got = try resample(std.testing.allocator, src, rp.from, rp.to);
            defer std.testing.allocator.free(got);

            const ratio = rp.from / rp.to;
            for (got, 0..) |sample, i| {
                const src_idx = @as(f64, @floatFromInt(i)) * ratio;
                const idx: usize = @min(@as(usize, @intFromFloat(src_idx)), src.len - 1);
                const expected: f32 = if (idx + 1 < src.len) blk: {
                    const frac = src_idx - @as(f64, @floatFromInt(idx));
                    break :blk src[idx] * @as(f32, @floatCast(1.0 - frac)) + src[idx + 1] * @as(f32, @floatCast(frac));
                } else src[idx];
                try std.testing.expectApproxEqAbs(expected, sample, 1e-4);
            }
        }
    }
}
