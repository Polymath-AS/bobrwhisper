//! User-curated vocabulary, word replacements, and voice snippets.
//!
//! Stored as plain text files at `<models_dir>/dictionary.txt` and optionally
//! `<models_dir>/snippets.txt`, one entry per line.
//!
//! Supported line forms:
//! - Plain phrase: `Whispy` (feeds Whisper/TinyASR context biasing)
//! - Starred entry: `* Whispy` or `* whisky -> Whispy` (prioritized first in
//!   the 768-byte initial prompt budget)
//! - Word replacement: `whisper cpp -> whisper.cpp`, `whisky -> Whispy`
//! - Voice snippet: `my calendly => https://cal.com/uzair`
//!
//! For replacement/snippet lines (`->` or `=>`), the replacement target also
//! feeds Whisper/TinyASR context biasing (within `max_prompt_bytes`) while the
//! `source -> target` rule is exposed for deterministic post-ASR application.
//!
//! Both files are owner-writable plain text so users can edit them directly.
//! Loading is lazy, mtime-cached, and best-effort: missing files yield an
//! empty store rather than erroring.

const std = @import("std");
const compat = @import("compat.zig");
const Postprocess = @import("Postprocess.zig");

const DictionaryStore = @This();

pub const ReplacementRule = Postprocess.ReplacementRule;

/// Soft cap on the prompt string passed to `whisper.cpp`. Whisper allows
/// ~224 prompt tokens; tokens average ~3.5–4 chars in English, leaving us a
/// 768-byte ceiling that comfortably stays under the limit while leaving
/// headroom for non-ASCII tokenization (e.g. UTF-8 names).
pub const max_prompt_bytes: usize = 768;

allocator: std.mem.Allocator,
/// Owned, allocator-backed strings. Starred phrases come first.
phrases: std.ArrayListUnmanaged([]u8) = .empty,
starred_count: usize = 0,
/// Owned deterministic post-ASR replacement / snippet rules, sorted
/// longest-source-first (stable on ties).
replacements: std.ArrayListUnmanaged(ReplacementRule) = .empty,

pub const FileMeta = struct {
    exists: bool = false,
    size: u64 = 0,
    mtime_ns: i96 = 0,

    pub fn eql(a: FileMeta, b: FileMeta) bool {
        return a.exists == b.exists and a.size == b.size and a.mtime_ns == b.mtime_ns;
    }
};

pub const FileStamp = struct {
    dictionary: FileMeta = .{},
    snippets: FileMeta = .{},

    pub fn eql(a: FileStamp, b: FileStamp) bool {
        return a.dictionary.eql(b.dictionary) and a.snippets.eql(b.snippets);
    }
};

fn statFile(allocator: std.mem.Allocator, models_dir: []const u8, filename: []const u8) FileMeta {
    const path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ models_dir, filename }) catch return .{};
    defer allocator.free(path);

    const file = std.Io.Dir.cwd().openFile(compat.io(), path, .{}) catch return .{};
    defer file.close(compat.io());

    const st = file.stat(compat.io()) catch return .{};
    return .{
        .exists = true,
        .size = st.size,
        .mtime_ns = st.mtime.nanoseconds,
    };
}

/// Cheap stat check for `<models_dir>/dictionary.txt` and `<models_dir>/snippets.txt`
/// so callers can avoid re-reading and re-parsing on every recording start when
/// nothing changed on disk.
pub fn statInModelsDir(allocator: std.mem.Allocator, models_dir: []const u8) FileStamp {
    return .{
        .dictionary = statFile(allocator, models_dir, "dictionary.txt"),
        .snippets = statFile(allocator, models_dir, "snippets.txt"),
    };
}

