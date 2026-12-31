//! Hand-vectorized primitives for the audio hot paths.
//!
//! Every function here is the same five steps, from
//! https://mitchellh.com/writing/everyone-should-know-simd:
//!
//!   1. Broadcast the loop constants across lanes with `@splat`.
//!   2. Step the loop by a whole vector instead of one element.
//!   3. Do the arithmetic on every lane in one instruction.
//!   4. Reduce the lanes back down to a scalar with `@reduce`.
//!   5. Run the original scalar loop over the tail.
//!
//! Step 5 doubles as the entire implementation on a target with no vector
//! register for the element type, where `lanes` is null and the vector body is
//! never compiled at all.
//!
//! These loops run over whole recordings — 16 kHz × minutes is millions of
//! samples — which is the size where a 4× (NEON) to 16× (AVX-512) lane count
//! pays for the extra lines. LLVM already auto-vectorizes some of this some of
//! the time; writing it out is what keeps it from silently regressing when the
//! optimizer changes its mind.
//!
//! Summing in lanes accumulates in a different order than the scalar loop, so
//! a reduced sum can differ from the scalar one in the last ulp. Both are
//! approximations of the same real number (the lane-wise one is usually the
//! closer of the two, being effectively partial pairwise summation), and every
//! caller compares the result against a tuned threshold, so this is not a
//! behavior change any of them can observe.

const std = @import("std");

/// Lanes to use for `T`, or null when the target has no vector register worth
/// using for it. Callers need the scalar tail either way, so null simply means
/// the tail does all the work.
fn lanes(comptime T: type) ?comptime_int {
    return std.simd.suggestVectorLength(T);
}

/// Σ s² over `samples`. Callers divide by the length and take the square root
/// to get RMS; keeping the division out of here lets `trimSilenceBounds`
/// compare raw energies across equal-sized windows without the sqrt.
pub fn sumOfSquares(samples: []const f32) f32 {
    var total: f32 = 0;
    var i: usize = 0;

    if (comptime lanes(f32)) |n| {
        const V = @Vector(n, f32);
        var acc: V = @splat(0);
        while (i + n <= samples.len) : (i += n) {
            const v: V = samples[i..][0..n].*;
            acc += v * v;
        }
        total = @reduce(.Add, acc);
    }

    for (samples[i..]) |s| total += s * s;
    return total;
}

/// `sumOfSquares` accumulated in f64. The offline tuning paths sum whole files
/// at once and report the RMS to four decimals, which is where an f32
/// accumulator starts losing digits to its own rounding.
pub fn sumOfSquaresWide(samples: []const f32) f64 {
    var total: f64 = 0;
    var i: usize = 0;

    if (comptime lanes(f64)) |n| {
        const V = @Vector(n, f64);
        var acc: V = @splat(0);
        while (i + n <= samples.len) : (i += n) {
            const narrow: @Vector(n, f32) = samples[i..][0..n].*;
            const v: V = @floatCast(narrow);
            acc += v * v;
        }
        total = @reduce(.Add, acc);
    }

    for (samples[i..]) |s| total += @as(f64, s) * @as(f64, s);
    return total;
}

pub const Energy = struct {
    sum_of_squares: f32,
    /// True only if every sample is bit-exact zero.
    all_zero: bool,
};

/// `sumOfSquares` with a bit-exact zero check fused into the same pass, for the
/// audio callback: it needs the RMS for the level meter and the zero check to
/// spot a stuck microphone, and the buffer is only walked once. The check is
/// not folded into `sumOfSquares` because voice-activity detection runs that
/// one over every window of every recording and should not pay for a compare
/// and an or per lane that it would throw away.
pub fn energy(samples: []const f32) Energy {
    var total: f32 = 0;
    var nonzero = false;
    var i: usize = 0;

    if (comptime lanes(f32)) |n| {
        const V = @Vector(n, f32);
        const zero: V = @splat(0);
        var acc: V = @splat(0);
        var nonzero_lanes: @Vector(n, bool) = @splat(false);
        while (i + n <= samples.len) : (i += n) {
            const v: V = samples[i..][0..n].*;
            acc += v * v;
            nonzero_lanes = @select(bool, v != zero, @as(@Vector(n, bool), @splat(true)), nonzero_lanes);
        }
        total = @reduce(.Add, acc);
        nonzero = @reduce(.Or, nonzero_lanes);
    }

    for (samples[i..]) |s| {
        total += s * s;
        if (s != 0) nonzero = true;
    }

    return .{ .sum_of_squares = total, .all_zero = !nonzero };
}

/// Largest absolute amplitude in `samples`, or 0 for an empty slice.
pub fn maxAbs(samples: []const f32) f32 {
    var peak: f32 = 0;
    var i: usize = 0;

    if (comptime lanes(f32)) |n| {
        const V = @Vector(n, f32);
        var acc: V = @splat(0);
        while (i + n <= samples.len) : (i += n) {
            const v: V = samples[i..][0..n].*;
            acc = @max(acc, @abs(v));
        }
        peak = @reduce(.Max, acc);
    }

    for (samples[i..]) |s| peak = @max(peak, @abs(s));
    return peak;
}

