//! Audio processing: everything between a capture device and an ASR engine.
//!
//! This module is deliberately dependency-free — no whisper.cpp, no ggml, no
//! platform audio APIs, not even libc beyond what Zig's standard library uses.
//! That is what makes it the easiest part of the project to work on and to test:
//! `zig build test-audio` needs no model, no microphone and no Xcode.
//!
//! The ASR library does not depend on this one. libwhisper takes 16 kHz mono
//! float PCM and nothing else, which keeps it embeddable by callers who already
//! have audio in that form. This module is what capture backends and file-based
//! tools use to *get* there.

const std = @import("std");

pub const simd = @import("simd.zig");
pub const wav = @import("wav.zig");
pub const vad = @import("vad.zig");
pub const level = @import("level.zig");
pub const filter = @import("filter.zig");
pub const denoise = @import("denoise.zig");
pub const spectrum = @import("spectrum.zig");
pub const Chunker = @import("Chunker.zig");

const resample_impl = @import("resample.zig");

pub const asr_sample_rate = resample_impl.asr_sample_rate;
pub const resample = resample_impl.resample;
pub const downmix = resample_impl.downmix;
pub const toAsrFormat = resample_impl.toAsrFormat;

// Flattened for the common calls, so a caller does not have to remember which
// file each one lives in.
pub const detectVoiceActivity = vad.detectVoiceActivity;
pub const trimSilenceBounds = vad.trimSilenceBounds;
pub const trimBoundsAdaptive = vad.trimBoundsAdaptive;
pub const computeNoiseFloor = vad.computeNoiseFloor;
pub const computeFrameStats = vad.computeFrameStats;
pub const FrameStats = vad.FrameStats;
pub const trimThresholdFromNoiseFloor = vad.trimThresholdFromNoiseFloor;
pub const TrimBounds = vad.TrimBounds;
pub const peakNormalize = level.peakNormalize;
pub const peakNormalizeWithMaxGain = level.peakNormalizeWithMaxGain;
pub const normalizeAdaptive = level.normalizeAdaptive;
pub const normalizeAdaptiveWithMaxGain = level.normalizeAdaptiveWithMaxGain;
pub const default_max_gain = level.default_max_gain;
pub const StreamingAgc = level.StreamingAgc;
pub const measureLevel = level.measure;
pub const Level = level.Level;
pub const Biquad = filter.Biquad;
pub const hpf_80hz_16k = filter.hpf_80hz_16k;
pub const highPass80Hz = filter.highPass80Hz;
pub const removeDcAndRumble = filter.removeDcAndRumble;
pub const denoiseInPlace = denoise.suppressInPlace;
pub const DenoiseOptions = denoise.Options;

/// The preprocessing the app applies before transcription, in one call: strip
/// DC offset and sub-80 Hz rumble, impulse-resilient adaptive normalization
/// (capped at `level.default_max_gain` with soft-knee limiting), optional
/// gentle STFT spectral noise suppression (auto-bypassed on clean audio), then
/// SNR-aware silence trimming. Returns a slice of `samples`, modified in place.
pub fn prepareForAsr(samples: []f32, options: PrepareOptions) Prepared {
    if (options.high_pass) filter.highPass80Hz(samples);
    const gain: f32 = if (options.normalize)
        if (options.adaptive_normalize)
            normalizeAdaptive(samples, options.target_peak)
        else
            peakNormalize(samples, options.target_peak)
    else
        1.0;

    // Gentle STFT spectral suppression runs only when ambient noise is elevated
    // and acoustic SNR is low; clean speech bypasses bit-for-bit.
    const denoise_applied = if (options.denoise)
        denoise.suppressInPlace(samples, options.denoise_options).applied
    else
        false;

    const stats = computeFrameStats(samples);
    const trim_res: vad.AdaptiveTrimResult = if (!options.trim)
        .{
            .bounds = .{ .start = 0, .end = samples.len },
            .threshold = trimThresholdFromNoiseFloor(stats.noise_floor_rms, options.noise_multiplier, options.min_threshold),
            .skipped_low_snr = false,
        }
    else if (options.adaptive_trim)
        trimBoundsAdaptive(samples, stats, options.noise_multiplier, options.min_threshold)
    else blk: {
        const thresh = trimThresholdFromNoiseFloor(stats.noise_floor_rms, options.noise_multiplier, options.min_threshold);
        break :blk .{
            .bounds = trimSilenceBounds(samples, thresh),
            .threshold = thresh,
            .skipped_low_snr = false,
        };
    };

    return .{
        .samples = samples[trim_res.bounds.start..trim_res.bounds.end],
        .gain = gain,
        .noise_floor = stats.noise_floor_rms,
        .threshold = trim_res.threshold,
        .bounds = trim_res.bounds,
        .denoised = denoise_applied,
        .skipped_trim_low_snr = trim_res.skipped_low_snr,
    };
}

pub const PrepareOptions = struct {
    /// Strip DC bias, handling bumps, and 50/60 Hz mains hum before gain/VAD.
    high_pass: bool = true,
    normalize: bool = true,
    /// Use 98th-percentile frame-peak normalization with soft-knee limiting so
    /// single impulsive spikes do not crush speech loudness.
    adaptive_normalize: bool = true,
    target_peak: f32 = 0.95,
    /// Apply optional in-place STFT spectral noise suppression on noisy clips.
    /// Defaults to `false` based on empirical A/B evaluation across all 6
    /// procedural and 12 real `corpus/noises/` environments: modern neural ASR
    /// (Whisper large-v3-turbo, Zipformer TinyASR) and Silero VAD achieve lower
    /// WER and zero pure-noise false triggers on untampered HPF+adaptive-norm
    /// audio than after single-channel STFT Wiener gating. Callers that want
    /// spectral suppression for non-ASR playback or extreme babble can opt in.
    denoise: bool = false,
    denoise_options: DenoiseOptions = .{},
    /// Trim leading/trailing silence before decoding. Set to `false` for
    /// neural-VAD streaming transducers (TinyASR) whose internal Silero VAD
    /// LSTM needs leading ambient context rather than energy-based head trim.
    trim: bool = true,
    /// Use SNR/noise-floor-aware trimming that avoids over-trimming low-SNR audio.
    adaptive_trim: bool = true,
    /// Multiplier on the squared noise floor. 9 is 3x in amplitude terms.
    noise_multiplier: f32 = vad.default_noise_multiplier,
    /// Floor for the derived threshold, so near-silent input still trims.
    min_threshold: f32 = vad.default_min_threshold,
};

