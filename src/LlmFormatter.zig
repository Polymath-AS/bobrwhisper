//! Local LLM catalog, thread-safe client ownership, and formatting prompts.
//!
//! Centralizes the GGUF model list (shared by `App` and `cli`), serialized
//! access to `LlamaClient`, and prompt construction for post-processing.

const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat.zig");
const ContextPack = @import("ContextPack.zig");

pub const has_llm = builtin.os.tag == .macos;
const LlamaClient = if (has_llm) @import("llm/LlamaClient.zig") else void;

pub const ModelSpec = struct {
    id: []const u8,
    filename: []const u8,
    url: []const u8,
    size_desc: []const u8,
};

/// Canonical downloadable local GGUF models, ordered by preference.
pub const models = [_]ModelSpec{
    .{
        .id = "qwen2.5-0.5b",
        .filename = "qwen2.5-0.5b-instruct-q4_k_m.gguf",
        .url = "https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/main/qwen2.5-0.5b-instruct-q4_k_m.gguf",
        .size_desc = "400 MB",
    },
    .{
        .id = "llama3.2-1b",
        .filename = "llama-3.2-1b-q4_k_m.gguf",
        .url = "https://huggingface.co/bartowski/Llama-3.2-1B-Instruct-GGUF/resolve/main/Llama-3.2-1B-Instruct-Q4_K_M.gguf",
        .size_desc = "700 MB",
    },
    .{
        .id = "llama3.2-3b",
        .filename = "llama-3.2-3b-q4_k_m.gguf",
        .url = "https://huggingface.co/bartowski/Llama-3.2-3B-Instruct-GGUF/resolve/main/Llama-3.2-3B-Instruct-Q4_K_M.gguf",
        .size_desc = "2.0 GB",
    },
    .{
        .id = "qwen2.5-1.5b",
        .filename = "qwen2.5-1.5b-instruct-q4_k_m.gguf",
        .url = "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/main/qwen2.5-1.5b-instruct-q4_k_m.gguf",
        .size_desc = "1.1 GB",
    },
};

/// Auto-discovery filenames tried in `models_dir` when no explicit path exists.
/// Includes legacy filenames alongside the canonical catalog filenames.
pub const candidate_filenames = [_][]const u8{
    "qwen2.5-0.5b-instruct-q4_k_m.gguf",
    "llama-3.2-1b-q4_k_m.gguf",
    "llama-3.2-3b-q4_k_m.gguf",
    "qwen2.5-0.5b-q4_k_m.gguf",
    "qwen2.5-1.5b-instruct-q4_k_m.gguf",
    "qwen2.5-1.5b-q4_k_m.gguf",
    "llama-3.2-1b-q4.gguf",
};

pub fn findModel(id: []const u8) ?ModelSpec {
    for (models) |spec| {
        if (std.mem.eql(u8, spec.id, id)) return spec;
    }
    return null;
}

pub fn defaultCliModel() ModelSpec {
    return findModel("llama3.2-1b") orelse models[0];
}

pub const LlmFormatter = @This();

allocator: std.mem.Allocator,
llama: if (has_llm) ?LlamaClient else void,
mutex: std.Io.Mutex = .init,
model_path_override: ?[]u8 = null,
custom_prompt: ?[]u8 = null,

pub fn init(allocator: std.mem.Allocator) LlmFormatter {
    return .{
        .allocator = allocator,
        .llama = if (has_llm) null else {},
    };
}

pub fn deinit(self: *LlmFormatter) void {
    if (has_llm) {
        if (self.llama) |*l| l.deinit();
        self.llama = null;
    }
    if (self.model_path_override) |path| self.allocator.free(path);
    if (self.custom_prompt) |cp| self.allocator.free(cp);
}

