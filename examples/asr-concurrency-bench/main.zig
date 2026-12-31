//! Real-audio quality/latency comparison and multi-thread shared-weight
//! concurrency + RSS stress benchmark for TinyASR and Whisper.
//!
//! Run via:
//!   zig build bench-asr -Doptimize=ReleaseFast -- [--mode=all|snippets|tinyasr-conc|whisper-conc] [--whisper-cpu|--whisper-gpu]

const std = @import("std");
const asr = @import("asr");

extern fn whispy_bench_rss_bytes() u64;

const sample_rate: f64 = 16000.0;

const Mode = enum { all, snippets, tinyasr_conc, whisper_conc };

fn currentRssBytes() u64 {
    return whispy_bench_rss_bytes();
}

fn mib(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
}

fn nowNs(io: std.Io) i128 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn msSince(io: std.Io, start_ns: i128) f64 {
    return @as(f64, @floatFromInt(nowNs(io) - start_ns)) / 1_000_000.0;
}

const Snippet = struct {
    name: []u8,
    prompt: []u8,
    whisper_speech: bool,
    samples: []f32,

    fn deinit(self: *Snippet, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.prompt);
        gpa.free(self.samples);
    }
};

fn decodePcmWav16(gpa: std.mem.Allocator, bytes: []const u8) ![]f32 {
    if (bytes.len < 44 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) {
        return error.InvalidWav;
    }
    var pos: usize = 12;
    var bits_per_sample: u16 = 16;
    var channels: u16 = 1;
    var fmt_code: u16 = 1;
    var data_slice: ?[]const u8 = null;

    while (pos + 8 <= bytes.len) {
        const chunk_id = bytes[pos .. pos + 4];
        const chunk_size = std.mem.readInt(u32, bytes[pos + 4 .. pos + 8][0..4], .little);
        const body_start = pos + 8;
        const body_end = @min(bytes.len, body_start + chunk_size);
        if (std.mem.eql(u8, chunk_id, "fmt ") and body_end - body_start >= 16) {
            fmt_code = std.mem.readInt(u16, bytes[body_start .. body_start + 2][0..2], .little);
            channels = std.mem.readInt(u16, bytes[body_start + 2 .. body_start + 4][0..2], .little);
            bits_per_sample = std.mem.readInt(u16, bytes[body_start + 14 .. body_start + 16][0..2], .little);
        } else if (std.mem.eql(u8, chunk_id, "data")) {
            data_slice = bytes[body_start..body_end];
        }
        pos = body_start + chunk_size + (chunk_size & 1);
    }

    const data = data_slice orelse return error.MissingWavData;
    const ch: usize = @max(channels, 1);
    if (fmt_code == 1 and bits_per_sample == 16) {
        const total_frames = data.len / (2 * ch);
        const out = try gpa.alloc(f32, total_frames);
        for (0..total_frames) |f| {
            var acc: f32 = 0;
            for (0..ch) |c| {
                const off = (f * ch + c) * 2;
                const s = std.mem.readInt(i16, data[off .. off + 2][0..2], .little);
                acc += @as(f32, @floatFromInt(s)) / 32768.0;
            }
            out[f] = acc / @as(f32, @floatFromInt(ch));
        }
        return out;
    } else if (fmt_code == 3 and bits_per_sample == 32) {
        const total_frames = data.len / (4 * ch);
        const out = try gpa.alloc(f32, total_frames);
        for (0..total_frames) |f| {
            var acc: f32 = 0;
            for (0..ch) |c| {
                const off = (f * ch + c) * 4;
                const bits = std.mem.readInt(u32, data[off .. off + 4][0..4], .little);
                acc += @bitCast(bits);
            }
            out[f] = acc / @as(f32, @floatFromInt(ch));
        }
        return out;
    }
    return error.UnsupportedWavFormat;
}

fn loadRecordingRaw(gpa: std.mem.Allocator, io: std.Io) ![]f32 {
    return loadRawF32(gpa, io, "recording.raw") catch
        loadRawF32(gpa, io, "../../recording.raw");
}

fn loadRawF32(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]f32 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024));
    defer gpa.free(bytes);
    const n = bytes.len / 4;
    const out = try gpa.alloc(f32, n);
    for (0..n) |i| {
        const bits = std.mem.readInt(u32, bytes[i * 4 .. i * 4 + 4][0..4], .little);
        out[i] = @bitCast(bits);
    }
    return out;
}

