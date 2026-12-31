//! Lock-free single-producer single-consumer sample ring.
//!
//! The producer is a real-time audio callback: CoreAudio's AudioQueue thread or
//! the ALSA reader thread. It must never block, never take a mutex, and never
//! allocate, so the ring is fixed-size and overruns drop the oldest audio rather
//! than growing or stalling. Dropped samples are counted, because silently
//! losing audio is worse than knowing you lost it.
//!
//! Synchronization uses monotonic 64-bit positions with acquire/release ordering:
//!   * `write_pos` is owned exclusively by the producer and published with
//!     `.release` after the two-slice atomic slot write completes.
//!   * `read_pos` is advanced by the consumer on read (`.acq_rel` CAS) and by
//!     the producer on overrun (`.acq_rel` CAS) BEFORE overwriting unread slots.
//!     If an overrun happens while the consumer is copying, the consumer's
//!     commit CAS fails and it retries from the updated `read_pos` so corrupted
//!     audio is never returned.
//!   * Sample slots are `std.atomic.Value(u32)` accessed with `.monotonic`
//!     ordering (bit-cast to/from `f32`), so speculative consumer reads that
//!     overlap a producer overrun remain 100% data-race-free under the LLVM/C11
//!     memory model while compiling to plain loads/stores on ARM64 and x86_64.

const std = @import("std");

const Ring = @This();

allocator: std.mem.Allocator,
samples: []std.atomic.Value(u32),
/// Monotonic count of samples published by the producer.
write_pos: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
/// Monotonic count of samples consumed or skipped on overrun.
read_pos: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
/// Samples the producer had to discard because the consumer fell behind.
dropped: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),

pub fn init(allocator: std.mem.Allocator, capacity: usize) !Ring {
    std.debug.assert(capacity > 0);
    const samples = try allocator.alloc(std.atomic.Value(u32), capacity);
    for (samples) |*slot| slot.* = .init(0);
    return .{
        .allocator = allocator,
        .samples = samples,
    };
}

pub fn deinit(self: *Ring) void {
    self.allocator.free(self.samples);
}

inline fn writeSlots(dst: []std.atomic.Value(u32), src: []const f32) void {
    std.debug.assert(dst.len == src.len);
    for (dst, src) |*slot, sample| {
        slot.store(@bitCast(sample), .monotonic);
    }
}

inline fn readSlots(dst: []f32, src: []const std.atomic.Value(u32)) void {
    std.debug.assert(dst.len == src.len);
    for (dst, src) |*out, *slot| {
        out.* = @bitCast(slot.load(.monotonic));
    }
}

/// Producer side. Lock-free and never fails; on overrun the oldest unread
/// samples are dropped before their slots are overwritten.
pub fn write(self: *Ring, incoming: []const f32) void {
    if (incoming.len == 0) return;

    const cap = self.samples.len;

    // A push larger than the whole ring can only keep its tail.
    const source = if (incoming.len > cap) blk: {
        _ = self.dropped.fetchAdd(incoming.len - cap, .release);
        break :blk incoming[incoming.len - cap ..];
    } else incoming;

    const w = self.write_pos.load(.monotonic);
    const new_w = w + source.len;

    // On overrun, advance read_pos BEFORE writing into slots that would
    // overwrite unread audio so any concurrent consumer detects the overwrite
    // on its commit CAS and retries cleanly.
    if (new_w > cap) {
        const min_r = new_w - cap;
        var cur_r = self.read_pos.load(.acquire);
        while (cur_r < min_r) {
            if (self.read_pos.cmpxchgWeak(cur_r, min_r, .acq_rel, .acquire)) |updated| {
                cur_r = updated;
            } else {
                _ = self.dropped.fetchAdd(min_r - cur_r, .release);
                break;
            }
        }
    }

    const start: usize = @intCast(w % cap);
    const first = @min(source.len, cap - start);
    writeSlots(self.samples[start .. start + first], source[0..first]);
    if (source.len > first) {
        writeSlots(self.samples[0 .. source.len - first], source[first..]);
    }

    self.write_pos.store(new_w, .release);
}

/// Consumer side. Copies out up to `out.len` samples, oldest first, and returns
/// how many were written.
pub fn read(self: *Ring, out: []f32) usize {
    if (out.len == 0) return 0;

    const cap = self.samples.len;
    while (true) {
        const r = self.read_pos.load(.acquire);
        const w = self.write_pos.load(.acquire);
        if (w <= r) return 0;

        const avail = w - r;
        if (avail > cap) {
            // Producer overran between loading read_pos and write_pos; r is stale.
            continue;
        }

        const count = @min(out.len, @as(usize, @intCast(avail)));
        const start: usize = @intCast(r % cap);
        const first = @min(count, cap - start);
        readSlots(out[0..first], self.samples[start .. start + first]);
        if (count > first) {
            readSlots(out[first..count], self.samples[0 .. count - first]);
        }

        if (self.read_pos.cmpxchgStrong(r, r + count, .acq_rel, .acquire) == null) {
            return count;
        }
    }
}

