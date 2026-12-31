//! Amplitude measurement and gain.

const std = @import("std");
const simd = @import("simd.zig");

/// Loudness of a buffer, in the two forms callers actually want: peak amplitude
/// for headroom decisions and RMS for perceived level.
pub const Level = struct {
    peak: f32,
    rms: f32,
};

pub fn measure(samples: []const f32) Level {
    if (samples.len == 0) return .{ .peak = 0, .rms = 0 };
    return .{
        .peak = simd.maxAbs(samples),
        .rms = @sqrt(simd.sumOfSquares(samples) / @as(f32, @floatFromInt(samples.len))),
    };
}

/// Default upper bound on automatic peak normalization gain (~+21.6 dB).
/// Real whispered speech has peaks around 0.14–0.29 (needing 3.3–6.8× gain),
/// whereas uncapped normalization would amplify a quiet 1e-4 noise spike by
/// 9500× and turn room noise or mic rubs into ASR hallucinations.
pub const default_max_gain: f32 = 12.0;

/// In-place peak normalization with the default gain cap (`default_max_gain`).
/// Scales `samples` so the largest absolute amplitude approaches `target_peak`
/// (typically 0.95 to avoid hard clipping) without exceeding `default_max_gain`.
/// Returns the gain factor that was applied. Only ever scales up: if the
/// input is already at or above `target_peak` the buffer is unchanged.
/// Silent buffers (peak < 1e-4) are also left alone to avoid amplifying noise.
///
/// Whispered speech routinely has peaks of ~0.14–0.29 vs. ~0.6 for normal voice,
/// which produced a 4–7× WER improvement in the `tune` experiments. Applying
/// this before trimming and transcription is safe for normal voice (the gain
/// factor stays near 1.0) while capping gain prevents runaway amplification on
/// near-silent non-speech buffers.
pub fn peakNormalize(samples: []f32, target_peak: f32) f32 {
    return peakNormalizeWithMaxGain(samples, target_peak, default_max_gain);
}

/// In-place peak normalization with an explicit upper bound on gain (`max_gain >= 1.0`).
pub fn peakNormalizeWithMaxGain(samples: []f32, target_peak: f32, max_gain: f32) f32 {
    std.debug.assert(target_peak > 0.0);
    std.debug.assert(target_peak <= 1.0);
    std.debug.assert(max_gain >= 1.0);
    if (samples.len == 0) return 1.0;

    const peak = simd.maxAbs(samples);
    if (peak < 1e-4 or peak >= target_peak) return 1.0;

    const gain = @min(target_peak / peak, max_gain);
    simd.scale(samples, gain);
    return gain;
}

/// Default soft-knee threshold for `normalizeAdaptive`. Samples below this
/// amplitude are scaled linearly with zero distortion; isolated impulsive
/// transients above it are gently saturated into `[-soft_limit_ceiling, +soft_limit_ceiling]`.
pub const soft_limit_knee: f32 = 0.90;
pub const soft_limit_ceiling: f32 = 0.98;

/// Impulse-resilient adaptive normalization with the default gain cap
/// (`default_max_gain`). Measures the 98th-percentile 20 ms frame peak instead
/// of the raw single-sample `maxAbs`, so isolated cup clinks, keyboard clicks,
/// raindrop pops, or mic bumps do not crush whispered speech gain. Any isolated
/// spikes that exceed `soft_limit_knee` after boosting are smoothly soft-limited.
/// Pure and allocation-free.
pub fn normalizeAdaptive(samples: []f32, target_peak: f32) f32 {
    return normalizeAdaptiveWithMaxGain(samples, target_peak, default_max_gain);
}

