const std = @import("std");

pub const TinyAsrLib = struct {
    lib: std.Build.LazyPath,
    include_path: std.Build.LazyPath,
    step: *std.Build.Step,
};

/// Build `libtinyasr.a` from the vendored zero-dependency Rust crate under
/// `vendor/tinyasr` using `cargo build --release --features c-api --offline`.
///
/// Returns `null` when TinyASR is disabled via `-Dtinyasr=false`, when the
/// target triple has no Rust mapping, or when `cargo` is unavailable in an
/// offline/minimal build environment (such as the standalone `libwhisper` Nix
/// derivation). Pass `-Dtinyasr=true` to require it and fail loudly if `cargo`
/// is missing.
pub fn build(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    requested: ?bool,
) ?TinyAsrLib {
    if (requested == false) return null;

    const triple = rustTriple(target.result) orelse {
        if (requested == true) {
            std.debug.panic("TinyASR requested (-Dtinyasr=true) but target has no Rust triple mapping", .{});
        }
        return null;
    };

    const cargo_path = findCargo(b) orelse {
        if (requested == true) {
            std.debug.panic("TinyASR requested (-Dtinyasr=true) but `cargo` was not found in PATH or $HOME/.cargo/bin", .{});
        }
        return null;
    };

    const cargo_dir = std.fs.path.dirname(cargo_path) orelse "";
    const target_dir = b.cache_root.join(b.allocator, &.{"tinyasr-target"}) catch @panic("OOM");

    const run = b.addSystemCommand(&.{
        "/bin/sh",
        "-c",
        \\set -eu
        \\cargo_dir="$1"
        \\manifest="$2"
        \\triple="$3"
        \\target_dir="$4"
        \\out_archive="$5"
        \\if [ -n "$cargo_dir" ]; then
        \\  export PATH="$cargo_dir:$PATH"
        \\fi
        \\cargo build --release --offline --features c-api \
        \\  --manifest-path "$manifest" \
        \\  --target "$triple" \
        \\  --target-dir "$target_dir"
        \\cp "$target_dir/$triple/release/libtinyasr.a" "$out_archive"
        ,
        "--",
        cargo_dir,
    });
    run.setName(b.fmt("cargo build tinyasr ({s})", .{triple}));
    run.addFileArg(b.path("vendor/tinyasr/Cargo.toml"));
    run.addArgs(&.{ triple, target_dir });
    const out_lib = run.addOutputFileArg("libtinyasr.a");

    // Track key crate source files so Zig invalidates its cache if vendored
    // TinyASR code changes.
    for ([_][]const u8{
        "vendor/tinyasr/include/tinyasr.h",
        "vendor/tinyasr/include/tinylid.h",
        "vendor/tinyasr/src/lib.rs",
        "vendor/tinyasr/src/ffi.rs",
        "vendor/tinyasr/src/model.rs",
        "vendor/tinyasr/src/session.rs",
        "vendor/tinyasr/src/file.rs",
        "vendor/tinyasr/src/par.rs",
        "vendor/tinyasr/src/pool.rs",
        "vendor/tinyasr/src/context.rs",
        "vendor/tinyasr/src/kernels.rs",
        "vendor/tinyasr/src/vad.rs",
        "vendor/tinyasr/src/text.rs",
        "vendor/tinyasr/src/zapformer.rs",
    }) |src_path| {
        run.addFileInput(b.path(src_path));
    }

    return .{
        .lib = out_lib,
        .include_path = b.path("vendor/tinyasr/include"),
        .step = &run.step,
    };
}

pub fn link(compile: *std.Build.Step.Compile, tinyasr: TinyAsrLib) void {
    compile.root_module.addObjectFile(tinyasr.lib);
    compile.root_module.addIncludePath(tinyasr.include_path);
    tinyasr.lib.addStepDependencies(&compile.step);
}

pub fn linkModule(module: *std.Build.Module, tinyasr: TinyAsrLib) void {
    module.addObjectFile(tinyasr.lib);
    module.addIncludePath(tinyasr.include_path);
}

fn rustTriple(target: std.Target) ?[]const u8 {
    return switch (target.os.tag) {
        .macos => switch (target.cpu.arch) {
            .aarch64 => "aarch64-apple-darwin",
            .x86_64 => "x86_64-apple-darwin",
            else => null,
        },
        .ios => switch (target.cpu.arch) {
            .aarch64 => if (target.abi == .simulator)
                "aarch64-apple-ios-sim"
            else
                "aarch64-apple-ios",
            .x86_64 => if (target.abi == .simulator)
                "x86_64-apple-ios"
            else
                null,
            else => null,
        },
        .linux => switch (target.cpu.arch) {
            .aarch64 => "aarch64-unknown-linux-gnu",
            .x86_64 => "x86_64-unknown-linux-gnu",
            else => null,
        },
        else => null,
    };
}

fn findCargo(b: *std.Build) ?[]const u8 {
    if (b.graph.environ_map.get("CARGO")) |env_cargo| {
        if (env_cargo.len > 0 and fileExists(b, env_cargo)) return b.dupe(env_cargo);
    }
    if (b.findProgram(&.{"cargo"}, &.{})) |found| {
        return found;
    } else |_| {}
    if (b.graph.environ_map.get("HOME")) |home| {
        const candidate = b.fmt("{s}/.cargo/bin/cargo", .{home});
        if (fileExists(b, candidate)) return candidate;
    }
    return null;
}

fn fileExists(b: *std.Build, path: []const u8) bool {
    std.Io.Dir.accessAbsolute(b.graph.io, path, .{}) catch return false;
    return true;
}