fn loadSnippets(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) !std.ArrayListUnmanaged(Snippet) {
    var list: std.ArrayListUnmanaged(Snippet) = .empty;
    errdefer {
        for (list.items) |*s| s.deinit(gpa);
        list.deinit(gpa);
    }

    var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var names: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name[0 .. entry.name.len - 5]));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    for (names.items) |stem| {
        const json_path = try std.fmt.allocPrint(gpa, "{s}/{s}.json", .{ dir_path, stem });
        defer gpa.free(json_path);
        const wav_path = try std.fmt.allocPrint(gpa, "{s}/{s}.wav", .{ dir_path, stem });
        defer gpa.free(wav_path);

        const json_bytes = try std.Io.Dir.cwd().readFileAlloc(io, json_path, gpa, .limited(256 * 1024));
        defer gpa.free(json_bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, json_bytes, .{});
        defer parsed.deinit();

        const obj = parsed.value.object;
        const prompt = if (obj.get("label")) |v|
            if (v == .string) v.string else ""
        else if (obj.get("prompt")) |v|
            if (v == .string) v.string else ""
        else
            "";
        const whisper_speech = if (obj.get("whisper")) |v| (v == .bool and v.bool) else false;

        const wav_bytes = try std.Io.Dir.cwd().readFileAlloc(io, wav_path, gpa, .limited(16 * 1024 * 1024));
        defer gpa.free(wav_bytes);
        const samples = try decodePcmWav16(gpa, wav_bytes);

        try list.append(gpa, .{
            .name = try gpa.dupe(u8, stem),
            .prompt = try gpa.dupe(u8, prompt),
            .whisper_speech = whisper_speech,
            .samples = samples,
        });
    }
    return list;
}

/// Peak-normalize low-amplitude clips (matches App.zig's offline path for quiet
/// whispered Bluetooth audio so we compare ASR quality fairly).
fn peakNormalize(gpa: std.mem.Allocator, samples: []const f32) ![]f32 {
    const out = try gpa.dupe(f32, samples);
    var peak: f32 = 0.0;
    for (out) |s| peak = @max(peak, @abs(s));
    if (peak > 1e-4 and peak < 0.5) {
        const gain: f32 = @min(0.8 / peak, 10.0);
        for (out) |*s| s.* = std.math.clamp(s.* * gain, -1.0, 1.0);
    }
    return out;
}

fn normalizeWords(gpa: std.mem.Allocator, text: []const u8) !std.ArrayListUnmanaged([]u8) {
    var words: std.ArrayListUnmanaged([]u8) = .empty;
    var cur: std.ArrayListUnmanaged(u8) = .empty;
    defer cur.deinit(gpa);
    for (text) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '\'') {
            try cur.append(gpa, std.ascii.toLower(ch));
        } else if (cur.items.len > 0) {
            try words.append(gpa, try cur.toOwnedSlice(gpa));
        }
    }
    if (cur.items.len > 0) {
        try words.append(gpa, try cur.toOwnedSlice(gpa));
    }
    return words;
}

fn wordErrors(gpa: std.mem.Allocator, ref_text: []const u8, hyp_text: []const u8) !struct { edits: usize, ref_words: usize } {
    var ref = try normalizeWords(gpa, ref_text);
    defer {
        for (ref.items) |w| gpa.free(w);
        ref.deinit(gpa);
    }
    var hyp = try normalizeWords(gpa, hyp_text);
    defer {
        for (hyp.items) |w| gpa.free(w);
        hyp.deinit(gpa);
    }
    const m = ref.items.len;
    const n = hyp.items.len;
    var dp = try gpa.alloc(usize, (m + 1) * (n + 1));
    defer gpa.free(dp);
    for (0..m + 1) |i| dp[i * (n + 1)] = i;
    for (0..n + 1) |j| dp[j] = j;
    for (1..m + 1) |i| {
        for (1..n + 1) |j| {
            const cost: usize = if (std.mem.eql(u8, ref.items[i - 1], hyp.items[j - 1])) 0 else 1;
            const del = dp[(i - 1) * (n + 1) + j] + 1;
            const ins = dp[i * (n + 1) + (j - 1)] + 1;
            const sub = dp[(i - 1) * (n + 1) + (j - 1)] + cost;
            dp[i * (n + 1) + j] = @min(del, @min(ins, sub));
        }
    }
    return .{ .edits = dp[m * (n + 1) + n], .ref_words = m };
}

