//! Overlap-aware transcript stitching for chunked live transcription.
//!
//! When live transcription freezes overlapping audio windows, adjacent Whisper
//! decodes often repeat 1–4 boundary words with slight punctuation or casing
//! differences ("for Friday." followed by "for Friday, at noon"). Comparing
//! normalized word spans reconciles those boundaries without duplicating text.

const std = @import("std");

pub fn appendDeduplicated(
    buffer: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    next_raw: []const u8,
) !void {
    const next = std.mem.trim(u8, next_raw, " \t\r\n");
    if (next.len == 0) return;
    if (buffer.items.len == 0) {
        try buffer.appendSlice(allocator, next);
        return;
    }

    const WordSpan = struct { start: usize, end: usize };
    var suffix_words: [16]WordSpan = undefined;
    var suffix_count: usize = 0;
    var cursor = buffer.items.len;
    while (cursor > 0 and suffix_count < suffix_words.len) {
        while (cursor > 0 and std.ascii.isWhitespace(buffer.items[cursor - 1])) cursor -= 1;
        if (cursor == 0) break;
        const end = cursor;
        while (cursor > 0 and !std.ascii.isWhitespace(buffer.items[cursor - 1])) cursor -= 1;
        suffix_words[suffix_count] = .{ .start = cursor, .end = end };
        suffix_count += 1;
    }

    var prefix_words: [16]WordSpan = undefined;
    var prefix_count: usize = 0;
    cursor = 0;
    while (cursor < next.len and prefix_count < prefix_words.len) {
        while (cursor < next.len and std.ascii.isWhitespace(next[cursor])) cursor += 1;
        if (cursor == next.len) break;
        const start = cursor;
        while (cursor < next.len and !std.ascii.isWhitespace(next[cursor])) cursor += 1;
        prefix_words[prefix_count] = .{ .start = start, .end = cursor };
        prefix_count += 1;
    }

    var best_words: usize = 0;
    const max_words = @min(suffix_count, prefix_count);
    var count: usize = 1;
    while (count <= max_words) : (count += 1) {
        var matches = true;
        for (0..count) |word_index| {
            const suffix = suffix_words[count - word_index - 1];
            const prefix = prefix_words[word_index];
            if (!wordsEqual(
                buffer.items[suffix.start..suffix.end],
                next[prefix.start..prefix.end],
            )) {
                matches = false;
                break;
            }
        }
        if (matches) best_words = count;
    }

    var append_start: usize = 0;
    if (best_words != 0) {
        append_start = prefix_words[best_words - 1].end;
        while (append_start < next.len and std.ascii.isWhitespace(next[append_start])) append_start += 1;
    }
    if (append_start == next.len) return;
    if (buffer.items[buffer.items.len - 1] != ' ') try buffer.append(allocator, ' ');
    try buffer.appendSlice(allocator, next[append_start..]);
}

fn wordsEqual(left_raw: []const u8, right_raw: []const u8) bool {
    const punctuation = ",.;:!?()[]{}<>\"'`—";
    const left = std.mem.trim(u8, left_raw, punctuation);
    const right = std.mem.trim(u8, right_raw, punctuation);
    return left.len != 0 and std.ascii.eqlIgnoreCase(left, right);
}

test "overlap stitching deduplicates word suffixes with punctuation changes" {
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try text.appendSlice(std.testing.allocator, "Please schedule the meeting for Friday.");
    try appendDeduplicated(&text, std.testing.allocator, "for Friday, at noon");
    try std.testing.expectEqualStrings(
        "Please schedule the meeting for Friday. at noon",
        text.items,
    );
}

test "overlap stitching handles empty, non-overlapping, and full duplicate inputs" {
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(std.testing.allocator);

    try appendDeduplicated(&text, std.testing.allocator, "   ");
    try std.testing.expectEqualStrings("", text.items);

    try appendDeduplicated(&text, std.testing.allocator, "hello world");
    try appendDeduplicated(&text, std.testing.allocator, "hello world");
    try std.testing.expectEqualStrings("hello world", text.items);

    try appendDeduplicated(&text, std.testing.allocator, "next sentence");
    try std.testing.expectEqualStrings("hello world next sentence", text.items);
}
