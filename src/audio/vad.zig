//! Energy-based voice activity detection and silence trimming.
//!
//! This is deliberately not whisper.cpp's VAD. That one runs a Silero model
//! inside the transcription call and needs a model file; these are cheap
//! decisions a caller makes *before* handing audio to an ASR engine — is there
//! any speech here at all, and where does it start and end.

const std = @import("std");
const simd = @import("simd.zig");

/// Mean energy above `threshold` counts as speech. `threshold` is in units of
/// mean square amplitude, so it compares against the square of an amplitude:
/// 0.01 is roughly a 0.1 amplitude floor.
pub fn detectVoiceActivity(samples: []const f32, threshold: f32) bool {
    if (samples.len == 0) return false;

    const mean_square = simd.sumOfSquares(samples) / @as(f32, @floatFromInt(samples.len));
    return mean_square > threshold;
}

pub const TrimBounds = struct {
    start: usize,
    end: usize,
};

/// Locate speech within `samples` by scanning 10 ms windows (160 samples at
/// stride 80) from both ends using non-overlapping 80-sample half-windows.
/// Returns `{ .start = 0, .end = 0 }` when no window exceeds `threshold` (no
/// head/tail padding is added on empty detections, so callers can detect
/// silence or fall back cleanly rather than receiving 200 ms of trailing noise).
pub fn trimSilenceBounds(samples: []const f32, threshold: f32) TrimBounds {
    if (samples.len == 0) return .{ .start = 0, .end = 0 };

    const window_size: usize = 160;
    if (samples.len <= window_size) {
        if (simd.sumOfSquares(samples) > threshold * @as(f32, @floatFromInt(samples.len))) {
            return .{ .start = 0, .end = samples.len };
        }
        return .{ .start = 0, .end = 0 };
    }

    const energy_threshold = threshold * @as(f32, @floatFromInt(window_size));

    var start_idx = simd.findSpeechStartOpt(samples, window_size, energy_threshold) orelse
        return .{ .start = 0, .end = 0 };
    var end_idx = simd.findSpeechEnd(samples, start_idx, window_size, energy_threshold);

    // Keep context on both sides of the detected speech. In particular, do
    // not cut exactly at the first active window: plosives and very short
    // words can begin below the energy threshold, and losing that onset can
    // turn "I"/"a" into an empty transcript. The trailing context lets
    // Whisper finalize the last token.
    const head_padding: usize = 3200; // 0.2 s at 16 kHz
    const tail_padding: usize = 8000;
    start_idx -|= head_padding;
    end_idx = @min(samples.len, end_idx + tail_padding);

    return .{ .start = start_idx, .end = end_idx };
}

/// Default multiplier applied to the squared RMS noise floor (3x amplitude = 9x energy).
pub const default_noise_multiplier: f32 = 9.0;

/// Default minimum mean-square threshold (~0.01 RMS) so near-silent audio still trims.
pub const default_min_threshold: f32 = 0.0001;

/// Derive a mean-square silence-trim threshold from an RMS noise floor.
/// `detectVoiceActivity` and `trimSilenceBounds` compare mean-square energy
/// against `threshold`, so the RMS floor must be squared.
pub fn trimThresholdFromNoiseFloor(
    noise_floor_rms: f32,
    noise_multiplier: f32,
    min_threshold: f32,
) f32 {
    return @max(min_threshold, noise_floor_rms * noise_floor_rms * noise_multiplier);
}

/// Summary of 20 ms frame RMS statistics across a buffer, computed in one
/// allocation-free pass.
pub const FrameStats = struct {
    /// 15th-percentile 20 ms frame RMS (ambient noise floor estimate).
    noise_floor_rms: f32,
    /// 97th-percentile 20 ms frame RMS (active speech level estimate — high
    /// enough to land inside short 150-250 ms Jarvis commands surrounded by
    /// 2-3 s of silence while still rejecting a single 20 ms click).
    speech_p90_rms: f32,
    /// Maximum finite 20 ms frame RMS.
    peak_frame_rms: f32,

    /// Estimated amplitude SNR ratio (`speech_p90_rms / noise_floor_rms`).
    pub fn snrRatio(self: FrameStats) f32 {
        if (self.noise_floor_rms <= 1e-6) {
            return if (self.speech_p90_rms > 1e-6) 100.0 else 1.0;
        }
        return self.speech_p90_rms / self.noise_floor_rms;
    }
};