fn runSnippetsComparison(
    gpa: std.mem.Allocator,
    io: std.Io,
    stdout: *std.Io.Writer,
    home: []const u8,
    whisper_gpu: bool,
) !void {
    const tinyasr_path = try std.fmt.allocPrint(gpa, "{s}/.whispy/models/en-ru-uk.tzf", .{home});
    defer gpa.free(tinyasr_path);
    const whisper_path = try std.fmt.allocPrint(gpa, "{s}/.whispy/models/ggml-large-v3-turbo.bin", .{home});
    defer gpa.free(whisper_path);
    const snippets_dir = try std.fmt.allocPrint(gpa, "{s}/.whispy/snippets", .{home});
    defer gpa.free(snippets_dir);

    var snippets = try loadSnippets(gpa, io, snippets_dir);
    defer {
        for (snippets.items) |*s| s.deinit(gpa);
        snippets.deinit(gpa);
    }
    const recording_raw = loadRecordingRaw(gpa, io) catch null;
    defer if (recording_raw) |r| gpa.free(r);

    try stdout.print("\n=== 1. REAL SNIPPETS & STREAMING COMPARISON (TinyASR vs Whisper) ===\n", .{});
    const rss_before = currentRssBytes();
    const t_ta_load = nowNs(io);
    var tinyasr = try asr.TinyAsrAdapter.init(gpa, .{
        .model_path = tinyasr_path,
        .language = "en",
        .n_threads = 0, // Apple GCD auto perf cores
    });
    defer tinyasr.deinit();
    const ta_load_ms = msSince(io, t_ta_load);
    const rss_after_ta = currentRssBytes();
    try stdout.print("TinyASR loaded in {d:.1} ms (chunk_ms={d}, threads={d}, RSS={d:.1} MiB, delta=+{d:.1} MiB)\n", .{
        ta_load_ms,
        tinyasr.chunkMs(),
        tinyasr.n_threads,
        mib(rss_after_ta),
        mib(if (rss_after_ta > rss_before) rss_after_ta - rss_before else 0),
    });

    const t_wh_load = nowNs(io);
    var whisper = try asr.WhisperCppAdapter.init(gpa, .{
        .model_path = whisper_path,
        .language = "en",
        .n_threads = 4,
        .use_gpu = whisper_gpu,
        .vad_enabled = false,
    });
    defer whisper.deinit();
    const wh_load_ms = msSince(io, t_wh_load);
    const rss_after_wh = currentRssBytes();
    try stdout.print("Whisper loaded in {d:.1} ms (gpu={}, RSS={d:.1} MiB, delta=+{d:.1} MiB)\n\n", .{
        wh_load_ms,
        whisper_gpu,
        mib(rss_after_wh),
        mib(if (rss_after_wh > rss_after_ta) rss_after_wh - rss_after_ta else 0),
    });

    var ta_edits: usize = 0;
    var ta_vad15_edits: usize = 0;
    var wh_edits: usize = 0;
    var total_ref_words: usize = 0;
    var ta_exact: usize = 0;
    var ta_vad15_exact: usize = 0;
    var wh_exact: usize = 0;
    var ta_total_ms: f64 = 0;
    var ta_vad15_total_ms: f64 = 0;
    var wh_total_ms: f64 = 0;
    var total_audio_s: f64 = 0;

    try stdout.print("{s:<22} | {s:<6} | {s:<18} | {s:<24} | {s:<24} | {s:<24}\n", .{
        "Snippet", "Mode", "Expected", "TinyASR def (ms)", "TinyASR 0.15/0.10 (ms)", "Whisper (ms)",
    });
    try stdout.print("{s}\n", .{"-" ** 133});

    for (snippets.items) |sn| {
        const norm = try peakNormalize(gpa, sn.samples);
        defer gpa.free(norm);
        const dur_s = @as(f64, @floatFromInt(norm.len)) / sample_rate;
        total_audio_s += dur_s;

        tinyasr.setVadThresholds(0.0, 0.0);
        const t0 = nowNs(io);
        var ta_rec = try tinyasr.transcribeDetailed(norm, .{ .language = "en", .timestamps = true });
        defer ta_rec.deinit();
        const ta_ms = msSince(io, t0);
        ta_total_ms += ta_ms;

        tinyasr.setVadThresholds(0.15, 0.10);
        const t0b = nowNs(io);
        var ta15_rec = try tinyasr.transcribeDetailed(norm, .{ .language = "en", .timestamps = true });
        defer ta15_rec.deinit();
        const ta15_ms = msSince(io, t0b);
        ta_vad15_total_ms += ta15_ms;
        tinyasr.setVadThresholds(0.0, 0.0);

        const t1 = nowNs(io);
        var wh_rec = try whisper.transcribeDetailed(norm, .{ .language = "en" });
        defer wh_rec.deinit();
        const wh_ms = msSince(io, t1);
        wh_total_ms += wh_ms;

        const ta_trim = std.mem.trim(u8, ta_rec.text, " \t\r\n");
        const ta15_trim = std.mem.trim(u8, ta15_rec.text, " \t\r\n");
        const wh_trim = std.mem.trim(u8, wh_rec.text, " \t\r\n");

        const ta_we = try wordErrors(gpa, sn.prompt, ta_trim);
        const ta15_we = try wordErrors(gpa, sn.prompt, ta15_trim);
        const wh_we = try wordErrors(gpa, sn.prompt, wh_trim);
        ta_edits += ta_we.edits;
        ta_vad15_edits += ta15_we.edits;
        wh_edits += wh_we.edits;
        total_ref_words += ta_we.ref_words;
        if (ta_we.edits == 0) ta_exact += 1;
        if (ta15_we.edits == 0) ta_vad15_exact += 1;
        if (wh_we.edits == 0) wh_exact += 1;

        try stdout.print("{s:<22} | {s:<6} | {s:<18} | {s:<16} ({d:>5.1}) | {s:<16} ({d:>5.1}) | {s:<16} ({d:>5.1})\n", .{
            sn.name,
            if (sn.whisper_speech) "whisp" else "normal",
            sn.prompt,
            ta_trim,
            ta_ms,
            ta15_trim,
            ta15_ms,
            wh_trim,
            wh_ms,
        });
    }

    const ta_wer = 100.0 * @as(f64, @floatFromInt(ta_edits)) / @as(f64, @floatFromInt(@max(total_ref_words, 1)));
    const ta15_wer = 100.0 * @as(f64, @floatFromInt(ta_vad15_edits)) / @as(f64, @floatFromInt(@max(total_ref_words, 1)));
    const wh_wer = 100.0 * @as(f64, @floatFromInt(wh_edits)) / @as(f64, @floatFromInt(@max(total_ref_words, 1)));
    try stdout.print("\n12-Snippet Summary ({d:.2} s audio total, {d} ref words):\n", .{ total_audio_s, total_ref_words });
    try stdout.print("  TinyASR (default VAD):  WER={d:.1}% ({d}/{d} edits), exact={d}/{d}, mean={d:.1} ms ({d:.1}x RT)\n", .{
        ta_wer,
        ta_edits,
        total_ref_words,
        ta_exact,
        snippets.items.len,
        ta_total_ms / @as(f64, @floatFromInt(snippets.items.len)),
        total_audio_s / (ta_total_ms / 1000.0),
    });
    try stdout.print("  TinyASR (0.15/0.10):    WER={d:.1}% ({d}/{d} edits), exact={d}/{d}, mean={d:.1} ms ({d:.1}x RT)\n", .{
        ta15_wer,
        ta_vad15_edits,
        total_ref_words,
        ta_vad15_exact,
        snippets.items.len,
        ta_vad15_total_ms / @as(f64, @floatFromInt(snippets.items.len)),
        total_audio_s / (ta_vad15_total_ms / 1000.0),
    });
    try stdout.print("  Whisper:                WER={d:.1}% ({d}/{d} edits), exact={d}/{d}, mean={d:.1} ms ({d:.1}x RT)\n", .{
        wh_wer,
        wh_edits,
        total_ref_words,
        wh_exact,
        snippets.items.len,
        wh_total_ms / @as(f64, @floatFromInt(snippets.items.len)),
        total_audio_s / (wh_total_ms / 1000.0),
    });

    if (recording_raw) |raw| {
        const dur_s = @as(f64, @floatFromInt(raw.len)) / sample_rate;
        const t0 = nowNs(io);
        var ta_rec = try tinyasr.transcribeDetailed(raw, .{ .language = "en", .timestamps = true });
        defer ta_rec.deinit();
        const ta_ms = msSince(io, t0);

        const t1 = nowNs(io);
        var wh_rec = try whisper.transcribeDetailed(raw, .{ .language = "en" });
        defer wh_rec.deinit();
        const wh_ms = msSince(io, t1);

        try stdout.print("\nrecording.raw ({d:.2} s):\n", .{dur_s});
        try stdout.print("  TinyASR ({d:.1} ms, {d:.1}x RT, {d} timed words): {s}\n", .{
            ta_ms, dur_s / (ta_ms / 1000.0), ta_rec.segments.len, ta_rec.text,
        });
        try stdout.print("  Whisper ({d:.1} ms, {d:.1}x RT): {s}\n", .{
            wh_ms, dur_s / (wh_ms / 1000.0), std.mem.trim(u8, wh_rec.text, " \t\r\n"),
        });

        // Exercise TinyASR true streaming session + EOU events on recording.raw
        var session = try tinyasr.openSession(gpa, .{ .language = "en" });
        defer session.deinit();
        const chunk_samples: usize = 2560; // 160 ms chunks
        var partial_events: usize = 0;
        var commit_events: usize = 0;
        var eou_events: usize = 0;
        var first_partial_chunk_ms: ?usize = null;
        const st_start = nowNs(io);
        var offset: usize = 0;
        while (offset < raw.len) : (offset += chunk_samples) {
            const end = @min(offset + chunk_samples, raw.len);
            const upd = try session.pushPcm(raw[offset..end]);
            if (upd.had_partial) {
                partial_events += 1;
                if (first_partial_chunk_ms == null and (upd.open_text.len > 0 or upd.tail_text.len > 0)) {
                    first_partial_chunk_ms = @intFromFloat(@as(f64, @floatFromInt(end)) / sample_rate * 1000.0);
                }
            }
            if (upd.had_commit) commit_events += 1;
            if (upd.had_eou) eou_events += 1;
        }
        const fin = try session.finish();
        if (fin.had_commit) commit_events += 1;
        if (fin.had_eou) eou_events += 1;
        const st_ms = msSince(io, st_start);
        var st_rec = try session.toRecognition(gpa);
        defer st_rec.deinit();
        try stdout.print("  TinyASR Streaming (160ms chunks): total_compute={d:.1} ms ({d:.1}x RT), first_partial_at={?d}ms audio, partials={d}, commits={d}, eou_events={d}, last_eou_p={?d:.3}\n", .{
            st_ms,
            dur_s / (st_ms / 1000.0),
            first_partial_chunk_ms,
            partial_events,
            commit_events,
            eou_events,
            if (fin.latest_eou) |e| e.probability else null,
        });
        try stdout.print("  TinyASR Streaming text: {s}\n", .{st_rec.text});
    }
    try stdout.flush();
}

