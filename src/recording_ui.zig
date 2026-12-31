//! libvaxis recording display shared by the CLI recording commands.
//!
//! A bounded snapshot of the newest PCM samples is transformed into one FFT
//! column per tick. Time scrolls horizontally, frequency rises vertically, and
//! color encodes energy on a fixed dBFS scale.

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const audio = @import("audio");
const spectrum = audio.spectrum;
const vad = audio.vad;
const render = @import("spectrogram_render.zig");

const refresh_ms: u32 = 50;
const history_capacity = 256;
pub const analysis_sample_count = spectrum.fft_size;

pub const Reading = struct {
    rms: f32,
    peak: f32,
    noise_floor: f32,
    sample_count: usize,
    copied_samples: usize,
    sample_rate_hz: f32,
};

/// Type-erased access to the capture state keeps this UI independent from a
/// particular audio backend and leaves its level conversion easy to test.
pub const Source = struct {
    context: *anyopaque,
    readFn: *const fn (context: *anyopaque, samples: *[spectrum.fft_size]f32) Reading,

    fn read(self: Source, samples: *[spectrum.fft_size]f32) Reading {
        return self.readFn(self.context, samples);
    }
};

pub const Options = struct {
    /// Null records until q or Ctrl+C. A value records for that many seconds.
    duration_secs: ?u64 = null,
};

pub fn run(init: std.process.Init, source: Source, options: Options) !void {
    var tty_buffer: [4096]u8 = undefined;
    var app: vxfw.App = try .init(init.io, init.gpa, init.environ_map, &tty_buffer);
    defer app.deinit();

    var model: Model = .{
        .io = init.io,
        .source = source,
        .duration_secs = options.duration_secs,
    };
    try app.run(model.widget(), .{ .framerate = 30 });
}

const SpectrogramHistory = struct {
    raw_columns: [history_capacity][spectrum.bin_count]u8 =
        [_][spectrum.bin_count]u8{[_]u8{0} ** spectrum.bin_count} ** history_capacity,
    normalized_columns: [history_capacity][spectrum.bin_count]u8 =
        [_][spectrum.bin_count]u8{[_]u8{0} ** spectrum.bin_count} ** history_capacity,
    sample_ends: [history_capacity]usize = [_]usize{0} ** history_capacity,
    start: usize = 0,
    len: usize = 0,

    fn push(self: *SpectrogramHistory, raw: spectrum.Column, normalized: spectrum.Column, sample_end: usize) void {
        if (self.len < self.raw_columns.len) {
            const destination = (self.start + self.len) % self.raw_columns.len;
            self.raw_columns[destination] = raw;
            self.normalized_columns[destination] = normalized;
            self.sample_ends[destination] = sample_end;
            self.len += 1;
            return;
        }

        self.raw_columns[self.start] = raw;
        self.normalized_columns[self.start] = normalized;
        self.sample_ends[self.start] = sample_end;
        self.start = (self.start + 1) % self.raw_columns.len;
    }

    fn rawAt(self: *const SpectrogramHistory, index: usize) *const spectrum.Column {
        std.debug.assert(index < self.len);
        return &self.raw_columns[(self.start + index) % self.raw_columns.len];
    }

    fn normalizedAt(self: *const SpectrogramHistory, index: usize) *const spectrum.Column {
        std.debug.assert(index < self.len);
        return &self.normalized_columns[(self.start + index) % self.normalized_columns.len];
    }

    fn sampleEndAt(self: *const SpectrogramHistory, index: usize) usize {
        std.debug.assert(index < self.len);
        return self.sample_ends[(self.start + index) % self.sample_ends.len];
    }
};

const LiveStage = enum { raw, normalized, whisper_input };

