//! Offline, stage-aligned spectrogram inspector for the CLI.

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const spectrum = @import("audio/spectrum.zig");
const render = @import("spectrogram_render.zig");

pub const StageKind = enum { raw, normalized, whisper_input };

pub const Stage = struct {
    kind: StageKind,
    name: []const u8,
    detail: []const u8,
    columns: []const spectrum.Column,
    /// Position of this stage on the raw recording's shared time axis.
    offset_samples: usize,
    sample_count: usize,
};

pub const Level = struct {
    peak: f32,
    rms: f32,
};

pub const Inspection = struct {
    path: []const u8,
    sample_rate: u32,
    source_sample_rate: u32,
    source_channels: u16,
    total_samples: usize,
    raw_level: Level,
    normalized_level: Level,
    gain: f32,
    noise_floor: f32,
    trim_threshold: f32,
    trim_start: usize,
    trim_end: usize,
    stages: [3]Stage,
};

pub fn run(init: std.process.Init, inspection: *const Inspection) !void {
    var tty_buffer: [4096]u8 = undefined;
    var app: vxfw.App = try .init(init.io, init.gpa, init.environ_map, &tty_buffer);
    defer app.deinit();

    var model: Model = .{ .inspection = inspection };
    try app.run(model.widget(), .{});
}

const ViewMode = enum { stacked, raw, normalized, whisper_input };