pub const AdaptiveTrimResult = struct {
    bounds: TrimBounds,
    threshold: f32,
    skipped_low_snr: bool,
};

/// SNR/noise-floor-aware silence trimming. On clean or moderate-SNR audio this
/// trims leading/trailing silence normally; when ambient noise is elevated and
/// speech-to-noise amplitude ratio is low (`snr_ratio < 3.5` on `noise_floor >= 0.025`),
/// hard broadband energy trimming cannot separate quiet speech syllables from
/// the floor without chopping words, so it preserves the full buffer for neural
/// Silero VAD segmentation instead.
pub fn trimBoundsAdaptive(
    samples: []const f32,
    stats: FrameStats,
    noise_multiplier: f32,
    min_threshold: f32,
) AdaptiveTrimResult {
    if (samples.len == 0) {
        return .{
            .bounds = .{ .start = 0, .end = 0 },
            .threshold = min_threshold,
            .skipped_low_snr = false,
        };
    }

    const snr_ratio = stats.snrRatio();

    // High ambient floor + low acoustic SNR (roughly <= +10 dB): broadband
    // energy cannot safely trim speech bounds without chopping soft onsets or
    // whispered syllables. Keep full buffer and let Silero VAD segment speech.
    if (stats.noise_floor_rms >= 0.025 and snr_ratio < 3.5) {
        const threshold = trimThresholdFromNoiseFloor(stats.noise_floor_rms, noise_multiplier, min_threshold);
        return .{
            .bounds = .{ .start = 0, .end = samples.len },
            .threshold = threshold,
            .skipped_low_snr = true,
        };
    }

    // Moderate noise: relax the squared multiplier from 9x (+9.5 dB) toward
    // 4x (+6 dB) so soft consonants and whispers over cafe/bus/train floors
    // are not clipped.
    const eff_multiplier: f32 = if (stats.noise_floor_rms >= 0.015 and snr_ratio < 6.5)
        @min(noise_multiplier, 4.0)
    else
        noise_multiplier;

    const threshold = trimThresholdFromNoiseFloor(stats.noise_floor_rms, eff_multiplier, min_threshold);
    const bounds = trimSilenceBounds(samples, threshold);

    // If trimming found nothing on an elevated-noise clip (possible low-SNR
    // utterance), fall back to full buffer so Silero VAD / ASR decides.
    if (bounds.end <= bounds.start and stats.noise_floor_rms >= 0.015) {
        return .{
            .bounds = .{ .start = 0, .end = samples.len },
            .threshold = threshold,
            .skipped_low_snr = true,
        };
    }

    return .{
        .bounds = bounds,
        .threshold = threshold,
        .skipped_low_snr = false,
    };
}

