const std = @import("std");
const AppleSdk = @import("AppleSdk.zig");
const llama_build = @import("llama.zig");

pub const WhisperLib = struct {
    lib: *std.Build.Step.Compile,
    include_path: std.Build.LazyPath,
};

pub fn build(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    ggml: llama_build.GgmlLib,
) !?WhisperLib {
    const whisper_dep = b.lazyDependency("whisper", .{}) orelse return null;
    const is_ios_simulator = target.result.os.tag == .ios and target.result.abi == .simulator;
    const has_metal = target.result.os.tag.isDarwin() and !is_ios_simulator;

    const whisper_lib = b.addLibrary(.{
        // Keep the vendored implementation distinct from the public
        // libwhisper artifact produced by this repository.
        .name = "whisper-cpp",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libcpp = true,
        }),
        .linkage = .static,
    });

    whisper_lib.root_module.addIncludePath(whisper_dep.path("include"));
    whisper_lib.root_module.addIncludePath(whisper_dep.path("src"));
    whisper_lib.root_module.addIncludePath(ggml.include_path);

    var flags = std.ArrayListUnmanaged([]const u8).empty;
    defer flags.deinit(b.graph.arena);
    try flags.appendSlice(b.graph.arena, &.{ "-std=c++17", "-fvisibility=hidden" });
    if (target.result.os.tag.isDarwin()) {
        try flags.append(b.graph.arena, "-D_DARWIN_C_SOURCE");
        // The CLI also links the full llama model registry and embedded Metal
        // sources. On arm64 that can place ggml more than 128 MiB away from
        // whisper.o, outside a direct branch relocation's range. Zig's Mach-O
        // linker does not currently synthesize a thunk for every such call.
        if (target.result.cpu.arch == .aarch64) {
            try flags.append(b.graph.arena, "-mcmodel=large");
        }
    }
    if (has_metal) {
        try flags.appendSlice(b.graph.arena, &.{
            "-DGGML_USE_METAL",
            "-DGGML_USE_BLAS",
            "-DGGML_USE_CPU",
            "-DGGML_USE_ACCELERATE",
        });
    } else if (target.result.os.tag.isDarwin()) {
        try flags.appendSlice(b.graph.arena, &.{
            "-D_DARWIN_C_SOURCE",
            "-DGGML_USE_BLAS",
            "-DGGML_USE_CPU",
            "-DGGML_USE_ACCELERATE",
        });
    } else {
        try flags.appendSlice(b.graph.arena, &.{ "-D_GNU_SOURCE", "-DGGML_USE_CPU" });
    }
    try flags.append(b.graph.arena, "-DWHISPER_VERSION=\"1.0.0\"");

    whisper_lib.root_module.addCSourceFiles(.{
        .root = whisper_dep.path("src"),
        .files = &.{"whisper.cpp"},
        .flags = flags.items,
    });

    whisper_lib.root_module.linkLibrary(ggml.lib);

    if (target.result.os.tag.isDarwin()) {
        try AppleSdk.addPaths(b, whisper_lib);
    }

    return .{
        .lib = whisper_lib,
        .include_path = whisper_dep.path("include"),
    };
}

pub fn link(compile: *std.Build.Step.Compile, whisper: WhisperLib) void {
    compile.root_module.linkLibrary(whisper.lib);
    compile.root_module.addIncludePath(whisper.include_path);
}
