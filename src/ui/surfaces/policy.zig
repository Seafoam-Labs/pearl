//! Logical-coordinate placement and one reservation owner per output edge.
const std = @import("std");
pub const Edge = enum { top, right, bottom, left };
pub const Rect = struct { x: i32, y: i32, width: i32, height: i32 };
pub const Reservation = struct {
    // Edge ownership and measured bar thickness remain valid even without a zone.
    bar_edge: Edge = .top,
    bar_size: u16 = 48,
    frames: [4]u16 = .{ 0, 0, 0, 0 },
    pub fn bar(self: *Reservation, edge: Edge, size: u16) !void {
        if (size < 32 or size > 160) return error.InvalidSize;
        if (self.frames[@backingInt(edge)] != 0) return error.EdgeOccupied;
        self.bar_edge = edge;
        self.bar_size = size;
    }
    pub fn frame(self: *Reservation, edge: Edge, size: u16) !void {
        if (size > 160) return error.InvalidSize;
        if (size != 0 and edge == self.bar_edge) return error.EdgeOccupied;
        self.frames[@backingInt(edge)] = size;
    }
};
/// Intersect usable space with the space beyond the bar, without double subtraction.
pub fn withBarFootprint(bounds: Rect, usable: Rect, edge: Edge, thickness: u16) Rect {
    var result = usable;
    switch (edge) {
        .top => {
            const top = @max(usable.y, @min(usable.y + usable.height - 1, bounds.y + thickness));
            result.height -= top - usable.y;
            result.y = top;
        },
        .left => {
            const left = @max(usable.x, @min(usable.x + usable.width - 1, bounds.x + thickness));
            result.width -= left - usable.x;
            result.x = left;
        },
        .bottom => result.height = @max(1, @min(usable.height, bounds.y + bounds.height - thickness - usable.y)),
        .right => result.width = @max(1, @min(usable.width, bounds.x + bounds.width - thickness - usable.x)),
    }
    return result;
}

test "bar footprint intersects existing reservations on all edges" {
    const t = std.testing;
    const bounds: Rect = .{ .x = -800, .y = -100, .width = 800, .height = 600 };
    for (std.enums.values(Edge)) |edge| {
        const usable = withBarFootprint(bounds, bounds, edge, 64);
        try t.expectEqual(usable, withBarFootprint(bounds, usable, edge, 64));
        try t.expectEqual(@as(i32, if (edge == .left or edge == .right) 736 else 800), usable.width);
        try t.expectEqual(@as(i32, if (edge == .top or edge == .bottom) 536 else 600), usable.height);
    }
    const tiny: Rect = .{ .x = 0, .y = 0, .width = 20, .height = 20 };
    try t.expectEqual(@as(i32, 1), withBarFootprint(tiny, tiny, .top, 64).height);
}
/// Aqueous geometry is global logical; layer margins are output-local logical.
/// Clamp first, then translate. Scale/rotation are already reflected in bounds.
pub fn popup(bounds: Rect, usable: Rect, width: i32, height: i32) Rect {
    const x0 = @max(@as(i64, bounds.x), usable.x);
    const y0 = @max(@as(i64, bounds.y), usable.y);
    const x1 = @max(x0, @min(@as(i64, bounds.x) + bounds.width, @as(i64, usable.x) + usable.width));
    const y1 = @max(y0, @min(@as(i64, bounds.y) + bounds.height, @as(i64, usable.y) + usable.height));
    const w = @min(@max(width, 1), @max(x1 - x0, 1));
    const h = @min(@max(height, 1), @max(y1 - y0, 1));
    return .{ .x = @intCast(x0 - bounds.x + @divTrunc(x1 - x0 - w, 2)), .y = @intCast(y0 - bounds.y + @divTrunc(y1 - y0 - h, 2)), .width = @intCast(w), .height = @intCast(h) };
}

