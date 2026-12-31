//! Executable architectural, naming, C ABI, dependency-pin, and doc-freshness lints.
//!
//! Replaces unstructured prose rules in AGENTS.md / README.md with fast,
//! deterministic checks run via `zig build lint` and CI.

const std = @import("std");
const compat = @import("compat.zig");

const io = compat.io;
const max_file_bytes: usize = 2 * 1024 * 1024;
const allowed_github_url = "https://github.com/polymath-as/bobrwhisper";

fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io(), path, allocator, .limited(max_file_bytes));
}

fn readFileIfExists(allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io(), path, allocator, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io(), path, .{}) catch return false;
    return true;
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// Extract all `pub export fn <name>(` declarations from a Zig source file.
fn collectZigExports(allocator: std.mem.Allocator, src: []const u8) !std.ArrayListUnmanaged([]const u8) {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer out.deinit(allocator);

    const marker = "pub export fn ";
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, src, pos, marker)) |idx| {
        const start = idx + marker.len;
        var end = start;
        while (end < src.len and isIdentChar(src[end])) : (end += 1) {}
        if (end > start) {
            try out.append(allocator, src[start..end]);
        }
        pos = end;
    }
    return out;
}

/// Extract all C function declarations whose name starts with `prefix` and is
/// immediately followed by `(`. Skips comments (`//` and `/* ... */`) and `#define`.
fn collectHeaderFunctions(
    allocator: std.mem.Allocator,
    header: []const u8,
    prefix: []const u8,
) !std.ArrayListUnmanaged([]const u8) {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer out.deinit(allocator);

    // Strip C comments first so doc-comment references aren't mistaken for decls.
    var stripped: std.ArrayListUnmanaged(u8) = .empty;
    defer stripped.deinit(allocator);
    var i: usize = 0;
    while (i < header.len) {
        if (i + 1 < header.len and header[i] == '/' and header[i + 1] == '/') {
            i += 2;
            while (i < header.len and header[i] != '\n') : (i += 1) {}
        } else if (i + 1 < header.len and header[i] == '/' and header[i + 1] == '*') {
            i += 2;
            while (i + 1 < header.len and !(header[i] == '*' and header[i + 1] == '/')) : (i += 1) {}
            i = @min(i + 2, header.len);
        } else {
            try stripped.append(allocator, header[i]);
            i += 1;
        }
    }

    var lines = std.mem.splitScalar(u8, stripped.items, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        // Skip typedef function pointers like `typedef void (*whispy_status_cb)(...);`
        if (std.mem.startsWith(u8, line, "typedef ")) continue;

        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, line, pos, prefix)) |idx| {
            if (idx > 0 and isIdentChar(line[idx - 1])) {
                pos = idx + 1;
                continue;
            }
            var end = idx + prefix.len;
            while (end < line.len and isIdentChar(line[end])) : (end += 1) {}
            if (end < line.len and line[end] == '(') {
                const name = line[idx..end];
                var seen = false;
                for (out.items) |existing| {
                    if (std.mem.eql(u8, existing, name)) {
                        seen = true;
                        break;
                    }
                }
                if (!seen) {
                    try out.append(allocator, try allocator.dupe(u8, name));
                }
            }
            pos = end;
        }
    }
    return out;
}

/// Extract quoted string literal value following `needle` on a line, e.g.
/// `const version = "0.1.0";` or `#define WHISPY_AUDIO_VERSION_STRING "0.1.0"`.
fn extractQuotedAfter(src: []const u8, needle: []const u8) ?[]const u8 {
    const idx = std.mem.indexOf(u8, src, needle) orelse return null;
    const after = src[idx + needle.len ..];
    const open = std.mem.indexOfScalar(u8, after, '"') orelse return null;
    const rest = after[open + 1 ..];
    const close = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    return rest[0..close];
}