/// Compute 15th-percentile noise floor, 97th-percentile speech RMS, and peak
/// 20 ms frame RMS across `samples`. Pure, allocation-free, and NaN-safe.
pub fn computeFrameStats(samples: []const f32) FrameStats {
    if (samples.len == 0) return .{ .noise_floor_rms = 0, .speech_p90_rms = 0, .peak_frame_rms = 0 };

    const frame_len: usize = 320; // 20 ms at 16 kHz
    const total_frames = samples.len / frame_len;
    if (total_frames < 2) {
        const energy = simd.sumOfSquares(samples);
        const rms: f32 = blk: {
            if (std.math.isFinite(energy)) {
                break :blk @sqrt(energy / @as(f32, @floatFromInt(samples.len)));
            }
            var finite_sum: f64 = 0.0;
            var finite_count: usize = 0;
            for (samples) |s| {
                if (std.math.isFinite(s)) {
                    const sf = @as(f64, s);
                    finite_sum += sf * sf;
                    finite_count += 1;
                }
            }
            if (finite_count == 0) break :blk 0;
            break :blk @floatCast(@sqrt(finite_sum / @as(f64, @floatFromInt(finite_count))));
        };
        return .{ .noise_floor_rms = rms, .speech_p90_rms = rms, .peak_frame_rms = rms };
    }

    const max_sampled_frames: usize = 1024;
    var frame_energies: [max_sampled_frames]f32 = undefined;
    const n_frames: usize = @min(total_frames, max_sampled_frames);
    const inv_frame_len: f32 = 1.0 / @as(f32, @floatFromInt(frame_len));

    var valid_frames: usize = 0;
    if (total_frames <= max_sampled_frames) {
        for (0..n_frames) |i| {
            const start = i * frame_len;
            const e = simd.sumOfSquares(samples[start..][0..frame_len]) * inv_frame_len;
            if (std.math.isFinite(e)) {
                frame_energies[valid_frames] = e;
                valid_frames += 1;
            }
        }
    } else {
        for (0..n_frames) |i| {
            const frame_idx = (i * total_frames) / n_frames;
            const start = frame_idx * frame_len;
            const e = simd.sumOfSquares(samples[start..][0..frame_len]) * inv_frame_len;
            if (std.math.isFinite(e)) {
                frame_energies[valid_frames] = e;
                valid_frames += 1;
            }
        }
    }

    if (valid_frames == 0) return .{ .noise_floor_rms = 0, .speech_p90_rms = 0, .peak_frame_rms = 0 };

    const slice = frame_energies[0..valid_frames];
    std.mem.sort(f32, slice, {}, std.sort.asc(f32));

    const p15_idx = ((valid_frames - 1) * 15) / 100;
    const p97_idx = ((valid_frames - 1) * 97) / 100;
    return .{
        .noise_floor_rms = @sqrt(slice[p15_idx]),
        .speech_p90_rms = @sqrt(slice[p97_idx]),
        .peak_frame_rms = @sqrt(slice[valid_frames - 1]),
    };
}

/// Estimate ambient noise floor as the 15th-percentile 20 ms (320-sample) frame
/// RMS across `samples`. Unlike a leading-window estimate, this stays robust
/// when speech or a microphone handling bump occurs in the first 0.5 s.
/// Falls back to whole-buffer RMS on clips shorter than 40 ms (< 640 samples).
/// Pure and allocation-free.
pub fn computeNoiseFloor(samples: []const f32) f32 {
    return computeFrameStats(samples).noise_floor_rms;
}

test "voice activity detection" {
    const silence = [_]f32{0.0} ** 100;
    const voice = [_]f32{0.5} ** 100;

    try std.testing.expect(!detectVoiceActivity(&silence, 0.01));
    try std.testing.expect(detectVoiceActivity(&voice, 0.01));
}

test "voice activity detection rejects an empty buffer" {
    try std.testing.expect(!detectVoiceActivity(&[_]f32{}, 0.01));
}

test "silence trimming preserves leading context for short speech" {
    var samples = [_]f32{0.0} ** 8000;
    @memset(samples[4000..4160], 0.5); // A single 10 ms active window.

    const bounds = trimSilenceBounds(&samples, 0.01);

    // Detection overlaps the active window at sample 3920. The 0.2 s head
    // padding must retain the quieter onset/context before it.
    try std.testing.expect(bounds.start <= 720);
    try std.testing.expect(bounds.start < 4000);
    try std.testing.expect(bounds.end > 4160);
}

test "silence trimming of an empty buffer yields an empty range" {
    const bounds = trimSilenceBounds(&[_]f32{}, 0.01);
    try std.testing.expectEqual(@as(usize, 0), bounds.start);
    try std.testing.expectEqual(@as(usize, 0), bounds.end);
}

test "silence trimming never returns a reversed range" {
    // All silence: the backward scan must not walk past the forward one.
    const silence = [_]f32{0.0} ** 8000;
    const bounds = trimSilenceBounds(&silence, 0.01);
    try std.testing.expect(bounds.start <= bounds.end);
    try std.testing.expect(bounds.end <= silence.len);
}

test "compute noise floor" {
    const silence = [_]f32{0.0} ** 100;
    const noise = [_]f32{0.1} ** 100;

    try std.testing.expectEqual(@as(f32, 0), computeNoiseFloor(&silence));
    try std.testing.expect(computeNoiseFloor(&noise) > 0.09);
    try std.testing.expect(computeNoiseFloor(&noise) < 0.11);
    try std.testing.expectEqual(@as(f32, 0), computeNoiseFloor(&[_]f32{}));
}

