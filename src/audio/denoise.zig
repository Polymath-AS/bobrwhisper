//! Lightweight, pure, zero-allocation in-place STFT spectral noise suppressor.
//!
//! Designed specifically for speech recognition (Whisper & Zipformer TinyASR):
//!   - 512-point radix-2 SIMD FFT (32 ms window at 16 kHz), 256-sample hop (50%
//!     overlap) with periodic `sqrt(Hann)` analysis & synthesis windows (exact
//!     COLA = 1.0 reconstruction).
//!   - Two-pass frame-energy-guided noise PSD estimation (averages per-bin power
//!     across the quietest ~20% frames), using < 14 KB of stack and zero heap.
//!   - Ephraim-Malah decision-directed a-priori SNR estimation with amplitude
//!     Wiener gain, 3-tap frequency-bin smoothing (prevents musical noise),
//!     gentle spectral floor (`gain_floor`), and optional wet/dry blend.
//!   - Automatic clean-audio bypass when `noise_floor < bypass_noise_floor` or
//!     acoustic SNR `p90 / floor >= bypass_snr_ratio`, guaranteeing zero
//!     degradation and zero FFT cost on clean speech.

const std = @import("std");
const vad = @import("vad.zig");

pub const fft_size: usize = 512;
pub const hop_size: usize = fft_size / 2;
pub const bin_count: usize = fft_size / 2 + 1; // 257 bins: DC .. Nyquist

pub const Options = struct {
    /// Bypass denoising when 15th-pct frame RMS is below this floor (already clean).
    bypass_noise_floor: f32 = 0.022,
    /// Bypass denoising when 90th-pct / 15th-pct amplitude ratio exceeds this
    /// threshold (high-SNR clean audio even if ambient floor is non-trivial).
    bypass_snr_ratio: f32 = 10.0,
    /// Noise PSD over-subtraction factor (`alpha >= 0.5`).
    over_subtraction: f32 = 1.15,
    /// Gentle minimum spectral gain (`g_min` in `(0, 1]`). Keeping `g_min >= 0.25`
    /// prevents musical noise artifacts and preserves whispered fricatives.
    gain_floor: f32 = 0.30,
    /// Decision-directed a-priori SNR smoothing factor (Ephraim-Malah, ~0.90-0.96).
    dd_alpha: f32 = 0.92,
    /// Maximum wet/dry mix ratio at low SNR (`1.0` = fully denoised, `0.0` = bypass).
    /// Automatically ramps down smoothly as acoustic SNR approaches `bypass_snr_ratio`
    /// so mildly noisy (+15 dB) speech stays natural while +5/0 dB gets full suppression.
    wet_mix: f32 = 0.85,
    /// Use amplitude-domain Wiener gain `sqrt(xi / (xi + 1))` instead of
    /// steeper power-domain `xi / (xi + 1)`.
    sqrt_wiener: bool = true,
};

pub const Result = struct {
    applied: bool,
    noise_floor_before: f32,
    snr_ratio_before: f32,
};

/// Periodic `sqrt(Hann)` window for exact 50% overlap-add COLA (`w^2(n) + w^2(n+N/2) = 1.0`).
const sqrt_hann_512: [fft_size]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var table: [fft_size]f32 = undefined;
    for (0..fft_size) |i| {
        const phase = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(fft_size));
        const hann = 0.5 - 0.5 * @cos(phase);
        table[i] = @floatCast(@sqrt(@max(0.0, hann)));
    }
    break :blk table;
};

const bit_rev_512: [fft_size]u16 = blk: {
    @setEvalBranchQuota(100_000);
    var table: [fft_size]u16 = undefined;
    for (0..fft_size) |i| {
        var x: u16 = @intCast(i);
        var r: u16 = 0;
        for (0..9) |_| {
            r = (r << 1) | (x & 1);
            x >>= 1;
        }
        table[i] = r;
    }
    break :blk table;
};