fn checkAbiSurface(
    allocator: std.mem.Allocator,
    zig_path: []const u8,
    header_path: []const u8,
    map_path: ?[]const u8,
    prefix: []const u8,
) !void {
    const zig_src = try readFile(allocator, zig_path);
    defer allocator.free(zig_src);
    const header_src = try readFile(allocator, header_path);
    defer allocator.free(header_src);

    var zig_exports = try collectZigExports(allocator, zig_src);
    defer zig_exports.deinit(allocator);

    var header_fns = try collectHeaderFunctions(allocator, header_src, prefix);
    defer {
        for (header_fns.items) |name| allocator.free(name);
        header_fns.deinit(allocator);
    }

    try std.testing.expect(zig_exports.items.len > 0);

    // Every Zig export must match the library prefix and exist in the C header.
    for (zig_exports.items) |sym| {
        if (!std.mem.startsWith(u8, sym, prefix)) {
            std.debug.print("ABI prefix violation in {s}: {s} does not start with {s}\n", .{ zig_path, sym, prefix });
            return error.AbiPrefixMismatch;
        }
        var found = false;
        for (header_fns.items) |h| {
            if (std.mem.eql(u8, h, sym)) {
                found = true;
                break;
            }
        }
        if (!found) {
            std.debug.print("ABI drift: {s} exported in {s} but missing from {s}\n", .{ sym, zig_path, header_path });
            return error.MissingHeaderDeclaration;
        }
    }

    // Every C header function declaration must be exported in Zig.
    for (header_fns.items) |h| {
        var found = false;
        for (zig_exports.items) |sym| {
            if (std.mem.eql(u8, h, sym)) {
                found = true;
                break;
            }
        }
        if (!found) {
            std.debug.print("ABI drift: {s} declared in {s} but not exported by {s}\n", .{ h, header_path, zig_path });
            return error.MissingZigExport;
        }
    }

    // Linker version script must export `<prefix>*;` and hide everything else.
    if (map_path) |mp| {
        const map_src = try readFile(allocator, mp);
        defer allocator.free(map_src);
        const expected_glob = try std.fmt.allocPrint(allocator, "{s}*;", .{prefix});
        defer allocator.free(expected_glob);
        if (std.mem.indexOf(u8, map_src, expected_glob) == null) {
            std.debug.print("Version script {s} missing expected export glob `{s}`\n", .{ mp, expected_glob });
            return error.VersionScriptMismatch;
        }
        if (std.mem.indexOf(u8, map_src, "local:") == null) {
            std.debug.print("Version script {s} missing `local:` hide section\n", .{mp});
            return error.VersionScriptMismatch;
        }
    }
}

fn checkForbiddenImportsInFile(
    allocator: std.mem.Allocator,
    path: []const u8,
    forbidden: []const []const u8,
) !void {
    const src = try readFile(allocator, path);
    defer allocator.free(src);

    var lines = std.mem.splitScalar(u8, src, '\n');
    var line_no: usize = 0;
    while (lines.next()) |line| {
        line_no += 1;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "//")) continue;

        const is_import_line =
            std.mem.indexOf(u8, trimmed, "@import(") != null or
            std.mem.indexOf(u8, trimmed, "@cInclude(") != null;
        if (!is_import_line) continue;

        for (forbidden) |bad| {
            if (std.mem.indexOf(u8, trimmed, bad) != null) {
                std.debug.print(
                    "Layer violation in {s}:{d}: forbidden dependency `{s}` in `{s}`\n",
                    .{ path, line_no, bad, trimmed },
                );
                return error.LayerDependencyViolation;
            }
        }
    }
}

fn checkForbiddenImportsInDir(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    forbidden: []const []const u8,
) !void {
    var dir = std.Io.Dir.cwd().openDir(io(), dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io());

    var walker = try dir.walk(allocator);
    defer walker.deinit();

    while (try walker.next(io())) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const full_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.path });
        defer allocator.free(full_path);
        try checkForbiddenImportsInFile(allocator, full_path, forbidden);
    }
}

// =============================================================================
// 1. Naming invariant: everything is Whispy except the GitHub repo URL.
// =============================================================================