/// Multiply every sample by `gain`, in place.
pub fn scale(samples: []f32, gain: f32) void {
    var i: usize = 0;

    if (comptime lanes(f32)) |n| {
        const V = @Vector(n, f32);
        const g: V = @splat(gain);
        while (i + n <= samples.len) : (i += n) {
            const v: V = samples[i..][0..n].*;
            samples[i..][0..n].* = v * g;
        }
    }

    for (samples[i..]) |*s| s.* *= gain;
}

/// Multiply every sample by `gain` and clamp the result into [-1, 1], in place.
pub fn scaleClamped(samples: []f32, gain: f32) void {
    var i: usize = 0;

    if (comptime lanes(f32)) |n| {
        const V = @Vector(n, f32);
        const g: V = @splat(gain);
        const min: V = @splat(-1.0);
        const max: V = @splat(1.0);
        while (i + n <= samples.len) : (i += n) {
            const v: V = samples[i..][0..n].*;
            samples[i..][0..n].* = @min(max, @max(min, v * g));
        }
    }

    for (samples[i..]) |*s| s.* = std.math.clamp(s.* * gain, -1.0, 1.0);
}

fn softLimitScalar(x: f32, knee: f32, ceiling: f32, headroom: f32, inv_headroom: f32) f32 {
    if (std.math.isNan(x)) return 0.0;
    const ax = @abs(x);
    if (ax <= knee) return x;
    const limited = knee + headroom * std.math.tanh((ax - knee) * inv_headroom);
    return std.math.clamp(if (x < 0.0) -limited else limited, -ceiling, ceiling);
}

/// Multiply every sample by `gain` in place with a smooth tanh soft-knee
/// limiter above `knee` into `[-ceiling, ceiling]`. Samples whose scaled
/// magnitude stays within `knee` pass through 100% linearly (zero distortion).
/// Non-finite inputs are sanitized deterministically across SIMD and scalar
/// lanes (`NaN` -> `0.0`, `±Inf` -> `±ceiling`).
pub fn scaleSoftLimit(samples: []f32, gain: f32, knee: f32, ceiling: f32) void {
    std.debug.assert(knee > 0.0 and knee < ceiling and ceiling <= 1.0);
    const headroom = ceiling - knee;
    const inv_headroom = 1.0 / headroom;

    var i: usize = 0;
    if (comptime lanes(f32)) |n| {
        const V = @Vector(n, f32);
        const g: V = @splat(gain);
        const knee_v: V = @splat(knee);
        while (i + n <= samples.len) : (i += n) {
            const scaled = @as(V, samples[i..][0..n].*) * g;
            // Fast path: when every lane is finite and within the knee
            // (`<=` is false for NaN, so any NaN lane enters the slow path),
            // store linearly with zero transcendentals.
            if (@reduce(.And, @abs(scaled) <= knee_v)) {
                samples[i..][0..n].* = scaled;
            } else {
                const arr: [n]f32 = scaled;
                for (0..n) |lane| {
                    samples[i + lane] = softLimitScalar(arr[lane], knee, ceiling, headroom, inv_headroom);
                }
            }
        }
    }

    for (samples[i..]) |*s| {
        s.* = softLimitScalar(s.* * gain, knee, ceiling, headroom, inv_headroom);
    }
}

/// Decode little-endian 16-bit PCM frames into normalized floats, keeping the
/// first channel of each frame. `frame_bytes` is `2 * channels`, so anything
/// but mono is an interleaved read that no vector load can express without a
/// gather; those fall through to the scalar loop, which is also what runs on a
/// big-endian target. `out` must hold `raw.len / frame_bytes` samples.
pub fn dequantizeFromI16(raw: []const u8, frame_bytes: usize, out: []f32) void {
    std.debug.assert(frame_bytes >= 2);
    const count = raw.len / frame_bytes;
    std.debug.assert(out.len >= count);

    var i: usize = 0;

    if (comptime lanes(i16)) |n| {
        if (frame_bytes == 2 and @import("builtin").cpu.arch.endian() == .little) {
            const inv_full_scale: @Vector(n, f32) = @splat(1.0 / 32768.0);
            while (i + n <= count) : (i += n) {
                // Copied out as an array first: `raw` is byte-aligned, and the
                // copy is what lets the backend pick an unaligned load.
                const bytes: [n * 2]u8 = raw[i * 2 ..][0 .. n * 2].*;
                const quantized: @Vector(n, i16) = @bitCast(bytes);
                const v: @Vector(n, f32) = @floatFromInt(quantized);
                out[i..][0..n].* = v * inv_full_scale;
            }
        }
    }

    while (i < count) : (i += 1) {
        const quantized = std.mem.readInt(i16, raw[i * frame_bytes ..][0..2], .little);
        out[i] = @as(f32, @floatFromInt(quantized)) / 32768.0;
    }
}

