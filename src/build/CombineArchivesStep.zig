const std = @import("std");

pub const CombineArchivesStep = @This();

step: *std.Build.Step,
output: std.Build.LazyPath,

pub const Options = struct {
    name: []const u8,
    /// Object format of the *target*, which decides the archive format. Not the
    /// host: cross-compiling to Apple still needs a Mach-O archive.
    ofmt: std.Target.ObjectFormat,
    sources: []const std.Build.LazyPath,
    /// Strip `__DWARF` / STABS debug sections from the combined static archive
    /// (Mach-O release XCFramework slices) while preserving all link symbols.
    strip_debug: bool = false,
};

/// Merge dependency archives so an installed static library is usable as a
/// single file.
///
/// Both branches deliberately avoid a bare `ar` from PATH: it is not a
/// build-graph input, so a toolchain change would not invalidate the cache, and
/// it is simply absent from a mkShellNoCC dev shell. `zig ar` ships with the
/// compiler that is already driving this build.
pub fn create(b: *std.Build, options: Options) *CombineArchivesStep {
    const self = b.allocator.create(CombineArchivesStep) catch @panic("OOM");
    const run = std.Build.Step.Run.create(b, b.fmt("combine lib{s}.a", .{options.name}));

    // MRI mode expands input archives rather than nesting them. Use Zig's
    // pinned LLVM archiver on every target: Apple libtool exits successfully
    // while silently dropping valid Zig Mach-O members whose sections are not
    // 8-byte aligned.
    const strip_macho_debug = options.strip_debug and options.ofmt == .macho;
    run.addArgs(&.{
        "sh",
        "-c",
        if (strip_macho_debug)
            \\set -eu
            \\ar="$1"
            \\output="$2"
            \\shift 2
            \\{
            \\  printf 'CREATE %s\n' "$output"
            \\  for archive do printf 'ADDLIB %s\n' "$archive"; done
            \\  printf 'SAVE\nEND\n'
            \\} | "$ar" ar -M
            \\if [ -x /usr/bin/strip ]; then
            \\  /usr/bin/strip -S "$output"
            \\else
            \\  strip -S "$output"
            \\fi
        else
            \\set -eu
            \\ar="$1"
            \\output="$2"
            \\shift 2
            \\{
            \\  printf 'CREATE %s\n' "$output"
            \\  for archive do printf 'ADDLIB %s\n' "$archive"; done
            \\  printf 'SAVE\nEND\n'
            \\} | "$ar" ar -M
        ,
        "--",
        b.graph.zig_exe,
    });

    const output = run.addOutputFileArg(b.fmt("lib{s}.a", .{options.name}));
    for (options.sources) |source| run.addFileArg(source);

    self.* = .{ .step = &run.step, .output = output };
    return self;
}
