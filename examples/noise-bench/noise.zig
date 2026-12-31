//! Deterministic procedural ambient noise generators, active-speech SNR mixer,
//! and circular WAV noise tiler for the Whispy Environmental Noise Stress Suite.
//!
//! All generators run at 16 kHz mono f32 with seeded PRNGs so benchmarks run
//! 100% offline and reproducibly across machines.

const std = @import("std");
const audio = @import("audio");

pub const sample_rate: u32 = 16000;
pub const sample_rate_f: f32 = 16000.0;
pub const nominal_pure_noise_rms: f32 = 0.06;

pub const EnvKind = enum {
    cafe,
    train,
    bus,
    car,
    airport,
    random_impulsive,

    pub fn name(self: EnvKind) []const u8 {
        return switch (self) {
            .cafe => "cafe",
            .train => "train",
            .bus => "bus",
            .car => "car",
            .airport => "airport",
            .random_impulsive => "random_impulsive",
        };
    }

    pub fn seedSalt(self: EnvKind) u64 {
        return switch (self) {
            .cafe => 0xCAFE_0001_5EED_1001,
            .train => 0x7AA1_0002_5EED_2002,
            .bus => 0xB055_0003_5EED_3003,
            .car => 0xCA40_0004_5EED_4004,
            .airport => 0xA149_0005_5EED_5005,
            .random_impulsive => 0x1990_0006_5EED_6006,
        };
    }
};

pub const all_envs = [_]EnvKind{
    .cafe,
    .train,
    .bus,
    .car,
    .airport,
    .random_impulsive,
};

pub const ActiveSpeechInfo = struct {
    active_rms: f32,
    active_start: usize,
    active_end: usize,
    active_frames: usize,
    total_frames: usize,
    noise_floor_rms: f32,
    peak_frame_rms: f32,
};

pub const MixResult = struct {
    samples: []f32,
    speech_active_rms: f32,
    noise_rms_raw: f32,
    noise_scale: f32,
    target_snr_db: f32,
    achieved_snr_db: f32,
    soft_clipped_samples: usize,

    pub fn deinit(self: MixResult, allocator: std.mem.Allocator) void {
        allocator.free(self.samples);
    }
};

/// Second-order Direct Form II Transposed biquad filter for noise shaping.
const Biquad = struct {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
    z1: f32 = 0.0,
    z2: f32 = 0.0,

    fn initLowPass(sr: f32, fc: f32, q: f32) Biquad {
        const w0: f64 = 2.0 * std.math.pi * @as(f64, fc) / @as(f64, sr);
        const cos_w = @cos(w0);
        const sin_w = @sin(w0);
        const alpha = sin_w / (2.0 * @as(f64, q));
        const a0 = 1.0 + alpha;
        const inv_a0 = 1.0 / a0;
        return .{
            .b0 = @floatCast(((1.0 - cos_w) * 0.5) * inv_a0),
            .b1 = @floatCast((1.0 - cos_w) * inv_a0),
            .b2 = @floatCast(((1.0 - cos_w) * 0.5) * inv_a0),
            .a1 = @floatCast((-2.0 * cos_w) * inv_a0),
            .a2 = @floatCast((1.0 - alpha) * inv_a0),
        };
    }

    fn initHighPass(sr: f32, fc: f32, q: f32) Biquad {
        const w0: f64 = 2.0 * std.math.pi * @as(f64, fc) / @as(f64, sr);
        const cos_w = @cos(w0);
        const sin_w = @sin(w0);
        const alpha = sin_w / (2.0 * @as(f64, q));
        const a0 = 1.0 + alpha;
        const inv_a0 = 1.0 / a0;
        return .{
            .b0 = @floatCast(((1.0 + cos_w) * 0.5) * inv_a0),
            .b1 = @floatCast(-(1.0 + cos_w) * inv_a0),
            .b2 = @floatCast(((1.0 + cos_w) * 0.5) * inv_a0),
            .a1 = @floatCast((-2.0 * cos_w) * inv_a0),
            .a2 = @floatCast((1.0 - alpha) * inv_a0),
        };
    }

    /// Constant 0 dB peak gain bandpass filter.
    fn initBandPass(sr: f32, fc: f32, q: f32) Biquad {
        const clamped_fc = std.math.clamp(fc, 20.0, sr * 0.45);
        const w0: f64 = 2.0 * std.math.pi * @as(f64, clamped_fc) / @as(f64, sr);
        const cos_w = @cos(w0);
        const sin_w = @sin(w0);
        const alpha = sin_w / (2.0 * @as(f64, q));
        const a0 = 1.0 + alpha;
        const inv_a0 = 1.0 / a0;
        return .{
            .b0 = @floatCast(alpha * inv_a0),
            .b1 = 0.0,
            .b2 = @floatCast(-alpha * inv_a0),
            .a1 = @floatCast((-2.0 * cos_w) * inv_a0),
            .a2 = @floatCast((1.0 - alpha) * inv_a0),
        };
    }

    inline fn step(self: *Biquad, x: f32) f32 {
        const y = @mulAdd(f32, self.b0, x, self.z1);
        self.z1 = @mulAdd(f32, self.b1, x, @mulAdd(f32, -self.a1, y, self.z2));
        self.z2 = @mulAdd(f32, self.b2, x, -self.a2 * y);
        return y;
    }
};