pub fn setModelPath(self: *LlmFormatter, model_path: []const u8) !void {
    if (!std.fs.path.isAbsolute(model_path) or !pathExists(model_path)) return error.ModelNotFound;

    const owned_path = try self.allocator.dupe(u8, model_path);
    errdefer self.allocator.free(owned_path);

    self.mutex.lockUncancelable(compat.io());
    defer self.mutex.unlock(compat.io());

    if (has_llm) {
        if (self.llama) |*llama| llama.deinit();
        self.llama = null;
    }
    if (self.model_path_override) |old_path| self.allocator.free(old_path);
    self.model_path_override = owned_path;
    std.log.info("Selected LLM model: {s}", .{model_path});
}

pub fn setCustomPrompt(self: *LlmFormatter, prompt: ?[]const u8) !void {
    const owned = if (prompt) |p| try self.allocator.dupe(u8, p) else null;
    if (self.custom_prompt) |old| self.allocator.free(old);
    self.custom_prompt = owned;
}

/// Thread-safely ensure the local GGUF model is loaded and run `generateWithin`.
pub fn generateWithin(
    self: *LlmFormatter,
    models_dir: []const u8,
    configured_llm_path: []const u8,
    prompt: []const u8,
    max_tokens: u32,
    deadline_ms: u64,
) ![]u8 {
    if (!has_llm) return error.UnsupportedPlatform;

    self.mutex.lockUncancelable(compat.io());
    defer self.mutex.unlock(compat.io());

    try self.ensureLoadedLocked(models_dir, configured_llm_path);
    return self.llama.?.generateWithin(prompt, max_tokens, deadline_ms);
}

fn ensureLoadedLocked(
    self: *LlmFormatter,
    models_dir: []const u8,
    configured_llm_path: []const u8,
) !void {
    if (!has_llm or self.llama != null) return;

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const llm_model_path = try self.resolveModelPath(models_dir, configured_llm_path, &path_buf);

    self.llama = LlamaClient.init(self.allocator, .{
        .model_path = llm_model_path,
        .n_ctx = 512,
        .n_threads = 4,
    }) catch |err| {
        std.log.err("Failed to load LLM model ({s}): {}", .{ llm_model_path, err });
        return err;
    };

    std.log.info("LLM model loaded: {s}", .{llm_model_path});
}

fn resolveModelPath(
    self: *const LlmFormatter,
    models_dir: []const u8,
    configured_llm_path: []const u8,
    path_buf: *[std.fs.max_path_bytes]u8,
) ![]const u8 {
    const configured_path = self.model_path_override orelse configured_llm_path;
    if (std.fs.path.isAbsolute(configured_path) and pathExists(configured_path)) {
        return configured_path;
    }
    if (std.mem.startsWith(u8, configured_path, "~/")) {
        if (compat.getenv("HOME")) |home| {
            const expanded = std.fmt.bufPrint(path_buf, "{s}/{s}", .{ home, configured_path[2..] }) catch {
                return error.PathTooLong;
            };
            if (pathExists(expanded)) return expanded;
        }
    }

    if (!std.fs.path.isAbsolute(models_dir)) {
        std.log.err("Models directory is not absolute: {s}", .{models_dir});
        return error.InvalidModelsDirectoryPath;
    }

    for (candidate_filenames) |filename| {
        const candidate_path = std.fmt.bufPrint(path_buf, "{s}/{s}", .{ models_dir, filename }) catch {
            return error.PathTooLong;
        };
        if (pathExists(candidate_path)) {
            std.log.info("Using LLM model: {s}", .{candidate_path});
            return candidate_path;
        }
    }

    return error.ModelNotFound;
}

pub fn buildContextualPrompt(
    self: *const LlmFormatter,
    context: ?*const ContextPack,
    input: []const u8,
    tone_suffix: []const u8,
) ![]u8 {
    const base = try buildFormattingPrompt(self.allocator, self.custom_prompt, input, tone_suffix);
    defer self.allocator.free(base);
    const context_block = if (context) |pack|
        try pack.buildStructuredBlock(self.allocator)
    else
        try self.allocator.dupe(u8, "No focused-field context was supplied.");
    defer self.allocator.free(context_block);
    return std.fmt.allocPrint(self.allocator, "{s}\n\n{s}", .{ context_block, base });
}