const Model = struct {
    inspection: *const Inspection,
    mode: ViewMode = .stacked,

    fn widget(self: *Model) vxfw.Widget {
        return .{
            .userdata = self,
            .eventHandler = typeErasedEventHandler,
            .drawFn = typeErasedDraw,
        };
    }

    fn typeErasedEventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *Model = @ptrCast(@alignCast(ptr));
        switch (event) {
            .init => ctx.redraw = true,
            .key_press => |key| {
                if (key.matches('q', .{}) or key.matches('Q', .{}) or key.matches('c', .{ .ctrl = true })) {
                    ctx.quit = true;
                    ctx.consume_event = true;
                } else if (key.matches('0', .{})) {
                    self.mode = .stacked;
                    ctx.redraw = true;
                    ctx.consume_event = true;
                } else if (key.matches('1', .{})) {
                    self.mode = .raw;
                    ctx.redraw = true;
                    ctx.consume_event = true;
                } else if (key.matches('2', .{})) {
                    self.mode = .normalized;
                    ctx.redraw = true;
                    ctx.consume_event = true;
                } else if (key.matches('3', .{})) {
                    self.mode = .whisper_input;
                    ctx.redraw = true;
                    ctx.consume_event = true;
                }
            },
            else => {},
        }
    }

    fn typeErasedDraw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Model = @ptrCast(@alignCast(ptr));
        const size = ctx.max.size();
        const cell_count = @as(usize, size.width) * @as(usize, size.height);
        const buffer = try ctx.arena.alloc(vaxis.Cell, cell_count);
        @memset(buffer, .{ .default = true });

        if (size.width == 0 or size.height == 0) return self.surface(size, buffer);

        const title_style: vaxis.Style = .{ .fg = .{ .rgb = .{ 244, 78, 92 } }, .bold = true };
        render.writeText(buffer, size, 0, 0, "AUDIO PIPELINE SPECTROGRAM", title_style);
        self.drawLegend(buffer, size);

        if (size.height > 1) {
            const duration = samplesToSeconds(self.inspection.total_samples, self.inspection.sample_rate);
            const converted = self.inspection.source_sample_rate != self.inspection.sample_rate or
                self.inspection.source_channels != 1;
            const summary = if (converted)
                try std.fmt.allocPrint(ctx.arena, "{s}  source {d} Hz/{d}ch -> {d} Hz mono  {d:.2}s  {d} samples", .{
                    self.inspection.path,
                    self.inspection.source_sample_rate,
                    self.inspection.source_channels,
                    self.inspection.sample_rate,
                    duration,
                    self.inspection.total_samples,
                })
            else
                try std.fmt.allocPrint(ctx.arena, "{s}  {d} Hz mono  {d:.2}s  {d} samples", .{
                    self.inspection.path,
                    self.inspection.sample_rate,
                    duration,
                    self.inspection.total_samples,
                });
            render.writeText(buffer, size, 1, 0, summary, .{ .bold = true });
        }

        if (size.height > 2) {
            const trim_start = samplesToSeconds(self.inspection.trim_start, self.inspection.sample_rate);
            const trim_end = samplesToSeconds(self.inspection.trim_end, self.inspection.sample_rate);
            const metrics = try std.fmt.allocPrint(ctx.arena, "gain {d:.2}x  noise {d:.5}  threshold {d:.5}  trim {d:.2}s..{d:.2}s", .{
                self.inspection.gain,
                self.inspection.noise_floor,
                self.inspection.trim_threshold,
                trim_start,
                trim_end,
            });
            render.writeText(buffer, size, 2, 0, metrics, render.axis_style);
        }

        if (size.height > 3) {
            const footer_row = size.height - 1;
            render.writeText(
                buffer,
                size,
                footer_row,
                0,
                "[0] all  [1] raw  [2] normalized  [3] Whisper input  [q] quit",
                .{ .dim = true },
            );

            const time_axis_row = size.height - 2;
            const content_top: u16 = 3;
            if (time_axis_row > content_top) {
                try self.drawPanels(ctx.arena, buffer, size, content_top, time_axis_row - content_top);
                try self.drawTimeAxis(ctx.arena, buffer, size, time_axis_row);
            }
        }

        return self.surface(size, buffer);
    }

    fn surface(self: *Model, size: vxfw.Size, buffer: []vaxis.Cell) vxfw.Surface {
        return .{
            .size = size,
            .widget = self.widget(),
            .buffer = buffer,
            .children = &.{},
        };
    }

    fn drawPanels(
        self: *const Model,
        arena: std.mem.Allocator,
        buffer: []vaxis.Cell,
        size: vxfw.Size,
        top: u16,
        height: u16,
    ) std.mem.Allocator.Error!void {
        if (self.mode != .stacked or height < 6) {
            const stage = &self.inspection.stages[stageIndex(self.mode)];
            try self.drawStage(arena, buffer, size, stage, top, height);
            return;
        }

        var row = top;
        for (&self.inspection.stages, 0..) |*stage, index| {
            const remaining = top + height - row;
            const panels_left: u16 = @intCast(self.inspection.stages.len - index);
            const panel_height = remaining / panels_left;
            try self.drawStage(arena, buffer, size, stage, row, panel_height);
            row += panel_height;
        }
    }

    fn drawStage(
        self: *const Model,
        arena: std.mem.Allocator,
        buffer: []vaxis.Cell,
        size: vxfw.Size,
        stage: *const Stage,
        top: u16,
        height: u16,
    ) std.mem.Allocator.Error!void {
        if (height == 0) return;

        const heading = try std.fmt.allocPrint(arena, "{s}  {s}", .{ stage.name, stage.detail });
        const heading_style: vaxis.Style = .{ .fg = stageColor(stage.kind), .bold = true };
        render.writeText(buffer, size, top, 0, heading, heading_style);
        if (height == 1) return;

        const y_axis_width: u16 = if (size.width >= 24) 8 else 0;
        const plot_width = size.width - y_axis_width;
        const plot_top = top + 1;
        const plot_height = height - 1;
        if (plot_width == 0 or plot_height == 0) return;

        if (y_axis_width > 0) {
            const nyquist_khz = @as(f32, @floatFromInt(self.inspection.sample_rate)) / 2000.0;
            const top_label = try std.fmt.allocPrint(arena, "{d:>4.1}k ", .{nyquist_khz});
            render.writeText(buffer, size, plot_top, 0, top_label, render.axis_style);
            if (plot_height > 1) {
                render.writeText(buffer, size, plot_top + plot_height - 1, 0, "  0 Hz ", render.axis_style);
            }
        }

        const black = render.heatColor(0);
        const display_bands = @as(usize, plot_height) * 2;
        for (0..plot_width) |x| {
            for (0..plot_height) |row_offset| {
                const upper_band = @as(usize, row_offset) * 2;
                const lower_band = upper_band + 1;
                const upper = render.heatColor(stageCellIntensity(
                    stage,
                    self.inspection.total_samples,
                    @intCast(x),
                    plot_width,
                    upper_band,
                    display_bands,
                ));
                const lower = render.heatColor(stageCellIntensity(
                    stage,
                    self.inspection.total_samples,
                    @intCast(x),
                    plot_width,
                    lower_band,
                    display_bands,
                ));
                render.writeHeatCell(
                    buffer,
                    size,
                    plot_top + @as(u16, @intCast(row_offset)),
                    y_axis_width + @as(u16, @intCast(x)),
                    if (stage.columns.len == 0) black else upper,
                    if (stage.columns.len == 0) black else lower,
                );
            }
        }

        if (stage.kind != .whisper_input) {
            self.drawTrimBoundary(buffer, size, y_axis_width, plot_width, plot_top, plot_height, self.inspection.trim_start);
            self.drawTrimBoundary(buffer, size, y_axis_width, plot_width, plot_top, plot_height, self.inspection.trim_end);
        }
    }

    fn drawTrimBoundary(
        self: *const Model,
        buffer: []vaxis.Cell,
        size: vxfw.Size,
        left: u16,
        width: u16,
        top: u16,
        height: u16,
        sample: usize,
    ) void {
        if (self.inspection.total_samples == 0 or sample == 0 or sample >= self.inspection.total_samples) return;
        const column = left + @as(u16, @intCast(scaledValue(sample, self.inspection.total_samples, width)));
        for (0..height) |row_offset| {
            const index = @as(usize, top + @as(u16, @intCast(row_offset))) * @as(usize, size.width) + column;
            var style = buffer[index].style;
            style.fg = .{ .rgb = .{ 74, 222, 222 } };
            style.bold = true;
            render.writeCell(buffer, size, top + @as(u16, @intCast(row_offset)), column, "│", style);
        }
    }

    fn drawTimeAxis(
        self: *const Model,
        arena: std.mem.Allocator,
        buffer: []vaxis.Cell,
        size: vxfw.Size,
        row: u16,
    ) std.mem.Allocator.Error!void {
        const y_axis_width: u16 = if (size.width >= 24) 8 else 0;
        const plot_width = size.width - y_axis_width;
        if (plot_width == 0) return;

        render.writeText(buffer, size, row, y_axis_width, "0s", render.axis_style);
        if (plot_width >= 22) {
            const duration = samplesToSeconds(self.inspection.total_samples, self.inspection.sample_rate);
            const middle_label = try std.fmt.allocPrint(arena, "{d:.2}s", .{duration / 2.0});
            const middle = y_axis_width + plot_width / 2 - @as(u16, @intCast(middle_label.len / 2));
            render.writeText(buffer, size, row, middle, middle_label, render.axis_style);
        }
        if (plot_width >= 10) {
            const duration = samplesToSeconds(self.inspection.total_samples, self.inspection.sample_rate);
            const end_label = try std.fmt.allocPrint(arena, "{d:.2}s", .{duration});
            render.writeText(buffer, size, row, size.width - @as(u16, @intCast(end_label.len)), end_label, render.axis_style);
        }
    }

    fn drawLegend(self: *const Model, buffer: []vaxis.Cell, size: vxfw.Size) void {
        _ = self;
        if (size.width < 54) return;
        const start = size.width - 26;
        render.writeText(buffer, size, 0, start, "-100", render.axis_style);
        for (0..12) |index| {
            const intensity: u8 = @intCast((index * 255) / 11);
            const color = render.heatColor(intensity);
            render.writeHeatCell(buffer, size, 0, start + 5 + @as(u16, @intCast(index)), color, color);
        }
        render.writeText(buffer, size, 0, start + 18, "-20 dBFS", render.axis_style);
    }
};