/// Paul Kellet 7-stage economy pink-noise filter (-3 dB/octave).
const PinkNoise = struct {
    b0: f32 = 0,
    b1: f32 = 0,
    b2: f32 = 0,
    b3: f32 = 0,
    b4: f32 = 0,
    b5: f32 = 0,
    b6: f32 = 0,

    fn next(self: *PinkNoise, rand: std.Random) f32 {
        const white = randSigned(rand);
        self.b0 = 0.99886 * self.b0 + white * 0.0555179;
        self.b1 = 0.99332 * self.b1 + white * 0.0750759;
        self.b2 = 0.96900 * self.b2 + white * 0.1538520;
        self.b3 = 0.86650 * self.b3 + white * 0.3104856;
        self.b4 = 0.55000 * self.b4 + white * 0.5329522;
        self.b5 = -0.7616 * self.b5 - white * 0.0168980;
        const out = self.b0 + self.b1 + self.b2 + self.b3 + self.b4 + self.b5 + self.b6 + white * 0.5362;
        self.b6 = white * 0.115926;
        return out * 0.18;
    }
};

/// Leaky brown-noise integrator (-6 dB/octave).
const BrownNoise = struct {
    state: f32 = 0.0,

    fn next(self: *BrownNoise, rand: std.Random) f32 {
        const white = randSigned(rand);
        self.state = 0.985 * self.state + 0.08 * white;
        return self.state;
    }
};

inline fn randSigned(rand: std.Random) f32 {
    return rand.float(f32) * 2.0 - 1.0;
}

inline fn randRange(rand: std.Random, lo: f32, hi: f32) f32 {
    return lo + rand.float(f32) * (hi - lo);
}

pub fn rmsOf(samples: []const f32) f32 {
    if (samples.len == 0) return 0.0;
    var sum: f64 = 0.0;
    for (samples) |s| {
        const d: f64 = s;
        sum += d * d;
    }
    return @floatCast(@sqrt(sum / @as(f64, @floatFromInt(samples.len))));
}

/// Smooth soft-knee saturator: linear for |x| <= 0.95, tanh knee into [-1, 1].
pub inline fn softClip(x: f32) struct { y: f32, clipped: bool } {
    const abs_x = @abs(x);
    if (abs_x <= 0.95) return .{ .y = x, .clipped = false };
    const excess = (abs_x - 0.95) / 0.05;
    const limited = 0.95 + 0.05 * std.math.tanh(excess);
    const signed = if (x < 0.0) -limited else limited;
    return .{ .y = std.math.clamp(signed, -1.0, 1.0), .clipped = true };
}

/// Scale `samples` in place to `target_rms` and soft-clip peaks.
fn normalizeToRms(samples: []f32, target_rms: f32) void {
    const cur = rmsOf(samples);
    if (cur <= 1e-8) return;
    const gain = target_rms / cur;
    for (samples) |*s| {
        s.* = softClip(s.* * gain).y;
    }
}

/// Generate a deterministic procedural ambient noise clip of `num_samples` at 16 kHz.
pub fn generateEnv(
    allocator: std.mem.Allocator,
    kind: EnvKind,
    num_samples: usize,
    seed: u64,
) ![]f32 {
    const out = try allocator.alloc(f32, num_samples);
    errdefer allocator.free(out);
    @memset(out, 0.0);
    if (num_samples == 0) return out;

    var prng = std.Random.DefaultPrng.init(seed ^ kind.seedSalt());
    const rand = prng.random();

    switch (kind) {
        .cafe => generateCafe(out, rand),
        .train => generateTrain(out, rand),
        .bus => generateBus(out, rand),
        .car => generateCar(out, rand),
        .airport => try generateAirport(allocator, out, rand),
        .random_impulsive => generateRandomImpulsive(out, rand),
    }

    normalizeToRms(out, nominal_pure_noise_rms);
    return out;
}