test "one reservation per edge is preserved through failed changes" {
    var p: Reservation = .{};
    try std.testing.expectError(error.EdgeOccupied, p.frame(.top, 8));
    try p.frame(.left, 8);
    try std.testing.expectError(error.EdgeOccupied, p.bar(.left, 48));
    try std.testing.expectEqual(Edge.top, p.bar_edge);
    try p.bar(.bottom, 64);
    try p.frame(.top, 8);
    try std.testing.expectError(error.InvalidSize, p.bar(.right, 1));
}
test "popup clamps rotated negative-origin logical outputs without rescaling" {
    const r = popup(.{ .x = -720, .y = -80, .width = 720, .height = 1280 }, .{ .x = -712, .y = -32, .width = 704, .height = 1210 }, 440, 280);
    try std.testing.expectEqual(Rect{ .x = 140, .y = 513, .width = 440, .height = 280 }, r);
    const tiny = popup(.{ .x = 100, .y = 50, .width = 120, .height = 90 }, .{ .x = 110, .y = 60, .width = 100, .height = 70 }, 440, 280);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 10, .width = 100, .height = 70 }, tiny);
}

/// Calendar/control popovers follow the occupied bar edge inside usable bounds.
pub fn anchored(bounds: Rect, usable: Rect, width: i32, height: i32, edge: Edge, end: bool) Rect {
    var rect = popup(bounds, usable, width, height);
    const left = @max(0, usable.x - bounds.x);
    const top = @max(0, usable.y - bounds.y);
    const right = @min(bounds.width, usable.x - bounds.x + usable.width) - rect.width;
    const bottom = @min(bounds.height, usable.y - bounds.y + usable.height) - rect.height;
    switch (edge) {
        .top, .bottom => {
            rect.y = if (edge == .top) @min(top + 4, bottom) else @max(top, bottom - 4);
            if (end) rect.x = @max(left, right - 4);
        },
        .left, .right => {
            rect.x = if (edge == .left) @min(left + 4, right) else @max(left, right - 4);
            if (end) rect.y = @max(top, bottom - 4);
        },
    }
    return rect;
}
test "edge-anchored control and calendar remain inside usable bounds" {
    const bounds: Rect = .{ .x = -1280, .y = 0, .width = 1280, .height = 720 };
    const usable: Rect = .{ .x = -1280, .y = 48, .width = 1280, .height = 672 };
    const top = anchored(bounds, usable, 600, 560, .top, true);
    try std.testing.expectEqual(@as(i32, 52), top.y);
    try std.testing.expectEqual(@as(i32, 676), top.x);
    const tiny = anchored(bounds, usable, 600, 800, .bottom, false);
    try std.testing.expectEqual(@as(i32, 48), tiny.y);
    try std.testing.expectEqual(@as(i32, 672), tiny.height);
}

/// Launcher beside the focused window: prefer the right side, then the left,
/// aligned to the window's top and clamped to usable space. When neither side
/// fits, fall back to the centered placement. The window is output-local.
pub fn besideWindow(bounds: Rect, usable: Rect, width: i32, height: i32, window: Rect) Rect {
    const left = @max(0, usable.x - bounds.x);
    const top = @max(0, usable.y - bounds.y);
    const right = @min(bounds.width, usable.x - bounds.x + usable.width);
    const bottom = @min(bounds.height, usable.y - bounds.y + usable.height);
    const w = @min(@max(width, 1), @max(right - left, 1));
    const h = @min(@max(height, 1), @max(bottom - top, 1));
    const gap = 8;
    const y = @min(@max(window.y, top), @max(top, bottom - h));
    if (window.x + window.width + gap + w <= right) return .{ .x = window.x + window.width + gap, .y = y, .width = w, .height = h };
    if (window.x - gap - w >= left) return .{ .x = window.x - gap - w, .y = y, .width = w, .height = h };
    return popup(bounds, usable, w, h);
}

