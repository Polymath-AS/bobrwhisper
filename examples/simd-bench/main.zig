//! Scalar-versus-vector timings for the loops in `src/audio/simd.zig`.
//!
//! The scalar functions below are the originals those helpers replaced, kept
//! verbatim so the comparison stays honest. The lane count — and therefore the
//! ceiling on the speedup — is a property of the host CPU, so run this on the
//! machine you care about:
//!
//!     zig build bench-simd -Doptimize=ReleaseFast
//!
//! Debug builds measure the absence of optimization, not the vectorization;
//! the step forces ReleaseFast for that reason.

const std = @import("std");
const simd = @import("simd");

/// 30 s at 16 kHz — a long dictation, and past every cache level, so the
/// numbers include the memory traffic a real recording pays for.
const sample_count = 480_000;
const reps = 200;

fn nanos() u64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

// ---- the scalar originals ----

fn scalarSumOfSquares(samples: []const f32) f32 {
    var energy: f32 = 0;
    for (samples) |s| energy += s * s;
    return energy;
}

fn scalarEnergy(samples: []const f32) struct { f32, bool } {
    var energy: f32 = 0;
    var any_nonzero = false;
    for (samples) |s| {
        energy += s * s;
        if (s != 0) any_nonzero = true;
    }
    return .{ energy, any_nonzero };
}

fn scalarMaxAbs(samples: []const f32) f32 {
    var peak: f32 = 0;
    for (samples) |s| {
        const a = @abs(s);
        if (a > peak) peak = a;
    }
    return peak;
}

fn scalarScale(samples: []f32, gain: f32) void {
    for (samples) |*s| s.* *= gain;
}

fn scalarScaleClamped(samples: []f32, gain: f32) void {
    for (samples) |*s| s.* = std.math.clamp(s.* * gain, -1.0, 1.0);
}

fn scalarQuantize(samples: []const f32, out: []i16) void {
    for (samples, out[0..samples.len]) |s, *o| {
        o.* = @intFromFloat(std.math.clamp(s, -1.0, 1.0) * 32767.0);
    }
}

fn scalarDequantize(raw: []const u8, frame_bytes: usize, out: []f32) void {
    for (0..raw.len / frame_bytes) |i| {
        const q = std.mem.readInt(i16, raw[i * frame_bytes ..][0..2], .little);
        out[i] = @as(f32, @floatFromInt(q)) / 32768.0;
    }
}

/// `computeAudioStats` before the change: peak and the f64 energy fused into
/// one pass. The vector version below splits it into two passes, so this row
/// is the one that answers whether that split cost more than it bought.
fn scalarStats(samples: []const f32) struct { f32, f64 } {
    var peak: f32 = 0;
    var energy: f64 = 0;
    for (samples) |s| {
        const a = @abs(s);
        if (a > peak) peak = a;
        energy += @as(f64, s) * @as(f64, s);
    }
    return .{ peak, energy };
}

fn vectorStats(samples: []const f32) struct { f32, f64 } {
    return .{ simd.maxAbs(samples), simd.sumOfSquaresWide(samples) };
}

/// The shape `trimSilenceBounds` originally ran: a 160-sample window advancing
/// by 80, so every sample is squared twice.
fn windowScan(samples: []const f32, comptime vectorized: bool) usize {
    const window: usize = 160;
    var hits: usize = 0;
    var i: usize = 0;
    while (i + window < samples.len) : (i += window / 2) {
        const e = if (vectorized)
            simd.sumOfSquares(samples[i..][0..window])
        else
            scalarSumOfSquares(samples[i..][0..window]);
        if (e / @as(f32, window) > 1e9) hits += 1;
    }
    return hits;
}

/// Original scalar `f64` linear resampler from `src/audio/resample.zig`.
fn scalarResample(src: []const f32, dst: []f32, ratio: f64) void {
    for (0..dst.len) |i| {
        const src_idx = @as(f64, @floatFromInt(i)) * ratio;
        const idx: usize = @intFromFloat(src_idx);
        const frac = src_idx - @as(f64, @floatFromInt(idx));
        if (idx + 1 < src.len) {
            dst[i] = src[idx] * @as(f32, @floatCast(1.0 - frac)) +
                src[idx + 1] * @as(f32, @floatCast(frac));
        } else {
            dst[i] = src[idx];
        }
    }
}