const LatencyStats = struct {
    mean_ms: f64,
    p95_ms: f64,
};

fn computeStats(gpa: std.mem.Allocator, values: []const f64) !LatencyStats {
    const sorted = try gpa.dupe(f64, values);
    defer gpa.free(sorted);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    var sum: f64 = 0;
    for (sorted) |v| sum += v;
    const idx = @min(sorted.len - 1, @as(usize, @intFromFloat(@ceil(0.95 * @as(f64, @floatFromInt(sorted.len))))) -| 1);
    return .{
        .mean_ms = sum / @as(f64, @floatFromInt(sorted.len)),
        .p95_ms = sorted[idx],
    };
}

fn runTinyAsrConcurrency(
    gpa: std.mem.Allocator,
    io: std.Io,
    stdout: *std.Io.Writer,
    home: []const u8,
) !void {
    const tinyasr_path = try std.fmt.allocPrint(gpa, "{s}/.whispy/models/en-ru-uk.tzf", .{home});
    defer gpa.free(tinyasr_path);
    const samples = try loadRecordingRaw(gpa, io);
    defer gpa.free(samples);
    const clip_s = @as(f64, @floatFromInt(samples.len)) / sample_rate;

    try stdout.print("\n=== 2. TINYASR SHARED-WEIGHT CONCURRENCY & RSS STRESS (1 / 2 / 4 / 8 threads) ===\n", .{});
    const rss_base = currentRssBytes();
    var adapter = try asr.TinyAsrAdapter.init(gpa, .{
        .model_path = tinyasr_path,
        .language = "en",
        .n_threads = 0, // Apple GCD dispatch_apply_f
    });
    defer adapter.deinit();

    // Baseline single-thread output for determinism/data-race verification.
    var baseline_rec = try adapter.transcribeDetailedShared(gpa, samples, .{ .language = "en" });
    defer baseline_rec.deinit();
    const rss_loaded = currentRssBytes();
    try stdout.print("TinyASR loaded (GCD threads={d}): RSS_base={d:.1} MiB -> RSS_loaded={d:.1} MiB (clip={d:.2} s)\n", .{
        adapter.n_threads, mib(rss_base), mib(rss_loaded), clip_s,
    });

    const thread_counts = [_]usize{ 1, 2, 4, 8 };
    const iters_per_thread: usize = 3;
    var rss_1: u64 = 0;
    var rss_8: u64 = 0;

    for (thread_counts) |n_threads| {
        const WorkerCtx = struct {
            adapter: *const asr.TinyAsrAdapter,
            io: std.Io,
            samples: []const f32,
            expected: []const u8,
            latencies: []f64,
            mismatch: *std.atomic.Value(usize),
            failed: *std.atomic.Value(usize),
        };
        const total_jobs = n_threads * iters_per_thread;
        const all_latencies = try gpa.alloc(f64, total_jobs);
        defer gpa.free(all_latencies);
        var mismatch = std.atomic.Value(usize).init(0);
        var failed = std.atomic.Value(usize).init(0);

        const threads = try gpa.alloc(std.Thread, n_threads);
        defer gpa.free(threads);
        const ctxs = try gpa.alloc(WorkerCtx, n_threads);
        defer gpa.free(ctxs);

        const wall_start = nowNs(io);
        for (0..n_threads) |t| {
            ctxs[t] = .{
                .adapter = &adapter,
                .io = io,
                .samples = samples,
                .expected = baseline_rec.text,
                .latencies = all_latencies[t * iters_per_thread .. (t + 1) * iters_per_thread],
                .mismatch = &mismatch,
                .failed = &failed,
            };
            threads[t] = try std.Thread.spawn(.{}, struct {
                fn run(ctx: *WorkerCtx) void {
                    const alloc = std.heap.c_allocator;
                    for (ctx.latencies) |*slot| {
                        const t0 = nowNs(ctx.io);
                        var rec = ctx.adapter.transcribeDetailedShared(alloc, ctx.samples, .{ .language = "en" }) catch {
                            _ = ctx.failed.fetchAdd(1, .monotonic);
                            slot.* = 0;
                            continue;
                        };
                        defer rec.deinit();
                        slot.* = msSince(ctx.io, t0);
                        if (!std.mem.eql(u8, rec.text, ctx.expected)) {
                            _ = ctx.mismatch.fetchAdd(1, .monotonic);
                        }
                    }
                }
            }.run, .{&ctxs[t]});
        }
        for (threads) |th| th.join();
        const wall_ms = msSince(io, wall_start);
        const rss_now = currentRssBytes();
        if (n_threads == 1) rss_1 = rss_now;
        if (n_threads == 8) rss_8 = rss_now;

        const stats = try computeStats(gpa, all_latencies);
        const agg_audio_s = clip_s * @as(f64, @floatFromInt(total_jobs));
        const agg_xrt = agg_audio_s / (wall_ms / 1000.0);

        try stdout.print("  T={d}: {d} jobs in {d:.1} ms | agg={d:.1} audio-s/s | stream mean={d:.1} ms p95={d:.1} ms | RSS={d:.1} MiB | errors={d} mismatches={d}\n", .{
            n_threads,
            total_jobs,
            wall_ms,
            agg_xrt,
            stats.mean_ms,
            stats.p95_ms,
            mib(rss_now),
            failed.load(.acquire),
            mismatch.load(.acquire),
        });
        if (failed.load(.acquire) != 0 or mismatch.load(.acquire) != 0) {
            return error.ConcurrencyCheckFailed;
        }
    }

    if (rss_1 > 0 and rss_8 > 0) {
        try stdout.print("  TinyASR RSS scaling: RSS(1)={d:.1} MiB, RSS(8)={d:.1} MiB, ratio RSS(8)/RSS(1)={d:.3}x\n", .{
            mib(rss_1), mib(rss_8), @as(f64, @floatFromInt(rss_8)) / @as(f64, @floatFromInt(rss_1)),
        });
    }
    try stdout.flush();
}