/// Load `<models_dir>/dictionary.txt` and optional `<models_dir>/snippets.txt`.
/// Missing/unreadable files return an empty store rather than erroring —
/// dictation should not break because the user hasn't created either file yet.
pub fn loadFromModelsDir(allocator: std.mem.Allocator, models_dir: []const u8) !DictionaryStore {
    std.debug.assert(models_dir.len > 0);

    var store: DictionaryStore = .{ .allocator = allocator };
    errdefer store.deinit();

    const loaded_dict = try loadFileIntoStore(allocator, &store, models_dir, "dictionary.txt");
    const loaded_snippets = try loadFileIntoStore(allocator, &store, models_dir, "snippets.txt");

    store.sortReplacementsLongestFirst();

    std.debug.assert(store.starred_count <= store.phrases.items.len);
    if (loaded_dict or loaded_snippets) {
        std.log.info(
            "DictionaryStore: loaded {d} phrases ({d} starred), {d} replacement rules from {s}",
            .{ store.phrases.items.len, store.starred_count, store.replacements.items.len, models_dir },
        );
    }
    return store;
}

fn loadFileIntoStore(
    allocator: std.mem.Allocator,
    store: *DictionaryStore,
    models_dir: []const u8,
    filename: []const u8,
) !bool {
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ models_dir, filename });
    defer allocator.free(path);

    const file = std.Io.Dir.cwd().openFile(compat.io(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => {
            std.log.warn("DictionaryStore: failed to open {s}: {}", .{ path, err });
            return false;
        },
    };
    defer file.close(compat.io());

    const stat = file.stat(compat.io()) catch |err| {
        std.log.warn("DictionaryStore: stat failed for {s}: {}", .{ path, err });
        return false;
    };
    // Refuse pathologically large files (>1 MiB) — a sane dictionary is well
    // under 100 KiB and we don't want a runaway file to balloon allocations.
    const max_file_bytes: u64 = 1024 * 1024;
    if (stat.size > max_file_bytes) {
        std.log.warn("DictionaryStore: {s} is {d} bytes, exceeds {d} byte cap", .{ path, stat.size, max_file_bytes });
        return false;
    }

    const raw = try allocator.alloc(u8, @intCast(stat.size));
    defer allocator.free(raw);

    var io_buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(compat.io(), &io_buffer);
    reader.interface.readSliceAll(raw) catch |err| {
        std.log.warn("DictionaryStore: read failed for {s}: {}", .{ path, err });
        return false;
    };

    try store.parseContent(raw);
    return true;
}

/// Parse lines of dictionary/snippets text into `self`. Supports `#` comments,
/// optional leading `*` starring, plain phrases, `source -> target` word
/// replacements, and `trigger => expansion` voice snippets.
pub fn parseContent(self: *DictionaryStore, raw: []const u8) !void {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '#') continue;

        const starred = line[0] == '*';
        const body = if (starred) std.mem.trim(u8, line[1..], " \t") else line;
        if (body.len == 0) continue;

        if (findArrow(body)) |arrow_idx| {
            const source = std.mem.trim(u8, body[0..arrow_idx], " \t");
            const target = std.mem.trim(u8, body[arrow_idx + 2 ..], " \t");
            if (source.len == 0 or target.len == 0) continue;

            try self.upsertReplacement(source, target);
            try self.addPhrase(target, starred);
        } else {
            try self.addPhrase(body, starred);
        }
    }
    self.sortReplacementsLongestFirst();
}

fn findArrow(body: []const u8) ?usize {
    const thin = std.mem.indexOf(u8, body, "->");
    const fat = std.mem.indexOf(u8, body, "=>");
    if (thin) |t| {
        if (fat) |f| return @min(t, f);
        return t;
    }
    return fat;
}

fn addPhrase(self: *DictionaryStore, phrase: []const u8, starred: bool) !void {
    for (self.phrases.items, 0..) |existing, idx| {
        if (std.mem.eql(u8, existing, phrase)) {
            // Promote an unstarred duplicate into the starred prefix when starred.
            if (starred and idx >= self.starred_count) {
                const moved = self.phrases.orderedRemove(idx);
                try self.phrases.insert(self.allocator, self.starred_count, moved);
                self.starred_count += 1;
            }
            return;
        }
    }

    const owned = try self.allocator.dupe(u8, phrase);
    errdefer self.allocator.free(owned);

    if (starred) {
        try self.phrases.insert(self.allocator, self.starred_count, owned);
        self.starred_count += 1;
    } else {
        try self.phrases.append(self.allocator, owned);
    }
}