fn stageIndex(mode: ViewMode) usize {
    return switch (mode) {
        .stacked, .raw => 0,
        .normalized => 1,
        .whisper_input => 2,
    };
}

fn stageColor(kind: StageKind) vaxis.Color {
    return .{ .rgb = switch (kind) {
        .raw => .{ 116, 192, 252 },
        .normalized => .{ 245, 184, 65 },
        .whisper_input => .{ 79, 201, 132 },
    } };
}

fn samplesToSeconds(samples: usize, sample_rate: u32) f64 {
    if (sample_rate == 0) return 0;
    return @as(f64, @floatFromInt(samples)) / @as(f64, @floatFromInt(sample_rate));
}

fn scaledValue(index: usize, from_count: usize, to_count: usize) usize {
    if (from_count == 0 or to_count == 0) return 0;
    return @intCast((@as(u128, index) * @as(u128, to_count)) / @as(u128, from_count));
}

fn stageCellIntensity(
    stage: *const Stage,
    total_samples: usize,
    x: u16,
    width: u16,
    band_from_top: usize,
    display_bands: usize,
) u8 {
    if (stage.columns.len == 0 or total_samples == 0 or width == 0) return 0;

    const global_start = scaledValue(x, width, total_samples);
    const proportional_end = scaledValue(@as(usize, x) + 1, width, total_samples);
    const global_end = @min(total_samples, @max(global_start + 1, proportional_end));
    const stage_end = stage.offset_samples +| stage.sample_count;
    const overlap_start = @max(global_start, stage.offset_samples);
    const overlap_end = @min(global_end, stage_end);
    if (overlap_start >= overlap_end) return 0;

    const local_start = overlap_start - stage.offset_samples;
    const local_end = overlap_end - stage.offset_samples;
    const first_column = @min(stage.columns.len - 1, local_start / spectrum.hop_size);
    const proportional_last = std.math.divCeil(usize, local_end, spectrum.hop_size) catch unreachable;
    const last_column = @min(stage.columns.len, @max(first_column + 1, proportional_last));

    var peak: u8 = 0;
    for (stage.columns[first_column..last_column]) |*column| {
        peak = @max(peak, render.displayBandIntensity(column, band_from_top, display_bands));
    }
    return peak;
}

test "trimmed stage remains aligned to the raw recording" {
    const quiet = [_]u8{0} ** spectrum.bin_count;
    const loud = [_]u8{200} ** spectrum.bin_count;
    const columns = [_]spectrum.Column{ quiet, loud };
    const stage: Stage = .{
        .kind = .whisper_input,
        .name = "WHISPER INPUT",
        .detail = "",
        .columns = &columns,
        .offset_samples = 200,
        .sample_count = 600,
    };

    try std.testing.expectEqual(@as(u8, 0), stageCellIntensity(&stage, 1000, 0, 10, 0, 8));
    try std.testing.expectEqual(@as(u8, 0), stageCellIntensity(&stage, 1000, 9, 10, 0, 8));
    try std.testing.expectEqual(@as(u8, 200), stageCellIntensity(&stage, 1000, 7, 10, 0, 8));
}

test "sample scale handles long recordings without multiplication overflow" {
    try std.testing.expectEqual(@as(usize, 39), scaledValue(std.math.maxInt(usize) / 2, std.math.maxInt(usize), 80));
}