// Twiddle tables for radix-2 stages span=8..512 (half = 4 + 8 + 16 + 32 + 64 + 128 + 256 = 508).
const twiddle_len_512: usize = 508;
const Twiddles512 = struct {
    re: [twiddle_len_512]f32,
    im: [twiddle_len_512]f32,
};

const fft_twiddles_512: Twiddles512 = blk: {
    @setEvalBranchQuota(100_000);
    var re: [twiddle_len_512]f32 = undefined;
    var im: [twiddle_len_512]f32 = undefined;
    var base: usize = 0;
    var span: usize = 8;
    while (span <= fft_size) : (span <<= 1) {
        const half = span / 2;
        const step = -2.0 * std.math.pi / @as(f64, @floatFromInt(span));
        for (0..half) |offset| {
            const angle = step * @as(f64, @floatFromInt(offset));
            re[base + offset] = @floatCast(@cos(angle));
            im[base + offset] = @floatCast(@sin(angle));
        }
        base += half;
    }
    break :blk .{ .re = re, .im = im };
};

/// In-place 512-point complex forward FFT using bit-reversed input arrays
/// (`re` and `im` must already be in bit-reversed order). 4-wide SIMD butterflies.
fn fft512BitReversed(re: *[fft_size]f32, im: *[fft_size]f32) void {
    // Stage 0 (span = 2, half = 1): twiddle = (1, 0)
    {
        var k: usize = 0;
        while (k < fft_size) : (k += 2) {
            const ar = re[k];
            const ai = im[k];
            const br = re[k + 1];
            const bi = im[k + 1];
            re[k] = ar + br;
            im[k] = ai + bi;
            re[k + 1] = ar - br;
            im[k + 1] = ai - bi;
        }
    }

    // Stage 1 (span = 4, half = 2): twiddles = (1, 0) and (0, -1)
    {
        var k: usize = 0;
        while (k < fft_size) : (k += 4) {
            const a0r = re[k];
            const a0i = im[k];
            const a1r = re[k + 1];
            const a1i = im[k + 1];
            const b0r = re[k + 2];
            const b0i = im[k + 2];
            const b1r = re[k + 3];
            const b1i = im[k + 3];

            re[k] = a0r + b0r;
            im[k] = a0i + b0i;
            re[k + 2] = a0r - b0r;
            im[k + 2] = a0i - b0i;

            // (b1r + i*b1i) * (-i) = b1i - i*b1r
            re[k + 1] = a1r + b1i;
            im[k + 1] = a1i - b1r;
            re[k + 3] = a1r - b1i;
            im[k + 3] = a1i + b1r;
        }
    }

    // Stages 2..8 (span = 8..512, half = 4..256): 4-wide SIMD butterflies
    const V = @Vector(4, f32);
    var tw_base: usize = 0;
    var span: usize = 8;
    while (span <= fft_size) : (span <<= 1) {
        const half = span / 2;
        var start: usize = 0;
        while (start < fft_size) : (start += span) {
            var off: usize = 0;
            while (off < half) : (off += 4) {
                const er: V = re[start + off ..][0..4].*;
                const ei: V = im[start + off ..][0..4].*;
                const or_: V = re[start + off + half ..][0..4].*;
                const oi: V = im[start + off + half ..][0..4].*;
                const wr: V = fft_twiddles_512.re[tw_base + off ..][0..4].*;
                const wi: V = fft_twiddles_512.im[tw_base + off ..][0..4].*;

                const tr = or_ * wr - oi * wi;
                const ti = or_ * wi + oi * wr;

                re[start + off ..][0..4].* = er + tr;
                im[start + off ..][0..4].* = ei + ti;
                re[start + off + half ..][0..4].* = er - tr;
                im[start + off + half ..][0..4].* = ei - ti;
            }
        }
        tw_base += half;
    }
}