test "lint: no legacy bobrwhisper names outside the GitHub repo URL" {
    const allocator = std.testing.allocator;

    const single_files = [_][]const u8{
        "build.zig",
        "build.zig.zon",
        "flake.nix",
        "Makefile",
        "macos/Whispy.xcodeproj/project.pbxproj",
        "ios/Whispy.xcodeproj/project.pbxproj",
    };
    const scan_dirs = [_][]const u8{
        "src",
        "pkg",
        "include",
        "examples",
        "nix",
        "scripts",
        ".github",
        "macos/Whispy",
        "macos/WhispyTests",
        "ios/Whispy",
        "ios/WhispyKeyboard",
        "ios/Shared",
    };

    const checker = struct {
        fn checkPath(alloc: std.mem.Allocator, path: []const u8) !void {
            // Skip this lint file itself because it contains the forbidden pattern literal.
            if (std.mem.eql(u8, path, "src/lint.zig")) return;
            const contents = try readFileIfExists(alloc, path) orelse return;
            defer alloc.free(contents);

            var lines = std.mem.splitScalar(u8, contents, '\n');
            var line_no: usize = 0;
            while (lines.next()) |line| {
                line_no += 1;
                if (!containsAsciiIgnoreCase(line, "bobr")) continue;
                // Remove allowed GitHub URL occurrences and verify nothing remains.
                var remaining = try alloc.dupe(u8, line);
                defer alloc.free(remaining);
                while (std.mem.indexOf(u8, remaining, allowed_github_url)) |idx| {
                    const next = try std.fmt.allocPrint(
                        alloc,
                        "{s}{s}",
                        .{ remaining[0..idx], remaining[idx + allowed_github_url.len ..] },
                    );
                    alloc.free(remaining);
                    remaining = next;
                }
                if (containsAsciiIgnoreCase(remaining, "bobr")) {
                    std.debug.print(
                        "Legacy naming violation in {s}:{d}: `{s}`\n",
                        .{ path, line_no, std.mem.trim(u8, line, " \t\r") },
                    );
                    return error.LegacyNameFound;
                }
            }
        }
    };

    for (single_files) |file| {
        try checker.checkPath(allocator, file);
    }
    for (scan_dirs) |dir_path| {
        var dir = std.Io.Dir.cwd().openDir(io(), dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io());

        var walker = try dir.walk(allocator);
        defer walker.deinit();

        while (try walker.next(io())) |entry| {
            if (entry.kind != .file) continue;
            // Skip binary assets.
            if (std.mem.endsWith(u8, entry.path, ".png") or
                std.mem.endsWith(u8, entry.path, ".icns") or
                std.mem.endsWith(u8, entry.path, ".bin") or
                std.mem.endsWith(u8, entry.path, ".DS_Store"))
            {
                continue;
            }
            const full_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.path });
            defer allocator.free(full_path);
            try checker.checkPath(allocator, full_path);
        }
    }
}

// =============================================================================
// 2. Three-library dependency DAG isolation.
// =============================================================================

test "lint: three-library dependency DAG stays shallow and isolated" {
    const allocator = std.testing.allocator;

    // 1) Pure audio library files (every .zig under src/audio/ except the two
    //    app-level CoreAudio wrappers, plus src/lib_audio.zig): zero dependency
    //    on capture, ASR, whisper, llama, platform audio, or App.
    const audio_forbidden = [_][]const u8{
        "capture",
        "asr",
        "whisper",
        "llama",
        "AudioToolbox",
        "CoreAudio",
        "alsa",
        "App.zig",
        "c_api.zig",
    };
    try checkForbiddenImportsInFile(allocator, "src/lib_audio.zig", &audio_forbidden);

    const audio_main = try readFile(allocator, "src/audio/main.zig");
    defer allocator.free(audio_main);

    {
        var audio_dir = try std.Io.Dir.cwd().openDir(io(), "src/audio", .{ .iterate = true });
        defer audio_dir.close(io());
        var walker = try audio_dir.walk(allocator);
        defer walker.deinit();

        while (try walker.next(io())) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
            // App-level macOS CoreAudio wrappers live alongside pure audio helpers.
            if (std.mem.eql(u8, entry.path, "AudioCapture.zig") or
                std.mem.eql(u8, entry.path, "AudioDevice.zig"))
            {
                continue;
            }
            const full_path = try std.fmt.allocPrint(allocator, "src/audio/{s}", .{entry.path});
            defer allocator.free(full_path);
            try checkForbiddenImportsInFile(allocator, full_path, &audio_forbidden);

            // Every pure audio submodule must be imported from src/audio/main.zig
            // so `zig build test-audio` cannot silently skip its tests.
            if (!std.mem.eql(u8, entry.path, "main.zig")) {
                const import_needle = try std.fmt.allocPrint(allocator, "\"{s}\"", .{entry.path});
                defer allocator.free(import_needle);
                if (std.mem.indexOf(u8, audio_main, import_needle) == null) {
                    std.debug.print(
                        "Unwired audio module: {s} is not imported by src/audio/main.zig\n",
                        .{full_path},
                    );
                    return error.UnwiredAudioModule;
                }
            }
        }
    }

    // 2) Capture library: may depend on audio, never on ASR/whisper/llama/App.
    const capture_forbidden = [_][]const u8{
        "asr",
        "whisper",
        "llama",
        "App.zig",
        "c_api.zig",
    };
    try checkForbiddenImportsInFile(allocator, "src/lib_capture.zig", &capture_forbidden);
    try checkForbiddenImportsInDir(allocator, "src/capture", &capture_forbidden);

    // 3) Standalone libwhisper + pkg/asr: takes 16 kHz mono PCM only; never
    //    depends on audio, capture, llama, App, or Swift.
    const whisper_forbidden = [_][]const u8{
        "audio",
        "capture",
        "llama",
        "App.zig",
        "c_api.zig",
    };
    try checkForbiddenImportsInFile(allocator, "src/libwhisper.zig", &whisper_forbidden);
    try checkForbiddenImportsInDir(allocator, "pkg/asr", &whisper_forbidden);
}