/// Impulse-resilient adaptive normalization with an explicit upper bound on
/// gain (`max_gain >= 1.0`). Pure and allocation-free.
///
/// Measures both the true sample peak (`max_peak`) and the 98th-percentile
/// 20 ms frame peak (`p98_peak`):
///   - When no isolated impulsive outlier is present (`max_peak <= 1.6 * p98_peak`,
///     the common case on clean or steady speech), uses `max_peak` directly so
///     scaling is 100% linear with zero soft-clipping distortion.
///   - When an isolated transient spike exceeds `1.6 * p98_peak` (cup clink,
///     keyboard click, mic bump, raindrop pop), normalizes against `p98_peak * 1.15`
///     instead of letting the single outlier crush whispered speech gain, and
///     smoothly soft-limits the isolated spike above `soft_limit_knee`.
pub fn normalizeAdaptiveWithMaxGain(samples: []f32, target_peak: f32, max_gain: f32) f32 {
    std.debug.assert(target_peak > 0.0);
    std.debug.assert(target_peak <= 1.0);
    std.debug.assert(max_gain >= 1.0);
    if (samples.len == 0) return 1.0;

    const raw_max = simd.maxAbs(samples);
    const max_peak: f32 = if (std.math.isFinite(raw_max)) raw_max else 0.0;
    if (max_peak < 1e-4) return 1.0;

    const frame_len: usize = 320; // 20 ms at 16 kHz
    const total_frames = samples.len / frame_len;
    const p98_peak: f32 = blk: {
        if (total_frames < 8) break :blk max_peak;
        const max_sampled_frames: usize = 1024;
        var frame_peaks: [max_sampled_frames]f32 = undefined;
        const n_frames: usize = @min(total_frames, max_sampled_frames);
        var valid: usize = 0;

        if (total_frames <= max_sampled_frames) {
            for (0..n_frames) |i| {
                const start = i * frame_len;
                const p = simd.maxAbs(samples[start..][0..frame_len]);
                if (std.math.isFinite(p)) {
                    frame_peaks[valid] = p;
                    valid += 1;
                }
            }
        } else {
            for (0..n_frames) |i| {
                const frame_idx = (i * total_frames) / n_frames;
                const start = frame_idx * frame_len;
                const p = simd.maxAbs(samples[start..][0..frame_len]);
                if (std.math.isFinite(p)) {
                    frame_peaks[valid] = p;
                    valid += 1;
                }
            }
        }

        if (valid == 0) break :blk 0.0;
        const slice = frame_peaks[0..valid];
        std.mem.sort(f32, slice, {}, std.sort.asc(f32));
        const p98_idx = ((valid - 1) * 98) / 100;
        break :blk slice[p98_idx];
    };

    // Only engage impulse-outlier bypass when a genuine transient spike sticks
    // > +4 dB (1.6x) above the 98th-percentile frame peak. Clean speech stays
    // 100% linear (identical to `peakNormalize`), with zero plosive saturation.
    const has_impulse_outlier = p98_peak >= 1e-4 and max_peak > p98_peak * 1.6;
    const ref_peak: f32 = if (has_impulse_outlier)
        @min(max_peak, p98_peak * 1.15)
    else
        max_peak;

    if (ref_peak < 1e-4 or ref_peak >= target_peak) return 1.0;

    const gain = @min(target_peak / ref_peak, max_gain);
    if (!has_impulse_outlier) {
        simd.scale(samples, gain);
    } else {
        const knee = @min(soft_limit_knee, target_peak);
        const ceiling = @max(soft_limit_ceiling, target_peak);
        simd.scaleSoftLimit(samples, gain, knee, ceiling);
    }
    return gain;
}

test "measure reports peak and rms" {
    const samples = [_]f32{ 0.5, -0.5, 0.5, -0.5 };
    const level = measure(&samples);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), level.peak, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), level.rms, 0.0001);
}

test "measure of an empty buffer is zero" {
    const level = measure(&[_]f32{});
    try std.testing.expectEqual(@as(f32, 0), level.peak);
    try std.testing.expectEqual(@as(f32, 0), level.rms);
}

test "peakNormalize boosts quiet audio" {
    var samples = [_]f32{ 0.1, -0.2, 0.05, -0.1 };
    const gain = peakNormalize(&samples, 0.95);
    try std.testing.expectApproxEqAbs(@as(f32, 4.75), gain, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, -0.95), samples[1], 0.001);
}

test "peakNormalize leaves loud audio unchanged" {
    var samples = [_]f32{ 0.5, -0.95 };
    const gain = peakNormalize(&samples, 0.95);
    try std.testing.expectEqual(@as(f32, 1.0), gain);
    try std.testing.expectEqual(@as(f32, 0.5), samples[0]);
}

test "peakNormalize handles silence" {
    var silence = [_]f32{0.0} ** 8;
    const gain = peakNormalize(&silence, 0.95);
    try std.testing.expectEqual(@as(f32, 1.0), gain);
}

test "peakNormalize empty buffer" {
    var empty: [0]f32 = .{};
    const gain = peakNormalize(&empty, 0.95);
    try std.testing.expectEqual(@as(f32, 1.0), gain);
}