fn upsertReplacement(self: *DictionaryStore, source: []const u8, target: []const u8) !void {
    for (self.replacements.items) |*existing| {
        if (std.ascii.eqlIgnoreCase(existing.source, source)) {
            const owned_target = try self.allocator.dupe(u8, target);
            self.allocator.free(existing.target);
            existing.target = owned_target;
            return;
        }
    }

    const owned_source = try self.allocator.dupe(u8, source);
    errdefer self.allocator.free(owned_source);
    const owned_target = try self.allocator.dupe(u8, target);
    errdefer self.allocator.free(owned_target);

    try self.replacements.append(self.allocator, .{
        .source = owned_source,
        .target = owned_target,
    });
}

fn sortReplacementsLongestFirst(self: *DictionaryStore) void {
    std.sort.insertion(ReplacementRule, self.replacements.items, {}, struct {
        fn lessThan(_: void, a: ReplacementRule, b: ReplacementRule) bool {
            return a.source.len > b.source.len;
        }
    }.lessThan);
}

pub fn replacementRules(self: *const DictionaryStore) []const ReplacementRule {
    return self.replacements.items;
}

pub fn deinit(self: *DictionaryStore) void {
    for (self.phrases.items) |phrase| {
        self.allocator.free(phrase);
    }
    self.phrases.deinit(self.allocator);
    for (self.replacements.items) |rule| {
        self.allocator.free(rule.source);
        self.allocator.free(rule.target);
    }
    self.replacements.deinit(self.allocator);
    self.starred_count = 0;
}

/// Build the Whisper `initial_prompt` string by concatenating phrases
/// (starred first) while staying inside `max_prompt_bytes`. Returns null
/// when the dictionary is empty so callers can branch on "no prompt to set".
/// Caller owns the returned slice.
pub fn buildPrompt(self: DictionaryStore, allocator: std.mem.Allocator) !?[]u8 {
    if (self.phrases.items.len == 0) return null;

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);

    for (self.phrases.items) |phrase| {
        std.debug.assert(phrase.len > 0);
        // +2 for ", " separator (only after the first entry)
        const sep_len: usize = if (buf.items.len == 0) 0 else 2;
        if (buf.items.len + sep_len + phrase.len > max_prompt_bytes) continue;
        if (sep_len > 0) try buf.appendSlice(allocator, ", ");
        try buf.appendSlice(allocator, phrase);
    }

    if (buf.items.len == 0) return null;
    std.debug.assert(buf.items.len <= max_prompt_bytes);
    return try buf.toOwnedSlice(allocator);
}

test "empty store builds null prompt" {
    var store: DictionaryStore = .{ .allocator = std.testing.allocator };
    defer store.deinit();
    const prompt = try store.buildPrompt(std.testing.allocator);
    try std.testing.expectEqual(@as(?[]u8, null), prompt);
}

test "starred phrases come before unstarred" {
    var store: DictionaryStore = .{ .allocator = std.testing.allocator };
    defer store.deinit();
    try store.phrases.append(std.testing.allocator, try std.testing.allocator.dupe(u8, "Banana"));
    // simulate one starred insert at front
    try store.phrases.insert(std.testing.allocator, 0, try std.testing.allocator.dupe(u8, "Apple"));
    store.starred_count = 1;

    const prompt = (try store.buildPrompt(std.testing.allocator)) orelse return error.UnexpectedNull;
    defer std.testing.allocator.free(prompt);
    try std.testing.expectEqualStrings("Apple, Banana", prompt);
}

test "prompt respects max_prompt_bytes" {
    var store: DictionaryStore = .{ .allocator = std.testing.allocator };
    defer store.deinit();

    // 100 phrases of 16 chars + 2 sep = ~1800 bytes worth, well over 768.
    const phrase = "ABCDEFGHIJKLMNOP";
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        try store.phrases.append(std.testing.allocator, try std.testing.allocator.dupe(u8, phrase));
    }
    const prompt = (try store.buildPrompt(std.testing.allocator)) orelse return error.UnexpectedNull;
    defer std.testing.allocator.free(prompt);
    try std.testing.expect(prompt.len <= max_prompt_bytes);
    try std.testing.expect(prompt.len > 0);
}

