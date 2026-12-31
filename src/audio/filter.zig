//! DC-offset removal and low-frequency rumble high-pass filtering.
//!
//! Microphones (especially built-in laptop mics and handheld/USB mics) produce
//! DC bias, handling bumps, breath pops, and 50/60 Hz mains hum below the human
//! vocal fundamental range (~85 Hz+). Stripping energy below 80 Hz before peak
//! normalization and silence trimming prevents sub-audible rumble from biasing
//! noise-floor estimates, inflating gain caps, or triggering VAD false positives.
//!
//! All filters here are pure, allocation-free, and run in place.

const std = @import("std");

/// Standard ASR sample rate (16 kHz).
pub const default_sample_rate: f32 = 16000.0;
/// Cutoff frequency (Hz): removes DC, handling rumble, and 50/60 Hz hum while
/// preserving human speech fundamentals (>= 85 Hz) and formants.
pub const default_cutoff_hz: f32 = 80.0;

/// Second-order Direct Form II Transposed biquad filter.
pub const Biquad = struct {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
    z1: f32 = 0.0,
    z2: f32 = 0.0,

    /// Design a 2nd-order Butterworth high-pass filter (Q = 1/sqrt(2),
    /// maximally flat passband, 12 dB/octave stopband roll-off).
    pub fn initHighPass(sample_rate: f32, cutoff_hz: f32) Biquad {
        std.debug.assert(sample_rate > 0.0);
        std.debug.assert(cutoff_hz > 0.0 and cutoff_hz < sample_rate * 0.5);

        const omega: f64 = 2.0 * std.math.pi * @as(f64, cutoff_hz) / @as(f64, sample_rate);
        const cos_w = @cos(omega);
        const sin_w = @sin(omega);
        // Butterworth Q = 1 / sqrt(2) -> alpha = sin(omega) / (2 * Q) = sin(omega) * sqrt(2) / 2.
        const alpha = sin_w * (std.math.sqrt2 * 0.5);
        const a0 = 1.0 + alpha;
        const inv_a0 = 1.0 / a0;

        const b0_f64 = ((1.0 + cos_w) * 0.5) * inv_a0;
        const b1_f64 = -(1.0 + cos_w) * inv_a0;
        const b2_f64 = b0_f64;
        const a1_f64 = (-2.0 * cos_w) * inv_a0;
        const a2_f64 = (1.0 - alpha) * inv_a0;

        return .{
            .b0 = @floatCast(b0_f64),
            .b1 = @floatCast(b1_f64),
            .b2 = @floatCast(b2_f64),
            .a1 = @floatCast(a1_f64),
            .a2 = @floatCast(a2_f64),
        };
    }

    /// Initialize internal delay state to the steady-state response of a
    /// constant DC input `dc_level`, eliminating startup step transients on
    /// DC-biased buffers. Valid for high-pass filters where `b0 + b1 + b2 == 0`.
    pub fn primeDc(self: *Biquad, dc_level: f32) void {
        self.z1 = -self.b0 * dc_level;
        self.z2 = self.b2 * dc_level;
    }

    /// Reset delay state to zero.
    pub fn reset(self: *Biquad) void {
        self.z1 = 0.0;
        self.z2 = 0.0;
    }

    /// Process a mono f32 slice in place.
    pub fn processInPlace(self: *Biquad, samples: []f32) void {
        const b0 = self.b0;
        const b1 = self.b1;
        const b2 = self.b2;
        const a1 = self.a1;
        const a2 = self.a2;
        var z1 = self.z1;
        var z2 = self.z2;

        for (samples) |*s| {
            const x = s.*;
            const y = @mulAdd(f32, b0, x, z1);
            z1 = @mulAdd(f32, b1, x, @mulAdd(f32, -a1, y, z2));
            z2 = @mulAdd(f32, b2, x, -a2 * y);
            s.* = y;
        }

        self.z1 = z1;
        self.z2 = z2;
    }
};