/// Original runtime-cos/sin scalar radix-2 FFT from `src/audio/spectrum.zig`.
fn scalarAnalyzeSpectrum1024(samples: *const [1024]f32) [512]u8 {
    const Complex = struct { re: f32, im: f32 };
    const fft_size: usize = 1024;
    const bin_count: usize = 512;
    const floor_db: f32 = -100.0;
    const ceiling_db: f32 = -20.0;

    var values: [fft_size]Complex = undefined;
    for (samples, 0..) |sample, index| {
        const phase = 2.0 * std.math.pi * @as(f32, @floatFromInt(index)) /
            @as(f32, @floatFromInt(fft_size - 1));
        const window = 0.5 - 0.5 * @cos(phase);
        values[index] = .{ .re = sample * window, .im = 0 };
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
        const angle = -2.0 * std.math.pi / @as(f32, @floatFromInt(span));
        const step = Complex{ .re = @cos(angle), .im = @sin(angle) };
        const half = span / 2;
        var start: usize = 0;
        while (start < fft_size) : (start += span) {
            var twiddle = Complex{ .re = 1, .im = 0 };
            for (0..half) |offset| {
                const even = values[start + offset];
                const os = values[start + offset + half];
                const odd = Complex{
                    .re = os.re * twiddle.re - os.im * twiddle.im,
                    .im = os.re * twiddle.im + os.im * twiddle.re,
                };
                values[start + offset] = .{ .re = even.re + odd.re, .im = even.im + odd.im };
                values[start + offset + half] = .{ .re = even.re - odd.re, .im = even.im - odd.im };
                twiddle = .{
                    .re = twiddle.re * step.re - twiddle.im * step.im,
                    .im = twiddle.re * step.im + twiddle.im * step.re,
                };
            }
        }
    }

    var result: [bin_count]u8 = undefined;
    const amplitude_scale = 4.0 / @as(f32, @floatFromInt(fft_size));
    for (&result, 0..) |*intensity, bin| {
        const v = values[bin];
        const mag = @sqrt(v.re * v.re + v.im * v.im) * amplitude_scale;
        const db = 20.0 * std.math.log10(@max(mag, 1.0e-10));
        const norm = std.math.clamp((db - floor_db) / (ceiling_db - floor_db), 0.0, 1.0);
        intensity.* = @intFromFloat(@round(norm * 255.0));
    }
    return result;
}