test "trimThresholdFromNoiseFloor squares the RMS noise floor" {
    // 0.05 RMS floor -> 3x amplitude = 0.15 RMS -> mean-square = 0.0225 (not 0.15).
    try std.testing.expectApproxEqAbs(
        @as(f32, 0.0225),
        trimThresholdFromNoiseFloor(0.05, default_noise_multiplier, default_min_threshold),
        0.00001,
    );
    // Near-silent noise floor clamps to min_threshold.
    try std.testing.expectEqual(
        default_min_threshold,
        trimThresholdFromNoiseFloor(0.001, default_noise_multiplier, default_min_threshold),
    );
}

test "computeNoiseFloor ignores loud burst in first 0.5 seconds" {
    // 2 seconds at 16 kHz: ambient floor 0.005, loud 0.25 bump at 0.25–0.50 s,
    // speech burst 0.12 at 1.0–1.5 s. Naive first-0.5s RMS would be ~0.177!
    var samples = [_]f32{0.005} ** 32000;
    @memset(samples[4000..8000], 0.25);
    @memset(samples[16000..24000], 0.12);

    const nf = computeNoiseFloor(&samples);
    try std.testing.expectApproxEqAbs(@as(f32, 0.005), nf, 0.001);
}

test "computeNoiseFloor handles clips shorter than 40 ms and longer than 20 s" {
    // Short clip (30 ms = 480 samples < 2 * 320): falls back to whole-buffer RMS.
    const short = [_]f32{0.07} ** 480;
    try std.testing.expectApproxEqAbs(@as(f32, 0.07), computeNoiseFloor(&short), 0.001);

    // Long clip (> 20.48 s = > 1024 frames): uniform strided sampling stays accurate.
    const long = try std.testing.allocator.alloc(f32, 16000 * 25);
    defer std.testing.allocator.free(long);
    @memset(long, 0.012);
    @memset(long[0..8000], 0.4); // loud start
    @memset(long[16000 * 10 .. 16000 * 18], 0.25); // 8 s of speech
    try std.testing.expectApproxEqAbs(@as(f32, 0.012), computeNoiseFloor(long), 0.001);
}

test "half-window trimSilenceBounds matches overlapping scan reference" {
    const referenceBounds = struct {
        fn run(samples: []const f32, threshold: f32) TrimBounds {
            if (samples.len == 0) return .{ .start = 0, .end = 0 };
            const window_size: usize = 160;
            if (samples.len <= window_size) {
                return if (detectVoiceActivity(samples, threshold))
                    .{ .start = 0, .end = samples.len }
                else
                    .{ .start = 0, .end = 0 };
            }
            var start_idx: usize = 0;
            var found = false;
            while (start_idx + window_size <= samples.len) {
                if (detectVoiceActivity(samples[start_idx .. start_idx + window_size], threshold)) {
                    found = true;
                    break;
                }
                start_idx += window_size / 2;
            }
            if (!found) {
                if (detectVoiceActivity(samples[samples.len - window_size ..], threshold)) {
                    start_idx = samples.len - window_size;
                    found = true;
                } else {
                    return .{ .start = 0, .end = 0 };
                }
            }
            var end_idx: usize = samples.len;
            while (end_idx > start_idx + window_size) {
                if (detectVoiceActivity(samples[end_idx - window_size .. end_idx], threshold)) break;
                end_idx -= window_size / 2;
            }
            start_idx -|= 3200;
            end_idx = @min(samples.len, end_idx + 8000);
            return .{ .start = start_idx, .end = end_idx };
        }
    }.run;

    const lengths = [_]usize{ 0, 50, 160, 161, 319, 320, 16000, 16073 };
    for (lengths) |len| {
        const buf = try std.testing.allocator.alloc(f32, len);
        defer std.testing.allocator.free(buf);
        @memset(buf, 0.002);
        if (len > 9000) {
            @memset(buf[5123..6789], 0.35);
        }
        const got = trimSilenceBounds(buf, 0.01);
        const want = referenceBounds(buf, 0.01);
        try std.testing.expectEqual(want.start, got.start);
        try std.testing.expectEqual(want.end, got.end);
    }
}

