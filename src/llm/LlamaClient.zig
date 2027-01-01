//! llama.cpp wrapper for local LLM inference with chat templates, Qwen3/3.5
//! thinking-mode suppression, KV-prefix caching, and thread-safe backend init.

const std = @import("std");
const builtin = @import("builtin");
const compat = @import("../compat.zig");
const Postprocess = @import("../Postprocess.zig");
const c = @cImport({
    @cInclude("llama.h");
    if (builtin.os.tag != .windows) {
        @cInclude("pthread.h");
    }
});

const LlamaClient = @This();

pub const StreamSink = *const fn (userdata: ?*anyopaque, partial_text: []const u8) void;

const BlockingMutex = if (builtin.os.tag != .windows) struct {
    inner: c.pthread_mutex_t = std.mem.zeroes(c.pthread_mutex_t),
    state: std.atomic.Value(u8) = .init(0), // 0=uninit, 1=initing, 2=ready

    fn ensureInit(self: *BlockingMutex) void {
        if (self.state.load(.acquire) == 2) return;
        if (self.state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
            _ = c.pthread_mutex_init(&self.inner, null);
            self.state.store(2, .release);
        } else {
            while (self.state.load(.acquire) != 2) std.atomic.spinLoopHint();
        }
    }

    fn lock(self: *BlockingMutex) void {
        self.ensureInit();
        _ = c.pthread_mutex_lock(&self.inner);
    }

    fn unlock(self: *BlockingMutex) void {
        _ = c.pthread_mutex_unlock(&self.inner);
    }

    fn deinit(self: *BlockingMutex) void {
        if (self.state.load(.acquire) == 2) {
            _ = c.pthread_mutex_destroy(&self.inner);
            self.state.store(0, .release);
        }
    }
} else struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *BlockingMutex) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *BlockingMutex) void {
        self.inner.unlock();
    }

    fn deinit(self: *BlockingMutex) void {
        _ = self;
    }
};

var backend_mutex: BlockingMutex = .{};
var backend_initialized: bool = false;

fn nullLogCallback(level: c.enum_ggml_log_level, text: [*c]const u8, user_data: ?*anyopaque) callconv(.c) void {
    _ = .{ level, text, user_data };
}

/// Initialize the global llama/ggml backend once per process. We deliberately
/// do not call `llama_backend_free()` in `deinit()` because multiple
/// `LlamaClient` instances (and whisper.cpp sharing the same ggml backend)
/// may coexist or reload models across threads.
fn ensureBackendInitialized() void {
    backend_mutex.lock();
    defer backend_mutex.unlock();
    if (backend_initialized) return;
    c.llama_log_set(nullLogCallback, null);
    c.llama_backend_init();
    backend_initialized = true;
}

pub const max_state_snapshot_slots: usize = 4;

pub const StateSnapshotSlot = struct {
    prefix_tokens: std.ArrayListUnmanaged(c.llama_token) = .empty,
    buf: ?[]u8 = null,
    flags: c.llama_state_seq_flags = c.LLAMA_STATE_SEQ_FLAGS_NONE,
    last_used_seq: u64 = 0,

    fn matches(self: *const StateSnapshotSlot, tokens: []const c.llama_token) bool {
        return self.buf != null and
            self.prefix_tokens.items.len == tokens.len and
            std.mem.eql(c.llama_token, self.prefix_tokens.items, tokens);
    }

    fn clear(self: *StateSnapshotSlot, allocator: std.mem.Allocator) void {
        self.prefix_tokens.clearRetainingCapacity();
        if (self.buf) |b| {
            allocator.free(b);
            self.buf = null;
        }
        self.last_used_seq = 0;
    }

    fn deinit(self: *StateSnapshotSlot, allocator: std.mem.Allocator) void {
        self.prefix_tokens.deinit(allocator);
        if (self.buf) |b| {
            allocator.free(b);
            self.buf = null;
        }
        self.last_used_seq = 0;
    }
};

