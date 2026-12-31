const std = @import("std");
const AsrBuild = @import("AsrBuild.zig");
const LibCapture = @import("LibCapture.zig");
const SharedDeps = @import("SharedDeps.zig");

pub const WhispyCLI = @This();

step: *std.Build.Step,
exe: *std.Build.Step.Compile,
metal_resources: ?SharedDeps.MetalResources,

pub fn init(b: *std.Build, deps: *const SharedDeps) !WhispyCLI {
    // Force ReleaseFast for CLI - ggml uses pointer arithmetic patterns that
    // trigger Zig's runtime safety checks (null pointer offset) in Debug mode
    const cli_optimize: std.builtin.OptimizeMode = if (deps.optimize == .Debug) .ReleaseFast else deps.optimize;
    // Non-null: the caller already holds resolved deps, so the lazy fetch this
    // re-resolution goes through is a cache hit.
    const cli_deps = try deps.retargetWithOptimize(b, deps.target, cli_optimize) orelse return error.DependencyNotFetched;
    const asr_module = AsrBuild.createModule(b, &cli_deps, deps.target, cli_optimize);
    const audio_module = b.createModule(.{
        .root_source_file = b.path("src/audio/main.zig"),
        .target = deps.target,
        .optimize = cli_optimize,
    });
    const capture_module = LibCapture.createModule(b, audio_module, deps.target, cli_optimize);
    const root_module = b.createModule(.{
        .root_source_file = b.path("src/cli.zig"),
        .target = deps.target,
        .optimize = cli_optimize,
    });
    root_module.addImport("asr", asr_module);
    root_module.addImport("audio", audio_module);
    root_module.addImport("capture", capture_module);
    const vaxis = b.dependency("vaxis", .{
        .target = deps.target,
        .optimize = cli_optimize,
    });
    root_module.addImport("vaxis", vaxis.module("vaxis"));

    const exe = b.addExecutable(.{
        .name = "whispy-cli",
        .root_module = root_module,
    });
    AsrBuild.addWhisperBridge(b, exe, &cli_deps, cli_optimize);

    try cli_deps.link(b, exe);

    return .{
        .step = &exe.step,
        .exe = exe,
        .metal_resources = cli_deps.metal_resources,
    };
}

pub fn install(self: *const WhispyCLI, b: *std.Build) void {
    b.installArtifact(self.exe);
    if (self.metal_resources) |res| {
        // Merge metal shader with inlined headers
        const merge_cmd = b.addSystemCommand(&.{"scripts/merge-metal.sh"});
        merge_cmd.addFileArg(res.shader);
        merge_cmd.addFileArg(res.common_header);
        merge_cmd.addFileArg(res.impl_header);
        const merged_metal = merge_cmd.addOutputFileArg("ggml-metal.metal");

        const install_shader = b.addInstallFile(merged_metal, "share/ggml-metal.metal");
        b.getInstallStep().dependOn(&install_shader.step);
    }
}

pub fn addRunStep(self: *const WhispyCLI, b: *std.Build) *std.Build.Step.Run {
    const run = b.addRunArtifact(self.exe);
    run.step.dependOn(b.getInstallStep());

    // Set Metal shader path for ggml
    if (self.metal_resources) |_| {
        run.setEnvironmentVariable("GGML_METAL_PATH_RESOURCES", b.getInstallPath(.prefix, "share"));
    }

    if (b.args) |args| {
        run.addArgs(args);
    }
    return run;
}