// =============================================================================
// 3. C ABI export / header / version-script / library-name / version parity.
// =============================================================================

test "lint: C ABI exports, headers, and version scripts stay in lockstep" {
    const allocator = std.testing.allocator;

    try checkAbiSurface(
        allocator,
        "src/lib_audio.zig",
        "include/whispy/audio.h",
        "src/build/libaudio.map",
        "whispy_audio_",
    );
    try checkAbiSurface(
        allocator,
        "src/lib_capture.zig",
        "include/whispy/capture.h",
        "src/build/libcapture.map",
        "whispy_capture_",
    );
    try checkAbiSurface(
        allocator,
        "src/libwhisper.zig",
        "include/libwhisper.h",
        "src/build/libwhisper.map",
        "libwhisper_",
    );
    try checkAbiSurface(
        allocator,
        "src/main.zig",
        "include/whispy.h",
        null,
        "whispy_",
    );
}

test "lint: libwhisper artifact name avoids colliding with whisper.cpp and app core" {
    const allocator = std.testing.allocator;
    const lw_src = try readFile(allocator, "src/build/LibWhisper.zig");
    defer allocator.free(lw_src);
    const app_src = try readFile(allocator, "src/build/WhispyLib.zig");
    defer allocator.free(app_src);

    const lw_name = extractQuotedAfter(lw_src, "pub const lib_name = ") orelse return error.MissingLibName;
    const app_name = extractQuotedAfter(app_src, "pub const lib_name = ") orelse return error.MissingLibName;
    try std.testing.expectEqualStrings("whispy", lw_name);
    try std.testing.expect(!std.mem.eql(u8, lw_name, "whisper"));
    try std.testing.expect(!std.mem.eql(u8, lw_name, app_name));
}

test "lint: library version strings match across Zig, C headers, and build pkg-config" {
    const allocator = std.testing.allocator;

    const specs = [_]struct {
        zig_path: []const u8,
        header_path: []const u8,
        header_macro: []const u8,
        build_path: []const u8,
    }{
        .{
            .zig_path = "src/lib_audio.zig",
            .header_path = "include/whispy/audio.h",
            .header_macro = "WHISPY_AUDIO_VERSION_STRING ",
            .build_path = "src/build/LibAudio.zig",
        },
        .{
            .zig_path = "src/lib_capture.zig",
            .header_path = "include/whispy/capture.h",
            .header_macro = "WHISPY_CAPTURE_VERSION_STRING ",
            .build_path = "src/build/LibCapture.zig",
        },
        .{
            .zig_path = "src/libwhisper.zig",
            .header_path = "include/libwhisper.h",
            .header_macro = "LIBWHISPER_VERSION_STRING ",
            .build_path = "src/build/LibWhisper.zig",
        },
    };

    for (specs) |spec| {
        const zig_src = try readFile(allocator, spec.zig_path);
        defer allocator.free(zig_src);
        const header_src = try readFile(allocator, spec.header_path);
        defer allocator.free(header_src);
        const build_src = try readFile(allocator, spec.build_path);
        defer allocator.free(build_src);

        const zig_ver = extractQuotedAfter(zig_src, "const version = ") orelse return error.MissingVersion;
        const header_ver = extractQuotedAfter(header_src, spec.header_macro) orelse return error.MissingVersion;
        try std.testing.expectEqualStrings(zig_ver, header_ver);

        const pc_line = try std.fmt.allocPrint(allocator, "Version: {s}", .{zig_ver});
        defer allocator.free(pc_line);
        try std.testing.expect(std.mem.indexOf(u8, build_src, pc_line) != null);
    }
}