/// Cafe: 6-talker formant-modulated babble (250-3500 Hz) + impulsive metallic
/// cup/cutlery clinks (2-6 kHz) + espresso steam hiss.
fn generateCafe(out: []f32, rand: std.Random) void {
    const Talker = struct {
        f0: f32,
        phase: f32,
        mod_phase: f32,
        mod_rate: f32,
        syll_phase: f32,
        syll_rate: f32,
        pause_phase: f32,
        pause_rate: f32,
        amp: f32,
        f1: Biquad,
        f2: Biquad,
        f3: Biquad,
    };

    const n_talkers = 6;
    var talkers: [n_talkers]Talker = undefined;
    for (&talkers) |*tk| {
        const f0 = randRange(rand, 105.0, 235.0);
        tk.* = .{
            .f0 = f0,
            .phase = rand.float(f32),
            .mod_phase = rand.float(f32) * 2.0 * std.math.pi,
            .mod_rate = randRange(rand, 1.4, 3.2),
            .syll_phase = rand.float(f32) * 2.0 * std.math.pi,
            .syll_rate = randRange(rand, 3.2, 5.8),
            .pause_phase = rand.float(f32) * 2.0 * std.math.pi,
            .pause_rate = randRange(rand, 0.35, 0.85),
            .amp = randRange(rand, 0.12, 0.24),
            .f1 = Biquad.initBandPass(sample_rate_f, randRange(rand, 360.0, 740.0), 4.0),
            .f2 = Biquad.initBandPass(sample_rate_f, randRange(rand, 1100.0, 2200.0), 5.0),
            .f3 = Biquad.initBandPass(sample_rate_f, randRange(rand, 2450.0, 3350.0), 5.5),
        };
    }

    var hiss_hp = Biquad.initHighPass(sample_rate_f, 2400.0, 0.707);
    var room_pink: PinkNoise = .{};
    var room_bp = Biquad.initBandPass(sample_rate_f, 650.0, 0.65);

    const hiss_rate = randRange(rand, 0.28, 0.48);
    const hiss_phase0 = rand.float(f32) * 2.0 * std.math.pi;

    for (out, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sample_rate_f;
        var acc: f32 = 0.0;

        // Multi-talker formant babble
        for (&talkers) |*tk| {
            const pitch_drift = 1.0 + 0.11 * @sin(2.0 * std.math.pi * tk.mod_rate * t + tk.mod_phase);
            tk.phase += (tk.f0 * pitch_drift) / sample_rate_f;
            if (tk.phase >= 1.0) tk.phase -= 1.0;

            // Band-limited-ish glottal saw + aspiration breath
            const glottal = (2.0 * tk.phase - 1.0) * 0.55 + randSigned(rand) * 0.45;
            const syll = 0.5 + 0.5 * @sin(2.0 * std.math.pi * tk.syll_rate * t + tk.syll_phase);
            const pause_gate = @max(0.0, @sin(2.0 * std.math.pi * tk.pause_rate * t + tk.pause_phase) + 0.25);
            const env = syll * syll * @min(1.0, pause_gate);

            const v = tk.f1.step(glottal) * 0.55 + tk.f2.step(glottal) * 0.32 + tk.f3.step(glottal) * 0.18;
            acc += v * env * tk.amp;
        }

        // Diffuse cafe room floor
        acc += room_bp.step(room_pink.next(rand)) * 0.16;

        // Intermittent espresso steam hiss
        const hiss_lfo = @sin(2.0 * std.math.pi * hiss_rate * t + hiss_phase0);
        const hiss_env = if (hiss_lfo > 0.35) (hiss_lfo - 0.35) / 0.65 else 0.0;
        acc += hiss_hp.step(randSigned(rand)) * (0.04 + 0.14 * hiss_env * hiss_env);

        s.* = acc;
    }

    // Sparse metallic cup/cutlery clinks (2-6 kHz)
    var clink_pos: usize = @intFromFloat(randRange(rand, 2400.0, 9600.0));
    while (clink_pos < out.len) {
        const f1 = randRange(rand, 2100.0, 3200.0);
        const f2 = randRange(rand, 3400.0, 4800.0);
        const f3 = randRange(rand, 4900.0, 6100.0);
        const tau_s = randRange(rand, 0.025, 0.065);
        const amp = randRange(rand, 0.14, 0.34);
        const dur: usize = @min(out.len - clink_pos, @as(usize, @intFromFloat(tau_s * 5.0 * sample_rate_f)));
        for (0..dur) |k| {
            const dt = @as(f32, @floatFromInt(k)) / sample_rate_f;
            const env = @exp(-dt / tau_s);
            const ring = 0.50 * @sin(2.0 * std.math.pi * f1 * dt) +
                0.32 * @sin(2.0 * std.math.pi * f2 * dt) +
                0.18 * @sin(2.0 * std.math.pi * f3 * dt);
            const strike = if (k < 48) randSigned(rand) * @exp(-dt / 0.0015) * 0.4 else 0.0;
            out[clink_pos + k] += (ring * env + strike) * amp;
        }
        clink_pos += @intFromFloat(randRange(rand, 8500.0, 24000.0));
    }
}