allocator: std.mem.Allocator,
model: ?*c.llama_model,
ctx: ?*c.llama_context,
sampler: ?*c.llama_sampler,
vocab: ?*const c.llama_vocab,
chat_template: ?[*:0]const u8 = null,
supports_thinking: bool = false,
is_hybrid_or_recurrent: bool = false,
n_batch: usize = 512,
cached_tokens: std.ArrayListUnmanaged(c.llama_token) = .empty,
// 4-slot LRU cache of hybrid/recurrent system-prompt state snapshots stored in
// self-contained host buffers (`LLAMA_STATE_SEQ_FLAGS_NONE` — required for
// multi-slot caching because llama.cpp's `LLAMA_STATE_SEQ_FLAGS_ON_DEVICE`
// stores only a single `mem_storage[seq_id]` buffer per sequence and overwrites
// earlier snapshots on seq 0). Allows switching Conservative / Code / Custom
// prompts with instant cache hits instead of ~40 ms prefix re-prefills.
state_snapshots: [max_state_snapshot_slots]StateSnapshotSlot = [_]StateSnapshotSlot{.{}} ** max_state_snapshot_slots,
state_snapshot_clock: u64 = 0,
state_snapshot_hits: usize = 0,
kv_prefix_hits: usize = 0,
kv_prefix_tokens_saved: usize = 0,
mutex: BlockingMutex = .{},

pub const Config = struct {
    model_path: []const u8,
    n_ctx: u32 = 1024,
    n_threads: i32 = 4,
    n_gpu_layers: i32 = 99,
};

pub fn init(allocator: std.mem.Allocator, config: Config) !LlamaClient {
    ensureBackendInitialized();

    var model_params = c.llama_model_default_params();
    model_params.n_gpu_layers = config.n_gpu_layers;

    const model_path_z = try allocator.dupeZ(u8, config.model_path);
    defer allocator.free(model_path_z);

    const model = c.llama_model_load_from_file(model_path_z.ptr, model_params);
    if (model == null) {
        return error.ModelLoadFailed;
    }

    var ctx_params = c.llama_context_default_params();
    ctx_params.n_ctx = config.n_ctx;
    ctx_params.n_batch = @min(config.n_ctx, 512);
    ctx_params.n_ubatch = @min(config.n_ctx, 512);
    ctx_params.n_threads = config.n_threads;
    ctx_params.n_threads_batch = config.n_threads;
    ctx_params.flash_attn_type = c.LLAMA_FLASH_ATTN_TYPE_ENABLED;
    ctx_params.type_k = c.GGML_TYPE_Q8_0;
    ctx_params.type_v = c.GGML_TYPE_Q8_0;

    var ctx = c.llama_init_from_model(model, ctx_params);
    if (ctx == null) {
        // Fallback cleanly to F16 KV + auto flash attention for architectures
        // that do not support Q8_0 KV quantization.
        ctx_params.flash_attn_type = c.LLAMA_FLASH_ATTN_TYPE_AUTO;
        ctx_params.type_k = c.GGML_TYPE_F16;
        ctx_params.type_v = c.GGML_TYPE_F16;
        ctx = c.llama_init_from_model(model, ctx_params);
    }
    if (ctx == null) {
        c.llama_model_free(model);
        return error.ContextCreationFailed;
    }

    const vocab = c.llama_model_get_vocab(model);
    const sampler = createSampler();
    const chat_template = c.llama_model_chat_template(model, null);
    const supports_thinking = detectThinkingModel(model, chat_template);
    const is_hybrid_or_recurrent = c.llama_model_is_hybrid(model) or c.llama_model_is_recurrent(model);
    const n_batch: usize = @intCast(@max(1, c.llama_n_batch(ctx)));
    const n_ctx_actual: usize = @intCast(@max(1, c.llama_n_ctx(ctx)));

    // Run a 16-token prefill batch + 1-token decode warmup so Metal compiles
    // `mul_mm`, `flash_attn`, and `mul_mv` PSO shaders during model load
    // instead of stalling ~1.5 s on the first real utterance.
    warmupContext(ctx.?, vocab.?, n_batch, n_ctx_actual);

    return .{
        .allocator = allocator,
        .model = model,
        .ctx = ctx,
        .sampler = sampler,
        .vocab = vocab,
        .chat_template = chat_template,
        .supports_thinking = supports_thinking,
        .is_hybrid_or_recurrent = is_hybrid_or_recurrent,
        .n_batch = n_batch,
    };
}