// =============================================================================
// 4. C ABI boundary safety invariants.
// =============================================================================

test "lint: C ABI error enums are non-exhaustive and struct_size fields are checked" {
    const allocator = std.testing.allocator;

    const abi_files = [_][]const u8{
        "src/lib_audio.zig",
        "src/lib_capture.zig",
        "src/libwhisper.zig",
    };

    for (abi_files) |path| {
        const src = try readFile(allocator, path);
        defer allocator.free(src);

        // Non-exhaustive Error enum (`_,` inside `const Error = enum(c_int) { ... };`)
        const enum_start = std.mem.indexOf(u8, src, "const Error = enum(c_int) {") orelse return error.MissingErrorEnum;
        const enum_end = std.mem.indexOfPos(u8, src, enum_start, "};") orelse return error.MissingErrorEnum;
        const enum_body = src[enum_start..enum_end];
        try std.testing.expect(std.mem.indexOf(u8, enum_body, "_,") != null);

        // Every extern struct declaring `struct_size: usize` must have its own
        // `struct_size != @sizeOf(<StructName>)` validation check.
        const struct_marker = " = extern struct {";
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, src, pos, struct_marker)) |idx| {
            const body_end = std.mem.indexOfPos(u8, src, idx, "\n};") orelse break;
            const body = src[idx..body_end];
            pos = body_end + 3;
            if (std.mem.indexOf(u8, body, "struct_size: usize") == null) continue;

            // Find the struct identifier right before ` = extern struct {`.
            const line_start = if (std.mem.lastIndexOfScalar(u8, src[0..idx], '\n')) |nl| nl + 1 else 0;
            const decl_prefix = std.mem.trim(u8, src[line_start..idx], " \t\r");
            const name_start = if (std.mem.lastIndexOfScalar(u8, decl_prefix, ' ')) |sp| sp + 1 else 0;
            const struct_name = decl_prefix[name_start..];

            const check_needle = try std.fmt.allocPrint(allocator, "struct_size != @sizeOf({s})", .{struct_name});
            defer allocator.free(check_needle);
            if (std.mem.indexOf(u8, src, check_needle) == null) {
                std.debug.print(
                    "Unchecked struct_size in {s}: extern struct `{s}` has no `{s}` validation\n",
                    .{ path, struct_name, check_needle },
                );
                return error.UncheckedStructSize;
            }
        }
    }

    // libwhisper absent metrics must remain NaN (never 0, which reads as max confidence).
    const lw_src = try readFile(allocator, "src/libwhisper.zig");
    defer allocator.free(lw_src);
    try std.testing.expect(std.mem.indexOf(u8, lw_src, "const absent_metric: f32 = std.math.nan(f32);") != null);
}

// =============================================================================
// 5. Dependency-pin sync (build.zig.zon <-> build.zig.zon.nix) & single ggml.
// =============================================================================

