const std = @import("std");
const builtin = @import("builtin");
const buildpkg = @import("src/build/main.zig");

comptime {
    if (builtin.zig_version.major != 0 or builtin.zig_version.minor != 16) {
        @compileError(
            "Whispy requires Zig 0.16.x (run inside `nix develop` or install Zig 0.16.0); found " ++
                builtin.zig_version_string,
        );
    }
}

pub fn build(b: *std.Build) !void {
    const config = buildpkg.Config.init(b);
    // whisper.cpp and llama.cpp are lazy dependencies. On a first run they are
    // not on disk yet: `lazyDependency` has queued the fetch and returned null,
    // and the build runner re-runs this script once it finishes. Declaring no
    // steps at all is the correct response, not an error.
    const deps = try buildpkg.SharedDeps.init(b, &config) orelse return;
    const asr_module = buildpkg.AsrBuild.createModule(b, &deps, config.target, config.optimize);

    // Steps
    const run_cli_step = b.step("run-cli", "Run CLI");
    const run_step = b.step("run", "Build and run macOS app");
    const xcframework_step = b.step("xcframework", "Build XCFramework for macOS");
    const xcframework_ios_step = b.step("xcframework-ios", "Build XCFramework for iOS");
    const macos_step = b.step("macos", "Build macOS app via Xcode");
    const ios_step = b.step("ios", "Build iOS app via Xcode");
    const test_step = b.step("test", "Run unit tests");
    const lint_step = b.step("lint", "Run architectural, naming, ABI, and dependency-pin lints");
    const test_libwhisper_step = b.step("test-libwhisper", "Run standalone libwhisper tests");
    const test_asr_step = b.step("test-asr", "Run ASR package unit & adapter tests (Whisper + TinyASR)");
    const bench_asr_step = b.step("bench-asr", "Benchmark TinyASR vs Whisper on real snippets and multi-thread RSS scaling");
    const test_audio_step = b.step("test-audio", "Run audio processing library tests (no model or device needed)");
    const test_capture_step = b.step("test-capture", "Run capture library tests (no device needed)");
    const test_recording_ui_step = b.step("test-recording-ui", "Run live and offline spectrogram UI tests (no device needed)");
    const test_sensibility_step = b.step("test-sensibility", "Run transcript-drop policy tests (no model or device needed)");
    const bench_libwhisper_step = b.step("bench-libwhisper", "Benchmark the standalone libwhisper C API");
    const bench_suite_step = b.step("bench-suite", "Run unified 4-axis Quality, Latency, RSS & Concurrency benchmark suite");
    const bench_noise_step = b.step("bench-noise", "Run environmental noise mixing & ASR robustness stress benchmark");
    const bench_simd_step = b.step("bench-simd", "Benchmark the vectorized audio helpers against their scalar originals");
    const bench_downmix_step = b.step("bench-downmix-poop", "Install the fixed-workload downmix benchmark for comparison with poop");
    const libwhisper_step = b.step("libwhisper", "Build and install the standalone libwhisper C library");
    const libaudio_step = b.step("libaudio", "Build and install the standalone audio processing C library");
    const libcapture_step = b.step("libcapture", "Build and install the standalone capture C library");

    // Public Zig module for dependency consumers. It carries the ASR bridges
    // and their link dependencies, so importing it is sufficient — a bare
    // module would leave consumers with undefined `whispy_whisper_*` /
    // `whispy_tinyasr_*` symbols.
    const public_module = b.addModule("whispy", .{
        .root_source_file = b.path("pkg/asr/main.zig"),
        .target = config.target,
        .optimize = config.optimize,
        .link_libc = true,
    });
    const public_opts = b.addOptions();
    public_opts.addOption(bool, "enable_tinyasr", deps.tinyasr != null);
    public_module.addOptions("asr_options", public_opts);
    public_module.addIncludePath(b.path("pkg/asr"));
    buildpkg.AsrBuild.addWhisperBridgeToModule(b, public_module, &deps, config.optimize);
    buildpkg.AsrBuild.addTinyAsrBridgeToModule(b, public_module, &deps, config.optimize);
    deps.linkAsrModule(public_module);

    // Standalone transcription library. Its install step is intentionally
    // separate from the app/XCFramework path and has no Swift requirements.
    const libwhisper = try buildpkg.LibWhisper.init(b, &deps);
    libwhisper.install(b, libwhisper_step);

    // App-core FFI library (`libwhispy-core.a` + `include/whispy.h`), kept
    // distinct from `LibWhisper`'s `libwhispy.{a,dylib,so}` in `lib/`.
    const lib = try buildpkg.WhispyLib.init(b, &deps);
    if (lib.lib) |l| b.installArtifact(l);
    b.installFile("include/whispy.h", "include/whispy.h");
    b.installFile("include/module.modulemap", "include/module.modulemap");

    // CLI
    const cli = try buildpkg.WhispyCLI.init(b, &deps);
    cli.install(b);
    run_cli_step.dependOn(&cli.addRunStep(b).step);

    // Apple application artifacts are not even initialized on other hosts.
    // This keeps the standalone library build free of Xcode/Swift SDK probes.
    if (builtin.os.tag == .macos) {
        // Neither can be null here: SharedDeps.init above already forced the
        // lazy fetch, so returning early cannot strand the steps declared below.
        const macos_xcframework = try buildpkg.WhispyXCFramework.init(b, &config, .macos) orelse return;
        xcframework_step.dependOn(macos_xcframework.step);

        const ios_xcframework = try buildpkg.WhispyXCFramework.init(b, &config, .ios) orelse return;
        xcframework_ios_step.dependOn(ios_xcframework.step);

        const macos_app = buildpkg.WhispyXcodebuild.init(b, &config, &macos_xcframework, .macos);
        macos_step.dependOn(macos_app.step);
        run_step.dependOn(&buildpkg.WhispyXcodebuild.addRunStep(b, &macos_app).step);

        const ios_app = buildpkg.WhispyXcodebuild.init(b, &config, &ios_xcframework, .ios);
        ios_step.dependOn(ios_app.step);
    } else {
        // Fail loudly instead of reporting success for a step that built
        // nothing. These need Xcode and a Swift toolchain; libwhisper does not,
        // which is why it is reachable on every host.
        const unavailable = b.addFail(
            "Apple app and XCFramework targets require a macOS host with Xcode. " ++
                "Use `zig build libwhisper` for the host-independent C library.",
        );
        for ([_]*std.Build.Step{
            xcframework_step,
            xcframework_ios_step,
            macos_step,
            ios_step,
            run_step,
        }) |step| step.dependOn(&unavailable.step);
    }

    // Tests
    const audio_module = b.addModule("whispy-audio", .{
        .root_source_file = b.path("src/audio/main.zig"),
        .target = config.target,
        .optimize = config.optimize,
    });
    const capture_module = b.addModule("whispy-capture", .{
        .root_source_file = b.path("src/capture/main.zig"),
        .target = config.target,
        .optimize = config.optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "audio", .module = audio_module }},
    });
    buildpkg.LibCapture.linkPlatformAudio(capture_module, config.target.result.os.tag);

    const test_root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = config.target,
        .optimize = config.optimize,
    });
    test_root_module.addImport("asr", asr_module);
    test_root_module.addImport("audio", audio_module);
    test_root_module.addImport("capture", capture_module);
    const lib_tests = b.addTest(.{
        .root_module = test_root_module,
    });
    buildpkg.AsrBuild.addAllBridges(b, lib_tests, &deps, config.optimize);
    try deps.link(b, lib_tests);
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);

    // Direct `pkg/asr` tests (ModelRegistry, Recognition, WhisperCppAdapter,
    // TinyAsrAdapter JSON/streaming/EOU parsing, and shared-weight session tests).
    const asr_test_module = buildpkg.AsrBuild.createModule(b, &deps, config.target, config.optimize);
    const asr_tests = b.addTest(.{
        .root_module = asr_test_module,
    });
    buildpkg.AsrBuild.addAllBridges(b, asr_tests, &deps, config.optimize);
    try deps.linkAsr(b, asr_tests);
    const run_asr_tests = b.addRunArtifact(asr_tests);
    test_asr_step.dependOn(&run_asr_tests.step);
    test_step.dependOn(&run_asr_tests.step);

    // Real-audio + multi-thread shared-weight concurrency & RSS benchmark for
    // TinyASR and Whisper (compiled under `test` so it cannot rot).
    const bench_asr_opt: std.builtin.OptimizeMode = if (config.optimize == .Debug) .ReleaseFast else config.optimize;
    const bench_asr_deps = try deps.retargetWithOptimize(b, config.target, bench_asr_opt) orelse return;
    const bench_asr_asr_module = buildpkg.AsrBuild.createModule(b, &bench_asr_deps, config.target, bench_asr_opt);
    const bench_asr_exe = b.addExecutable(.{
        .name = "asr-concurrency-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/asr-concurrency-bench/main.zig"),
            .target = config.target,
            .optimize = bench_asr_opt,
            .link_libc = true,
            .imports = &.{.{ .name = "asr", .module = bench_asr_asr_module }},
        }),
    });
    bench_asr_exe.root_module.addCSourceFiles(.{
        .root = b.path("examples/asr-concurrency-bench"),
        .files = &.{"rss.c"},
    });
    buildpkg.AsrBuild.addAllBridges(b, bench_asr_exe, &bench_asr_deps, bench_asr_opt);
    try bench_asr_deps.linkAsr(b, bench_asr_exe);
    const run_bench_asr = b.addRunArtifact(bench_asr_exe);
    if (b.args) |args| run_bench_asr.addArgs(args);
    bench_asr_step.dependOn(&run_bench_asr.step);
    test_step.dependOn(&bench_asr_exe.step);

    // Sensibility decides whether a transcript ever reaches the user, and it is
    // pure std — no whisper, no ggml, no model. It gets its own fast step for
    // the same reason the audio and lint tests do: quick iteration without
    // compiling or linking the native inference stack.
    const sensibility_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/Sensibility.zig"),
            .target = config.target,
            .optimize = config.optimize,
        }),
    });
    const run_sensibility_tests = b.addRunArtifact(sensibility_tests);
    test_sensibility_step.dependOn(&run_sensibility_tests.step);
    test_step.dependOn(&run_sensibility_tests.step);

    // Pure-std architectural, naming, C ABI, pin-sync, and doc-freshness lints.
    // Runs on every host with zero native or model dependencies.
    const lint_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lint.zig"),
            .target = config.target,
            .optimize = config.optimize,
        }),
    });
    const run_lint_tests = b.addRunArtifact(lint_tests);
    lint_step.dependOn(&run_lint_tests.step);
    test_step.dependOn(&run_lint_tests.step);

    const libwhisper_asr_module = buildpkg.AsrBuild.createWhisperOnlyModule(b, &deps, config.target, config.optimize);
    const libwhisper_test_module = b.createModule(.{
        .root_source_file = b.path("src/libwhisper.zig"),
        .target = config.target,
        .optimize = config.optimize,
    });
    libwhisper_test_module.addImport("asr", libwhisper_asr_module);
    const libwhisper_tests = b.addTest(.{ .root_module = libwhisper_test_module });
    buildpkg.AsrBuild.addWhisperBridge(b, libwhisper_tests, &deps, config.optimize);
    try deps.linkWhisper(b, libwhisper_tests);
    const run_libwhisper_tests = b.addRunArtifact(libwhisper_tests);
    test_libwhisper_step.dependOn(&run_libwhisper_tests.step);
    test_step.dependOn(&run_libwhisper_tests.step);

    // Smoke-test the C ABI from a real C translation unit against the installed
    // static archive. The Zig tests cannot catch header/ABI drift on their own.
    const c_smoke = try libwhisper.addCExample(
        b,
        &deps,
        "examples/c-smoke/main.c",
        "libwhisper-c-smoke",
    );
    const run_c_smoke = b.addRunArtifact(c_smoke);
    run_c_smoke.expectExitCode(0);
    test_libwhisper_step.dependOn(&run_c_smoke.step);
    test_step.dependOn(&run_c_smoke.step);

    // Audio processing library. It depends on nothing — no whisper, no ggml, no
    // platform audio API, no model fixture — which is why it has its own test
    // step: it is the one part of this project that can be worked on and
    // verified without an Apple toolchain or a microphone.
    const audio_tests = b.addTest(.{ .root_module = audio_module });
    test_audio_step.dependOn(&b.addRunArtifact(audio_tests).step);
    test_step.dependOn(&b.addRunArtifact(audio_tests).step);

    // The recording spectrogram is pure terminal rendering and FFT math. Test
    // it separately from the CLI so no microphone, model, or ASR linkage is
    // needed to verify its dB scaling and rolling history.
    const vaxis_tests_dep = b.dependency("vaxis", .{
        .target = config.target,
        .optimize = config.optimize,
    });
    const recording_ui_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/recording_ui.zig"),
            .target = config.target,
            .optimize = config.optimize,
            .imports = &.{
                .{ .name = "audio", .module = audio_module },
                .{ .name = "vaxis", .module = vaxis_tests_dep.module("vaxis") },
            },
        }),
    });
    const run_recording_ui_tests = b.addRunArtifact(recording_ui_tests);
    test_recording_ui_step.dependOn(&run_recording_ui_tests.step);
    test_step.dependOn(&run_recording_ui_tests.step);

    const audio_inspector_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/audio_inspector_ui.zig"),
            .target = config.target,
            .optimize = config.optimize,
            .imports = &.{
                .{ .name = "audio", .module = audio_module },
                .{ .name = "vaxis", .module = vaxis_tests_dep.module("vaxis") },
            },
        }),
    });
    const run_audio_inspector_tests = b.addRunArtifact(audio_inspector_tests);
    test_recording_ui_step.dependOn(&run_audio_inspector_tests.step);
    test_step.dependOn(&run_audio_inspector_tests.step);

    // Capture library. Depends on the audio library for format conversion and on
    // nothing else; the ASR library is not involved in either direction. Links
    // the platform audio API, so unlike the audio library it is not dependency
    // free — but the backend for an unsupported host reports a runtime error
    // rather than failing to build.
    const capture_tests = b.addTest(.{ .root_module = capture_module });
    if (config.target.result.os.tag.isDarwin()) {
        try buildpkg.AppleSdk.addPaths(b, capture_tests);
    }
    test_capture_step.dependOn(&b.addRunArtifact(capture_tests).step);
    test_step.dependOn(&b.addRunArtifact(capture_tests).step);

    const audio_capture_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/audio/AudioCapture.zig"),
            .target = config.target,
            .optimize = config.optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "audio", .module = audio_module },
                .{ .name = "capture", .module = capture_module },
            },
        }),
    });
    if (config.target.result.os.tag.isDarwin()) {
        try buildpkg.AppleSdk.addPaths(b, audio_capture_tests);
    }
    test_capture_step.dependOn(&b.addRunArtifact(audio_capture_tests).step);
    test_step.dependOn(&b.addRunArtifact(audio_capture_tests).step);

    const audio_device_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/audio/AudioDevice.zig"),
            .target = config.target,
            .optimize = config.optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "capture", .module = capture_module }},
        }),
    });
    if (config.target.result.os.tag.isDarwin()) {
        try buildpkg.AppleSdk.addPaths(b, audio_device_tests);
    }
    test_capture_step.dependOn(&b.addRunArtifact(audio_device_tests).step);
    test_step.dependOn(&b.addRunArtifact(audio_device_tests).step);

    // And its C ABI.
    const libcapture = try buildpkg.LibCapture.init(b, capture_module, config.target, config.optimize);
    libcapture.install(b, libcapture_step);

    const libcapture_abi_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lib_capture.zig"),
            .target = config.target,
            .optimize = config.optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "capture", .module = capture_module }},
        }),
    });
    if (config.target.result.os.tag.isDarwin()) {
        try buildpkg.AppleSdk.addPaths(b, libcapture_abi_tests);
    }
    test_capture_step.dependOn(&b.addRunArtifact(libcapture_abi_tests).step);
    test_step.dependOn(&b.addRunArtifact(libcapture_abi_tests).step);

    const capture_smoke = try libcapture.addCExample(
        b,
        config.target,
        config.optimize,
        "examples/capture-smoke/main.c",
        "whispy-capture-smoke",
    );
    const run_capture_smoke = b.addRunArtifact(capture_smoke);
    // .inherit rather than an exit-code check: the check variant also inspects
    // stderr, and the ALSA library logs there on a machine with no capture
    // device, which is not a failure of ours. .inherit still fails the step on a
    // non-zero exit, which is the signal that matters.
    run_capture_smoke.stdio = .inherit;
    test_capture_step.dependOn(&run_capture_smoke.step);
    test_step.dependOn(&run_capture_smoke.step);

    // Its C ABI, installed as libwhispy-audio with a header under
    // include/whispy/, following ghostty's include/ghostty/vt.h layout.
    const libaudio = buildpkg.LibAudio.init(b, audio_module, config.target, config.optimize);
    libaudio.install(b, libaudio_step);

    const libaudio_c_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lib_audio.zig"),
            .target = config.target,
            .optimize = config.optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "audio", .module = audio_module }},
        }),
    });
    test_audio_step.dependOn(&b.addRunArtifact(libaudio_c_tests).step);
    test_step.dependOn(&b.addRunArtifact(libaudio_c_tests).step);

    // And from actual C, which is the only thing that checks the header is valid
    // C and that the struct layouts agree.
    const audio_smoke = libaudio.addCExample(
        b,
        config.target,
        config.optimize,
        "examples/audio-smoke/main.c",
        "whispy-audio-smoke",
    );
    const run_audio_smoke = b.addRunArtifact(audio_smoke);
    run_audio_smoke.expectExitCode(0);
    test_audio_step.dependOn(&run_audio_smoke.step);
    test_step.dependOn(&run_audio_smoke.step);

    // Scalar-vs-vector timings for the audio SIMD helpers. It links nothing —
    // no whisper, no ggml, no libc — so it stays runnable on any host, and it is
    // pinned to ReleaseFast because a Debug build would only be measuring the
    // absence of optimization in both columns.
    const simd_module = b.createModule(.{
        .root_source_file = b.path("src/audio/simd.zig"),
        .target = config.target,
        .optimize = .ReleaseFast,
    });
    const bench_simd = b.addExecutable(.{
        .name = "simd-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/simd-bench/main.zig"),
            .target = config.target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "simd", .module = simd_module }},
        }),
    });
    bench_simd_step.dependOn(&b.addRunArtifact(bench_simd).step);
    // Compile it under the regular test step so it cannot rot unnoticed. It is
    // not run there: a timing loop is not a pass/fail check.
    test_step.dependOn(&bench_simd.step);

    // A quiet, fixed-workload executable intended for whole-process comparison:
    // build the old and new revisions, preserve each binary, then run
    // `poop old/downmix-bench new/downmix-bench`. Keeping measurement outside
    // the process avoids the timer and warm-up pitfalls described in the SIMD
    // article while also exposing memory and hardware-counter regressions.
    const downmix_bench = b.addExecutable(.{
        .name = "downmix-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/downmix-bench/main.zig"),
            .target = config.target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "audio", .module = audio_module }},
        }),
    });
    bench_downmix_step.dependOn(&b.addInstallArtifact(downmix_bench, .{}).step);
    test_step.dependOn(&downmix_bench.step);

    // Keep the benchmark on the public C boundary and link the exact combined
    // static archive that `zig build libwhisper` installs. Arguments after `--`
    // are forwarded to the runner, for example:
    //   zig build bench-libwhisper -Doptimize=ReleaseFast -- model.bin audio.wav
    const bench = try libwhisper.addZigExample(
        b,
        &deps,
        "examples/bench/main.zig",
        "libwhisper-bench",
    );
    // The benchmark decodes WAV through the audio library rather than carrying
    // its own parser, which is the first real consumer of that boundary.
    bench.root_module.addImport("audio", audio_module);
    const run_bench = b.addRunArtifact(bench);
    if (b.args) |args| run_bench.addArgs(args);
    bench_libwhisper_step.dependOn(&run_bench.step);
    // Compile (but do not run) it with the regular libwhisper checks so C API
    // or build-wiring drift is caught without requiring a model fixture in CI.
    test_libwhisper_step.dependOn(&bench.step);
    test_step.dependOn(&bench.step);

    // Unified 4-axis Quality + Latency + RSS + Concurrency benchmark suite.
    // Uses ReleaseFast for realistic inference and postprocessing timings.
    const suite_opt: std.builtin.OptimizeMode = if (config.optimize == .Debug) .ReleaseFast else config.optimize;
    const suite_deps = try deps.retargetWithOptimize(b, config.target, suite_opt) orelse return;
    const suite_asr_module = buildpkg.AsrBuild.createModule(b, &suite_deps, config.target, suite_opt);
    const suite_audio_module = b.createModule(.{
        .root_source_file = b.path("src/audio/main.zig"),
        .target = config.target,
        .optimize = suite_opt,
    });
    const suite_capture_module = b.createModule(.{
        .root_source_file = b.path("src/capture/main.zig"),
        .target = config.target,
        .optimize = suite_opt,
        .link_libc = true,
        .imports = &.{.{ .name = "audio", .module = suite_audio_module }},
    });
    buildpkg.LibCapture.linkPlatformAudio(suite_capture_module, config.target.result.os.tag);
    const suite_core_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = config.target,
        .optimize = suite_opt,
    });
    suite_core_module.addImport("asr", suite_asr_module);
    suite_core_module.addImport("audio", suite_audio_module);
    suite_core_module.addImport("capture", suite_capture_module);
    if (suite_deps.llama) |llama| {
        suite_core_module.addIncludePath(llama.include_path);
    }
    suite_core_module.addIncludePath(suite_deps.ggml.include_path);
    const bench_suite = b.addExecutable(.{
        .name = "whispy-bench-suite",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/bench-suite/main.zig"),
            .target = config.target,
            .optimize = suite_opt,
            .link_libc = true,
            .imports = &.{
                .{ .name = "asr", .module = suite_asr_module },
                .{ .name = "whispy_core", .module = suite_core_module },
            },
        }),
    });
    buildpkg.AsrBuild.addAllBridges(b, bench_suite, &suite_deps, suite_opt);
    try suite_deps.link(b, bench_suite);
    const run_bench_suite = b.addRunArtifact(bench_suite);
    if (b.args) |args| run_bench_suite.addArgs(args);
    bench_suite_step.dependOn(&run_bench_suite.step);
    test_step.dependOn(&bench_suite.step);

    // Environmental Noise Mixing & Stress Benchmark Suite (Whisper + TinyASR
    // across 6 procedural ambient environments + optional real WAVs at Clean/15/10/5/0 dB).
    const bench_noise = b.addExecutable(.{
        .name = "whispy-noise-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/noise-bench/main.zig"),
            .target = config.target,
            .optimize = suite_opt,
            .link_libc = true,
            .imports = &.{
                .{ .name = "asr", .module = suite_asr_module },
                .{ .name = "audio", .module = suite_audio_module },
                .{ .name = "whispy_core", .module = suite_core_module },
            },
        }),
    });
    buildpkg.AsrBuild.addAllBridges(b, bench_noise, &suite_deps, suite_opt);
    try suite_deps.link(b, bench_noise);
    const run_bench_noise = b.addRunArtifact(bench_noise);
    if (b.args) |args| run_bench_noise.addArgs(args);
    bench_noise_step.dependOn(&run_bench_noise.step);
    test_step.dependOn(&bench_noise.step);

    // Unit tests for the procedural noise generators and active-speech SNR mixer.
    const noise_gen_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/noise-bench/noise.zig"),
            .target = config.target,
            .optimize = config.optimize,
            .imports = &.{.{ .name = "audio", .module = audio_module }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(noise_gen_tests).step);
}
