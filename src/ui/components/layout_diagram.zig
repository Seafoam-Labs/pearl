//! Aqueous workspace layout diagrams, drawn in the widget's text color.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const cairo = @import("cairo1");

pub fn area(name: []const u8, width: c_int, height: c_int) *gtk.DrawingArea {
    const diagram = gtk.DrawingArea.new();
    diagram.setContentWidth(width);
    diagram.setContentHeight(height);
    diagram.as(gtk.Widget).setHalign(.center);
    diagram.setDrawFunc(drawLayout, @ptrCast(@constCast(diagramFor(name))), null);
    return diagram;
}
pub const Shape = struct { x: f64, y: f64, w: f64, h: f64, ghost: bool = false, region: bool = false };
pub const Diagram = struct { shapes: []const Shape };
// A 76 by 50 grid.
const diagrams = struct {
    const tile: Diagram = .{ .shapes = &.{ .{ .x = 1, .y = 1, .w = 40, .h = 48 }, .{ .x = 44, .y = 1, .w = 31, .h = 23 }, .{ .x = 44, .y = 26, .w = 31, .h = 23 } } };
    const dwindle: Diagram = .{ .shapes = &.{ .{ .x = 1, .y = 1, .w = 40, .h = 48 }, .{ .x = 44, .y = 1, .w = 31, .h = 23 }, .{ .x = 44, .y = 26, .w = 14, .h = 23 }, .{ .x = 61, .y = 26, .w = 14, .h = 23 } } };
    const reverse: Diagram = .{ .shapes = &.{ .{ .x = 35, .y = 1, .w = 40, .h = 48 }, .{ .x = 1, .y = 1, .w = 31, .h = 23 }, .{ .x = 18, .y = 26, .w = 14, .h = 23 }, .{ .x = 1, .y = 26, .w = 14, .h = 23 } } };
    const grid: Diagram = .{ .shapes = &.{ .{ .x = 1, .y = 1, .w = 36, .h = 23 }, .{ .x = 39, .y = 1, .w = 36, .h = 23 }, .{ .x = 1, .y = 26, .w = 36, .h = 23 }, .{ .x = 39, .y = 26, .w = 36, .h = 23 } } };
    const rows: Diagram = .{ .shapes = &.{ .{ .x = 1, .y = 1, .w = 74, .h = 14.5 }, .{ .x = 1, .y = 17.75, .w = 74, .h = 14.5 }, .{ .x = 1, .y = 34.5, .w = 74, .h = 14.5 } } };
    const scrolling: Diagram = .{ .shapes = &.{ .{ .x = 1, .y = 1, .w = 8, .h = 48, .ghost = true }, .{ .x = 12, .y = 1, .w = 34, .h = 48 }, .{ .x = 49, .y = 1, .w = 26, .h = 48, .ghost = true } } };
    const monocle: Diagram = .{ .shapes = &.{ .{ .x = 6, .y = 6, .w = 69, .h = 43, .ghost = true }, .{ .x = 1, .y = 1, .w = 69, .h = 43 } } };
    const game: Diagram = .{ .shapes = &.{ .{ .x = 1, .y = 1, .w = 54, .h = 48 }, .{ .x = 58, .y = 1, .w = 17, .h = 23 }, .{ .x = 58, .y = 26, .w = 17, .h = 23 } } };
    const float: Diagram = .{ .shapes = &.{ .{ .x = 4, .y = 5, .w = 38, .h = 26 }, .{ .x = 30, .y = 18, .w = 40, .h = 28 } } };
    const composable: Diagram = .{ .shapes = &.{ .{ .x = 0.5, .y = 0.5, .w = 44, .h = 49, .region = true }, .{ .x = 47.5, .y = 0.5, .w = 28, .h = 49, .region = true }, .{ .x = 4, .y = 4, .w = 18, .h = 42 }, .{ .x = 24, .y = 4, .w = 17, .h = 20 }, .{ .x = 24, .y = 26, .w = 17, .h = 20 }, .{ .x = 51, .y = 4, .w = 21, .h = 42 } } };
    const unknown: Diagram = .{ .shapes = &.{.{ .x = 1, .y = 1, .w = 74, .h = 48, .ghost = true }} };
};
pub fn diagramFor(name: []const u8) *const Diagram {
    const table = .{ .{ "tile", &diagrams.tile }, .{ "dwindle", &diagrams.dwindle }, .{ "reverse-dwindle", &diagrams.reverse }, .{ "grid", &diagrams.grid }, .{ "rows", &diagrams.rows }, .{ "scrolling", &diagrams.scrolling }, .{ "monocle", &diagrams.monocle }, .{ "game-mode", &diagrams.game }, .{ "float", &diagrams.float }, .{ "composable", &diagrams.composable } };
    inline for (table) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
    return &diagrams.unknown;
}
pub fn drawLayout(widget: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
    const diagram: *const Diagram = @ptrCast(@alignCast(data.?));
    var color: gdk.RGBA = undefined;
    widget.as(gtk.Widget).getColor(&color);
    const scale = @min(@as(f64, @floatFromInt(width)) / 76, @as(f64, @floatFromInt(height)) / 50);
    const left = (@as(f64, @floatFromInt(width)) - 76 * scale) / 2;
    const top = (@as(f64, @floatFromInt(height)) - 50 * scale) / 2;
    cr.setLineWidth(1);
    for (diagram.shapes) |s| {
        const x = left + s.x * scale + 0.5;
        const y = top + s.y * scale + 0.5;
        const wide = s.w * scale - 1;
        const tall = s.h * scale - 1;
        const r = @min(3 * scale, @min(wide, tall) / 2);
        cr.newSubPath();
        cr.arc(x + wide - r, y + r, r, -std.math.pi / 2.0, 0);
        cr.arc(x + wide - r, y + tall - r, r, 0, std.math.pi / 2.0);
        cr.arc(x + r, y + tall - r, r, std.math.pi / 2.0, std.math.pi);
        cr.arc(x + r, y + r, r, std.math.pi, 3 * std.math.pi / 2.0);
        cr.closePath();
        if (s.region) {
            const dash = [_]f64{ 3, 2 };
            cr.setDash(&dash, dash.len, 0);
            cr.setSourceRgba(color.f_red, color.f_green, color.f_blue, 0.45);
            cr.stroke();
            cr.setDash(&dash, 0, 0);
            continue;
        }
        const weight: f64 = if (s.ghost) 0.45 else 1;
        cr.setSourceRgba(color.f_red, color.f_green, color.f_blue, 0.18 * weight);
        cr.fillPreserve();
        cr.setSourceRgba(color.f_red, color.f_green, color.f_blue, 0.6 * weight);
        cr.stroke();
    }
}