/// Train: low-freq bogie rumble (40-140 Hz) + rhythmic rail-joint clack pairs
/// (~1.5 Hz) + metallic wheel whine.
fn generateTrain(out: []f32, rand: std.Random) void {
    var brown: BrownNoise = .{};
    var pink: PinkNoise = .{};
    var bogie_bp = Biquad.initBandPass(sample_rate_f, 82.0, 0.85);
    var bogie_lp = Biquad.initLowPass(sample_rate_f, 150.0, 0.707);
    var body_bp = Biquad.initBandPass(sample_rate_f, 340.0, 0.9);

    var whine_phase1: f32 = rand.float(f32) * 2.0 * std.math.pi;
    var whine_phase2: f32 = rand.float(f32) * 2.0 * std.math.pi;
    const whine_base = randRange(rand, 1450.0, 2150.0);
    const sway_phase = rand.float(f32) * 2.0 * std.math.pi;

    for (out, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sample_rate_f;
        const sway = 0.80 + 0.20 * @sin(2.0 * std.math.pi * 0.38 * t + sway_phase);
        const rumble = bogie_lp.step(bogie_bp.step(brown.next(rand) * 1.4 + pink.next(rand) * 0.5)) * 1.35 * sway;
        const cabin_body = body_bp.step(pink.next(rand)) * 0.25;

        // Metallic wheel/traction whine with slow FM & AM
        const f1 = whine_base + 55.0 * @sin(2.0 * std.math.pi * 0.23 * t + 0.7);
        const f2 = f1 * 1.48;
        whine_phase1 += 2.0 * std.math.pi * f1 / sample_rate_f;
        whine_phase2 += 2.0 * std.math.pi * f2 / sample_rate_f;
        const whine_am = 0.55 + 0.45 * @sin(2.0 * std.math.pi * 0.41 * t + sway_phase);
        const whine = (@sin(whine_phase1) * 0.65 + @sin(whine_phase2) * 0.35) * 0.08 * whine_am;

        s.* = rumble + cabin_body + whine;
    }

    // Rhythmic rail-joint clack pairs (~1.5 Hz = ~10667 samples period)
    const period: usize = @intFromFloat(sample_rate_f / 1.5);
    const pair_gap: usize = @intFromFloat(0.125 * sample_rate_f);
    var cycle: usize = @intFromFloat(randRange(rand, 800.0, 3200.0));
    while (cycle < out.len) {
        const hits = [_]usize{ cycle, cycle + pair_gap };
        for (hits, 0..) |hit_pos, hi| {
            if (hit_pos >= out.len) break;
            const amp: f32 = if (hi == 0) randRange(rand, 0.28, 0.42) else randRange(rand, 0.22, 0.36);
            const thud_f = randRange(rand, 130.0, 230.0);
            const clack_f = randRange(rand, 1050.0, 1950.0);
            const dur: usize = @min(out.len - hit_pos, 2400);
            for (0..dur) |k| {
                const dt = @as(f32, @floatFromInt(k)) / sample_rate_f;
                const thud = @sin(2.0 * std.math.pi * thud_f * dt) * @exp(-dt / 0.032) * 0.65;
                const clack = (@sin(2.0 * std.math.pi * clack_f * dt) * 0.5 + randSigned(rand) * 0.5) *
                    @exp(-dt / 0.014) * 0.45;
                out[hit_pos + k] += (thud + clack) * amp;
            }
        }
        const jitter: isize = @intFromFloat(randRange(rand, -320.0, 320.0));
        const next_c: isize = @as(isize, @intCast(cycle)) + @as(isize, @intCast(period)) + jitter;
        cycle = if (next_c > 0) @intCast(next_c) else out.len;
    }
}

/// Bus: diesel engine harmonics (35-180 Hz) + cabin rattle + pneumatic brake hiss.
fn generateBus(out: []f32, rand: std.Random) void {
    var pink: PinkNoise = .{};
    var rattle_bp = Biquad.initBandPass(sample_rate_f, 1050.0, 1.3);
    var diesel_lp = Biquad.initLowPass(sample_rate_f, 220.0, 0.8);
    var hiss_bp = Biquad.initBandPass(sample_rate_f, 3400.0, 0.9);

    var eng_phase: f32 = rand.float(f32) * 2.0 * std.math.pi;
    const base_f0 = randRange(rand, 40.0, 52.0);
    const rpm_phase = rand.float(f32) * 2.0 * std.math.pi;

    for (out, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sample_rate_f;
        // Drifting diesel engine harmonics (35-180 Hz)
        const f0 = base_f0 * (1.0 + 0.14 * @sin(2.0 * std.math.pi * 0.22 * t + rpm_phase));
        eng_phase += 2.0 * std.math.pi * f0 / sample_rate_f;
        const harm = 0.55 * @sin(eng_phase) +
            0.35 * @sin(2.0 * eng_phase + 0.4) +
            0.22 * @sin(3.0 * eng_phase + 0.9) +
            0.14 * @sin(4.0 * eng_phase + 1.3);
        const engine = std.math.tanh(harm * 1.45) * 0.42 + diesel_lp.step(pink.next(rand)) * 0.55;

        // Cabin vibration rattle modulated by engine flutter (~20 Hz)
        const flutter = 0.45 + 0.55 * @abs(@sin(2.0 * std.math.pi * (f0 * 0.45) * t));
        const rattle = rattle_bp.step(pink.next(rand)) * 0.28 * flutter;

        s.* = engine + rattle;
    }

    // Pneumatic air-brake hiss bursts
    var hiss_pos: usize = @intFromFloat(randRange(rand, 12000.0, 28000.0));
    while (hiss_pos < out.len) {
        const dur_s = randRange(rand, 0.35, 0.70);
        const dur: usize = @min(out.len - hiss_pos, @as(usize, @intFromFloat(dur_s * sample_rate_f)));
        const amp = randRange(rand, 0.26, 0.44);
        for (0..dur) |k| {
            const dt = @as(f32, @floatFromInt(k)) / sample_rate_f;
            const attack = @min(1.0, dt / 0.018);
            const decay = @exp(-dt / (dur_s * 0.38));
            out[hiss_pos + k] += hiss_bp.step(randSigned(rand)) * attack * decay * amp;
        }
        hiss_pos += @intFromFloat(randRange(rand, 36000.0, 64000.0));
    }
}