test "peakNormalize never exceeds the target" {
    var samples = [_]f32{ 0.01, -0.003, 0.007 };
    const gain = peakNormalize(&samples, 0.95);
    try std.testing.expectApproxEqAbs(default_max_gain, gain, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.01 * default_max_gain), simd.maxAbs(&samples), 0.0001);
    try std.testing.expect(simd.maxAbs(&samples) <= 0.95 + 0.0001);
}

test "peakNormalize caps runaway gain on near-silent spikes" {
    var quiet_spike = [_]f32{ 0.0002, -0.0001, 0.0, 0.00015 };
    const gain = peakNormalize(&quiet_spike, 0.95);
    try std.testing.expectApproxEqAbs(default_max_gain, gain, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0002 * default_max_gain), simd.maxAbs(&quiet_spike), 1e-6);
}

test "peakNormalizeWithMaxGain honors custom gain ceiling" {
    var samples = [_]f32{ 0.05, -0.1, 0.02, -0.04 };
    const capped = peakNormalizeWithMaxGain(&samples, 0.95, 4.0);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), capped, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, -0.4), samples[1], 0.001);
}

test "normalizeAdaptive ignores isolated impulsive spikes and soft-limits peaks" {
    // 2 seconds at 16 kHz (100 frames of 20 ms): quiet whispered speech at 0.12
    // across 30 frames, plus a single loud 0.95 cup-clink spike in frame 5.
    var samples = [_]f32{0.005} ** 32000;
    for (16000..25600) |i| {
        samples[i] = if (i % 2 == 0) 0.12 else -0.12;
    }
    samples[1600] = 0.95; // single-sample impulse that would pin peakNormalize to 1.0x!

    const gain = normalizeAdaptive(&samples, 0.95);
    // Must boost the 0.12 speech (~7.9x) rather than being crushed to 1.0x by the clink.
    try std.testing.expect(gain > 6.0 and gain <= default_max_gain);
    // Isolated spike is smoothly soft-limited within [-1, 1] without wrapping or NaN.
    for (samples) |s| {
        try std.testing.expect(std.math.isFinite(s));
        try std.testing.expect(@abs(s) <= 1.0);
    }
    try std.testing.expect(@abs(samples[1600]) <= soft_limit_ceiling + 1e-4);
    try std.testing.expect(@abs(samples[20000]) > 0.70);
}

test "normalizeAdaptive handles silence and short buffers safely" {
    var silence = [_]f32{0.0} ** 1600;
    try std.testing.expectEqual(@as(f32, 1.0), normalizeAdaptive(&silence, 0.95));

    var empty: [0]f32 = .{};
    try std.testing.expectEqual(@as(f32, 1.0), normalizeAdaptive(&empty, 0.95));

    var short = [_]f32{ 0.1, -0.2, 0.05 };
    const g = normalizeAdaptive(&short, 0.95);
    try std.testing.expectApproxEqAbs(@as(f32, 4.75), g, 0.01);
}

test "normalizeAdaptive sanitizes NaN on impulse path and handles Inf safely" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);

    // Non-multiple-of-SIMD length (32003) with quiet speech, a loud impulse spike
    // (engaging scaleSoftLimit), and NaNs in a quiet vector, loud vector, and scalar tail.
    var samples = [_]f32{0.005} ** 32003;
    for (16000..25600) |i| {
        samples[i] = if (i % 2 == 0) 0.10 else -0.10;
    }
    samples[1600] = 0.95; // impulse spike
    samples[1601] = nan; // shares SIMD vector with the impulse spike
    samples[5] = nan; // inside a quiet SIMD vector
    samples[32002] = nan; // inside the scalar tail

    const gain = normalizeAdaptive(&samples, 0.95);
    try std.testing.expect(gain > 6.0 and gain <= default_max_gain);
    try std.testing.expectEqual(@as(f32, 0.0), samples[5]);
    try std.testing.expectEqual(@as(f32, 0.0), samples[1601]);
    try std.testing.expectEqual(@as(f32, 0.0), samples[32002]);
    for (samples) |s| {
        try std.testing.expect(std.math.isFinite(s));
        try std.testing.expect(@abs(s) <= 1.0);
    }

    // Buffer containing ±Inf returns unity gain without crashing.
    var with_inf = [_]f32{ 0.1, inf, -inf, -0.1 };
    try std.testing.expectEqual(@as(f32, 1.0), normalizeAdaptive(&with_inf, 0.95));
}