/// Precomputed 2nd-order Butterworth 80 Hz high-pass coefficients at 16 kHz.
pub const hpf_80hz_16k: Biquad = Biquad.initHighPass(default_sample_rate, default_cutoff_hz);

/// Remove DC offset, handling bumps, and sub-80 Hz hum (50/60 Hz) from 16 kHz
/// mono f32 PCM in place. Allocation-free.
pub fn highPass80Hz(samples: []f32) void {
    if (samples.len == 0) return;
    var biquad = hpf_80hz_16k;
    biquad.primeDc(samples[0]);
    biquad.processInPlace(samples);
}

/// Remove DC offset and low-frequency rumble below 80 Hz in place for an
/// arbitrary sample rate (> 160 Hz). Allocation-free.
pub fn removeDcAndRumble(samples: []f32, sample_rate: f32) void {
    if (samples.len == 0) return;
    if (sample_rate == default_sample_rate) {
        highPass80Hz(samples);
        return;
    }
    var biquad = Biquad.initHighPass(sample_rate, default_cutoff_hz);
    biquad.primeDc(samples[0]);
    biquad.processInPlace(samples);
}

test "highPass80Hz strips constant DC with zero startup transient" {
    var dc = [_]f32{0.35} ** 1600;
    highPass80Hz(&dc);
    for (dc) |s| {
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), s, 1e-5);
    }
}

test "highPass80Hz attenuates 20 Hz rumble and 50/60 Hz hum while preserving speech" {
    const sr: f32 = 16000.0;
    const n: usize = 16000; // 1.0 s

    const measureGain = struct {
        fn run(freq_hz: f32) f32 {
            var buf: [n]f32 = undefined;
            for (&buf, 0..) |*s, i| {
                const t = @as(f32, @floatFromInt(i)) / sr;
                s.* = @sin(2.0 * std.math.pi * freq_hz * t);
            }
            highPass80Hz(&buf);
            // Measure steady-state RMS over the second half (0.5s..1.0s).
            var sum_sq: f64 = 0;
            for (buf[n / 2 ..]) |s| sum_sq += @as(f64, s) * @as(f64, s);
            const rms_out = @sqrt(sum_sq / @as(f64, @floatFromInt(n / 2)));
            const rms_in = 1.0 / std.math.sqrt2;
            return @floatCast(rms_out / rms_in);
        }
    }.run;

    // 20 Hz handling rumble: -24 dB (~0.062)
    try std.testing.expect(measureGain(20.0) < 0.08);
    // 50 Hz EU mains hum: -8.8 dB (~0.363)
    try std.testing.expect(measureGain(50.0) < 0.40);
    // 60 Hz US mains hum: -6.2 dB (~0.490)
    try std.testing.expect(measureGain(60.0) < 0.52);
    // 80 Hz cutoff: -3 dB (~0.707)
    try std.testing.expectApproxEqAbs(@as(f32, 0.707), measureGain(80.0), 0.02);
    // 150 Hz male fundamental: > 0.95
    try std.testing.expect(measureGain(150.0) > 0.95);
    // 1 kHz speech formant: > 0.995
    try std.testing.expect(measureGain(1000.0) > 0.995);
}

test "highPass80Hz handles empty and single-sample buffers" {
    var empty: [0]f32 = .{};
    highPass80Hz(&empty);

    var one = [_]f32{0.5};
    highPass80Hz(&one);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), one[0], 1e-5);
}

test "removeDcAndRumble supports 48 kHz sample rate" {
    const sr: f32 = 48000.0;
    var buf: [4800]f32 = undefined;
    for (&buf, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sr;
        s.* = 0.4 + 0.5 * @sin(2.0 * std.math.pi * 1000.0 * t);
    }
    removeDcAndRumble(&buf, sr);
    var mean: f64 = 0;
    for (buf[2400..]) |s| mean += s;
    mean /= 2400.0;
    try std.testing.expect(@abs(mean) < 0.01);
}
