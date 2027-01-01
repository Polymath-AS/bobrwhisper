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

/// Lightweight, zero-allocation causal streaming AGC for incremental 16 kHz
/// mono PCM chunks (e.g. quiet AirPods Bluetooth mic speech at RMS 0.010–0.030).
///
/// Designed to leave normal-volume speech bit-exact untouched (`gain = 1.0`)
/// while smoothly lifting genuinely quiet whispered/Bluetooth audio without
/// distorting Zipformer log-mel dynamics:
///   - Unity pass-through (`target_gain = 1.0`) whenever active speech RMS is
///     already `>= passthrough_rms` (`0.035`), so normal-volume speech passes
///     through with zero modification.
///   - Tracks an asymmetric causal noise-floor envelope across 20 ms sub-frames
///     so pure stationary ambient noise is never amplified.
///   - Uses a slow syllabic speech-level envelope with gentle `attack_alpha`
///     (`0.04`) and `release_alpha` (`0.015`) plus `max_gain = 4.0` and
///     `target_rms = 0.06` to avoid per-syllable pumping.
///   - Applies a smooth tanh soft-knee limiter above `soft_knee` (`0.85`) into
///     `[-peak_ceiling, +peak_ceiling]` whenever boosting causes a transient
///     peak to exceed the knee, avoiding hard-clipping harmonic distortion.
pub const StreamingAgc = struct {
    target_rms: f32 = 0.06,
    passthrough_rms: f32 = 0.035,
    max_gain: f32 = 4.0,
    soft_knee: f32 = 0.85,
    peak_ceiling: f32 = 0.95,
    min_speech_rms: f32 = 0.008,
    speech_snr_ratio: f32 = 1.8,
    attack_alpha: f32 = 0.04,
    duck_alpha: f32 = 0.08,
    release_alpha: f32 = 0.015,

    current_gain: f32 = 1.0,
    noise_floor_rms: f32 = 0.0,
    speech_rms: f32 = 0.0,
    initialized: bool = false,
    speech_initialized: bool = false,

    pub fn reset(self: *StreamingAgc) void {
        self.current_gain = 1.0;
        self.noise_floor_rms = 0.0;
        self.speech_rms = 0.0;
        self.initialized = false;
        self.speech_initialized = false;
    }

    pub fn processInPlace(self: *StreamingAgc, samples: []f32) void {
        if (samples.len == 0) return;

        const sub_frame_len: usize = 320; // 20 ms at 16 kHz
        var offset: usize = 0;
        while (offset < samples.len) {
            const end = @min(offset + sub_frame_len, samples.len);
            self.processSubFrame(samples[offset..end]);
            offset = end;
        }
    }

    fn softLimitSample(x: f32, knee: f32, ceiling: f32) f32 {
        const ax = @abs(x);
        if (ax <= knee) return x;
        const headroom = ceiling - knee;
        const limited = knee + headroom * std.math.tanh((ax - knee) / headroom);
        return std.math.clamp(if (x < 0.0) -limited else limited, -ceiling, ceiling);
    }

    fn processSubFrame(self: *StreamingAgc, frame: []f32) void {
        if (frame.len == 0) return;

        var frame_peak = simd.maxAbs(frame);
        var sum_sq = simd.sumOfSquares(frame);
        if (!std.math.isFinite(frame_peak) or !std.math.isFinite(sum_sq)) {
            frame_peak = 0.0;
            sum_sq = 0.0;
            for (frame) |*s| {
                if (!std.math.isFinite(s.*)) {
                    s.* = 0.0;
                } else {
                    const a = @abs(s.*);
                    if (a > frame_peak) frame_peak = a;
                    sum_sq += s.* * s.*;
                }
            }
        }
        const frame_rms: f32 = @sqrt(sum_sq / @as(f32, @floatFromInt(frame.len)));

        // Causal noise-floor tracker: fast downward tracking on quiet pauses,
        // very slow upward drift on steady ambient floors, frozen during speech.
        if (!self.initialized) {
            self.noise_floor_rms = frame_rms;
            self.initialized = true;
        } else if (frame_rms < self.noise_floor_rms) {
            self.noise_floor_rms += 0.25 * (frame_rms - self.noise_floor_rms);
        } else if (frame_rms < self.noise_floor_rms * 2.5) {
            self.noise_floor_rms += 0.015 * (frame_rms - self.noise_floor_rms);
        }

        const is_speech = frame_rms >= self.min_speech_rms and
            frame_rms >= self.noise_floor_rms * self.speech_snr_ratio;

        if (is_speech) {
            if (!self.speech_initialized) {
                self.speech_rms = frame_rms;
                self.speech_initialized = true;
            } else {
                // Slow syllabic speech-level tracker so quiet consonants inside
                // normal-volume speech do not trigger gain pumping.
                const speech_alpha: f32 = if (frame_rms > self.speech_rms) 0.15 else 0.05;
                self.speech_rms += speech_alpha * (frame_rms - self.speech_rms);
            }
        }

        // Unity pass-through whenever active speech is already >= passthrough_rms (0.035),
        // or during silence/noise. Only genuinely quiet speech gets lifted toward target_rms.
        const active_rms = @max(frame_rms, self.speech_rms);
        const target_gain: f32 = if (is_speech and active_rms < self.passthrough_rms)
            std.math.clamp(self.target_rms / @max(self.speech_rms, self.min_speech_rms), 1.0, self.max_gain)
        else
            1.0;

        const prev_gain = self.current_gain;
        if (target_gain > self.current_gain) {
            self.current_gain += self.attack_alpha * (target_gain - self.current_gain);
        } else {
            const alpha = if (is_speech) self.duck_alpha else self.release_alpha;
            self.current_gain += alpha * (target_gain - self.current_gain);
        }
        self.current_gain = std.math.clamp(self.current_gain, 1.0, self.max_gain);

        const start_gain = prev_gain;
        const eff_gain = self.current_gain;

        // Bit-exact unity pass-through when AGC is not boosting.
        if (@abs(start_gain - 1.0) < 1e-4 and @abs(eff_gain - 1.0) < 1e-4) {
            return;
        }

        const needs_soft_limit = frame_peak * @max(start_gain, eff_gain) > self.soft_knee;
        if (@abs(eff_gain - start_gain) < 1e-4) {
            if (needs_soft_limit) {
                simd.scaleSoftLimit(frame, eff_gain, self.soft_knee, self.peak_ceiling);
            } else {
                simd.scale(frame, eff_gain);
            }
        } else {
            const inv_n: f32 = 1.0 / @as(f32, @floatFromInt(frame.len));
            const delta = (eff_gain - start_gain) * inv_n;
            var g = start_gain;
            if (needs_soft_limit) {
                for (frame) |*s| {
                    s.* = softLimitSample(s.* * g, self.soft_knee, self.peak_ceiling);
                    g += delta;
                }
            } else {
                for (frame) |*s| {
                    s.* *= g;
                    g += delta;
                }
            }
        }
    }
};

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