const Model = struct {
    io: std.Io,
    source: Source,
    duration_secs: ?u64,
    started_at: ?std.Io.Timestamp = null,
    elapsed_ms: i64 = 0,
    reading: Reading = .{
        .rms = 0,
        .peak = 0,
        .noise_floor = 0,
        .sample_count = 0,
        .copied_samples = 0,
        .sample_rate_hz = 16000,
    },
    history: SpectrogramHistory = .{},
    normalization_gain: f32 = 1,
    normalized_noise_floor: f32 = 0,
    trim_threshold: f32 = vad.default_min_threshold,
    trim_start: ?usize = null,
    last_voice_end: ?usize = null,
    trim_end: usize = 0,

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
            .init => {
                self.started_at = .now(self.io, .awake);
                try ctx.tick(refresh_ms, self.widget());
                ctx.redraw = true;
            },
            .tick => {
                var samples = [_]f32{0} ** spectrum.fft_size;
                self.reading = self.source.read(&samples);
                self.updatePipelineEstimate(&samples);

                const raw_column = if (self.reading.copied_samples > 0)
                    spectrum.analyze(&samples)
                else
                    [_]u8{0} ** spectrum.bin_count;
                var normalized_samples = samples;
                for (&normalized_samples) |*sample| sample.* *= self.normalization_gain;
                const normalized_column = if (self.reading.copied_samples > 0)
                    spectrum.analyze(&normalized_samples)
                else
                    [_]u8{0} ** spectrum.bin_count;
                self.history.push(raw_column, normalized_column, self.reading.sample_count);

                const now: std.Io.Timestamp = .now(self.io, .awake);
                self.elapsed_ms = self.started_at.?.durationTo(now).toMilliseconds();
                if (self.duration_secs) |seconds| {
                    const target_ms = durationMilliseconds(seconds);
                    if (self.elapsed_ms >= target_ms) {
                        ctx.quit = true;
                        return;
                    }
                }

                try ctx.tick(refresh_ms, self.widget());
                ctx.redraw = true;
            },
            .key_press => |key| {
                if (key.matches('q', .{}) or key.matches('Q', .{}) or key.matches('c', .{ .ctrl = true })) {
                    ctx.quit = true;
                    ctx.consume_event = true;
                }
            },
            else => {},
        }
    }

    fn updatePipelineEstimate(self: *Model, samples: *const [spectrum.fft_size]f32) void {
        self.normalization_gain = normalizationGain(self.reading.peak);
        self.normalized_noise_floor = self.reading.noise_floor * self.normalization_gain;
        self.trim_threshold = vad.trimThresholdFromNoiseFloor(
            self.normalized_noise_floor,
            vad.default_noise_multiplier,
            vad.default_min_threshold,
        );

        const window_size = @min(@as(usize, 160), self.reading.copied_samples);
        if (window_size > 0) {
            var sum_of_squares: f32 = 0;
            for (samples[samples.len - window_size ..]) |sample| sum_of_squares += sample * sample;
            const normalized_mean_square = sum_of_squares /
                @as(f32, @floatFromInt(window_size)) *
                self.normalization_gain * self.normalization_gain;
            if (normalized_mean_square > self.trim_threshold) {
                const window_start = self.reading.sample_count -| window_size;
                if (self.trim_start == null) self.trim_start = window_start -| 3200;
                self.last_voice_end = self.reading.sample_count;
            }
        }

        self.trim_end = if (self.last_voice_end) |last_voice|
            @min(self.reading.sample_count, last_voice +| 8000)
        else
            0;
    }

    fn typeErasedDraw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Model = @ptrCast(@alignCast(ptr));
        const size = ctx.max.size();
        const cell_count = @as(usize, size.width) * @as(usize, size.height);
        const buffer = try ctx.arena.alloc(vaxis.Cell, cell_count);
        @memset(buffer, .{ .default = true });

        if (size.width == 0 or size.height == 0) {
            return self.surface(size, buffer);
        }

        const title_style: vaxis.Style = .{ .fg = .{ .rgb = .{ 244, 78, 92 } }, .bold = true };
        render.writeText(buffer, size, 0, 0, "RECORDING · LIVE PIPELINE", title_style);
        self.drawLegend(buffer, size);

        if (size.height > 1) {
            const elapsed_seconds = @as(f64, @floatFromInt(self.elapsed_ms)) / 1000.0;
            const db = rmsToDb(self.reading.rms);
            const status = if (self.duration_secs) |duration|
                try std.fmt.allocPrint(ctx.arena, "RMS {d:.4}  {d:.1} dBFS  {d:.1}/{d}s  {d} samples", .{
                    self.reading.rms,
                    db,
                    elapsed_seconds,
                    duration,
                    self.reading.sample_count,
                })
            else
                try std.fmt.allocPrint(ctx.arena, "RMS {d:.4}  {d:.1} dBFS  {d:.1}s  {d} samples", .{
                    self.reading.rms,
                    db,
                    elapsed_seconds,
                    self.reading.sample_count,
                });
            render.writeText(buffer, size, 1, 0, status, .{ .bold = true });
        }

        if (size.height > 2) {
            const trim_status = if (self.trim_start) |start|
                try std.fmt.allocPrint(ctx.arena, "trim ~{d:.2}s..{d:.2}s", .{
                    samplesToSeconds(start, self.reading.sample_rate_hz),
                    samplesToSeconds(self.trim_end, self.reading.sample_rate_hz),
                })
            else
                "trim waiting for voice";
            const pipeline = try std.fmt.allocPrint(ctx.arena, "gain ~{d:.2}x  noise ~{d:.5}  threshold ~{d:.5}  {s}", .{
                self.normalization_gain,
                self.normalized_noise_floor,
                self.trim_threshold,
                trim_status,
            });
            render.writeText(buffer, size, 2, 0, pipeline, render.axis_style);
        }

        if (size.height > 3) {
            const footer_row = size.height - 1;
            const instruction = if (self.duration_secs == null)
                "q or Ctrl+C to stop"
            else
                "q or Ctrl+C to stop early";
            render.writeText(buffer, size, footer_row, 0, instruction, .{ .dim = true });

            const time_axis_row = size.height - 2;
            const content_top: u16 = 3;
            if (time_axis_row > content_top) {
                try self.drawLivePanels(ctx.arena, buffer, size, content_top, time_axis_row - content_top);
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

    fn drawLiveStage(
        self: *const Model,
        arena: std.mem.Allocator,
        buffer: []vaxis.Cell,
        size: vxfw.Size,
        stage: LiveStage,
        top: u16,
        height: u16,
    ) std.mem.Allocator.Error!void {
        if (size.width == 0 or height < 2) return;

        const y_axis_width: u16 = if (size.width >= 24) 8 else 0;
        const plot_width = size.width - y_axis_width;
        if (plot_width == 0) return;

        const plot_top = top + 1;
        const plot_height = height - 1;
        const heading = switch (stage) {
            .raw => "RAW CAPTURE",
            .normalized => try std.fmt.allocPrint(arena, "PEAK NORMALIZED · ~{d:.2}x", .{self.normalization_gain}),
            .whisper_input => "WHISPER INPUT · LIVE TRIM ESTIMATE",
        };
        const heading_color: [3]u8 = switch (stage) {
            .raw => .{ 116, 192, 252 },
            .normalized => .{ 245, 184, 65 },
            .whisper_input => .{ 79, 201, 132 },
        };
        render.writeText(buffer, size, top, 0, heading, .{ .fg = .{ .rgb = heading_color }, .bold = true });

        const axis_style: vaxis.Style = .{ .fg = .{ .rgb = .{ 115, 125, 140 } }, .dim = true };
        if (y_axis_width > 0) {
            const nyquist_khz = self.reading.sample_rate_hz / 2000.0;
            const top_label = try std.fmt.allocPrint(arena, "{d:>4.1}k ", .{nyquist_khz});
            render.writeText(buffer, size, plot_top, 0, top_label, axis_style);

            if (plot_height >= 5) {
                const middle_label = try std.fmt.allocPrint(arena, "{d:>4.1}k ", .{nyquist_khz / 2.0});
                render.writeText(buffer, size, plot_top + plot_height / 2, 0, middle_label, axis_style);
            }
            render.writeText(buffer, size, plot_top + plot_height - 1, 0, "  0 Hz ", axis_style);
        }

        const black = render.heatColor(0);
        for (0..plot_height) |row_offset| {
            const row = plot_top + @as(u16, @intCast(row_offset));
            for (y_axis_width..size.width) |column| {
                render.writeHeatCell(buffer, size, row, @intCast(column), black, black);
            }
        }

        const visible = @min(self.history.len, @as(usize, plot_width));
        const history_start = self.history.len - visible;
        const x_start = y_axis_width + plot_width - @as(u16, @intCast(visible));
        const display_bands = @as(usize, plot_height) * 2;
        for (0..visible) |column_offset| {
            const history_index = history_start + column_offset;
            const intensities = switch (stage) {
                .raw => self.history.rawAt(history_index),
                .normalized, .whisper_input => self.history.normalizedAt(history_index),
            };
            const sample_end = self.history.sampleEndAt(history_index);
            const sample_center = sample_end -| spectrum.fft_size / 2;
            const retained = stage != .whisper_input or
                (self.trim_start != null and sample_center >= self.trim_start.? and sample_center < self.trim_end);
            for (0..plot_height) |row_offset| {
                const upper_band = @as(usize, row_offset) * 2;
                const lower_band = upper_band + 1;
                const upper = if (retained)
                    render.heatColor(render.displayBandIntensity(intensities, upper_band, display_bands))
                else
                    black;
                const lower = if (retained)
                    render.heatColor(render.displayBandIntensity(intensities, lower_band, display_bands))
                else
                    black;
                render.writeHeatCell(
                    buffer,
                    size,
                    plot_top + @as(u16, @intCast(row_offset)),
                    x_start + @as(u16, @intCast(column_offset)),
                    upper,
                    lower,
                );
            }
        }
    }

    fn drawLivePanels(
        self: *const Model,
        arena: std.mem.Allocator,
        buffer: []vaxis.Cell,
        size: vxfw.Size,
        top: u16,
        height: u16,
    ) std.mem.Allocator.Error!void {
        if (height < 6) {
            render.writeText(buffer, size, top, 0, "Terminal is too short for three live spectrograms", render.axis_style);
            return;
        }

        const stages = [_]LiveStage{ .raw, .normalized, .whisper_input };
        var row = top;
        for (stages, 0..) |stage, index| {
            const remaining = top + height - row;
            const panels_left: u16 = @intCast(stages.len - index);
            const panel_height = remaining / panels_left;
            try self.drawLiveStage(arena, buffer, size, stage, row, panel_height);
            row += panel_height;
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

        const visible = @min(self.history.len, @as(usize, plot_width));
        const visible_seconds = @as(f32, @floatFromInt(visible)) * @as(f32, @floatFromInt(refresh_ms)) / 1000.0;
        const start_label = try std.fmt.allocPrint(arena, "-{d:.1}s", .{visible_seconds});
        render.writeText(buffer, size, row, y_axis_width, start_label, render.axis_style);
        if (plot_width >= 22) {
            const middle_label = try std.fmt.allocPrint(arena, "-{d:.1}s", .{visible_seconds / 2.0});
            const middle = y_axis_width + plot_width / 2 - @as(u16, @intCast(middle_label.len / 2));
            render.writeText(buffer, size, row, middle, middle_label, render.axis_style);
        }
        if (plot_width >= 10) {
            const end_label = "now";
            render.writeText(buffer, size, row, size.width - @as(u16, @intCast(end_label.len)), end_label, render.axis_style);
        }
    }

    fn drawLegend(self: *const Model, buffer: []vaxis.Cell, size: vxfw.Size) void {
        _ = self;
        if (size.width < 58) return;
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

fn rmsToDb(rms: f32) f32 {
    if (!std.math.isFinite(rms) or rms <= 0) return spectrum.floor_db;
    return @max(20.0 * std.math.log10(rms), spectrum.floor_db);
}

fn normalizationGain(peak: f32) f32 {
    if (!std.math.isFinite(peak) or peak < 0.0001 or peak >= 0.95) return 1;
    return 0.95 / peak;
}

fn samplesToSeconds(samples: usize, sample_rate_hz: f32) f64 {
    if (!std.math.isFinite(sample_rate_hz) or sample_rate_hz <= 0) return 0;
    return @as(f64, @floatFromInt(samples)) / @as(f64, sample_rate_hz);
}

fn durationMilliseconds(seconds: u64) i64 {
    const max_seconds: u64 = @intCast(@divTrunc(std.math.maxInt(i64), 1000));
    if (seconds > max_seconds) return std.math.maxInt(i64);
    return @intCast(seconds * 1000);
}

test "spectrogram history retains the newest columns in order" {
    var history: SpectrogramHistory = .{};
    for (0..history_capacity + 2) |index| {
        const value: u8 = @intCast(index % 256);
        const raw = [_]u8{value} ** spectrum.bin_count;
        const normalized = [_]u8{value +| 1} ** spectrum.bin_count;
        history.push(raw, normalized, index);
    }

    try std.testing.expectEqual(history_capacity, history.len);
    try std.testing.expectEqual(@as(u8, 2), history.rawAt(0)[0]);
    try std.testing.expectEqual(@as(u8, 3), history.normalizedAt(0)[0]);
    try std.testing.expectEqual(@as(u8, 1), history.rawAt(history.len - 1)[0]);
    try std.testing.expectEqual(history_capacity + 1, history.sampleEndAt(history.len - 1));
}

test "live normalization matches the final peak-normalize policy" {
    try std.testing.expectEqual(@as(f32, 1), normalizationGain(0));
    try std.testing.expectApproxEqAbs(@as(f32, 4.75), normalizationGain(0.2), 0.0001);
    try std.testing.expectEqual(@as(f32, 1), normalizationGain(0.95));
}

test "duration conversion saturates instead of overflowing" {
    try std.testing.expectEqual(@as(i64, 5000), durationMilliseconds(5));
    try std.testing.expectEqual(std.math.maxInt(i64), durationMilliseconds(std.math.maxInt(u64)));
}

test "live pipeline estimate uses squared noise floor for mean-square voice detection" {
    const dummy = struct {
        fn read(_: *anyopaque, _: *[spectrum.fft_size]f32) Reading {
            unreachable;
        }
    };
    var ctx: u8 = 0;
    var model: Model = .{
        .io = undefined,
        .source = .{ .context = &ctx, .readFn = dummy.read },
        .duration_secs = null,
        .reading = .{
            .rms = 0.09,
            .peak = 0.18,
            .noise_floor = 0.018,
            .sample_count = 16000,
            .copied_samples = spectrum.fft_size,
            .sample_rate_hz = 16000,
        },
    };
    var samples = [_]f32{0.09} ** spectrum.fft_size;
    model.updatePipelineEstimate(&samples);

    // Post-normalization noise floor is ~0.095 -> squared * 9 = ~0.0812,
    // well below post-normalization speech mean-square (~0.225).
    try std.testing.expect(model.trim_threshold < 0.1);
    try std.testing.expect(model.trim_start != null);
}
