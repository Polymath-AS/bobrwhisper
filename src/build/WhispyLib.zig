const std = @import("std");
const AsrBuild = @import("AsrBuild.zig");
const LibCapture = @import("LibCapture.zig");
const SharedDeps = @import("SharedDeps.zig");
const CombineArchivesStep = @import("CombineArchivesStep.zig");

pub const WhispyLib = @This();

/// Installed archive name for the app-core FFI library (`include/whispy.h`).
/// Kept distinct from `LibWhisper.lib_name` ("whispy") so `zig build` and
/// `zig build libwhisper` can both install into the same `lib/` prefix without
/// overwriting `lib/libwhispy.a`.
pub const lib_name = "whispy-core";

step: *std.Build.Step,
output: std.Build.LazyPath,
lib: ?*std.Build.Step.Compile = null,

pub fn init(b: *std.Build, deps: *const SharedDeps) !WhispyLib {
    const asr_module = AsrBuild.createModule(b, deps, deps.target, deps.optimize);
    const audio_module = b.createModule(.{
        .root_source_file = b.path("src/audio/main.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    const capture_module = LibCapture.createModule(b, audio_module, deps.target, deps.optimize);
    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    root_module.addImport("asr", asr_module);
    root_module.addImport("audio", audio_module);
    root_module.addImport("capture", capture_module);

    const lib = b.addLibrary(.{
        .name = lib_name,
        .root_module = root_module,
        .linkage = .static,
    });
    AsrBuild.addAllBridges(b, lib, deps, deps.optimize);

    try deps.link(b, lib);

    return .{
        .step = &lib.step,
        .output = lib.getEmittedBin(),
        .lib = lib,
    };
}

pub fn initStatic(b: *std.Build, deps: *const SharedDeps) !WhispyLib {
    const asr_module = AsrBuild.createModule(b, deps, deps.target, deps.optimize);
    const audio_module = b.createModule(.{
        .root_source_file = b.path("src/audio/main.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    const capture_module = LibCapture.createModule(b, audio_module, deps.target, deps.optimize);
    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    root_module.addImport("asr", asr_module);
    root_module.addImport("audio", audio_module);
    root_module.addImport("capture", capture_module);

    const lib = b.addLibrary(.{
        .name = lib_name,
        .root_module = root_module,
        .linkage = .static,
    });
    AsrBuild.addAllBridges(b, lib, deps, deps.optimize);

    try deps.linkForStaticCombine(b, lib);
    lib.bundle_compiler_rt = true;

    // The LazyPaths below already establish the dependency on each producing
    // step, so no explicit dependOn is needed.
    var archive_sources: [5]std.Build.LazyPath = undefined;
    var source_count: usize = 0;
    archive_sources[source_count] = lib.getEmittedBin();
    source_count += 1;
    archive_sources[source_count] = deps.whisper.lib.getEmittedBin();
    source_count += 1;
    if (deps.llama) |llama| {
        archive_sources[source_count] = llama.lib.getEmittedBin();
        source_count += 1;
    }
    archive_sources[source_count] = deps.ggml.lib.getEmittedBin();
    source_count += 1;
    if (deps.tinyasr) |ta| {
        archive_sources[source_count] = ta.lib;
        source_count += 1;
    }

    const combined = CombineArchivesStep.create(b, .{
        .name = "whispy",
        .ofmt = deps.target.result.ofmt,
        .sources = archive_sources[0..source_count],
        .strip_debug = deps.optimize != .Debug,
    });

    return .{
        .step = combined.step,
        .output = combined.output,
    };
}

pub fn install(self: *const WhispyLib, b: *std.Build) void {
    b.getInstallStep().dependOn(self.step);
}