pub fn buildFormattingPrompt(
    allocator: std.mem.Allocator,
    custom_prompt: ?[]const u8,
    input: []const u8,
    tone_suffix: []const u8,
) ![]u8 {
    if (custom_prompt) |cp| {
        return std.fmt.allocPrint(allocator, "{s}\n\nInput: {s}\n\nOutput:", .{ cp, input });
    }

    // Two-stage prompt selection: for neutral tone (empty suffix), use a tighter
    // cleanup-only prompt so small local LLMs (0.5B–3B) do not paraphrase or
    // invent commentary. For explicit tones, include the style suffix.
    if (tone_suffix.len == 0) {
        const cleanup_prompt =
            \\Rewrite the transcribed speech below verbatim with two changes only:
            \\remove disfluencies (um, uh, like, you know) and fix obvious grammar
            \\or punctuation mistakes. Do NOT rephrase, summarize, expand, or
            \\add commentary. Preserve every meaningful word.
            \\
            \\Input: {s}
            \\
            \\Output:
        ;
        return std.fmt.allocPrint(allocator, cleanup_prompt, .{input});
    }

    const polish_prompt =
        \\Rewrite the transcribed speech below. Remove disfluencies
        \\(um, uh, like, you know), fix grammar and punctuation, and adjust
        \\style.{s} Preserve the speaker's meaning. Output only the rewritten
        \\text with no commentary.
        \\
        \\Input: {s}
        \\
        \\Output:
    ;
    return std.fmt.allocPrint(allocator, polish_prompt, .{ tone_suffix, input });
}

pub fn boundedTailStart(text: []const u8, max_words: usize) usize {
    if (max_words == 0) return text.len;
    var words: usize = 0;
    var i = text.len;
    var in_word = false;
    while (i > 0) {
        i -= 1;
        if (std.ascii.isWhitespace(text[i])) {
            if (in_word) {
                words += 1;
                if (words == max_words) {
                    while (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
                    return i;
                }
            }
            in_word = false;
        } else in_word = true;
    }
    return 0;
}

fn pathExists(path: []const u8) bool {
    compat.accessAbsolute(path) catch return false;
    return true;
}

test "model catalog finds canonical IDs" {
    const qwen = findModel("qwen2.5-0.5b") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("qwen2.5-0.5b-instruct-q4_k_m.gguf", qwen.filename);
    try std.testing.expect(findModel("does-not-exist") == null);
    try std.testing.expectEqualStrings("llama3.2-1b", defaultCliModel().id);
}

test "boundedTailStart returns byte offset of last N words" {
    const text = "one two three four five";
    try std.testing.expectEqualStrings("four five", text[boundedTailStart(text, 2)..]);
    try std.testing.expectEqualStrings(text, text[boundedTailStart(text, 10)..]);
    try std.testing.expectEqualStrings("", text[boundedTailStart(text, 0)..]);
}

test "buildFormattingPrompt selects neutral, styled, and custom templates" {
    const neutral = try buildFormattingPrompt(std.testing.allocator, null, "hello um world", "");
    defer std.testing.allocator.free(neutral);
    try std.testing.expect(std.mem.indexOf(u8, neutral, "Do NOT rephrase") != null);

    const formal = try buildFormattingPrompt(std.testing.allocator, null, "hello", " Use formal, professional language.");
    defer std.testing.allocator.free(formal);
    try std.testing.expect(std.mem.indexOf(u8, formal, "Use formal, professional language.") != null);

    const custom = try buildFormattingPrompt(std.testing.allocator, "Fix typos only.", "helo", "");
    defer std.testing.allocator.free(custom);
    try std.testing.expect(std.mem.startsWith(u8, custom, "Fix typos only."));
}