/// Convert normalized float samples to 16-bit PCM, clamping out-of-range
/// values instead of wrapping them. `out` must be at least as long as
/// `samples`; only `out[0..samples.len]` is written.
pub fn quantizeToI16(samples: []const f32, out: []i16) void {
    std.debug.assert(out.len >= samples.len);
    var i: usize = 0;

    if (comptime lanes(f32)) |n| {
        const V = @Vector(n, f32);
        const min: V = @splat(-1.0);
        const max: V = @splat(1.0);
        const full_scale: V = @splat(32767.0);
        while (i + n <= samples.len) : (i += n) {
            const v: V = samples[i..][0..n].*;
            const clamped = @min(max, @max(min, v));
            const quantized: @Vector(n, i16) = @intFromFloat(clamped * full_scale);
            out[i..][0..n].* = quantized;
        }
    }

    for (samples[i..], out[i..samples.len]) |s, *o| {
        o.* = @intFromFloat(std.math.clamp(s, -1.0, 1.0) * 32767.0);
    }
}

fn stereoShuffleMask(comptime n: comptime_int, comptime channel: comptime_int) @Vector(n, i32) {
    var mask: [n]i32 = undefined;
    for (0..n) |lane| {
        const source = lane * 2 + channel;
        mask[lane] = if (source < n)
            @intCast(source)
        else
            ~@as(i32, @intCast(source - n));
    }
    return @bitCast(mask);
}

/// Average interleaved stereo frames into `out`. Two vector loads cover `n`
/// frames; `@shuffle` then deinterleaves their left and right lanes before the
/// lane-wise mean produces a full vector of mono samples. This is preferable
/// to a gather: stereo is both the overwhelmingly common multichannel capture
/// format and the one whose fixed stride maps cleanly onto a shuffle.
pub fn downmixStereo(interleaved: []const f32, out: []f32) void {
    std.debug.assert(interleaved.len % 2 == 0);
    const frames = interleaved.len / 2;
    std.debug.assert(out.len >= frames);

    var frame: usize = 0;
    if (comptime lanes(f32)) |n| {
        const V = @Vector(n, f32);
        const left_mask = comptime stereoShuffleMask(n, 0);
        const right_mask = comptime stereoShuffleMask(n, 1);
        const half: V = @splat(0.5);

        while (frame + n <= frames) : (frame += n) {
            const offset = frame * 2;
            const low: V = interleaved[offset..][0..n].*;
            const high: V = interleaved[offset + n ..][0..n].*;
            const left = @shuffle(f32, low, high, left_mask);
            const right = @shuffle(f32, low, high, right_mask);
            // Halve first so two same-sign finite f32 values cannot overflow
            // before their mean is taken.
            out[frame..][0..n].* = left * half + right * half;
        }
    }

    for (frame..frames) |i| {
        out[i] = interleaved[i * 2] * 0.5 + interleaved[i * 2 + 1] * 0.5;
    }
}

/// Forward silence scan using non-overlapping half-window energies (`window_size / 2`).
/// Adjacent half-windows are summed to form each overlapping `window_size` window at
/// stride `window_size / 2`, halving memory traffic and FMAs compared to resumming
/// every sample twice. `energy_threshold` is `mean_square_threshold * window_size`.
pub fn findSpeechStart(samples: []const f32, window_size: usize, energy_threshold: f32) usize {
    std.debug.assert(window_size >= 2 and window_size % 2 == 0);
    if (samples.len <= window_size) return 0;

    const half = window_size / 2;
    var prev_half = sumOfSquares(samples[0..half]);
    var start_idx: usize = 0;
    while (start_idx + window_size < samples.len) {
        const next_half = sumOfSquares(samples[start_idx + half .. start_idx + window_size]);
        if (prev_half + next_half > energy_threshold) break;
        prev_half = next_half;
        start_idx += half;
    }
    return start_idx;
}

/// Optional-returning variant of `findSpeechStart`: returns `null` when no
/// window in `samples` exceeds `energy_threshold`, rather than pointing near
/// the end of the buffer. Callers can distinguish "no speech found" from
/// "speech starts near the tail".
pub fn findSpeechStartOpt(samples: []const f32, window_size: usize, energy_threshold: f32) ?usize {
    std.debug.assert(window_size >= 2 and window_size % 2 == 0);
    if (samples.len < window_size) return null;

    const half = window_size / 2;
    var prev_half = sumOfSquares(samples[0..half]);
    var start_idx: usize = 0;
    while (start_idx + window_size <= samples.len) {
        const next_half = sumOfSquares(samples[start_idx + half .. start_idx + window_size]);
        if (prev_half + next_half > energy_threshold) return start_idx;
        prev_half = next_half;
        start_idx += half;
    }
    // Check final unaligned tail window if `samples.len` was not a multiple of `half`.
    if (samples.len > window_size) {
        const tail_start = samples.len - window_size;
        if (sumOfSquares(samples[tail_start..samples.len]) > energy_threshold) {
            return tail_start;
        }
    }
    return null;
}