pub fn available(self: *Ring) usize {
    const cap = self.samples.len;
    while (true) {
        const r = self.read_pos.load(.acquire);
        const w = self.write_pos.load(.acquire);
        if (w <= r) return 0;
        const diff = w - r;
        if (diff <= cap) return @intCast(diff);
    }
}

pub fn droppedCount(self: *Ring) u64 {
    return self.dropped.load(.acquire);
}

/// Reset the ring. Caller must ensure the producer is stopped.
pub fn clear(self: *Ring) void {
    self.write_pos.store(0, .release);
    self.read_pos.store(0, .release);
    self.dropped.store(0, .release);
}

test "writes and reads in order" {
    var ring = try Ring.init(std.testing.allocator, 8);
    defer ring.deinit();

    ring.write(&[_]f32{ 1, 2, 3 });
    try std.testing.expectEqual(@as(usize, 3), ring.available());

    var out: [4]f32 = undefined;
    try std.testing.expectEqual(@as(usize, 3), ring.read(&out));
    try std.testing.expectEqualSlices(f32, &[_]f32{ 1, 2, 3 }, out[0..3]);
    try std.testing.expectEqual(@as(usize, 0), ring.available());
}

test "reading an empty ring yields nothing" {
    var ring = try Ring.init(std.testing.allocator, 4);
    defer ring.deinit();
    var out: [4]f32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), ring.read(&out));
}

test "wraps around the end of the buffer" {
    var ring = try Ring.init(std.testing.allocator, 4);
    defer ring.deinit();

    ring.write(&[_]f32{ 1, 2, 3 });
    var out: [2]f32 = undefined;
    _ = ring.read(&out); // consume 1,2 -> write_pos=3, read_pos=2
    ring.write(&[_]f32{ 4, 5, 6 }); // wraps

    var rest: [4]f32 = undefined;
    const n = ring.read(&rest);
    try std.testing.expectEqualSlices(f32, &[_]f32{ 3, 4, 5, 6 }, rest[0..n]);
    try std.testing.expectEqual(@as(u64, 0), ring.droppedCount());
}

test "overrun drops the oldest samples and counts them" {
    var ring = try Ring.init(std.testing.allocator, 4);
    defer ring.deinit();

    ring.write(&[_]f32{ 1, 2, 3, 4 });
    ring.write(&[_]f32{ 5, 6 }); // pushes 1,2 out

    try std.testing.expectEqual(@as(u64, 2), ring.droppedCount());
    var out: [4]f32 = undefined;
    const n = ring.read(&out);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualSlices(f32, &[_]f32{ 3, 4, 5, 6 }, out[0..n]);
}

test "a push larger than the ring keeps the newest audio" {
    var ring = try Ring.init(std.testing.allocator, 3);
    defer ring.deinit();

    ring.write(&[_]f32{ 1, 2, 3, 4, 5 });
    try std.testing.expectEqual(@as(u64, 2), ring.droppedCount());

    var out: [3]f32 = undefined;
    const n = ring.read(&out);
    try std.testing.expectEqualSlices(f32, &[_]f32{ 3, 4, 5 }, out[0..n]);
}

test "partial reads leave the remainder in order" {
    var ring = try Ring.init(std.testing.allocator, 8);
    defer ring.deinit();

    ring.write(&[_]f32{ 1, 2, 3, 4, 5 });
    var two: [2]f32 = undefined;
    _ = ring.read(&two);
    try std.testing.expectEqualSlices(f32, &[_]f32{ 1, 2 }, &two);

    var rest: [8]f32 = undefined;
    const n = ring.read(&rest);
    try std.testing.expectEqualSlices(f32, &[_]f32{ 3, 4, 5 }, rest[0..n]);
}

test "clear discards everything including the drop count" {
    var ring = try Ring.init(std.testing.allocator, 2);
    defer ring.deinit();
    ring.write(&[_]f32{ 1, 2, 3 });
    ring.clear();
    try std.testing.expectEqual(@as(usize, 0), ring.available());
    try std.testing.expectEqual(@as(u64, 0), ring.droppedCount());
}