/// Forward real-input 512-point windowed FFT into `(out_re, out_im)`.
fn forwardWindowed512(frame: *const [fft_size]f32, out_re: *[fft_size]f32, out_im: *[fft_size]f32) void {
    @memset(out_im, 0.0);
    for (0..fft_size) |i| {
        const s = frame[i];
        out_re[bit_rev_512[i]] = (if (std.math.isFinite(s)) s else 0.0) * sqrt_hann_512[i];
    }
    fft512BitReversed(out_re, out_im);
}

/// Inverse 512-point FFT of Hermitian-symmetric spectrum `(spec_re, spec_im)`
/// into real time-domain `out_time` scaled by `sqrt_hann_512 / fft_size`.
fn inverseWindowed512(spec_re: *const [fft_size]f32, spec_im: *const [fft_size]f32, out_time: *[fft_size]f32) void {
    var re: [fft_size]f32 = undefined;
    var im: [fft_size]f32 = undefined;
    // IFFT(X) = conj(FFT(conj(X))) / N
    for (0..fft_size) |i| {
        const br = bit_rev_512[i];
        re[br] = spec_re[i];
        im[br] = -spec_im[i];
    }
    fft512BitReversed(&re, &im);
    const inv_n: f32 = 1.0 / @as(f32, @floatFromInt(fft_size));
    for (0..fft_size) |i| {
        out_time[i] = re[i] * inv_n * sqrt_hann_512[i];
    }
}

/// Load a 512-sample frame centered/offset at `sample_start` (which may be
/// negative via `isize` for clean leading/trailing overlap-add padding).
fn loadFrame(samples: []const f32, sample_start: isize, dst: *[fft_size]f32) void {
    const len_i: isize = @intCast(samples.len);
    for (0..fft_size) |i| {
        const idx = sample_start + @as(isize, @intCast(i));
        if (idx >= 0 and idx < len_i) {
            const s = samples[@intCast(idx)];
            dst[i] = if (std.math.isFinite(s)) s else 0.0;
        } else {
            dst[i] = 0.0;
        }
    }
}

/// Estimate per-bin noise PSD `noise_psd[0..bin_count]` by averaging the
/// power spectra of the quietest ~20% frames (up to 256 uniformly sampled
/// frames). Pure and stack-allocated (< 4 KB).
fn estimateNoisePsd(samples: []const f32, noise_psd: *[bin_count]f32) void {
    const total_frames = samples.len / hop_size;
    if (total_frames == 0) {
        @memset(noise_psd, 0.0);
        return;
    }

    const max_probe: usize = 256;
    const n_probe: usize = @min(total_frames, max_probe);
    var probe_energies: [max_probe]f32 = undefined;
    var sorted_energies: [max_probe]f32 = undefined;

    for (0..n_probe) |p| {
        const f_idx = if (total_frames <= max_probe) p else (p * total_frames) / n_probe;
        const start = f_idx * hop_size;
        const end = @min(samples.len, start + fft_size);
        var e: f32 = 0.0;
        for (samples[start..end]) |s| {
            if (std.math.isFinite(s)) e += s * s;
        }
        const mean_e = e / @as(f32, @floatFromInt(@max(1, end - start)));
        probe_energies[p] = mean_e;
        sorted_energies[p] = mean_e;
    }

    std.mem.sort(f32, sorted_energies[0..n_probe], {}, std.sort.asc(f32));
    // 20th-percentile energy cutoff with mild 1.35x slack so we average enough
    // noise-only frames for low PSD variance without absorbing speech bursts.
    const p20_idx = ((n_probe - 1) * 20) / 100;
    const cutoff = @max(sorted_energies[p20_idx] * 1.35, 1e-12);

    @memset(noise_psd, 0.0);
    var frame_buf: [fft_size]f32 = undefined;
    var re: [fft_size]f32 = undefined;
    var im: [fft_size]f32 = undefined;
    var used: usize = 0;

    for (0..n_probe) |p| {
        if (probe_energies[p] > cutoff) continue;
        const f_idx = if (total_frames <= max_probe) p else (p * total_frames) / n_probe;
        loadFrame(samples, @as(isize, @intCast(f_idx * hop_size)), &frame_buf);
        forwardWindowed512(&frame_buf, &re, &im);
        for (0..bin_count) |k| {
            noise_psd[k] += re[k] * re[k] + im[k] * im[k];
        }
        used += 1;
    }

    // Fallback: if no frame passed (e.g. all-zero), use the single quietest frame.
    if (used == 0) {
        var best_p: usize = 0;
        for (1..n_probe) |p| {
            if (probe_energies[p] < probe_energies[best_p]) best_p = p;
        }
        const f_idx = if (total_frames <= max_probe) best_p else (best_p * total_frames) / n_probe;
        loadFrame(samples, @as(isize, @intCast(f_idx * hop_size)), &frame_buf);
        forwardWindowed512(&frame_buf, &re, &im);
        for (0..bin_count) |k| {
            noise_psd[k] = re[k] * re[k] + im[k] * im[k];
        }
        used = 1;
    }

    const inv_used: f32 = 1.0 / @as(f32, @floatFromInt(used));
    for (noise_psd) |*v| v.* *= inv_used;
}