/// Backward silence scan paired with `findSpeechStart`, reusing non-overlapping
/// half-window energies from the tail so each sample is squared once.
pub fn findSpeechEnd(samples: []const f32, start_idx: usize, window_size: usize, energy_threshold: f32) usize {
    std.debug.assert(window_size >= 2 and window_size % 2 == 0);
    var end_idx: usize = samples.len;
    if (end_idx <= start_idx + window_size) return end_idx;

    const half = window_size / 2;
    var right_half = sumOfSquares(samples[end_idx - half .. end_idx]);
    while (end_idx > start_idx + window_size) {
        const left_half = sumOfSquares(samples[end_idx - window_size .. end_idx - half]);
        if (left_half + right_half > energy_threshold) break;
        right_half = left_half;
        end_idx -= half;
    }
    return end_idx;
}

/// SIMD 3:1 anti-aliased decimator (e.g. 48 kHz -> 16 kHz).
/// Averages each consecutive triple `(src[3i] + src[3i+1] + src[3i+2]) / 3`,
/// acting as a 3-tap box anti-aliasing filter (zero gain at 16 kHz fold-back)
/// while processing 4 output frames (12 input samples) per vector step.
pub fn decimate3x(src: []const f32, dst: []f32) void {
    std.debug.assert(src.len >= dst.len * 3);
    const inv3: f32 = 1.0 / 3.0;
    var i: usize = 0;

    if (comptime lanes(f32)) |_| {
        const V = @Vector(4, f32);
        const inv3_v: V = @splat(inv3);
        const m0_ab = [4]i32{ 0, 3, ~@as(i32, 2), 0 };
        const m0_c = [4]i32{ 0, 1, 2, ~@as(i32, 1) };
        const m1_ab = [4]i32{ 1, ~@as(i32, 0), ~@as(i32, 3), 0 };
        const m1_c = [4]i32{ 0, 1, 2, ~@as(i32, 2) };
        const m2_ab = [4]i32{ 2, ~@as(i32, 1), 0, 0 };
        const m2_c = [4]i32{ 0, 1, ~@as(i32, 0), ~@as(i32, 3) };

        while (i + 4 <= dst.len) : (i += 4) {
            const base = i * 3;
            const a: V = src[base..][0..4].*;
            const b: V = src[base + 4 ..][0..4].*;
            const c: V = src[base + 8 ..][0..4].*;

            const s0 = @shuffle(f32, @shuffle(f32, a, b, m0_ab), c, m0_c);
            const s1 = @shuffle(f32, @shuffle(f32, a, b, m1_ab), c, m1_c);
            const s2 = @shuffle(f32, @shuffle(f32, a, b, m2_ab), c, m2_c);

            dst[i..][0..4].* = (s0 + s1 + s2) * inv3_v;
        }
    }

    while (i < dst.len) : (i += 1) {
        const base = i * 3;
        dst[i] = (src[base] + src[base + 1] + src[base + 2]) * inv3;
    }
}