/// Car: pink/brown road roar (60-800 Hz) + modulated wind buffeting (200-1200 Hz).
fn generateCar(out: []f32, rand: std.Random) void {
    var pink: PinkNoise = .{};
    var brown: BrownNoise = .{};
    var road_lp = Biquad.initLowPass(sample_rate_f, 780.0, 0.707);
    var road_hp = Biquad.initHighPass(sample_rate_f, 55.0, 0.707);
    var road_bp = Biquad.initBandPass(sample_rate_f, 210.0, 0.85);
    var wind_bp = Biquad.initBandPass(sample_rate_f, 580.0, 0.75);
    var buffet_bp = Biquad.initBandPass(sample_rate_f, 65.0, 1.4);

    const g1 = rand.float(f32) * 2.0 * std.math.pi;
    const g2 = rand.float(f32) * 2.0 * std.math.pi;

    for (out, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sample_rate_f;
        const p = pink.next(rand);
        const b = brown.next(rand);

        // Continuous tire/asphalt road roar (60-800 Hz)
        const road = road_hp.step(road_lp.step(p * 0.70 + b * 0.85)) * 0.75 +
            road_bp.step(p) * 0.45;

        // Gusting wind buffeting (200-1200 Hz) + low-freq cabin throb
        const gust = 0.50 + 0.30 * @sin(2.0 * std.math.pi * 0.62 * t + g1) +
            0.20 * @sin(2.0 * std.math.pi * 1.73 * t + g2);
        const wind = wind_bp.step(pink.next(rand)) * (0.28 + 0.55 * gust * gust);
        const buffet = buffet_bp.step(brown.next(rand)) * (0.20 * gust);

        s.* = road + wind + buffet;
    }
}

/// Airport: terminal crowd murmur + reverberant HVAC drone + suitcase rumble +
/// distant PA chime / modulated announcement bursts.
fn generateAirport(allocator: std.mem.Allocator, out: []f32, rand: std.Random) !void {
    var pink: PinkNoise = .{};
    var hvac_lp = Biquad.initLowPass(sample_rate_f, 340.0, 0.707);
    var crowd_bp1 = Biquad.initBandPass(sample_rate_f, 480.0, 1.1);
    var crowd_bp2 = Biquad.initBandPass(sample_rate_f, 1350.0, 1.2);
    var pa_bp1 = Biquad.initBandPass(sample_rate_f, 680.0, 2.2);
    var pa_bp2 = Biquad.initBandPass(sample_rate_f, 1650.0, 2.8);
    var suit_bp = Biquad.initBandPass(sample_rate_f, 220.0, 1.2);

    // Simple multi-tap reverberant terminal delay line (63 ms = 1008 samples)
    const rev_len: usize = 1024;
    const rev_buf = try allocator.alloc(f32, rev_len);
    defer allocator.free(rev_buf);
    @memset(rev_buf, 0.0);

    var pa_phase: f32 = 0.0;
    const hvac_p = rand.float(f32) * 2.0 * std.math.pi;
    const suit_start_s = randRange(rand, 0.5, 1.8);
    const pa_period_s: f32 = 3.2;
    const pa_offset_s = randRange(rand, 0.35, 0.85);

    for (out, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sample_rate_f;
        const p = pink.next(rand);

        // Reverberant HVAC drone + 120/240 Hz tonal hum
        const hvac = hvac_lp.step(p) * 0.55 +
            0.045 * @sin(2.0 * std.math.pi * 120.0 * t + hvac_p) +
            0.025 * @sin(2.0 * std.math.pi * 240.0 * t + hvac_p * 0.5);

        // Diffuse terminal crowd murmur
        const murmur_env = 0.72 + 0.28 * @sin(2.0 * std.math.pi * 0.45 * t + 1.1);
        const crowd = (crowd_bp1.step(pink.next(rand)) * 0.55 + crowd_bp2.step(pink.next(rand)) * 0.35) * 0.50 * murmur_env;

        // Rolling suitcase wheel rumble swell
        const dt_suit = t - suit_start_s;
        const suit_env = @exp(-(dt_suit * dt_suit) / 0.35);
        const suit_rattle = 0.65 + 0.35 * @sin(2.0 * std.math.pi * 15.0 * t);
        const suitcase = suit_bp.step(pink.next(rand)) * 0.48 * suit_env * suit_rattle;

        // Distant PA chime + modulated speech-like announcement burst
        var pa_sig: f32 = 0.0;
        const cyc_t = @mod(t + pa_period_s - pa_offset_s, pa_period_s);
        if (cyc_t < 0.19) {
            // Note 1: D5 (587 Hz)
            pa_sig = @sin(2.0 * std.math.pi * 587.33 * cyc_t) * @exp(-cyc_t / 0.09) * 0.22;
        } else if (cyc_t < 0.40) {
            // Note 2: A4 (440 Hz)
            const nt = cyc_t - 0.19;
            pa_sig = @sin(2.0 * std.math.pi * 440.0 * nt) * @exp(-nt / 0.11) * 0.20;
        } else if (cyc_t < 1.55) {
            // Distant formant-modulated PA voice announcement
            const at = cyc_t - 0.40;
            const pa_f0 = 155.0 + 22.0 * @sin(2.0 * std.math.pi * 2.1 * at);
            pa_phase += pa_f0 / sample_rate_f;
            if (pa_phase >= 1.0) pa_phase -= 1.0;
            const src = (2.0 * pa_phase - 1.0) * 0.5 + randSigned(rand) * 0.5;
            const syll = 0.4 + 0.6 * @abs(@sin(2.0 * std.math.pi * 4.3 * at));
            const fade = @min(1.0, at / 0.05) * @min(1.0, (1.15 - at) / 0.08);
            pa_sig = (pa_bp1.step(src) * 0.55 + pa_bp2.step(src) * 0.45) * syll * fade * 0.36;
        }

        // Feed crowd + PA through terminal hall reverb taps
        const dry_hall = crowd + pa_sig;
        const tap1 = rev_buf[(i + rev_len - 431) % rev_len];
        const tap2 = rev_buf[(i + rev_len - 659) % rev_len];
        const tap3 = rev_buf[(i + rev_len - 1009) % rev_len];
        const wet = 0.42 * tap1 + 0.33 * tap2 + 0.25 * tap3;
        rev_buf[i % rev_len] = dry_hall + wet * 0.48;

        s.* = hvac + suitcase + dry_hall * 0.65 + wet * 0.55;
    }
}