test "StreamingAgc leaves normal speech and pure noise bit-exact untouched while gently lifting quiet speech" {
    // 1. Pure stationary ambient noise (rms = 0.025) must stay at unity gain (1.0x).
    var pure_noise_agc: StreamingAgc = .{};
    var noise_chunk: [2560]f32 = undefined;
    for (0..8) |_| {
        for (&noise_chunk, 0..) |*s, i| {
            s.* = if (i % 2 == 0) 0.025 else -0.025;
        }
        pure_noise_agc.processInPlace(&noise_chunk);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), pure_noise_agc.current_gain, 1e-4);
        try std.testing.expect(simd.maxAbs(&noise_chunk) <= 0.026);
    }

    // 2. Normal-volume speech (RMS >= 0.035, e.g. ~0.07 RMS) must pass through
    //    bit-exact at unity gain (1.0x) so Zipformer log-mel dynamics are untouched.
    var normal_agc: StreamingAgc = .{};
    var floor_chunk: [2560]f32 = undefined;
    for (&floor_chunk, 0..) |*s, i| {
        s.* = if (i % 2 == 0) 0.003 else -0.003;
    }
    normal_agc.processInPlace(&floor_chunk);

    var normal_ref: [2560]f32 = undefined;
    var normal_chunk: [2560]f32 = undefined;
    for (&normal_ref, 0..) |*s, i| {
        const phase = 2.0 * std.math.pi * 300.0 * @as(f32, @floatFromInt(i)) / 16000.0;
        s.* = 0.10 * @sin(phase); // RMS ~0.071 (>= 0.035 passthrough_rms)
    }
    @memcpy(&normal_chunk, &normal_ref);
    normal_agc.processInPlace(&normal_chunk);
    try std.testing.expectEqual(@as(f32, 1.0), normal_agc.current_gain);
    try std.testing.expectEqualSlices(f32, &normal_ref, &normal_chunk);

    // 3. Ambient room floor (0.003) followed by genuinely quiet AirPods/whispered
    //    speech (~0.018 RMS) must lift slowly toward target_rms (0.06) without
    //    exceeding max_gain (4.0).
    var agc: StreamingAgc = .{};
    for (&floor_chunk, 0..) |*s, i| {
        s.* = if (i % 2 == 0) 0.003 else -0.003;
    }
    agc.processInPlace(&floor_chunk);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), agc.current_gain, 1e-4);

    var speech_chunk: [2560]f32 = undefined;
    for (0..8) |_| {
        for (&speech_chunk, 0..) |*s, i| {
            const phase = 2.0 * std.math.pi * 300.0 * @as(f32, @floatFromInt(i)) / 16000.0;
            s.* = 0.025 * @sin(phase); // RMS ~0.0177 (quiet whispered / AirPods)
        }
        agc.processInPlace(&speech_chunk);
    }
    try std.testing.expect(agc.current_gain > 2.5 and agc.current_gain <= agc.max_gain);
    const boosted_rms = measure(&speech_chunk).rms;
    try std.testing.expect(boosted_rms > 0.045 and boosted_rms <= 0.08);

    // 4. Sudden loud plosive burst right after quiet boosted speech must be
    //    smoothly tanh soft-limited into [-peak_ceiling, peak_ceiling].
    var loud_chunk: [2560]f32 = undefined;
    for (&loud_chunk, 0..) |*s, i| {
        const phase = 2.0 * std.math.pi * 300.0 * @as(f32, @floatFromInt(i)) / 16000.0;
        s.* = 0.75 * @sin(phase);
    }
    agc.processInPlace(&loud_chunk);
    for (loud_chunk) |s| {
        try std.testing.expect(std.math.isFinite(s));
        try std.testing.expect(@abs(s) <= agc.peak_ceiling + 1e-4);
    }
}