fn warmupContext(ctx: *c.llama_context, vocab: *const c.llama_vocab, n_batch: usize, n_ctx: usize) void {
    const bos = c.llama_vocab_bos(vocab);
    const tok: c.llama_token = if (bos >= 0) bos else 0;
    const max_prefill = if (n_ctx > 2) n_ctx - 2 else 1;
    const warmup_len: usize = @min(@as(usize, 16), @min(@max(@as(usize, 1), n_batch), max_prefill));
    var toks: [16]c.llama_token = @splat(tok);
    // 16-token batch warms `mul_mm` and `flash_attn` prompt-prefill Metal PSOs.
    const prefill_batch = c.llama_batch_get_one(&toks, @intCast(warmup_len));
    _ = c.llama_decode(ctx, prefill_batch);
    // Follow with a 1-token decode to also warm `mul_mv` single-token PSOs.
    if (warmup_len + 1 < n_ctx) {
        var single_tok: c.llama_token = tok;
        const decode_batch = c.llama_batch_get_one(&single_tok, 1);
        _ = c.llama_decode(ctx, decode_batch);
    }
    const mem = c.llama_get_memory(ctx);
    c.llama_memory_clear(mem, true);
}

pub fn deinit(self: *LlamaClient) void {
    {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.cached_tokens.deinit(self.allocator);
        for (&self.state_snapshots) |*slot| {
            slot.deinit(self.allocator);
        }
        if (self.sampler) |s| c.llama_sampler_free(s);
        if (self.ctx) |ctx| c.llama_free(ctx);
        if (self.model) |m| c.llama_model_free(m);
        self.sampler = null;
        self.ctx = null;
        self.model = null;
        self.vocab = null;
    }
    self.mutex.deinit();
}