pub const Prepared = struct {
    samples: []f32,
    gain: f32,
    noise_floor: f32,
    threshold: f32,
    bounds: TrimBounds,
    denoised: bool = false,
    skipped_trim_low_snr: bool = false,
};

test {
    // Pull in every submodule's tests. Referencing the files directly rather
    // than via refAllDecls, which does not recurse in 0.16 and so would silently
    // skip them.
    _ = simd;
    _ = wav;
    _ = vad;
    _ = level;
    _ = filter;
    _ = denoise;
    _ = spectrum;
    _ = Chunker;
    _ = resample_impl;
}

test "prepareForAsr normalizes and trims to the speech" {
    var samples = [_]f32{0.0} ** 32000;
    // A quiet burst of speech in the middle of two seconds of silence.
    @memset(samples[16000..16800], 0.05);

    const prepared = prepareForAsr(&samples, .{});

    try std.testing.expect(prepared.gain > 1.0);
    try std.testing.expect(prepared.samples.len < samples.len);
    try std.testing.expect(prepared.samples.len > 800);
    try std.testing.expect(prepared.bounds.start < 16000);
    try std.testing.expect(prepared.bounds.end > 16800);
}

test "prepareForAsr can skip normalization" {
    var samples = [_]f32{0.0} ** 16000;
    @memset(samples[8000..8400], 0.05);
    const prepared = prepareForAsr(&samples, .{ .normalize = false });
    try std.testing.expectEqual(@as(f32, 1.0), prepared.gain);
}

test "prepareForAsr can skip silence trimming for transducer engines" {
    var samples = [_]f32{0.0} ** 32000;
    @memset(samples[16000..16800], 0.05);
    const prepared = prepareForAsr(&samples, .{ .trim = false });
    try std.testing.expect(prepared.gain > 1.0);
    try std.testing.expectEqual(@as(usize, 0), prepared.bounds.start);
    try std.testing.expectEqual(samples.len, prepared.bounds.end);
    try std.testing.expectEqual(samples.len, prepared.samples.len);
}

test "prepareForAsr on silence yields a usable empty-ish range" {
    var samples = [_]f32{0.0} ** 16000;
    const prepared = prepareForAsr(&samples, .{});
    try std.testing.expect(prepared.bounds.start <= prepared.bounds.end);
    try std.testing.expect(prepared.samples.len <= samples.len);
}

test "prepareForAsr preserves whispered speech over noisy Bluetooth floor" {
    // Reproduces the noisy BT whisper case: 0.018 RMS background, 0.09 RMS
    // whispered speech (~0.18 peak). With an un-squared threshold (3 * 0.095 = 0.285)
    // the whisper (post-norm RMS ~0.47, mean-square ~0.22) was wrongly chopped.
    var samples = [_]f32{0.018} ** 32000;
    @memset(samples[16000..16800], 0.09);
    samples[16400] = 0.18;

    const prepared = prepareForAsr(&samples, .{});
    try std.testing.expect(prepared.bounds.start <= 16000);
    try std.testing.expect(prepared.bounds.end >= 16800);
    try std.testing.expect(prepared.threshold < 0.1);
}

test "prepareForAsr strips DC bias and 60 Hz hum while preserving speech" {
    const sr: f32 = 16000.0;
    var samples: [32000]f32 = undefined;
    for (&samples, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sr;
        const hum = 0.03 * @sin(2.0 * std.math.pi * 60.0 * t);
        const speech: f32 = if (i >= 16000 and i < 22400)
            0.12 * @sin(2.0 * std.math.pi * 440.0 * t)
        else
            0.0;
        s.* = 0.25 + hum + speech;
    }

    const prepared = prepareForAsr(&samples, .{});
    // DC bias removed: mean near zero.
    var mean: f64 = 0;
    for (prepared.samples) |s| mean += s;
    mean /= @as(f64, @floatFromInt(prepared.samples.len));
    try std.testing.expect(@abs(mean) < 0.02);
    // Speech window preserved.
    try std.testing.expect(prepared.bounds.start <= 16000);
    try std.testing.expect(prepared.bounds.end >= 22400);
}

test "a capture-shaped buffer converts and chunks end to end" {
    const allocator = std.testing.allocator;

    // 48 kHz stereo, as a device would deliver it.
    const interleaved = [_]f32{ 0.4, 0.6 } ** 4800;
    const mono16k = try toAsrFormat(allocator, &interleaved, 2, 48000);
    defer allocator.free(mono16k);
    try std.testing.expectEqual(@as(usize, 1600), mono16k.len);

    var chunker = Chunker.init(allocator, .{ .chunk_len = 512 });
    defer chunker.deinit();
    try chunker.push(mono16k);

    var chunks: usize = 0;
    while (chunker.next()) |chunk| {
        try std.testing.expectEqual(@as(usize, 512), chunk.len);
        chunks += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), chunks);
    try std.testing.expectEqual(@as(usize, 64), chunker.flush().len);
}
