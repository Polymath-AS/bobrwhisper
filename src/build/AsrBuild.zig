const std = @import("std");
const SharedDeps = @import("SharedDeps.zig");

pub fn createModule(
    b: *std.Build,
    deps: *const SharedDeps,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    return createModuleWithOptions(b, deps, target, optimize, deps.tinyasr != null);
}

/// Variant for standalone `libwhisper`, which exposes only the Whisper C ABI
/// and must build in offline/Rust-free environments without linking TinyASR.
pub fn createWhisperOnlyModule(
    b: *std.Build,
    deps: *const SharedDeps,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    return createModuleWithOptions(b, deps, target, optimize, false);
}

fn createModuleWithOptions(
    b: *std.Build,
    deps: *const SharedDeps,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    enable_tinyasr: bool,
) *std.Build.Module {
    const asr_module = b.createModule(.{
        .root_source_file = b.path("pkg/asr/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const opts = b.addOptions();
    opts.addOption(bool, "enable_tinyasr", enable_tinyasr and deps.tinyasr != null);
    asr_module.addOptions("asr_options", opts);

    asr_module.addIncludePath(b.path("pkg/asr"));
    asr_module.addIncludePath(deps.whisper.include_path);
    asr_module.addIncludePath(deps.llama.ggml_include_path);
    if (enable_tinyasr) {
        if (deps.tinyasr) |ta| {
            asr_module.addIncludePath(ta.include_path);
        }
    }
    return asr_module;
}

pub fn addWhisperBridge(
    b: *std.Build,
    compile: *std.Build.Step.Compile,
    deps: *const SharedDeps,
    optimize: std.builtin.OptimizeMode,
) void {
    addWhisperBridgeToModule(b, compile.root_module, deps, optimize);
}

pub fn addTinyAsrBridge(
    b: *std.Build,
    compile: *std.Build.Step.Compile,
    deps: *const SharedDeps,
    optimize: std.builtin.OptimizeMode,
) void {
    addTinyAsrBridgeToModule(b, compile.root_module, deps, optimize);
}

pub fn addAllBridges(
    b: *std.Build,
    compile: *std.Build.Step.Compile,
    deps: *const SharedDeps,
    optimize: std.builtin.OptimizeMode,
) void {
    addWhisperBridge(b, compile, deps, optimize);
    addTinyAsrBridge(b, compile, deps, optimize);
}

/// Module-level variant, needed for `b.addModule` exports: a public module has
/// no Compile step of its own, but must still carry the bridge or every
/// consumer hits undefined `whispy_whisper_*` symbols.
pub fn addWhisperBridgeToModule(
    b: *std.Build,
    module: *std.Build.Module,
    deps: *const SharedDeps,
    optimize: std.builtin.OptimizeMode,
) void {
    module.addCSourceFiles(.{
        .root = b.path("pkg/asr"),
        .files = &.{"whisper_bridge.c"},
        .flags = bridgeFlags(optimize),
    });
    module.addIncludePath(deps.whisper.include_path);
    module.addIncludePath(deps.llama.ggml_include_path);
}

pub fn addTinyAsrBridgeToModule(
    b: *std.Build,
    module: *std.Build.Module,
    deps: *const SharedDeps,
    optimize: std.builtin.OptimizeMode,
) void {
    const ta = deps.tinyasr orelse return;
    module.addCSourceFiles(.{
        .root = b.path("pkg/asr"),
        .files = &.{"tinyasr_bridge.c"},
        .flags = bridgeFlags(optimize),
    });
    module.addIncludePath(ta.include_path);
}

fn bridgeFlags(optimize: std.builtin.OptimizeMode) []const []const u8 {
    return if (optimize == .Debug)
        &.{ "-O2", "-fno-sanitize=undefined", "-fvisibility=hidden" }
    else
        &.{"-fvisibility=hidden"};
}