fn createSampler() *c.llama_sampler {
    // Transcript cleanup must be reproducible. Greedy decoding also avoids the
    // commentary/expansion variance that small local instruct models show with
    // temperature sampling.
    return c.llama_sampler_init_greedy();
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn detectThinkingModel(model: ?*const c.llama_model, chat_template: ?[*:0]const u8) bool {
    if (chat_template) |tmpl_ptr| {
        const tmpl = std.mem.span(tmpl_ptr);
        if (std.mem.indexOf(u8, tmpl, "<think>") != null or
            std.mem.indexOf(u8, tmpl, "enable_thinking") != null)
        {
            return true;
        }
    }
    if (model) |m| {
        const keys = [_][*:0]const u8{ "general.architecture", "general.name" };
        var buf: [256]u8 = undefined;
        for (keys) |key| {
            const len = c.llama_model_meta_val_str(m, key, &buf, buf.len);
            if (len > 0) {
                const slice = buf[0..@min(@as(usize, @intCast(len)), buf.len)];
                if (containsAsciiIgnoreCase(slice, "qwen3")) return true;
            }
        }
    }
    return false;
}

/// Apply the model's native chat template (falling back to ChatML, then raw
/// prompt text). For Qwen3 / Qwen3.5 thinking-capable models, appends an empty
/// `<think>\n\n</think>\n` assistant prefix so thinking is suppressed at zero
/// token cost.
pub fn formatChatPrompt(
    self: *const LlamaClient,
    system_prompt: []const u8,
    user_prompt: []const u8,
) ![]u8 {
    const sys_z = try self.allocator.dupeZ(u8, system_prompt);
    defer self.allocator.free(sys_z);
    const usr_z = try self.allocator.dupeZ(u8, user_prompt);
    defer self.allocator.free(usr_z);

    var msgs: [2]c.llama_chat_message = undefined;
    var n_msg: usize = 0;
    if (system_prompt.len > 0) {
        msgs[n_msg] = .{ .role = "system", .content = sys_z.ptr };
        n_msg += 1;
    }
    msgs[n_msg] = .{ .role = "user", .content = usr_z.ptr };
    n_msg += 1;

    var base: ?[]u8 = null;
    errdefer if (base) |b| self.allocator.free(b);

    const templates = [_]?[*:0]const u8{ self.chat_template, "chatml" };
    for (templates) |tmpl| {
        const t = tmpl orelse continue;
        const needed = c.llama_chat_apply_template(t, &msgs, n_msg, true, null, 0);
        if (needed <= 0) continue;
        const buf = try self.allocator.alloc(u8, @intCast(needed + 1));
        const written = c.llama_chat_apply_template(t, &msgs, n_msg, true, buf.ptr, @intCast(buf.len));
        if (written > 0 and written <= needed) {
            base = self.allocator.realloc(buf, @intCast(written)) catch |err| {
                self.allocator.free(buf);
                return err;
            };
            break;
        }
        self.allocator.free(buf);
    }

    const formatted = base orelse try std.fmt.allocPrint(
        self.allocator,
        "{s}\n\n{s}\n",
        .{ system_prompt, user_prompt },
    );

    if (!self.supports_thinking) return formatted;
    defer self.allocator.free(formatted);

    // Avoid doubling `<think>` if the template itself already appended one.
    const suffix = if (std.mem.endsWith(u8, formatted, "<think>\n"))
        "\n</think>\n"
    else if (std.mem.endsWith(u8, formatted, "<think>"))
        "\n\n</think>\n"
    else
        "<think>\n\n</think>\n";
    return std.fmt.allocPrint(self.allocator, "{s}{s}", .{ formatted, suffix });
}

pub fn generate(self: *LlamaClient, prompt: []const u8, max_tokens: u32) ![]u8 {
    return self.generateStreaming(prompt, max_tokens, null, null);
}

pub fn generateWithin(self: *LlamaClient, prompt: []const u8, max_tokens: u32, timeout_ms: u64) ![]u8 {
    return self.generateWithinCancelable(prompt, max_tokens, timeout_ms, null);
}

pub fn generateWithinCancelable(
    self: *LlamaClient,
    prompt: []const u8,
    max_tokens: u32,
    timeout_ms: u64,
    cancel_flag: ?*const std.atomic.Value(bool),
) ![]u8 {
    const deadline = compat.nanoTimestamp() + @as(i128, timeout_ms) * std.time.ns_per_ms;
    return self.generateStreamingWithDeadline(prompt, max_tokens, null, null, deadline, cancel_flag);
}

/// Format `(system_prompt, user_prompt)` with the model's native chat template,
/// suppress Qwen3/3.5 thinking mode, reuse any matching KV system-prompt
/// prefix (via `llama_memory_seq_rm` for pure-KV models or on-device sequence
/// state snapshots for hybrid/recurrent models like Qwen3.5 DeltaNet),
/// generate within `timeout_ms`, and defensively strip any `<think>` blocks
/// and echoed `<transcript>` wrapper tags before returning.
pub fn generateChatWithin(
    self: *LlamaClient,
    system_prompt: []const u8,
    user_prompt: []const u8,
    max_tokens: u32,
    timeout_ms: u64,
    cancel_flag: ?*const std.atomic.Value(bool),
) ![]u8 {
    const prompt = try self.formatChatPrompt(system_prompt, user_prompt);
    defer self.allocator.free(prompt);

    const static_prefix_bytes: usize = if (system_prompt.len > 0 and user_prompt.len > 0)
        std.mem.lastIndexOf(u8, prompt, user_prompt) orelse 0
    else
        0;

    const deadline = compat.nanoTimestamp() + @as(i128, timeout_ms) * std.time.ns_per_ms;
    const raw = try self.generateStreamingWithDeadlineAndPrefix(
        prompt,
        static_prefix_bytes,
        max_tokens,
        null,
        null,
        deadline,
        cancel_flag,
    );
    defer self.allocator.free(raw);

    const no_think = try Postprocess.stripThinkingBlocksAlloc(self.allocator, raw);
    defer self.allocator.free(no_think);
    return Postprocess.stripTranscriptDelimitersAlloc(self.allocator, no_think);
}

pub fn generateStreaming(
    self: *LlamaClient,
    prompt: []const u8,
    max_tokens: u32,
    stream_sink: ?StreamSink,
    stream_userdata: ?*anyopaque,
) ![]u8 {
    return self.generateStreamingWithDeadlineAndPrefix(prompt, 0, max_tokens, stream_sink, stream_userdata, null, null);
}

fn generateStreamingWithDeadline(
    self: *LlamaClient,
    prompt: []const u8,
    max_tokens: u32,
    stream_sink: ?StreamSink,
    stream_userdata: ?*anyopaque,
    deadline_ns: ?i128,
    cancel_flag: ?*const std.atomic.Value(bool),
) ![]u8 {
    return self.generateStreamingWithDeadlineAndPrefix(prompt, 0, max_tokens, stream_sink, stream_userdata, deadline_ns, cancel_flag);
}

pub fn activeStateSnapshotCount(self: *const LlamaClient) usize {
    var count: usize = 0;
    for (&self.state_snapshots) |*slot| {
        if (slot.buf != null) count += 1;
    }
    return count;
}

fn findStateSnapshotSlot(
    slots: *const [max_state_snapshot_slots]StateSnapshotSlot,
    prefix_tokens: []const c.llama_token,
) ?usize {
    for (slots, 0..) |*slot, idx| {
        if (slot.matches(prefix_tokens)) return idx;
    }
    return null;
}

fn selectEvictionSlot(slots: *const [max_state_snapshot_slots]StateSnapshotSlot) usize {
    var victim: usize = 0;
    var oldest_seq: u64 = std.math.maxInt(u64);
    for (slots, 0..) |*slot, idx| {
        if (slot.buf == null) return idx;
        if (slot.last_used_seq < oldest_seq) {
            oldest_seq = slot.last_used_seq;
            victim = idx;
        }
    }
    return victim;
}

fn decodeTokenRangeLocked(
    self: *LlamaClient,
    ctx: *c.llama_context,
    mem: c.llama_memory_t,
    tokens: []c.llama_token,
    deadline_ns: ?i128,
    cancel_flag: ?*const std.atomic.Value(bool),
) !void {
    var offset: usize = 0;
    while (offset < tokens.len) {
        if (cancel_flag) |flag| if (flag.load(.acquire)) {
            c.llama_memory_clear(mem, true);
            self.cached_tokens.clearRetainingCapacity();
            return error.Cancelled;
        };
        if (deadline_ns) |deadline| if (compat.nanoTimestamp() >= deadline) {
            c.llama_memory_clear(mem, true);
            self.cached_tokens.clearRetainingCapacity();
            return error.DeadlineExceeded;
        };
        const chunk_len = @min(self.n_batch, tokens.len - offset);
        const batch = c.llama_batch_get_one(tokens[offset..].ptr, @intCast(chunk_len));
        if (c.llama_decode(ctx, batch) != 0) {
            c.llama_memory_clear(mem, true);
            self.cached_tokens.clearRetainingCapacity();
            return error.DecodeFailed;
        }
        try self.cached_tokens.appendSlice(self.allocator, tokens[offset .. offset + chunk_len]);
        offset += chunk_len;
    }
}

fn saveStateSnapshotLocked(
    self: *LlamaClient,
    ctx: *c.llama_context,
    prefix_tokens: []const c.llama_token,
) void {
    const slot_idx = findStateSnapshotSlot(&self.state_snapshots, prefix_tokens) orelse
        selectEvictionSlot(&self.state_snapshots);
    const slot = &self.state_snapshots[slot_idx];
    slot.clear(self.allocator);

    // Use self-contained host snapshots (`LLAMA_STATE_SEQ_FLAGS_NONE`) so all
    // 4 LRU slots remain mutually independent without clobbering llama.cpp's
    // single per-seq `mem_storage[0]` device buffer.
    const flags: c.llama_state_seq_flags = c.LLAMA_STATE_SEQ_FLAGS_NONE;
    const size = c.llama_state_seq_get_size_ext(ctx, 0, flags);
    if (size == 0) return;
    const buf = self.allocator.alloc(u8, size) catch return;
    const written = c.llama_state_seq_get_data_ext(ctx, buf.ptr, buf.len, 0, flags);
    if (written > 0 and written <= buf.len) {
        const final_buf = if (written == buf.len)
            buf
        else
            self.allocator.realloc(buf, written) catch buf;
        slot.prefix_tokens.appendSlice(self.allocator, prefix_tokens) catch {
            self.allocator.free(final_buf);
            return;
        };
        self.state_snapshot_clock +%= 1;
        if (self.state_snapshot_clock == 0) self.state_snapshot_clock = 1;
        slot.buf = final_buf;
        slot.flags = flags;
        slot.last_used_seq = self.state_snapshot_clock;
        return;
    }
    self.allocator.free(buf);
}

fn generateStreamingWithDeadlineAndPrefix(
    self: *LlamaClient,
    prompt: []const u8,
    static_prefix_bytes: usize,
    max_tokens: u32,
    stream_sink: ?StreamSink,
    stream_userdata: ?*anyopaque,
    deadline_ns: ?i128,
    cancel_flag: ?*const std.atomic.Value(bool),
) ![]u8 {
    self.mutex.lock();
    defer self.mutex.unlock();

    _ = self.model orelse return error.NoModel;
    const ctx = self.ctx orelse return error.NoContext;
    const sampler = self.sampler orelse return error.NoSampler;
    const vocab = self.vocab orelse return error.NoVocab;
    const mem = c.llama_get_memory(ctx);

    if (cancel_flag) |flag| if (flag.load(.acquire)) return error.Cancelled;

    // Tokenize prompt (parse_special=true so chat template markers & <think>
    // map to their exact special token IDs).
    const n_prompt_max: i32 = @intCast(prompt.len + 128);
    const prompt_tokens = try self.allocator.alloc(c.llama_token, @intCast(n_prompt_max));
    defer self.allocator.free(prompt_tokens);

    const prompt_z = try self.allocator.dupeZ(u8, prompt);
    defer self.allocator.free(prompt_z);

    const n_prompt_i32 = c.llama_tokenize(
        vocab,
        prompt_z.ptr,
        @intCast(prompt.len),
        prompt_tokens.ptr,
        n_prompt_max,
        true,
        true,
    );
    if (n_prompt_i32 <= 0) {
        return error.TokenizeFailed;
    }
    const n_prompt: usize = @intCast(n_prompt_i32);
    const n_ctx: usize = @intCast(c.llama_n_ctx(ctx));
    if (n_prompt >= n_ctx) {
        return error.PromptTooLong;
    }

    var common_prefix: usize = 0;

    if (self.is_hybrid_or_recurrent and static_prefix_bytes > 0 and static_prefix_bytes < prompt.len) {
        // Hybrid/recurrent models (e.g. Qwen3.5 DeltaNet) cannot roll back
        // arbitrary suffixes with `llama_memory_seq_rm`. Snapshot the static
        // system-prompt sequence state on-device once and restore it in ~0.5 ms
        // on subsequent utterances.
        var static_prefix_len: usize = 0;
        const pfx_max: i32 = @intCast(static_prefix_bytes + 64);
        const pfx_tokens = try self.allocator.alloc(c.llama_token, @intCast(pfx_max));
        defer self.allocator.free(pfx_tokens);
        const pfx_n_i32 = c.llama_tokenize(
            vocab,
            prompt_z.ptr,
            @intCast(static_prefix_bytes),
            pfx_tokens.ptr,
            pfx_max,
            true,
            true,
        );
        if (pfx_n_i32 > 0) {
            const pfx_n: usize = @min(@as(usize, @intCast(pfx_n_i32)), n_prompt - 1);
            while (static_prefix_len < pfx_n and pfx_tokens[static_prefix_len] == prompt_tokens[static_prefix_len]) {
                static_prefix_len += 1;
            }
        }

        if (static_prefix_len >= 8) {
            if (findStateSnapshotSlot(&self.state_snapshots, prompt_tokens[0..static_prefix_len])) |slot_idx| {
                const slot = &self.state_snapshots[slot_idx];
                const snap = slot.buf.?;
                c.llama_memory_clear(mem, false);
                const restored = c.llama_state_seq_set_data_ext(ctx, snap.ptr, snap.len, 0, slot.flags);
                const pos_max = c.llama_memory_seq_pos_max(mem, 0);
                if (restored > 0 and pos_max + 1 == @as(c.llama_pos, @intCast(static_prefix_len))) {
                    self.state_snapshot_clock +%= 1;
                    if (self.state_snapshot_clock == 0) self.state_snapshot_clock = 1;
                    slot.last_used_seq = self.state_snapshot_clock;
                    self.cached_tokens.clearRetainingCapacity();
                    try self.cached_tokens.appendSlice(self.allocator, prompt_tokens[0..static_prefix_len]);
                    common_prefix = static_prefix_len;
                    self.kv_prefix_hits += 1;
                    self.kv_prefix_tokens_saved += static_prefix_len;
                    self.state_snapshot_hits += 1;
                } else {
                    slot.clear(self.allocator);
                    c.llama_memory_clear(mem, true);
                    self.cached_tokens.clearRetainingCapacity();
                }
            }

            if (common_prefix == 0) {
                c.llama_memory_clear(mem, true);
                self.cached_tokens.clearRetainingCapacity();
                try self.decodeTokenRangeLocked(ctx, mem, prompt_tokens[0..static_prefix_len], deadline_ns, cancel_flag);
                self.saveStateSnapshotLocked(ctx, prompt_tokens[0..static_prefix_len]);
                common_prefix = static_prefix_len;
            }
        } else {
            c.llama_memory_clear(mem, true);
            self.cached_tokens.clearRetainingCapacity();
        }
    } else {
        // Preserve the longest matching KV prefix (typically the static system
        // prompt across utterances). Leave at least 1 token to decode so logits at
        // the final prompt position are freshly populated.
        const max_common = @min(self.cached_tokens.items.len, n_prompt - 1);
        while (common_prefix < max_common and self.cached_tokens.items[common_prefix] == prompt_tokens[common_prefix]) {
            common_prefix += 1;
        }

        if (common_prefix > 0) {
            const removed = c.llama_memory_seq_rm(mem, 0, @intCast(common_prefix), -1);
            const pos_max = c.llama_memory_seq_pos_max(mem, 0);
            if (!removed or pos_max + 1 != @as(c.llama_pos, @intCast(common_prefix))) {
                c.llama_memory_clear(mem, true);
                self.cached_tokens.clearRetainingCapacity();
                common_prefix = 0;
            } else {
                self.cached_tokens.items.len = common_prefix;
                self.kv_prefix_hits += 1;
                self.kv_prefix_tokens_saved += common_prefix;
            }
        } else {
            c.llama_memory_clear(mem, true);
            self.cached_tokens.clearRetainingCapacity();
        }
    }

    // Decode remaining prompt tokens in `n_batch`-sized chunks.
    try self.decodeTokenRangeLocked(ctx, mem, prompt_tokens[common_prefix..n_prompt], deadline_ns, cancel_flag);

    if (deadline_ns) |deadline| if (compat.nanoTimestamp() >= deadline) return error.DeadlineExceeded;

    // Generate tokens
    var output: std.ArrayListUnmanaged(u8) = .empty;
    errdefer output.deinit(self.allocator);
    const stream_interval_ns: i128 = 40 * std.time.ns_per_ms;
    var last_stream_ns: i128 = compat.nanoTimestamp() - stream_interval_ns;
    var last_streamed_len: usize = 0;

    var n_cur: usize = n_prompt;
    const n_max: usize = @min(n_ctx, n_prompt + @as(usize, max_tokens));

    while (n_cur < n_max) {
        if (cancel_flag) |flag| if (flag.load(.acquire)) return error.Cancelled;
        if (deadline_ns) |deadline| if (compat.nanoTimestamp() >= deadline) return error.DeadlineExceeded;
        const new_token = c.llama_sampler_sample(sampler, ctx, -1);

        if (c.llama_vocab_is_eog(vocab, new_token)) {
            break;
        }

        // Convert token to text
        var buf: [256]u8 = undefined;
        const n = c.llama_token_to_piece(vocab, new_token, &buf, buf.len, 0, true);
        if (n > 0) {
            try output.appendSlice(self.allocator, buf[0..@intCast(n)]);

            if (stream_sink) |sink| {
                const now_ns = compat.nanoTimestamp();
                if (output.items.len > last_streamed_len and now_ns - last_stream_ns >= stream_interval_ns) {
                    sink(stream_userdata, output.items);
                    last_stream_ns = now_ns;
                    last_streamed_len = output.items.len;
                }
            }
        }

        // Decode next token
        var token_buf = [_]c.llama_token{new_token};
        const batch = c.llama_batch_get_one(&token_buf, 1);
        if (c.llama_decode(ctx, batch) != 0) {
            c.llama_memory_clear(mem, true);
            self.cached_tokens.clearRetainingCapacity();
            break;
        }
        try self.cached_tokens.append(self.allocator, new_token);

        n_cur += 1;
    }

    if (stream_sink) |sink| {
        if (output.items.len > last_streamed_len) {
            sink(stream_userdata, output.items);
        }
    }

    return output.toOwnedSlice(self.allocator);
}

pub fn formatTranscript(self: *LlamaClient, transcript: []const u8) ![]u8 {
    const user_prompt = try Postprocess.wrapTranscriptUserPrompt(self.allocator, transcript);
    defer self.allocator.free(user_prompt);
    return self.generateChatWithin(
        Postprocess.conservative_system_prompt,
        user_prompt,
        Postprocess.boundedMaxTokens(transcript),
        Postprocess.llm_deadline_ms,
        null,
    );
}

test "state snapshot cache selects empty slots first and evicts LRU across 4 slots" {
    const allocator = std.testing.allocator;
    var slots: [max_state_snapshot_slots]StateSnapshotSlot = [_]StateSnapshotSlot{.{}} ** max_state_snapshot_slots;
    defer for (&slots) |*slot| slot.deinit(allocator);

    const p0 = [_]c.llama_token{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const p1 = [_]c.llama_token{ 1, 2, 3, 4, 5, 6, 7, 9 };
    const p2 = [_]c.llama_token{ 1, 2, 3, 4, 5, 6, 7, 10 };
    const p3 = [_]c.llama_token{ 1, 2, 3, 4, 5, 6, 7, 11 };

    const all_prefixes = [_][]const c.llama_token{ &p0, &p1, &p2, &p3 };
    for (all_prefixes, 0..) |pfx, i| {
        const idx = selectEvictionSlot(&slots);
        try std.testing.expectEqual(i, idx);
        try slots[idx].prefix_tokens.appendSlice(allocator, pfx);
        slots[idx].buf = try allocator.alloc(u8, 8);
        slots[idx].last_used_seq = @intCast(i + 1);
    }

    // All 4 prefixes match cleanly.
    for (all_prefixes, 0..) |pfx, i| {
        try std.testing.expectEqual(@as(?usize, i), findStateSnapshotSlot(&slots, pfx));
    }

    // Touch slot 0 so slot 1 becomes the least recently used.
    slots[0].last_used_seq = 10;
    try std.testing.expectEqual(@as(usize, 1), selectEvictionSlot(&slots));
}

test "Qwen3.5 hybrid on-device state snapshot accelerates repeated and multi-prompt calls" {
    const home_z = compat.getenv("HOME") orelse return;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const model_path = try std.fmt.bufPrint(&path_buf, "{s}/.whispy/models/Qwen3.5-0.8B-Q4_K_M.gguf", .{home_z});
    compat.accessAbsolute(model_path) catch return;

    var client = try LlamaClient.init(std.testing.allocator, .{
        .model_path = model_path,
        .n_ctx = 1024,
        .n_threads = 4,
    });
    defer client.deinit();

    try std.testing.expect(client.is_hybrid_or_recurrent);

    const usr1 = try Postprocess.wrapTranscriptUserPrompt(std.testing.allocator, "open settings");
    defer std.testing.allocator.free(usr1);
    const out1 = try client.generateChatWithin(
        Postprocess.conservative_system_prompt,
        usr1,
        Postprocess.boundedMaxTokens("open settings"),
        Postprocess.llm_deadline_ms,
        null,
    );
    defer std.testing.allocator.free(out1);
    try std.testing.expect(out1.len > 0);
    try std.testing.expectEqual(@as(usize, 1), client.activeStateSnapshotCount());

    // Switch to code prompt (slot 2), then back to conservative prompt (slot 1 hit!),
    // then back to code prompt (slot 2 hit!).
    const usr2 = try Postprocess.wrapTranscriptUserPrompt(std.testing.allocator, "stop recording");
    defer std.testing.allocator.free(usr2);
    const out_code1 = try client.generateChatWithin(
        Postprocess.code_polish_system_prompt,
        usr2,
        Postprocess.boundedMaxTokens("stop recording"),
        Postprocess.llm_deadline_ms,
        null,
    );
    defer std.testing.allocator.free(out_code1);
    try std.testing.expect(out_code1.len > 0);
    try std.testing.expectEqual(@as(usize, 2), client.activeStateSnapshotCount());

    const out2 = try client.generateChatWithin(
        Postprocess.conservative_system_prompt,
        usr2,
        Postprocess.boundedMaxTokens("stop recording"),
        Postprocess.llm_deadline_ms,
        null,
    );
    defer std.testing.allocator.free(out2);
    try std.testing.expect(out2.len > 0);
    try std.testing.expectEqual(@as(usize, 1), client.state_snapshot_hits);

    const out_code2 = try client.generateChatWithin(
        Postprocess.code_polish_system_prompt,
        usr1,
        Postprocess.boundedMaxTokens("open settings"),
        Postprocess.llm_deadline_ms,
        null,
    );
    defer std.testing.allocator.free(out_code2);
    try std.testing.expect(out_code2.len > 0);
    try std.testing.expectEqual(@as(usize, 2), client.state_snapshot_hits);
    try std.testing.expectEqual(@as(usize, 2), client.kv_prefix_hits);
    try std.testing.expect(client.kv_prefix_tokens_saved >= 100);
}