test "parses arrow replacements and voice snippets with optional star and feeds targets to prompt" {
    var store: DictionaryStore = .{ .allocator = std.testing.allocator };
    defer store.deinit();

    try store.parseContent(
        \\# comment -> ignored
        \\* Sourcegraph
        \\whisky -> Whispy
        \\* whisper cpp -> whisper.cpp
        \\my calendly => https://cal.com/uzair
        \\my arrow => a -> b
        \\-> missing source
        \\missing target ->
        \\=>
        \\* Whispy
        \\Polymath
    );

    // Starred entries come first (Sourcegraph, whisper.cpp, Whispy promoted to starred),
    // with no raw "source ->" strings leaking into the Whisper initial prompt.
    const prompt = (try store.buildPrompt(std.testing.allocator)) orelse return error.UnexpectedNull;
    defer std.testing.allocator.free(prompt);
    try std.testing.expectEqualStrings(
        "Sourcegraph, whisper.cpp, Whispy, https://cal.com/uzair, a -> b, Polymath",
        prompt,
    );
    try std.testing.expectEqual(@as(usize, 3), store.starred_count);

    // Replacement rules are sorted longest-source-first (stable on equal lengths:
    // "whisper cpp" and "my calendly" are both 11 bytes).
    const rules = store.replacementRules();
    try std.testing.expectEqual(@as(usize, 4), rules.len);
    try std.testing.expectEqualStrings("whisper cpp", rules[0].source);
    try std.testing.expectEqualStrings("whisper.cpp", rules[0].target);
    try std.testing.expectEqualStrings("my calendly", rules[1].source);
    try std.testing.expectEqualStrings("https://cal.com/uzair", rules[1].target);
    try std.testing.expectEqualStrings("my arrow", rules[2].source);
    try std.testing.expectEqualStrings("a -> b", rules[2].target);
    try std.testing.expectEqualStrings("whisky", rules[3].source);
    try std.testing.expectEqualStrings("Whispy", rules[3].target);
}

test "loadFromModelsDir loads dictionary.txt and snippets.txt with mtime-cached FileStamp" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const rel_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(rel_dir);

    // Missing files produce empty stamp and empty store without error.
    const empty_stamp = statInModelsDir(allocator, rel_dir);
    try std.testing.expect(!empty_stamp.dictionary.exists);
    try std.testing.expect(!empty_stamp.snippets.exists);
    var empty_store = try loadFromModelsDir(allocator, rel_dir);
    defer empty_store.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty_store.phrases.items.len);
    try std.testing.expectEqual(@as(usize, 0), empty_store.replacementRules().len);

    // Create dictionary.txt and verify stamp changes and loads cleanly.
    try tmp_dir.dir.writeFile(compat.io(), .{
        .sub_path = "dictionary.txt",
        .data = "* whisky -> Whispy\nwhisper cpp -> whisper.cpp\n",
    });
    const stamp1 = statInModelsDir(allocator, rel_dir);
    try std.testing.expect(!stamp1.eql(empty_stamp));
    try std.testing.expect(stamp1.dictionary.exists);
    try std.testing.expect(!stamp1.snippets.exists);

    // Create snippets.txt (including an override for whisky) and verify stamp changes.
    try tmp_dir.dir.writeFile(compat.io(), .{
        .sub_path = "snippets.txt",
        .data = "my calendly => https://cal.com/uzair\nwhisky -> WhispyApp\n",
    });
    const stamp2 = statInModelsDir(allocator, rel_dir);
    try std.testing.expect(!stamp2.eql(stamp1));
    try std.testing.expect(stamp2.snippets.exists);
    // Unchanged disk state produces identical stamp (mtime cache hit).
    try std.testing.expect(stamp2.eql(statInModelsDir(allocator, rel_dir)));

    var store = try loadFromModelsDir(allocator, rel_dir);
    defer store.deinit();
    try std.testing.expectEqual(@as(usize, 3), store.replacementRules().len);

    // snippets.txt overrides earlier dictionary.txt rule for the same source.
    const applied = try Postprocess.applyReplacements(
        allocator,
        "Try whisky with whisper cpp and book my calendly.",
        store.replacementRules(),
    );
    defer allocator.free(applied);
    try std.testing.expectEqualStrings(
        "Try WhispyApp with whisper.cpp and book https://cal.com/uzair.",
        applied,
    );
}