fn report(name: []const u8, scalar_ns: u64, vector_ns: u64) void {
    std.debug.print("{s: <22} scalar {d: >7.2} ms   simd {d: >7.2} ms   {d: >5.2}x\n", .{
        name,
        @as(f64, @floatFromInt(scalar_ns)) / 1e6,
        @as(f64, @floatFromInt(vector_ns)) / 1e6,
        @as(f64, @floatFromInt(scalar_ns)) / @as(f64, @floatFromInt(vector_ns)),
    });
}

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    const gpa = gpa_state.allocator();

    const samples = try gpa.alloc(f32, sample_count);
    defer gpa.free(samples);
    const scratch = try gpa.alloc(f32, sample_count);
    defer gpa.free(scratch);
    const quantized = try gpa.alloc(i16, sample_count);
    defer gpa.free(quantized);
    const raw = try gpa.alloc(u8, sample_count * 2);
    defer gpa.free(raw);

    var prng = std.Random.DefaultPrng.init(0xfeedface);
    const rand = prng.random();
    // Spread past ±1.0 so the clamping paths reach their clamps.
    for (samples) |*s| s.* = rand.float(f32) * 1.6 - 0.8;
    for (raw) |*b| b.* = rand.int(u8);

    std.debug.print("{d} samples/pass, {d} reps, {?d} f32 lanes\n\n", .{
        sample_count,
        reps,
        std.simd.suggestVectorLength(f32),
    });

    {
        var start = nanos();
        for (0..reps) |_| std.mem.doNotOptimizeAway(scalarSumOfSquares(samples));
        const scalar_ns = nanos() - start;
        start = nanos();
        for (0..reps) |_| std.mem.doNotOptimizeAway(simd.sumOfSquares(samples));
        report("sumOfSquares", scalar_ns, nanos() - start);
    }

    {
        var start = nanos();
        for (0..reps) |_| std.mem.doNotOptimizeAway(scalarEnergy(samples));
        const scalar_ns = nanos() - start;
        start = nanos();
        for (0..reps) |_| std.mem.doNotOptimizeAway(simd.energy(samples));
        report("energy (callback)", scalar_ns, nanos() - start);
    }

    {
        var start = nanos();
        for (0..reps) |_| std.mem.doNotOptimizeAway(windowScan(samples, false));
        const scalar_ns = nanos() - start;
        start = nanos();
        for (0..reps) |_| std.mem.doNotOptimizeAway(windowScan(samples, true));
        report("trimSilence scan", scalar_ns, nanos() - start);
    }

    {
        var start = nanos();
        for (0..reps) |_| std.mem.doNotOptimizeAway(scalarMaxAbs(samples));
        const scalar_ns = nanos() - start;
        start = nanos();
        for (0..reps) |_| std.mem.doNotOptimizeAway(simd.maxAbs(samples));
        report("maxAbs", scalar_ns, nanos() - start);
    }

    {
        @memcpy(scratch, samples);
        var start = nanos();
        for (0..reps) |_| {
            scalarScale(scratch, 1.0000001);
            std.mem.doNotOptimizeAway(scratch.ptr);
        }
        const scalar_ns = nanos() - start;
        @memcpy(scratch, samples);
        start = nanos();
        for (0..reps) |_| {
            simd.scale(scratch, 1.0000001);
            std.mem.doNotOptimizeAway(scratch.ptr);
        }
        report("scale", scalar_ns, nanos() - start);
    }

    {
        @memcpy(scratch, samples);
        var start = nanos();
        for (0..reps) |_| {
            scalarScaleClamped(scratch, 1.0000001);
            std.mem.doNotOptimizeAway(scratch.ptr);
        }
        const scalar_ns = nanos() - start;
        @memcpy(scratch, samples);
        start = nanos();
        for (0..reps) |_| {
            simd.scaleClamped(scratch, 1.0000001);
            std.mem.doNotOptimizeAway(scratch.ptr);
        }
        report("scaleClamped", scalar_ns, nanos() - start);
    }

    {
        var start = nanos();
        for (0..reps) |_| {
            scalarQuantize(samples, quantized);
            std.mem.doNotOptimizeAway(quantized.ptr);
        }
        const scalar_ns = nanos() - start;
        start = nanos();
        for (0..reps) |_| {
            simd.quantizeToI16(samples, quantized);
            std.mem.doNotOptimizeAway(quantized.ptr);
        }
        report("quantizeToI16", scalar_ns, nanos() - start);
    }

    {
        var start = nanos();
        for (0..reps) |_| {
            scalarDequantize(raw, 2, scratch);
            std.mem.doNotOptimizeAway(scratch.ptr);
        }
        const scalar_ns = nanos() - start;
        start = nanos();
        for (0..reps) |_| {
            simd.dequantizeFromI16(raw, 2, scratch);
            std.mem.doNotOptimizeAway(scratch.ptr);
        }
        report("dequantizeFromI16", scalar_ns, nanos() - start);
    }

    {
        var start = nanos();
        for (0..reps) |_| std.mem.doNotOptimizeAway(scalarStats(samples));
        const scalar_ns = nanos() - start;
        start = nanos();
        for (0..reps) |_| std.mem.doNotOptimizeAway(vectorStats(samples));
        report("audioStats 1 vs 2 pass", scalar_ns, nanos() - start);
    }

    {
        // Overlapping 160-sample SIMD scan (old) vs non-overlapping 80-sample half-window scan (new).
        var start = nanos();
        for (0..reps) |_| std.mem.doNotOptimizeAway(windowScan(samples, true));
        const old_ns = nanos() - start;
        start = nanos();
        for (0..reps) |_| std.mem.doNotOptimizeAway(simd.findSpeechStart(samples, 160, 1e9 * 160.0));
        report("trimSilence half-win", old_ns, nanos() - start);
    }

    {
        // 48 kHz -> 16 kHz (3:1): 480k input -> 160k output.
        const out3 = scratch[0 .. sample_count / 3];
        var start = nanos();
        for (0..reps) |_| {
            scalarResample(samples, out3, 3.0);
            std.mem.doNotOptimizeAway(out3.ptr);
        }
        const scalar_ns = nanos() - start;
        start = nanos();
        for (0..reps) |_| {
            simd.decimate3x(samples, out3);
            std.mem.doNotOptimizeAway(out3.ptr);
        }
        report("resample 48k->16k", scalar_ns, nanos() - start);
    }

    {
        // 44.1 kHz -> 16 kHz: 480k input -> ~174k output.
        const ratio: f64 = 44100.0 / 16000.0;
        const out_len: usize = @intFromFloat(@as(f64, @floatFromInt(sample_count)) / ratio);
        const out_lin = scratch[0..out_len];
        var start = nanos();
        for (0..reps) |_| {
            scalarResample(samples, out_lin, ratio);
            std.mem.doNotOptimizeAway(out_lin.ptr);
        }
        const scalar_ns = nanos() - start;
        start = nanos();
        for (0..reps) |_| {
            simd.resampleLinear(samples, out_lin, ratio);
            std.mem.doNotOptimizeAway(out_lin.ptr);
        }
        report("resample 44.1k->16k", scalar_ns, nanos() - start);
    }

    {
        // 1024-pt Hann + FFT + dB scaling across 5000 frames (~160 s of spectrogram).
        const fft_reps: usize = 5000;
        const frame: *const [1024]f32 = samples[0..1024];
        var start = nanos();
        for (0..fft_reps) |_| std.mem.doNotOptimizeAway(scalarAnalyzeSpectrum1024(frame));
        const scalar_ns = nanos() - start;
        start = nanos();
        for (0..fft_reps) |_| std.mem.doNotOptimizeAway(simd.analyzeSpectrum1024(frame, -100.0, -20.0));
        report("spectrum analyze 1024", scalar_ns, nanos() - start);
    }
}