test "launcher beside window prefers right, then left, and centers when neither fits" {
    const t = std.testing;
    const bounds: Rect = .{ .x = 0, .y = 0, .width = 1920, .height = 1080 };
    const usable: Rect = .{ .x = 0, .y = 48, .width = 1920, .height = 1032 };
    const window: Rect = .{ .x = 100, .y = 100, .width = 800, .height = 600 };
    try t.expectEqual(Rect{ .x = 908, .y = 100, .width = 620, .height = 600 }, besideWindow(bounds, usable, 620, 600, window));
    const left = besideWindow(bounds, usable, 620, 600, .{ .x = 700, .y = 100, .width = 1200, .height = 600 });
    try t.expectEqual(Rect{ .x = 72, .y = 100, .width = 620, .height = 600 }, left);
    const full = besideWindow(bounds, usable, 620, 600, .{ .x = 0, .y = 48, .width = 1920, .height = 1032 });
    try t.expectEqual(popup(bounds, usable, 620, 600), full);
    const low = besideWindow(bounds, usable, 620, 600, .{ .x = 100, .y = 900, .width = 800, .height = 180 });
    try t.expectEqual(@as(i32, 480), low.y);
    const negative = besideWindow(.{ .x = -1280, .y = 0, .width = 1280, .height = 720 }, .{ .x = -1280, .y = 48, .width = 1280, .height = 672 }, 620, 600, .{ .x = 100, .y = 100, .width = 400, .height = 300 });
    try t.expectEqual(Rect{ .x = 508, .y = 100, .width = 620, .height = 600 }, negative);
}

/// Align a bar popup with its invoking widget, clamped to usable output space.
/// Both the popup and widget are in output-local coordinates.
pub fn followAnchor(rectangle: Rect, bounds: Rect, usable: Rect, anchor: Rect, edge: Edge) Rect {
    var rect = rectangle;
    if (edge == .top or edge == .bottom) {
        const left = @max(0, usable.x - bounds.x);
        const right = @min(bounds.width, usable.x - bounds.x + usable.width) - rect.width;
        rect.x = @min(@max(anchor.x + @divTrunc(anchor.width, 2) - @divTrunc(rect.width, 2), left), @max(left, right));
    } else {
        const top = @max(0, usable.y - bounds.y);
        const bottom = @min(bounds.height, usable.y - bounds.y + usable.height) - rect.height;
        rect.y = @min(@max(anchor.y + @divTrunc(anchor.height, 2) - @divTrunc(rect.height, 2), top), @max(top, bottom));
    }
    return rect;
}

test "bar popup follows clicked icons on every edge and clamps to usable bounds" {
    const t = std.testing;
    const bounds: Rect = .{ .x = -800, .y = -100, .width = 800, .height = 600 };
    const usable: Rect = .{ .x = -790, .y = -90, .width = 780, .height = 580 };
    const rect: Rect = .{ .x = 20, .y = 30, .width = 200, .height = 100 };
    const anchor: Rect = .{ .x = 350, .y = 250, .width = 20, .height = 20 };
    for ([_]Edge{ .top, .bottom }) |edge| {
        const placed = followAnchor(rect, bounds, usable, anchor, edge);
        try t.expectEqual(@as(i32, 260), placed.x);
        try t.expectEqual(rect.y, placed.y);
        const clamped = followAnchor(rect, bounds, usable, .{ .x = 790, .y = 0, .width = 20, .height = 20 }, edge);
        try t.expectEqual(@as(i32, 590), clamped.x);
    }
    for ([_]Edge{ .left, .right }) |edge| {
        const placed = followAnchor(rect, bounds, usable, anchor, edge);
        try t.expectEqual(@as(i32, 210), placed.y);
        try t.expectEqual(rect.x, placed.x);
        const clamped = followAnchor(rect, bounds, usable, .{ .x = 0, .y = 0, .width = 20, .height = 20 }, edge);
        try t.expectEqual(@as(i32, 10), clamped.y);
    }
}