/// Apply gentle in-place STFT spectral noise suppression to `samples` (16 kHz mono f32).
/// Automatically bypasses clean audio (`noise_floor < bypass_noise_floor` or
/// `snr_ratio >= bypass_snr_ratio`) so clean speech is bit-for-bit untouched.
/// Pure, deterministic, and zero heap allocation.
pub fn suppressInPlace(samples: []f32, options: Options) Result {
    const stats = vad.computeFrameStats(samples);
    const snr_ratio = stats.snrRatio();

    if (samples.len < fft_size or
        options.wet_mix <= 0.0 or
        options.gain_floor >= 1.0 or
        stats.noise_floor_rms < options.bypass_noise_floor or
        snr_ratio >= options.bypass_snr_ratio)
    {
        return .{
            .applied = false,
            .noise_floor_before = stats.noise_floor_rms,
            .snr_ratio_before = snr_ratio,
        };
    }

    var noise_psd: [bin_count]f32 = undefined;
    estimateNoisePsd(samples, &noise_psd);

    const g_min = std.math.clamp(options.gain_floor, 0.05, 1.0);
    const alpha_over = @max(0.1, options.over_subtraction);
    const dd_alpha = std.math.clamp(options.dd_alpha, 0.0, 0.99);
    const max_wet = std.math.clamp(options.wet_mix, 0.0, 1.0);
    // SNR-adaptive wet/dry ramp: full `max_wet` at heavy noise (`snr_ratio <= 3.5`),
    // tapering smoothly toward gentle suppression as `snr_ratio -> bypass_snr_ratio`.
    const snr_scale: f32 = if (snr_ratio <= 3.5 or options.bypass_snr_ratio <= 3.5)
        1.0
    else
        std.math.clamp(
            (options.bypass_snr_ratio - snr_ratio) / (options.bypass_snr_ratio - 3.5),
            0.25,
            1.0,
        );
    const wet = max_wet * snr_scale;
    const dry = 1.0 - wet;

    var prev_gain: [bin_count]f32 = @splat(1.0);
    var prev_gamma: [bin_count]f32 = @splat(1.0);
    var gain_raw: [bin_count]f32 = undefined;
    var gain_smooth: [bin_count]f32 = undefined;

    var in_frame: [fft_size]f32 = undefined;
    var re: [fft_size]f32 = undefined;
    var im: [fft_size]f32 = undefined;
    var synth_frame: [fft_size]f32 = undefined;

    // Rolling overlap-add buffer + one-hop lookahead copy so we overwrite
    // `samples` strictly behind the read cursor (100% in-place, zero heap!).
    var ola_tail: [hop_size]f32 = @splat(0.0);
    var next_in_hop: [hop_size]f32 = undefined;
    var cur_in_hop: [hop_size]f32 = @splat(0.0);

    // Pre-read first hop [0..hop_size)
    for (0..hop_size) |i| {
        const s = samples[i];
        next_in_hop[i] = if (std.math.isFinite(s)) s else 0.0;
    }

    // Frame `f` covers sample range `[f*hop_size - hop_size .. f*hop_size + hop_size)`.
    // Starting at `-hop_size` and ending past `samples.len` ensures exact
    // unity COLA coverage on sample 0 AND sample `samples.len - 1`!
    const n_hops = (samples.len + hop_size - 1) / hop_size;
    const total_frames = n_hops + 1;

    for (0..total_frames) |f| {
        // Assemble 512-sample input frame from [cur_in_hop | next_in_hop]
        @memcpy(in_frame[0..hop_size], &cur_in_hop);
        @memcpy(in_frame[hop_size..fft_size], &next_in_hop);

        // Advance input read cursor by one hop before we overwrite finished output
        @memcpy(&cur_in_hop, &next_in_hop);
        const read_start = (f + 1) * hop_size;
        for (0..hop_size) |i| {
            const idx = read_start + i;
            if (idx < samples.len) {
                const s = samples[idx];
                next_in_hop[i] = if (std.math.isFinite(s)) s else 0.0;
            } else {
                next_in_hop[i] = 0.0;
            }
        }

        // Forward STFT
        forwardWindowed512(&in_frame, &re, &im);

        // Compute Ephraim-Malah decision-directed Wiener gains on bins 0..256
        for (0..bin_count) |k| {
            const mag2 = re[k] * re[k] + im[k] * im[k];
            const n_floor = @max(noise_psd[k] * alpha_over, 1e-12);
            const gamma = @min(mag2 / n_floor, 1000.0);
            const inst_xi = @max(gamma - 1.0, 0.0);
            const xi = dd_alpha * (prev_gain[k] * prev_gain[k] * prev_gamma[k]) + (1.0 - dd_alpha) * inst_xi;

            const wiener_pow = xi / (xi + 1.0);
            const raw_g = if (options.sqrt_wiener) @sqrt(wiener_pow) else wiener_pow;
            const g = std.math.clamp(raw_g, g_min, 1.0);
            gain_raw[k] = g;
            prev_gain[k] = g;
            prev_gamma[k] = gamma;
        }

        // 3-tap frequency-bin smoothing eliminates isolated musical-noise peaks
        gain_smooth[0] = gain_raw[0];
        gain_smooth[bin_count - 1] = gain_raw[bin_count - 1];
        for (1..bin_count - 1) |k| {
            gain_smooth[k] = 0.25 * gain_raw[k - 1] + 0.50 * gain_raw[k] + 0.25 * gain_raw[k + 1];
        }

        // Apply blended spectral gain preserving exact phase & Hermitian symmetry
        const g_dc = dry + wet * gain_smooth[0];
        re[0] *= g_dc;
        im[0] *= g_dc;
        const g_nyq = dry + wet * gain_smooth[bin_count - 1];
        re[fft_size / 2] *= g_nyq;
        im[fft_size / 2] *= g_nyq;

        for (1..fft_size / 2) |k| {
            const g = dry + wet * gain_smooth[k];
            re[k] *= g;
            im[k] *= g;
            re[fft_size - k] *= g;
            im[fft_size - k] *= g;
        }

        // Inverse STFT
        inverseWindowed512(&re, &im, &synth_frame);

        // Overlap-add: frame `f >= 1` finalizes output hop `(f - 1) * hop_size`
        if (f > 0) {
            const out_start = (f - 1) * hop_size;
            const out_count = @min(hop_size, samples.len -| out_start);
            for (0..out_count) |i| {
                samples[out_start + i] = std.math.clamp(ola_tail[i] + synth_frame[i], -1.0, 1.0);
            }
        }
        @memcpy(&ola_tail, synth_frame[hop_size..fft_size]);
    }

    return .{
        .applied = true,
        .noise_floor_before = stats.noise_floor_rms,
        .snr_ratio_before = snr_ratio,
    };
}