/// Fast branch-free linear resampler using 32.32 fixed-point phase stepping and
/// 4-wide SIMD FMA interpolation (`a + (b - a) * frac`). Periodically re-anchors
/// the phase accumulator to `i * ratio` so long recordings stay within < 1e-6 of
/// the reference `f64` loop.
pub fn resampleLinear(src: []const f32, dst: []f32, ratio: f64) void {
    std.debug.assert(ratio > 0.0);
    if (dst.len == 0) return;
    if (src.len == 0) {
        @memset(dst, 0);
        return;
    }

    // Last output index where both `floor(i * ratio) + 1 < src.len` and the
    // fixed-point chunk accumulator (rounding up by <= 0.5 ULP/step over up to
    // `chunk_size` steps) stays strictly below `src.len - 1`.
    const scale_f64: f64 = 4294967296.0; // 2^32
    const inv_scale: f32 = 1.0 / 4294967296.0;
    const chunk_size: usize = 4096;
    const last_valid_src = @as(f64, @floatFromInt(src.len - 1));
    const can_fixed = src.len >= 2 and last_valid_src < 4294967295.0 and ratio < 4294967295.0;
    const drift_margin: f64 = if (can_fixed) @as(f64, chunk_size + 64) / scale_f64 else 0.0;

    var safe_end: usize = if (src.len >= 2) blk: {
        const bound = @floor(last_valid_src / ratio) + 1.0;
        if (bound >= @as(f64, @floatFromInt(dst.len))) break :blk dst.len;
        break :blk @intFromFloat(@max(bound, 0.0));
    } else 0;

    while (safe_end > 0) {
        const idx_f = @as(f64, @floatFromInt(safe_end - 1)) * ratio;
        if (idx_f + drift_margin < last_valid_src and
            @as(usize, @intFromFloat(idx_f)) + 1 < src.len)
        {
            break;
        }
        safe_end -= 1;
    }

    if (can_fixed) {
        const step: u64 = @intFromFloat(@round(ratio * scale_f64));
        var i: usize = 0;

        while (i < safe_end) {
            const block_end = @min(safe_end, i + chunk_size);
            // Split integer and fractional parts before scaling by 2^32 so
            // large `i * ratio` values do not lose fractional precision.
            const exact_pos = @as(f64, @floatFromInt(i)) * ratio;
            const int_part: u64 = @intFromFloat(exact_pos);
            const frac_part: u64 = @intFromFloat((exact_pos - @as(f64, @floatFromInt(int_part))) * scale_f64);
            var pos: u64 = (int_part << 32) | @min(frac_part, 0xFFFF_FFFF);

            if (comptime lanes(f32)) |_| {
                const V = @Vector(4, f32);
                const inv_v: V = @splat(inv_scale);
                while (i + 4 <= block_end) : (i += 4) {
                    const p0 = pos;
                    const p1 = p0 +% step;
                    const p2 = p1 +% step;
                    const p3 = p2 +% step;
                    pos = p3 +% step;

                    const idx0: usize = @intCast(p0 >> 32);
                    const idx1: usize = @intCast(p1 >> 32);
                    const idx2: usize = @intCast(p2 >> 32);
                    const idx3: usize = @intCast(p3 >> 32);

                    const a = V{ src[idx0], src[idx1], src[idx2], src[idx3] };
                    const b = V{ src[idx0 + 1], src[idx1 + 1], src[idx2 + 1], src[idx3 + 1] };
                    const frac_u = @Vector(4, u32){
                        @truncate(p0),
                        @truncate(p1),
                        @truncate(p2),
                        @truncate(p3),
                    };
                    const frac: V = @as(V, @floatFromInt(frac_u)) * inv_v;
                    dst[i..][0..4].* = @mulAdd(V, b - a, frac, a);
                }
            }

            while (i < block_end) : (i += 1) {
                const idx: usize = @intCast(pos >> 32);
                const frac = @as(f32, @floatFromInt(@as(u32, @truncate(pos)))) * inv_scale;
                const a = src[idx];
                dst[i] = @mulAdd(f32, src[idx + 1] - a, frac, a);
                pos +%= step;
            }
        }
    } else {
        for (0..safe_end) |i| {
            const src_idx = @as(f64, @floatFromInt(i)) * ratio;
            const idx: usize = @intFromFloat(src_idx);
            const frac: f32 = @floatCast(src_idx - @as(f64, @floatFromInt(idx)));
            const a = src[idx];
            dst[i] = @mulAdd(f32, src[idx + 1] - a, frac, a);
        }
    }

    for (safe_end..dst.len) |i| {
        const src_idx = @as(f64, @floatFromInt(i)) * ratio;
        if (src_idx < last_valid_src) {
            const idx: usize = @intFromFloat(src_idx);
            if (idx + 1 < src.len) {
                const frac: f32 = @floatCast(src_idx - @as(f64, @floatFromInt(idx)));
                const a = src[idx];
                dst[i] = @mulAdd(f32, src[idx + 1] - a, frac, a);
                continue;
            }
        }
        dst[i] = src[src.len - 1];
    }
}

pub const spectrum_fft_size: usize = 1024;
pub const spectrum_bin_count: usize = spectrum_fft_size / 2;

const hann_window_1024: [spectrum_fft_size]f32 = blk: {
    @setEvalBranchQuota(200_000);
    var table: [spectrum_fft_size]f32 = undefined;
    for (0..spectrum_fft_size) |i| {
        const phase = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) /
            @as(f64, @floatFromInt(spectrum_fft_size - 1));
        table[i] = @floatCast(0.5 - 0.5 * @cos(phase));
    }
    break :blk table;
};

const bit_rev_1024: [spectrum_fft_size]u16 = blk: {
    @setEvalBranchQuota(200_000);
    var table: [spectrum_fft_size]u16 = undefined;
    for (0..spectrum_fft_size) |i| {
        var x: u16 = @intCast(i);
        var r: u16 = 0;
        for (0..10) |_| {
            r = (r << 1) | (x & 1);
            x >>= 1;
        }
        table[i] = r;
    }
    break :blk table;
};

// Contiguous twiddle tables for radix-2 stages span=8..1024 (half = 4, 8, ..., 512).
// Total entries: 4 + 8 + 16 + 32 + 64 + 128 + 256 + 512 = 1020.
const twiddle_table_len: usize = 1020;