fn runWhisperConcurrency(
    gpa: std.mem.Allocator,
    io: std.Io,
    stdout: *std.Io.Writer,
    home: []const u8,
    use_gpu: bool,
) !void {
    const whisper_path = try std.fmt.allocPrint(gpa, "{s}/.whispy/models/ggml-large-v3-turbo.bin", .{home});
    defer gpa.free(whisper_path);
    // Use one real 2.5s snippet for fast 1/2/4/8 multi-thread stress
    const snippets_dir = try std.fmt.allocPrint(gpa, "{s}/.whispy/snippets", .{home});
    defer gpa.free(snippets_dir);
    var snippets = try loadSnippets(gpa, io, snippets_dir);
    defer {
        for (snippets.items) |*s| s.deinit(gpa);
        snippets.deinit(gpa);
    }
    const samples = try peakNormalize(gpa, snippets.items[0].samples);
    defer gpa.free(samples);
    const clip_s = @as(f64, @floatFromInt(samples.len)) / sample_rate;

    try stdout.print("\n=== 3. WHISPER SHARED-WEIGHT CONCURRENCY & RSS STRESS (gpu={}, 1 / 2 / 4 / 8 threads) ===\n", .{use_gpu});
    const rss_base = currentRssBytes();
    var adapter = try asr.WhisperCppAdapter.init(gpa, .{
        .model_path = whisper_path,
        .language = "en",
        .n_threads = 2,
        .use_gpu = use_gpu,
        .vad_enabled = false,
    });
    defer adapter.deinit();

    var base_sess = try adapter.createSharedSession(gpa, 2);
    defer base_sess.deinit();
    var base_rec = try base_sess.transcribeDetailed(samples, .{ .language = "en" });
    defer base_rec.deinit();
    const rss_loaded = currentRssBytes();
    try stdout.print("Whisper loaded (gpu={}): RSS_base={d:.1} MiB -> RSS_loaded={d:.1} MiB (clip={d:.2} s, baseline=\"{s}\")\n", .{
        use_gpu, mib(rss_base), mib(rss_loaded), clip_s, std.mem.trim(u8, base_rec.text, " \t\r\n"),
    });

    const thread_counts = [_]usize{ 1, 2, 4, 8 };
    const iters_per_thread: usize = 2;
    var rss_1: u64 = 0;
    var rss_8: u64 = 0;

    for (thread_counts) |n_threads| {
        const WorkerCtx = struct {
            adapter: *const asr.WhisperCppAdapter,
            io: std.Io,
            samples: []const f32,
            expected: []const u8,
            per_stream_threads: u32,
            latencies: []f64,
            mismatch: *std.atomic.Value(usize),
            failed: *std.atomic.Value(usize),
        };
        const total_jobs = n_threads * iters_per_thread;
        const all_latencies = try gpa.alloc(f64, total_jobs);
        defer gpa.free(all_latencies);
        var mismatch = std.atomic.Value(usize).init(0);
        var failed = std.atomic.Value(usize).init(0);

        const threads = try gpa.alloc(std.Thread, n_threads);
        defer gpa.free(threads);
        const ctxs = try gpa.alloc(WorkerCtx, n_threads);
        defer gpa.free(ctxs);

        const per_stream_threads: u32 = if (n_threads <= 2) 4 else if (n_threads == 4) 2 else 1;
        const wall_start = nowNs(io);
        for (0..n_threads) |t| {
            ctxs[t] = .{
                .adapter = &adapter,
                .io = io,
                .samples = samples,
                .expected = base_rec.text,
                .per_stream_threads = per_stream_threads,
                .latencies = all_latencies[t * iters_per_thread .. (t + 1) * iters_per_thread],
                .mismatch = &mismatch,
                .failed = &failed,
            };
            threads[t] = try std.Thread.spawn(.{}, struct {
                fn run(ctx: *WorkerCtx) void {
                    const alloc = std.heap.c_allocator;
                    var sess = ctx.adapter.createSharedSession(alloc, ctx.per_stream_threads) catch {
                        _ = ctx.failed.fetchAdd(ctx.latencies.len, .monotonic);
                        return;
                    };
                    defer sess.deinit();
                    for (ctx.latencies) |*slot| {
                        const t0 = nowNs(ctx.io);
                        var rec = sess.transcribeDetailed(ctx.samples, .{ .language = "en" }) catch {
                            _ = ctx.failed.fetchAdd(1, .monotonic);
                            slot.* = 0;
                            continue;
                        };
                        defer rec.deinit();
                        slot.* = msSince(ctx.io, t0);
                        if (!std.mem.eql(u8, rec.text, ctx.expected)) {
                            _ = ctx.mismatch.fetchAdd(1, .monotonic);
                        }
                    }
                }
            }.run, .{&ctxs[t]});
        }
        for (threads) |th| th.join();
        const wall_ms = msSince(io, wall_start);
        const rss_now = currentRssBytes();
        if (n_threads == 1) rss_1 = rss_now;
        if (n_threads == 8) rss_8 = rss_now;

        const stats = try computeStats(gpa, all_latencies);
        const agg_audio_s = clip_s * @as(f64, @floatFromInt(total_jobs));
        const agg_xrt = agg_audio_s / (wall_ms / 1000.0);

        try stdout.print("  T={d} (t_per_stream={d}): {d} jobs in {d:.1} ms | agg={d:.2} audio-s/s | stream mean={d:.1} ms p95={d:.1} ms | RSS={d:.1} MiB | errors={d} mismatches={d}\n", .{
            n_threads,
            per_stream_threads,
            total_jobs,
            wall_ms,
            agg_xrt,
            stats.mean_ms,
            stats.p95_ms,
            mib(rss_now),
            failed.load(.acquire),
            mismatch.load(.acquire),
        });
        if (failed.load(.acquire) != 0 or mismatch.load(.acquire) != 0) {
            return error.ConcurrencyCheckFailed;
        }
    }

    if (rss_1 > 0 and rss_8 > 0) {
        try stdout.print("  Whisper Shared-Weight RSS scaling: RSS(1)={d:.1} MiB, RSS(8)={d:.1} MiB, ratio RSS(8)/RSS(1)={d:.3}x\n", .{
            mib(rss_1), mib(rss_8), @as(f64, @floatFromInt(rss_8)) / @as(f64, @floatFromInt(rss_1)),
        });
    }
    try stdout.flush();
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    var mode: Mode = .all;
    var whisper_gpu: bool = true;
    var whisper_conc_gpu: bool = false; // CPU default for safe concurrent whisper_full_with_state; override with --whisper-conc-gpu

    const args = try init.minimal.args.toSlice(arena);
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--mode=snippets")) {
            mode = .snippets;
        } else if (std.mem.eql(u8, arg, "--mode=tinyasr-conc")) {
            mode = .tinyasr_conc;
        } else if (std.mem.eql(u8, arg, "--mode=whisper-conc")) {
            mode = .whisper_conc;
        } else if (std.mem.eql(u8, arg, "--mode=all")) {
            mode = .all;
        } else if (std.mem.eql(u8, arg, "--whisper-cpu")) {
            whisper_gpu = false;
            whisper_conc_gpu = false;
        } else if (std.mem.eql(u8, arg, "--whisper-conc-gpu")) {
            whisper_conc_gpu = true;
        }
    }

    const home = init.environ_map.get("HOME") orelse return error.NoHomeEnv;

    switch (mode) {
        .snippets => try runSnippetsComparison(gpa, io, stdout, home, whisper_gpu),
        .tinyasr_conc => try runTinyAsrConcurrency(gpa, io, stdout, home),
        .whisper_conc => try runWhisperConcurrency(gpa, io, stdout, home, whisper_conc_gpu),
        .all => {
            try runSnippetsComparison(gpa, io, stdout, home, whisper_gpu);
            try runTinyAsrConcurrency(gpa, io, stdout, home);
            try runWhisperConcurrency(gpa, io, stdout, home, whisper_conc_gpu);
        },
    }
}