// =============================================================================
// Unit tests
// =============================================================================

test "STFT forward+inverse with unity gain achieves exact COLA reconstruction" {
    const n: usize = 4096;
    var orig: [n]f32 = undefined;
    var buf: [n]f32 = undefined;
    for (0..n) |i| {
        const t = @as(f32, @floatFromInt(i)) / 16000.0;
        const v = 0.35 * @sin(2.0 * std.math.pi * 440.0 * t) + 0.15 * @cos(2.0 * std.math.pi * 1320.0 * t);
        orig[i] = v;
        buf[i] = v;
    }

    // Force STFT path by testing gain_floor = 0.999999 (practically unity)
    const res = suppressInPlace(&buf, .{
        .bypass_noise_floor = 0.0,
        .bypass_snr_ratio = 1e9,
        .gain_floor = 0.99999,
        .wet_mix = 1.0,
    });
    try std.testing.expect(res.applied);

    // Check interior + boundary accuracy (exact COLA everywhere)
    var max_err: f32 = 0.0;
    for (orig, buf) |o, b| {
        max_err = @max(max_err, @abs(o - b));
    }
    try std.testing.expect(max_err < 1e-4);
}

test "suppressInPlace bypasses clean audio bit-for-bit" {
    var samples = [_]f32{0.0} ** 8000;
    for (2000..6000) |i| {
        const t = @as(f32, @floatFromInt(i)) / 16000.0;
        samples[i] = 0.3 * @sin(2.0 * std.math.pi * 300.0 * t);
    }
    const copy = samples;
    const res = suppressInPlace(&samples, .{});
    try std.testing.expect(!res.applied);
    try std.testing.expectEqualSlices(f32, &copy, &samples);
}