test "trimSilenceBounds returns empty 0..0 when no window exceeds threshold" {
    // Previously returned the final 200 ms of trailing noise due to unconditional
    // head_padding subtraction, defeating downstream fallback logic.
    const noise_only = [_]f32{0.05} ** 32000;
    const bounds = trimSilenceBounds(&noise_only, 0.05); // 0.05^2 = 0.0025 < 0.05
    try std.testing.expectEqual(@as(usize, 0), bounds.start);
    try std.testing.expectEqual(@as(usize, 0), bounds.end);
}

test "trimBoundsAdaptive preserves full clip on low-SNR noisy speech instead of over-trimming" {
    // Reproduce 0 dB noisy car/cafe clip: ambient floor ~0.11, speech+noise ~0.16.
    // Raw 9x squared threshold would be 0.109 (RMS 0.33), destroying the entire clip.
    var samples = [_]f32{0.11} ** 32000;
    @memset(samples[10000..22000], 0.16);

    const stats = computeFrameStats(&samples);
    try std.testing.expect(stats.noise_floor_rms > 0.10);
    try std.testing.expect(stats.snrRatio() < 2.0);

    const res = trimBoundsAdaptive(&samples, stats, default_noise_multiplier, default_min_threshold);
    try std.testing.expect(res.skipped_low_snr);
    try std.testing.expectEqual(@as(usize, 0), res.bounds.start);
    try std.testing.expectEqual(samples.len, res.bounds.end);
}

test "computeNoiseFloor does not over-trim real whispered snippet 20260505T083413152Z" {
    const wav = @import("wav.zig");
    const level = @import("level.zig");

    const home = std.testing.environ.getPosix("HOME") orelse return;
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/.whispy/snippets/20260505T083413152Z.wav", .{home});
    defer std.testing.allocator.free(path);

    const wav_bytes = std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(4 * 1024 * 1024)) catch return;
    defer std.testing.allocator.free(wav_bytes);

    const decoded = try wav.decode(std.testing.allocator, wav_bytes, 16000);
    defer decoded.deinit(std.testing.allocator);

    // Raw noise floor must reflect quiet background (~0.004-0.005), NOT the
    // 0.25-0.50 s handling bump that inflated the old first-0.5s window to 0.0184.
    const raw_nf = computeNoiseFloor(decoded.samples);
    try std.testing.expect(raw_nf < 0.008);

    _ = level.peakNormalize(decoded.samples, 0.95);
    const norm_nf = computeNoiseFloor(decoded.samples);
    try std.testing.expect(norm_nf < 0.03);

    const threshold = @max(norm_nf * norm_nf * 9.0, 0.0005);
    const bounds = trimSilenceBounds(decoded.samples, threshold);
    const kept = bounds.end - bounds.start;
    // Previously trimmed 50,880 -> 16,640 samples (32.7%); must now retain > 60%.
    try std.testing.expect(kept * 10 > decoded.samples.len * 6);
}

test "computeNoiseFloor ignores non-finite frames and samples" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);

    // 1. 15/100 frames contain NaN (85 finite at 0.02): must return ~0.02, never NaN.
    var multi: [320 * 100]f32 = undefined;
    @memset(&multi, 0.02);
    for (0..15) |frame| {
        multi[frame * 320 + 7] = nan;
    }
    multi[15 * 320 + 3] = inf;
    const nf_multi = computeNoiseFloor(&multi);
    try std.testing.expect(std.math.isFinite(nf_multi));
    try std.testing.expectApproxEqAbs(@as(f32, 0.02), nf_multi, 1e-4);

    // 2. All-NaN multi-frame buffer returns 0.
    var all_nan_multi: [320 * 4]f32 = undefined;
    @memset(&all_nan_multi, nan);
    try std.testing.expectEqual(@as(f32, 0.0), computeNoiseFloor(&all_nan_multi));

    // 3. Short (< 2 frames) mixed NaN + finite returns finite RMS of finite samples.
    const short_mixed = [_]f32{ 0.04, nan, -0.04, inf, 0.04 };
    const nf_short = computeNoiseFloor(&short_mixed);
    try std.testing.expect(std.math.isFinite(nf_short));
    try std.testing.expectApproxEqAbs(@as(f32, 0.04), nf_short, 1e-5);

    // 4. Short (< 2 frames) all-NaN returns 0.
    const short_nan = [_]f32{ nan, nan, nan };
    try std.testing.expectEqual(@as(f32, 0.0), computeNoiseFloor(&short_nan));
}
