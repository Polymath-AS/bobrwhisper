//! Shared terminal-cell rendering for live and offline spectrogram views.

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const spectrum = @import("audio/spectrum.zig");

pub const axis_style: vaxis.Style = .{ .fg = .{ .rgb = .{ 115, 125, 140 } }, .dim = true };

/// Collapse FFT bins into a terminal display band. Bands are numbered from the
/// top of the display, while FFT bins are numbered upward from DC.
pub fn displayBandIntensity(
    column: *const spectrum.Column,
    band_from_top: usize,
    display_bands: usize,
) u8 {
    std.debug.assert(display_bands > 0 and band_from_top < display_bands);
    const band_from_bottom = display_bands - 1 - band_from_top;
    const start = band_from_bottom * spectrum.bin_count / display_bands;
    const proportional_end = (band_from_bottom + 1) * spectrum.bin_count / display_bands;
    const end = @min(spectrum.bin_count, @max(start + 1, proportional_end));

    var peak: u8 = 0;
    for (column[start..end]) |intensity| peak = @max(peak, intensity);
    return peak;
}

/// Inferno-like palette with fixed endpoints matching the FFT's dBFS scale.
pub fn heatColor(intensity: u8) [3]u8 {
    const palette = [_][3]u8{
        .{ 0, 0, 4 },
        .{ 48, 12, 93 },
        .{ 121, 28, 109 },
        .{ 199, 48, 72 },
        .{ 246, 119, 35 },
        .{ 252, 255, 164 },
    };
    const scaled = @as(u16, intensity) * (palette.len - 1);
    const segment = scaled / 255;
    if (segment >= palette.len - 1) return palette[palette.len - 1];
    const blend = scaled % 255;

    var color: [3]u8 = undefined;
    for (0..3) |channel| {
        const low = @as(u16, palette[segment][channel]) * (255 - blend);
        const high = @as(u16, palette[segment + 1][channel]) * blend;
        color[channel] = @intCast((low + high) / 255);
    }
    return color;
}

pub fn writeText(
    buffer: []vaxis.Cell,
    size: vxfw.Size,
    row: u16,
    col: u16,
    value: []const u8,
    style: vaxis.Style,
) void {
    if (row >= size.height or col >= size.width) return;
    var x = col;
    var iterator = std.unicode.Utf8Iterator{ .bytes = value, .i = 0 };
    while (iterator.nextCodepointSlice()) |grapheme| {
        if (x >= size.width) break;
        writeCell(buffer, size, row, x, grapheme, style);
        x += 1;
    }
}

pub fn writeCell(
    buffer: []vaxis.Cell,
    size: vxfw.Size,
    row: u16,
    col: u16,
    grapheme: []const u8,
    style: vaxis.Style,
) void {
    if (row >= size.height or col >= size.width) return;
    const index = @as(usize, row) * @as(usize, size.width) + @as(usize, col);
    buffer[index] = .{
        .char = .{ .grapheme = grapheme, .width = 1 },
        .style = style,
    };
}

/// One terminal half-block carries two independently colored frequency bands.
pub fn writeHeatCell(
    buffer: []vaxis.Cell,
    size: vxfw.Size,
    row: u16,
    col: u16,
    upper: [3]u8,
    lower: [3]u8,
) void {
    writeCell(buffer, size, row, col, "▀", .{
        .fg = .{ .rgb = upper },
        .bg = .{ .rgb = lower },
    });
}

test "display bands run from high frequencies at the top to DC at the bottom" {
    var column = [_]u8{0} ** spectrum.bin_count;
    column[0] = 31;
    column[spectrum.bin_count - 1] = 229;

    try std.testing.expectEqual(@as(u8, 229), displayBandIntensity(&column, 0, 8));
    try std.testing.expectEqual(@as(u8, 31), displayBandIntensity(&column, 7, 8));
}

test "heat map has dark and bright fixed endpoints" {
    try std.testing.expectEqual([3]u8{ 0, 0, 4 }, heatColor(0));
    try std.testing.expectEqual([3]u8{ 252, 255, 164 }, heatColor(255));
}