test "suppressInPlace attenuates broadband noise while preserving speech tone" {
    const n: usize = 32000; // 2.0 s
    var prng = std.Random.DefaultPrng.init(0x12345678);
    const rand = prng.random();

    var buf = try std.testing.allocator.alloc(f32, n);
    defer std.testing.allocator.free(buf);

    for (buf, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / 16000.0;
        const noise_val = (rand.float(f32) * 2.0 - 1.0) * 0.10;
        const speech_val: f32 = if (i >= 12000 and i < 20000)
            0.22 * @sin(2.0 * std.math.pi * 500.0 * t)
        else
            0.0;
        s.* = noise_val + speech_val;
    }

    const nf_before = vad.computeNoiseFloor(buf);
    const res = suppressInPlace(buf, .{});
    try std.testing.expect(res.applied);

    const nf_after = vad.computeNoiseFloor(buf);
    // Broadband noise floor must drop meaningfully while speech region retains energy.
    try std.testing.expect(nf_after < nf_before * 0.65);

    var speech_sq: f64 = 0.0;
    for (buf[13000..19000]) |s| {
        try std.testing.expect(std.math.isFinite(s));
        speech_sq += @as(f64, s) * @as(f64, s);
    }
    const speech_rms = @sqrt(speech_sq / 6000.0);
    try std.testing.expect(speech_rms > 0.10);
}

test "suppressInPlace handles short buffers and NaN safely" {
    var empty: [0]f32 = .{};
    try std.testing.expect(!suppressInPlace(&empty, .{}).applied);

    var short = [_]f32{0.1} ** 300;
    try std.testing.expect(!suppressInPlace(&short, .{}).applied);

    var with_nan = [_]f32{0.08} ** 1024;
    with_nan[100] = std.math.nan(f32);
    with_nan[700] = std.math.inf(f32);
    _ = suppressInPlace(&with_nan, .{ .bypass_noise_floor = 0.0, .bypass_snr_ratio = 1e9 });
    for (with_nan) |s| {
        try std.testing.expect(std.math.isFinite(s));
        try std.testing.expect(@abs(s) <= 1.0);
    }
}