test "lint: build.zig.zon dependency URLs and hashes match build.zig.zon.nix" {
    const allocator = std.testing.allocator;

    const zon = try readFile(allocator, "build.zig.zon");
    defer allocator.free(zon);
    const zon_nix = try readFile(allocator, "build.zig.zon.nix");
    defer allocator.free(zon_nix);

    var checked_hashes: usize = 0;
    var checked_urls: usize = 0;

    var lines = std.mem.splitScalar(u8, zon, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "//")) continue;

        if (extractQuotedAfter(trimmed, ".hash = ")) |hash| {
            checked_hashes += 1;
            if (std.mem.indexOf(u8, zon_nix, hash) == null) {
                std.debug.print(
                    "Pin drift: build.zig.zon hash `{s}` missing from build.zig.zon.nix (run zon2nix)\n",
                    .{hash},
                );
                return error.DependencyPinDrift;
            }
        }
        if (extractQuotedAfter(trimmed, ".url = ")) |url| {
            checked_urls += 1;
            if (std.mem.indexOf(u8, zon_nix, url) == null) {
                std.debug.print(
                    "Pin drift: build.zig.zon url `{s}` missing from build.zig.zon.nix (run zon2nix)\n",
                    .{url},
                );
                return error.DependencyPinDrift;
            }
        }
    }

    try std.testing.expect(checked_hashes >= 3);
    try std.testing.expectEqual(checked_hashes, checked_urls);
}

test "lint: whisper shares llama's ggml build (no duplicate ggml symbols)" {
    const allocator = std.testing.allocator;
    const shared_deps = try readFile(allocator, "src/build/SharedDeps.zig");
    defer allocator.free(shared_deps);

    try std.testing.expect(std.mem.indexOf(u8, shared_deps, "const ggml = try llama_build.buildGgml(") != null);
    try std.testing.expect(std.mem.indexOf(u8, shared_deps, "whisper_build.build(b, target, c_optimize, ggml)") != null);
}

// =============================================================================
// 6. No prebuilt native library binaries in source tree.
// =============================================================================

test "lint: no prebuilt static or dynamic library archives in source directories" {
    const allocator = std.testing.allocator;
    const dirs = [_][]const u8{ "src", "pkg", "include", "examples" };
    for (dirs) |dir_path| {
        var dir = std.Io.Dir.cwd().openDir(io(), dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io());
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io())) |entry| {
            if (entry.kind != .file) continue;
            if (std.mem.endsWith(u8, entry.path, ".a") or
                std.mem.endsWith(u8, entry.path, ".dylib") or
                std.mem.endsWith(u8, entry.path, ".so"))
            {
                std.debug.print("Prebuilt native library found in source tree: {s}/{s}\n", .{ dir_path, entry.path });
                return error.PrebuiltBinaryFound;
            }
        }
    }
}

// =============================================================================
// 7. Markdown path freshness: backticked repo paths in root docs must exist.
// =============================================================================

test "lint: repo paths referenced in AGENTS.md and README.md exist on disk" {
    const allocator = std.testing.allocator;
    const docs = [_][]const u8{ "AGENTS.md", "README.md" };
    const repo_prefixes = [_][]const u8{
        "src/",
        "pkg/",
        "include/",
        "examples/",
        "scripts/",
        "nix/",
        "macos/",
        "ios/",
        "docs/",
        ".github/",
    };

    for (docs) |doc_path| {
        const contents = try readFileIfExists(allocator, doc_path) orelse continue;
        defer allocator.free(contents);

        var in_fence = false;
        var lines = std.mem.splitScalar(u8, contents, '\n');
        var line_no: usize = 0;
        while (lines.next()) |line| {
            line_no += 1;
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (std.mem.startsWith(u8, trimmed, "```")) {
                in_fence = !in_fence;
                continue;
            }
            if (in_fence) continue;

            var pos: usize = 0;
            while (std.mem.indexOfScalarPos(u8, line, pos, '`')) |open| {
                const close = std.mem.indexOfScalarPos(u8, line, open + 1, '`') orelse break;
                const token = line[open + 1 .. close];
                pos = close + 1;

                // Ignore globs, spaces, command invocations, and generated XCFramework outputs.
                if (token.len == 0) continue;
                if (std.mem.indexOfAny(u8, token, " *{}<>|") != null) continue;
                if (std.mem.indexOf(u8, token, ".xcframework") != null) continue;

                var is_repo_path = false;
                for (repo_prefixes) |pfx| {
                    if (std.mem.startsWith(u8, token, pfx)) {
                        is_repo_path = true;
                        break;
                    }
                }
                if (!is_repo_path) continue;

                const clean = std.mem.trimEnd(u8, token, "/");
                if (!pathExists(clean)) {
                    std.debug.print(
                        "Stale path in {s}:{d}: `{s}` does not exist\n",
                        .{ doc_path, line_no, token },
                    );
                    return error.StaleDocPath;
                }
            }
        }
    }
}