test "survives a concurrent producer and consumer" {
    var ring = try Ring.init(std.testing.allocator, 1024);
    defer ring.deinit();

    const Producer = struct {
        fn run(r: *Ring) void {
            var block: [64]f32 = undefined;
            for (0..200) |i| {
                @memset(&block, @floatFromInt(i % 8));
                r.write(&block);
            }
        }
    };

    const thread = try std.Thread.spawn(.{}, Producer.run, .{&ring});
    var out: [128]f32 = undefined;
    var total: usize = 0;
    for (0..500) |_| total += ring.read(&out);
    thread.join();
    total += ring.read(&out);

    // Exact counts depend on scheduling; the invariant is that nothing is
    // corrupted and every sample is accounted for as either read or dropped.
    try std.testing.expect(total + ring.droppedCount() + ring.available() == 200 * 64);
}

test "lock-free SPSC stress test preserves strict monotonicity and exact accounting" {
    // Non-power-of-two capacity exercises wrap-around slices across every boundary.
    // Small ring (257 samples) forces heavy wrap-around and concurrent overruns.
    const capacity: usize = 257;
    const total_samples: usize = 200_000;

    var ring = try Ring.init(std.testing.allocator, capacity);
    defer ring.deinit();

    var done = std.atomic.Value(bool).init(false);

    const Producer = struct {
        fn run(r: *Ring, finished: *std.atomic.Value(bool)) void {
            var seq: u32 = 1;
            var block: [73]f32 = undefined;
            while (seq <= total_samples) {
                const remaining = total_samples - @as(usize, seq - 1);
                const chunk_len = @min(block.len, remaining);
                for (0..chunk_len) |i| {
                    block[i] = @floatFromInt(seq);
                    seq += 1;
                }
                r.write(block[0..chunk_len]);
            }
            finished.store(true, .release);
        }
    };

    const thread = try std.Thread.spawn(.{}, Producer.run, .{ &ring, &done });

    var out: [61]f32 = undefined;
    var total_read: u64 = 0;
    var prev_val: f32 = 0;

    while (true) {
        const n = ring.read(&out);
        if (n > 0) {
            for (out[0..n]) |sample| {
                // Every sample must be strictly increasing (no reordering, no
                // duplicates, no torn/zero reads from overwritten slots).
                try std.testing.expect(sample > prev_val);
                try std.testing.expect(sample <= @as(f32, @floatFromInt(total_samples)));
                // Values within a single contiguous read must be consecutive integers.
                prev_val = sample;
            }
            for (1..n) |i| {
                try std.testing.expectEqual(out[i - 1] + 1.0, out[i]);
            }
            total_read += n;
        } else if (done.load(.acquire)) {
            const tail = ring.read(&out);
            if (tail == 0) break;
            for (out[0..tail]) |sample| {
                try std.testing.expect(sample > prev_val);
                prev_val = sample;
            }
            for (1..tail) |i| {
                try std.testing.expectEqual(out[i - 1] + 1.0, out[i]);
            }
            total_read += tail;
        } else {
            std.atomic.spinLoopHint();
        }
    }

    thread.join();

    try std.testing.expectEqual(@as(usize, 0), ring.available());
    try std.testing.expectEqual(@as(u64, total_samples), total_read + ring.droppedCount());
    // When producer finishes, the very last sample written must have been read.
    try std.testing.expectEqual(@as(f32, @floatFromInt(total_samples)), prev_val);
}

test "lock-free SPSC steady-state stress test delivers every sample losslessly" {
    const capacity: usize = 8192;
    const total_samples: usize = 100_000;

    var ring = try Ring.init(std.testing.allocator, capacity);
    defer ring.deinit();

    var done = std.atomic.Value(bool).init(false);

    const Producer = struct {
        fn run(r: *Ring, finished: *std.atomic.Value(bool)) void {
            var seq: u32 = 1;
            var block: [64]f32 = undefined;
            while (seq <= total_samples) {
                // Back off gently before exceeding ring capacity to exercise the
                // lossless steady-state path across many wrap-arounds.
                while (r.available() + block.len > capacity) {
                    std.atomic.spinLoopHint();
                }
                const remaining = total_samples - @as(usize, seq - 1);
                const chunk_len = @min(block.len, remaining);
                for (0..chunk_len) |i| {
                    block[i] = @floatFromInt(seq);
                    seq += 1;
                }
                r.write(block[0..chunk_len]);
            }
            finished.store(true, .release);
        }
    };

    const thread = try std.Thread.spawn(.{}, Producer.run, .{ &ring, &done });

    var out: [97]f32 = undefined;
    var expected: u32 = 1;
    while (expected <= total_samples) {
        const n = ring.read(&out);
        if (n == 0) {
            std.atomic.spinLoopHint();
            continue;
        }
        for (out[0..n]) |sample| {
            try std.testing.expectEqual(@as(f32, @floatFromInt(expected)), sample);
            expected += 1;
        }
    }

    thread.join();
    try std.testing.expect(done.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), ring.droppedCount());
    try std.testing.expectEqual(@as(usize, 0), ring.available());
}