/// Random impulsive: broadband pink noise + random keyboard clacks, door thuds,
/// and low-frequency mic-bump transients.
fn generateRandomImpulsive(out: []f32, rand: std.Random) void {
    var pink: PinkNoise = .{};
    for (out) |*s| {
        s.* = pink.next(rand) * 0.32;
    }

    // 1. Keyboard clack bursts (1.5-5.5 kHz, 5-12 ms)
    var pos: usize = @intFromFloat(randRange(rand, 1600.0, 6400.0));
    while (pos < out.len) {
        const keys_in_burst: usize = 3 + (rand.int(usize) % 6);
        for (0..keys_in_burst) |_| {
            if (pos >= out.len) break;
            const amp = randRange(rand, 0.22, 0.48);
            const tau = randRange(rand, 0.004, 0.011);
            const fc = randRange(rand, 1700.0, 5000.0);
            var click_bp = Biquad.initBandPass(sample_rate_f, fc, 1.5);
            const dur: usize = @min(out.len - pos, 640);
            for (0..dur) |k| {
                const dt = @as(f32, @floatFromInt(k)) / sample_rate_f;
                out[pos + k] += click_bp.step(randSigned(rand)) * @exp(-dt / tau) * amp;
            }
            pos += @intFromFloat(randRange(rand, 1400.0, 3200.0));
        }
        pos += @intFromFloat(randRange(rand, 7000.0, 18000.0));
    }

    // 2. Door thuds (70-220 Hz damped impacts)
    var door_pos: usize = @intFromFloat(randRange(rand, 6000.0, 22000.0));
    while (door_pos < out.len) {
        const amp = randRange(rand, 0.38, 0.65);
        const f0 = randRange(rand, 75.0, 185.0);
        const tau = randRange(rand, 0.045, 0.085);
        const dur: usize = @min(out.len - door_pos, 4800);
        for (0..dur) |k| {
            const dt = @as(f32, @floatFromInt(k)) / sample_rate_f;
            const body = @sin(2.0 * std.math.pi * f0 * dt) * 0.7 +
                @sin(2.0 * std.math.pi * f0 * 1.9 * dt) * 0.3;
            out[door_pos + k] += body * @exp(-dt / tau) * amp;
        }
        door_pos += @intFromFloat(randRange(rand, 22000.0, 48000.0));
    }

    // 3. Mic-bump transients (30-110 Hz high-amplitude damped thumps)
    var bump_pos: usize = @intFromFloat(randRange(rand, 4000.0, 18000.0));
    while (bump_pos < out.len) {
        const amp = randRange(rand, 0.45, 0.80);
        const f0 = randRange(rand, 32.0, 95.0);
        const tau = randRange(rand, 0.040, 0.090);
        const dur: usize = @min(out.len - bump_pos, 5600);
        for (0..dur) |k| {
            const dt = @as(f32, @floatFromInt(k)) / sample_rate_f;
            out[bump_pos + k] += @sin(2.0 * std.math.pi * f0 * dt) * @exp(-dt / tau) * amp;
        }
        bump_pos += @intFromFloat(randRange(rand, 18000.0, 42000.0));
    }
}