const TwiddleTables = struct {
    re: [twiddle_table_len]f32,
    im: [twiddle_table_len]f32,
};

const fft_twiddles_1024: TwiddleTables = blk: {
    @setEvalBranchQuota(200_000);
    var re: [twiddle_table_len]f32 = undefined;
    var im: [twiddle_table_len]f32 = undefined;
    var base: usize = 0;
    var span: usize = 8;
    while (span <= spectrum_fft_size) : (span <<= 1) {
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

/// 1024-point Hann-windowed FFT -> 512 dB-mapped spectrogram bins (`0..255`).
/// Uses comptime Hann/bit-reversal/twiddle LUTs (zero runtime `@cos`/`@sin`),
/// multiply-free stages 0–1, 4-wide SIMD SoA radix-2 butterflies for stages 2–9,
/// and sqrt-free `10 * log10(power)` dB scaling.
pub fn analyzeSpectrum1024(
    samples: *const [spectrum_fft_size]f32,
    floor_db: f32,
    ceiling_db: f32,
) [spectrum_bin_count]u8 {
    var re: [spectrum_fft_size]f32 = undefined;
    var im: [spectrum_fft_size]f32 = @splat(0.0);

    // Apply comptime Hann window and bit-reverse scatter into SoA arrays.
    for (0..spectrum_fft_size) |i| {
        re[bit_rev_1024[i]] = samples[i] * hann_window_1024[i];
    }

    // Stage 0 (span = 2, half = 1): real-only inputs, twiddle = (1, 0).
    {
        var k: usize = 0;
        while (k < spectrum_fft_size) : (k += 2) {
            const a = re[k];
            const b = re[k + 1];
            re[k] = a + b;
            re[k + 1] = a - b;
        }
    }

    // Stage 1 (span = 4, half = 2): real-only inputs, twiddles = (1, 0) and (0, -1).
    {
        var k: usize = 0;
        while (k < spectrum_fft_size) : (k += 4) {
            const a0 = re[k];
            const a1 = re[k + 1];
            const b0 = re[k + 2];
            const b1 = re[k + 3];
            re[k] = a0 + b0;
            re[k + 2] = a0 - b0;
            re[k + 1] = a1;
            im[k + 1] = -b1;
            re[k + 3] = a1;
            im[k + 3] = b1;
        }
    }

    // Stages 2..9 (span = 8..1024, half = 4..512): 4-wide SIMD butterflies.
    {
        const V = @Vector(4, f32);
        var tw_base: usize = 0;
        var span: usize = 8;
        while (span <= spectrum_fft_size) : (span <<= 1) {
            const half = span / 2;
            var start: usize = 0;
            while (start < spectrum_fft_size) : (start += span) {
                var off: usize = 0;
                while (off < half) : (off += 4) {
                    const er: V = re[start + off ..][0..4].*;
                    const ei: V = im[start + off ..][0..4].*;
                    const or_: V = re[start + off + half ..][0..4].*;
                    const oi: V = im[start + off + half ..][0..4].*;
                    const wr: V = fft_twiddles_1024.re[tw_base + off ..][0..4].*;
                    const wi: V = fft_twiddles_1024.im[tw_base + off ..][0..4].*;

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

    var result: [spectrum_bin_count]u8 = undefined;
    const amplitude_scale: f32 = 4.0 / @as(f32, @floatFromInt(spectrum_fft_size));
    const power_scale: f32 = amplitude_scale * amplitude_scale;
    const min_power: f32 = 1.0e-20;
    const inv_range: f32 = 1.0 / (ceiling_db - floor_db);

    const V = @Vector(4, f32);
    const pscale_v: V = @splat(power_scale);
    const minp_v: V = @splat(min_power);
    const ten_v: V = @splat(10.0);
    const floor_v: V = @splat(floor_db);
    const inv_range_v: V = @splat(inv_range);
    const zero_v: V = @splat(0.0);
    const one_v: V = @splat(1.0);
    const byte_max_v: V = @splat(255.0);

    var bin: usize = 0;
    while (bin < spectrum_bin_count) : (bin += 4) {
        const vr: V = re[bin..][0..4].*;
        const vi: V = im[bin..][0..4].*;
        const power = @max((vr * vr + vi * vi) * pscale_v, minp_v);
        const db = ten_v * @log10(power);
        const normalized = @min(one_v, @max(zero_v, (db - floor_v) * inv_range_v));
        const scaled = @round(normalized * byte_max_v);
        const bytes: @Vector(4, u8) = @intFromFloat(scaled);
        result[bin..][0..4].* = bytes;
    }

    return result;
}

// Every test below runs lengths 0..64 so that the vector body and the scalar
// tail are both exercised on any lane count a target might pick, including the
// lengths where one of the two does nothing at all.
const max_test_len = 64;

fn testSamples(buf: []f32) []f32 {
    var seed: u32 = 0x9e3779b9;
    for (buf) |*s| {
        seed = seed *% 1664525 +% 1013904223;
        // Spread over [-1.25, 1.25) so the quantizer's clamp is reached too.
        s.* = (@as(f32, @floatFromInt(seed >> 8)) / 8388608.0 - 1.0) * 1.25;
    }
    return buf;
}

test "sumOfSquares matches the scalar loop" {
    var buf: [max_test_len]f32 = undefined;
    const all = testSamples(&buf);

    for (0..all.len + 1) |len| {
        const samples = all[0..len];
        var expected: f32 = 0;
        for (samples) |s| expected += s * s;
        try std.testing.expectApproxEqRel(expected, sumOfSquares(samples), 1e-5);
    }
}

test "energy matches the scalar loop and flags all-zero buffers" {
    var buf: [max_test_len]f32 = undefined;
    const all = testSamples(&buf);

    for (0..all.len + 1) |len| {
        const samples = all[0..len];
        var expected: f32 = 0;
        for (samples) |s| expected += s * s;

        const result = energy(samples);
        try std.testing.expectApproxEqRel(expected, result.sum_of_squares, 1e-5);
        try std.testing.expectEqual(len == 0, result.all_zero);
    }

    var zeros: [max_test_len]f32 = @splat(0);
    for (0..zeros.len + 1) |len| {
        try std.testing.expect(energy(zeros[0..len]).all_zero);
    }

    // A single non-zero sample must defeat the check from any position,
    // including one only the tail sees.
    for (0..zeros.len) |idx| {
        zeros[idx] = 1e-9;
        try std.testing.expect(!energy(&zeros).all_zero);
        zeros[idx] = 0;
    }
}

test "sumOfSquaresWide matches the scalar loop" {
    var buf: [max_test_len]f32 = undefined;
    const all = testSamples(&buf);

    for (0..all.len + 1) |len| {
        const samples = all[0..len];
        var expected: f64 = 0;
        for (samples) |s| expected += @as(f64, s) * @as(f64, s);
        try std.testing.expectApproxEqRel(expected, sumOfSquaresWide(samples), 1e-12);
    }
}

test "maxAbs matches the scalar loop" {
    var buf: [max_test_len]f32 = undefined;
    const all = testSamples(&buf);

    for (0..all.len + 1) |len| {
        const samples = all[0..len];
        var expected: f32 = 0;
        for (samples) |s| expected = @max(expected, @abs(s));
        try std.testing.expectEqual(expected, maxAbs(samples));
    }
}

test "downmixStereo matches the scalar loop including every tail length" {
    var interleaved: [max_test_len * 2]f32 = undefined;
    _ = testSamples(&interleaved);
    var actual: [max_test_len]f32 = undefined;

    for (0..max_test_len + 1) |frames| {
        downmixStereo(interleaved[0 .. frames * 2], actual[0..frames]);
        for (0..frames) |frame| {
            const expected = interleaved[frame * 2] * 0.5 + interleaved[frame * 2 + 1] * 0.5;
            try std.testing.expectEqual(expected, actual[frame]);
        }
    }
}

test "downmixStereo does not overflow while averaging finite samples" {
    const largest = std.math.floatMax(f32);
    const interleaved = [_]f32{ largest, largest, -largest, -largest };
    var actual: [2]f32 = undefined;
    downmixStereo(&interleaved, &actual);
    try std.testing.expectEqual(largest, actual[0]);
    try std.testing.expectEqual(-largest, actual[1]);
}

test "scale matches the scalar loop" {
    var buf: [max_test_len]f32 = undefined;
    const all = testSamples(&buf);

    for (0..all.len + 1) |len| {
        var expected: [max_test_len]f32 = undefined;
        var actual: [max_test_len]f32 = undefined;
        for (all[0..len], 0..) |s, i| {
            expected[i] = s * 0.75;
            actual[i] = s;
        }
        scale(actual[0..len], 0.75);
        try std.testing.expectEqualSlices(f32, expected[0..len], actual[0..len]);
    }
}

test "scaleClamped matches the scalar loop" {
    var buf: [max_test_len]f32 = undefined;
    const all = testSamples(&buf);

    for (0..all.len + 1) |len| {
        var expected: [max_test_len]f32 = undefined;
        var actual: [max_test_len]f32 = undefined;
        for (all[0..len], 0..) |s, i| {
            // A gain of 1.5 pushes the generated samples past 1.0, so the
            // clamp is what is actually being compared here.
            expected[i] = std.math.clamp(s * 1.5, -1.0, 1.0);
            actual[i] = s;
        }
        scaleClamped(actual[0..len], 1.5);
        try std.testing.expectEqualSlices(f32, expected[0..len], actual[0..len]);
    }
}

test "scaleSoftLimit matches the scalar loop across lengths 0..64" {
    var buf: [max_test_len]f32 = undefined;
    const all = testSamples(&buf);

    const knee: f32 = 0.90;
    const ceiling: f32 = 0.98;
    const headroom = ceiling - knee;
    const inv_headroom = 1.0 / headroom;

    for ([_]f32{ 0.5, 2.5 }) |gain| {
        for (0..all.len + 1) |len| {
            var expected: [max_test_len]f32 = undefined;
            var actual: [max_test_len]f32 = undefined;
            for (all[0..len], 0..) |s, i| {
                expected[i] = softLimitScalar(s * gain, knee, ceiling, headroom, inv_headroom);
                actual[i] = s;
            }
            scaleSoftLimit(actual[0..len], gain, knee, ceiling);
            try std.testing.expectEqualSlices(f32, expected[0..len], actual[0..len]);
        }
    }
}

test "scaleSoftLimit handles NaN and Inf identically in SIMD and scalar lanes" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const knee: f32 = 0.90;
    const ceiling: f32 = 0.98;

    // Cover: (1) quiet SIMD block containing NaN (all other lanes <= knee),
    //        (2) loud SIMD block containing NaN + ±Inf (sibling lane > knee),
    //        (3) scalar tail containing NaN and ±Inf (len = 19 is non-multiple of 4/8/16).
    var buf = [_]f32{
        // Quiet block (indices 0..7): all finite lanes stay <= knee after 2x gain.
        0.1, nan, -0.1, 0.2,  -0.2, 0.0, 0.15, -0.15,
        // Loud block (indices 8..15): sibling lane 0.9 * 2 = 1.8 > knee.
        0.9, nan, inf,  -inf, -0.9, 0.1, 0.0,  0.2,
        // Scalar tail (indices 16..18):
        nan, inf, -inf,
    };
    scaleSoftLimit(&buf, 2.0, knee, ceiling);

    // Every NaN lane must become 0.0 regardless of whether sibling lanes exceed knee or land in tail.
    try std.testing.expectEqual(@as(f32, 0.0), buf[1]);
    try std.testing.expectEqual(@as(f32, 0.0), buf[9]);
    try std.testing.expectEqual(@as(f32, 0.0), buf[16]);

    // ±Inf lanes must map deterministically to ±ceiling.
    try std.testing.expectEqual(ceiling, buf[10]);
    try std.testing.expectEqual(-ceiling, buf[11]);
    try std.testing.expectEqual(ceiling, buf[17]);
    try std.testing.expectEqual(-ceiling, buf[18]);

    // Linear lanes stay exact; loud lanes stay finite within [-ceiling, ceiling].
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), buf[0], 1e-6);
    try std.testing.expect(buf[8] > knee and buf[8] <= ceiling);
    try std.testing.expect(buf[12] < -knee and buf[12] >= -ceiling);
    for (buf) |s| {
        try std.testing.expect(std.math.isFinite(s));
        try std.testing.expect(@abs(s) <= ceiling + 1e-6);
    }
}

test "dequantizeFromI16 matches the scalar loop for mono and interleaved input" {
    const max_frame_bytes = 6;
    var raw: [max_test_len * max_frame_bytes]u8 = undefined;
    var seed: u32 = 0x1234567;
    for (&raw) |*b| {
        seed = seed *% 1664525 +% 1013904223;
        b.* = @truncate(seed >> 16);
    }

    for ([_]usize{ 2, 4, 6 }) |frame_bytes| {
        for (0..max_test_len + 1) |count| {
            const used = raw[0 .. count * frame_bytes];

            var expected: [max_test_len]f32 = undefined;
            for (0..count) |i| {
                const quantized = std.mem.readInt(i16, used[i * frame_bytes ..][0..2], .little);
                expected[i] = @as(f32, @floatFromInt(quantized)) / 32768.0;
            }

            var actual: [max_test_len]f32 = undefined;
            dequantizeFromI16(used, frame_bytes, &actual);
            try std.testing.expectEqualSlices(f32, expected[0..count], actual[0..count]);
        }
    }
}

test "quantizeToI16 matches the scalar loop and clamps" {
    var buf: [max_test_len]f32 = undefined;
    const all = testSamples(&buf);

    for (0..all.len + 1) |len| {
        var expected: [max_test_len]i16 = undefined;
        var actual: [max_test_len]i16 = undefined;
        for (all[0..len], 0..) |s, i| {
            expected[i] = @intFromFloat(std.math.clamp(s, -1.0, 1.0) * 32767.0);
        }
        quantizeToI16(all[0..len], &actual);
        try std.testing.expectEqualSlices(i16, expected[0..len], actual[0..len]);
    }

    var extremes = [_]f32{ 2.0, -2.0, 1.0, -1.0, 0.0, 0.5 };
    var quantized: [extremes.len]i16 = undefined;
    quantizeToI16(&extremes, &quantized);
    try std.testing.expectEqualSlices(i16, &.{ 32767, -32767, 32767, -32767, 0, 16383 }, &quantized);
}