/// Measure active speech RMS over active 20 ms frames (excluding leading/trailing
/// silence), plus the active speech sample bounds for trim diagnostics.
pub fn measureActiveSpeech(speech: []const f32) ActiveSpeechInfo {
    const frame_len: usize = 320; // 20 ms at 16 kHz
    const total_frames = speech.len / frame_len;
    const nf = audio.computeNoiseFloor(speech);

    if (total_frames == 0) {
        const whole_rms = rmsOf(speech);
        return .{
            .active_rms = whole_rms,
            .active_start = 0,
            .active_end = speech.len,
            .active_frames = if (speech.len > 0) 1 else 0,
            .total_frames = 0,
            .noise_floor_rms = nf,
            .peak_frame_rms = whole_rms,
        };
    }

    // Pass 1: find peak frame RMS across all 20 ms frames.
    var peak_frame_rms: f32 = 0.0;
    for (0..total_frames) |f| {
        const seg = speech[f * frame_len .. (f + 1) * frame_len];
        const r = rmsOf(seg);
        if (r > peak_frame_rms) peak_frame_rms = r;
    }

    // Activity threshold: within ~16.5 dB of peak speech frame and clearly above floor.
    const thresh = @max(@max(peak_frame_rms * 0.15, nf * 2.5), 0.004);

    // Pass 2: accumulate active-frame mean-square energy and active span.
    var sum_sq: f64 = 0.0;
    var active_frames: usize = 0;
    var first_active: ?usize = null;
    var last_active: usize = 0;
    for (0..total_frames) |f| {
        const seg = speech[f * frame_len .. (f + 1) * frame_len];
        var e: f64 = 0.0;
        for (seg) |s| e += @as(f64, s) * @as(f64, s);
        const frame_ms = e / @as(f64, @floatFromInt(frame_len));
        const frame_rms: f32 = @floatCast(@sqrt(frame_ms));
        if (frame_rms >= thresh) {
            sum_sq += frame_ms;
            active_frames += 1;
            if (first_active == null) first_active = f * frame_len;
            last_active = (f + 1) * frame_len;
        }
    }

    if (active_frames > 0) {
        return .{
            .active_rms = @floatCast(@sqrt(sum_sq / @as(f64, @floatFromInt(active_frames)))),
            .active_start = first_active.?,
            .active_end = @min(speech.len, last_active),
            .active_frames = active_frames,
            .total_frames = total_frames,
            .noise_floor_rms = nf,
            .peak_frame_rms = peak_frame_rms,
        };
    }

    // Fallback for ultra-quiet signals: use frames >= 50% of peak frame RMS.
    const fallback_thresh = peak_frame_rms * 0.5;
    for (0..total_frames) |f| {
        const seg = speech[f * frame_len .. (f + 1) * frame_len];
        var e: f64 = 0.0;
        for (seg) |s| e += @as(f64, s) * @as(f64, s);
        const frame_ms = e / @as(f64, @floatFromInt(frame_len));
        const frame_rms: f32 = @floatCast(@sqrt(frame_ms));
        if (frame_rms >= fallback_thresh) {
            sum_sq += frame_ms;
            active_frames += 1;
            if (first_active == null) first_active = f * frame_len;
            last_active = (f + 1) * frame_len;
        }
    }

    const active_rms: f32 = if (active_frames > 0)
        @floatCast(@sqrt(sum_sq / @as(f64, @floatFromInt(active_frames))))
    else
        rmsOf(speech);
    return .{
        .active_rms = active_rms,
        .active_start = first_active orelse 0,
        .active_end = if (active_frames > 0) @min(speech.len, last_active) else speech.len,
        .active_frames = active_frames,
        .total_frames = total_frames,
        .noise_floor_rms = nf,
        .peak_frame_rms = peak_frame_rms,
    };
}

/// Circularly tile a real ambient noise clip into `target_len` samples starting
/// at a deterministic PRNG offset derived from `seed`, with a short 8 ms
/// crossfade at wrap seams so tiling never injects artificial clicks.
pub fn tileNoise(
    allocator: std.mem.Allocator,
    noise_src: []const f32,
    target_len: usize,
    seed: u64,
) ![]f32 {
    const out = try allocator.alloc(f32, target_len);
    errdefer allocator.free(out);
    if (target_len == 0 or noise_src.len == 0) {
        @memset(out, 0.0);
        return out;
    }

    var prng = std.Random.DefaultPrng.init(seed);
    const start_off: usize = @intCast(prng.next() % noise_src.len);

    const xfade: usize = if (noise_src.len > 512) 128 else 0;
    var src_idx: usize = start_off;
    for (out, 0..) |*s, i| {
        var val = noise_src[src_idx];
        // Blend smoothly across the circular wrap seam [noise_src.len - xfade .. noise_src.len)
        if (xfade > 0 and i > 0 and src_idx >= noise_src.len - xfade) {
            const k = src_idx - (noise_src.len - xfade);
            const alpha = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(xfade));
            val = val * (1.0 - alpha) + noise_src[k] * alpha;
        }
        s.* = val;
        src_idx += 1;
        if (src_idx >= noise_src.len) {
            src_idx = if (xfade > 0) xfade else 0;
        }
    }
    return out;
}

/// Mix `speech` with `noise_segment` at exact active-speech SNR (`snr_db`),
/// soft-clipping peaks into `[-1, 1]`.
pub fn mixAtSnr(
    allocator: std.mem.Allocator,
    speech: []const f32,
    noise_segment: []const f32,
    snr_db: f32,
) !MixResult {
    std.debug.assert(noise_segment.len >= speech.len);

    const active = measureActiveSpeech(speech);
    const noise_slice = noise_segment[0..speech.len];
    const noise_rms_raw = rmsOf(noise_slice);

    const target_noise_rms = active.active_rms * std.math.pow(f32, 10.0, -snr_db / 20.0);
    const scale: f32 = if (noise_rms_raw > 1e-8) target_noise_rms / noise_rms_raw else 0.0;

    const mixed = try allocator.alloc(f32, speech.len);
    errdefer allocator.free(mixed);

    var soft_clipped: usize = 0;
    for (speech, 0..) |sp, i| {
        const sc = softClip(sp + noise_slice[i] * scale);
        mixed[i] = sc.y;
        if (sc.clipped) soft_clipped += 1;
    }

    const scaled_noise_rms = noise_rms_raw * scale;
    const achieved_snr_db: f32 = if (scaled_noise_rms > 1e-9 and active.active_rms > 1e-9)
        20.0 * std.math.log10(active.active_rms / scaled_noise_rms)
    else
        99.0;

    return .{
        .samples = mixed,
        .speech_active_rms = active.active_rms,
        .noise_rms_raw = noise_rms_raw,
        .noise_scale = scale,
        .target_snr_db = snr_db,
        .achieved_snr_db = achieved_snr_db,
        .soft_clipped_samples = soft_clipped,
    };
}

/// Stable FNV-1a 64-bit hash for deterministic per-(clip, env, snr) seeds.
pub fn hashSeed(a: []const u8, b: []const u8, tag: i32) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (a) |c| {
        h ^= c;
        h *%= 0x100000001b3;
    }
    h ^= 0xff;
    h *%= 0x100000001b3;
    for (b) |c| {
        h ^= c;
        h *%= 0x100000001b3;
    }
    const tag_u: u64 = @bitCast(@as(i64, tag));
    h ^= tag_u;
    h *%= 0x100000001b3;
    return h;
}

// =============================================================================
// Unit tests
// =============================================================================

test "all procedural environments are deterministic, finite, and near nominal RMS" {
    const allocator = std.testing.allocator;
    const n = sample_rate * 2; // 2 s

    for (all_envs) |env| {
        const a = try generateEnv(allocator, env, n, 42);
        defer allocator.free(a);
        const b = try generateEnv(allocator, env, n, 42);
        defer allocator.free(b);

        try std.testing.expectEqualSlices(f32, a, b);
        for (a) |s| {
            try std.testing.expect(std.math.isFinite(s));
            try std.testing.expect(@abs(s) <= 1.0);
        }
        const r = rmsOf(a);
        try std.testing.expectApproxEqAbs(nominal_pure_noise_rms, r, 0.006);
    }
}

test "measureActiveSpeech ignores leading and trailing silence" {
    // 3 s buffer: 1 s silence, 1 s 0.2-amplitude sine (RMS = 0.2 / sqrt(2) ~= 0.1414), 1 s silence.
    const n = sample_rate * 3;
    const buf = try std.testing.allocator.alloc(f32, n);
    defer std.testing.allocator.free(buf);
    @memset(buf, 0.0);
    for (sample_rate..sample_rate * 2) |i| {
        const t = @as(f32, @floatFromInt(i)) / sample_rate_f;
        buf[i] = 0.2 * @sin(2.0 * std.math.pi * 440.0 * t);
    }

    const info = measureActiveSpeech(buf);
    const expected_rms: f32 = 0.2 / std.math.sqrt2;
    try std.testing.expectApproxEqAbs(expected_rms, info.active_rms, 0.005);
    try std.testing.expect(info.active_start >= sample_rate - 320 and info.active_start <= sample_rate + 320);
    try std.testing.expect(info.active_end >= sample_rate * 2 - 320 and info.active_end <= sample_rate * 2 + 320);
}

test "mixAtSnr achieves exact target SNR across +15, +10, +5, 0 dB" {
    const allocator = std.testing.allocator;
    const n = sample_rate * 2;
    const speech = try allocator.alloc(f32, n);
    defer allocator.free(speech);
    @memset(speech, 0.0);
    for (8000..24000) |i| {
        const t = @as(f32, @floatFromInt(i)) / sample_rate_f;
        speech[i] = 0.18 * @sin(2.0 * std.math.pi * 350.0 * t);
    }

    const bed = try generateEnv(allocator, .cafe, n, 12345);
    defer allocator.free(bed);

    const snrs = [_]f32{ 15.0, 10.0, 5.0, 0.0 };
    for (snrs) |snr| {
        const mix = try mixAtSnr(allocator, speech, bed, snr);
        defer mix.deinit(allocator);
        try std.testing.expectApproxEqAbs(snr, mix.achieved_snr_db, 0.05);
        for (mix.samples) |s| {
            try std.testing.expect(std.math.isFinite(s));
            try std.testing.expect(@abs(s) <= 1.0);
        }
    }
}

test "tileNoise wraps circularly with deterministic offsets" {
    const allocator = std.testing.allocator;
    var src: [1000]f32 = undefined;
    for (&src, 0..) |*s, i| s.* = @as(f32, @floatFromInt(i)) / 1000.0;

    const t1 = try tileNoise(allocator, &src, 2500, 999);
    defer allocator.free(t1);
    const t2 = try tileNoise(allocator, &src, 2500, 999);
    defer allocator.free(t2);
    const t3 = try tileNoise(allocator, &src, 2500, 1000);
    defer allocator.free(t3);

    try std.testing.expectEqualSlices(f32, t1, t2);
    try std.testing.expect(!std.mem.eql(f32, t1, t3));
}
