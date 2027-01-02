//! Resolved decoration colors, tint/accent math and frame geometry for shell
//! decorations. Kept GTK/Wayland-free so `zig build test` covers it directly.
const std = @import("std");
const m = @import("aqueous_model.zig");
const theme = @import("libpearl").theme;

pub const width_limit: i32 = 64;
pub const accent_limit: i32 = 3;
pub const tint_focused: f64 = 0.16;
pub const tint_unfocused: f64 = 0.08;
pub const tint_urgent: f64 = 0.20;
pub const contrast_target: f64 = 4.5;

pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8,

    pub const none: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    pub const black: Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    pub const white: Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

    pub fn channels(self: Color) [4]f64 {
        return .{
            @as(f64, @floatFromInt(self.r)) / 255.0,
            @as(f64, @floatFromInt(self.g)) / 255.0,
            @as(f64, @floatFromInt(self.b)) / 255.0,
            @as(f64, @floatFromInt(self.a)) / 255.0,
        };
    }
};

/// Canonical `0xAARRGGBB` from Aqueous, or `#RRGGBB` opaque from Pearl palettes.
pub fn parseColor(text: []const u8) ?Color {
    if (text.len == 10 and (std.mem.startsWith(u8, text, "0x") or std.mem.startsWith(u8, text, "0X"))) {
        const value = std.fmt.parseInt(u32, text[2..], 16) catch return null;
        return .{
            .r = @truncate(value >> 16),
            .g = @truncate(value >> 8),
            .b = @truncate(value),
            .a = @truncate(value >> 24),
        };
    }
    if (text.len == 7 and text[0] == '#') {
        const value = std.fmt.parseInt(u24, text[1..], 16) catch return null;
        return .{
            .r = @truncate(value >> 16),
            .g = @truncate(value >> 8),
            .b = @truncate(value),
            .a = 255,
        };
    }
    return null;
}

pub fn luminance(color: Color) f64 {
    return 0.2126 * linear(color.r) + 0.7152 * linear(color.g) + 0.0722 * linear(color.b);
}

fn linear(value: u8) f64 {
    const channel = @as(f64, @floatFromInt(value)) / 255.0;
    return if (channel <= 0.04045) channel / 12.92 else std.math.pow(f64, (channel + 0.055) / 1.055, 2.4);
}

pub fn contrastRatio(a: Color, b: Color) f64 {
    const x = luminance(a);
    const y = luminance(b);
    return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
}

/// Composite `top` over an opaque `base` at `ratio` scaled by the top alpha.
pub fn blend(base: Color, top: Color, ratio: f64) Color {
    const t = std.math.clamp(ratio, 0.0, 1.0) * (@as(f64, @floatFromInt(top.a)) / 255.0);
    return .{
        .r = mix(base.r, top.r, t),
        .g = mix(base.g, top.g, t),
        .b = mix(base.b, top.b, t),
        .a = 255,
    };
}

fn mix(base: u8, top: u8, t: f64) u8 {
    const from: f64 = @floatFromInt(base);
    const to: f64 = @floatFromInt(top);
    const result: i32 = @intFromFloat(@round(from + (to - from) * t));
    return @intCast(std.math.clamp(result, 0, 255));
}

pub fn tintRatio(focused: bool, urgent: bool) f64 {
    if (focused) return tint_focused;
    return if (urgent) tint_urgent else tint_unfocused;
}

pub fn titlebarFill(base: Color, border: Color, focused: bool, urgent: bool) Color {
    return blend(base, border, tintRatio(focused, urgent));
}

pub fn accentThickness(border_width: i32) i32 {
    return std.math.clamp(border_width, 0, accent_limit);
}

/// Keep the preferred palette foreground when it meets the contrast target;
/// otherwise pick the best palette role (or black/white) for the actual fill.
pub fn readable(preferred: Color, background: Color, palette: theme.Palette) Color {
    if (contrastRatio(preferred, background) >= contrast_target) return preferred;
    var best = preferred;
    var best_ratio = contrastRatio(preferred, background);
    const roles = [_][]const u8{ palette.text, palette.secondary, palette.on_primary, palette.surface };
    for (roles) |role| {
        const candidate = parseColor(role) orelse continue;
        const ratio = contrastRatio(candidate, background);
        if (ratio > best_ratio) {
            best = candidate;
            best_ratio = ratio;
        }
    }
    if (best_ratio >= contrast_target) return best;
    for ([_]Color{ Color.black, Color.white }) |candidate| {
        const ratio = contrastRatio(candidate, background);
        if (ratio > best_ratio) {
            best = candidate;
            best_ratio = ratio;
        }
    }
    return best;
}

pub const Edges = struct {
    top: bool = false,
    right: bool = false,
    bottom: bool = false,
    left: bool = false,

    pub fn all() Edges {
        return .{ .top = true, .right = true, .bottom = true, .left = true };
    }

    pub fn any(self: Edges) bool {
        return self.top or self.right or self.bottom or self.left;
    }

    pub fn complete(self: Edges) bool {
        return self.top and self.right and self.bottom and self.left;
    }
};

pub const Settings = struct {
    focused: Color,
    normal: Color,
    urgent: Color,
    width: i32,
};

pub fn fallbackSettings(palette: theme.Palette) Settings {
    return .{
        .focused = parseColor(palette.primary) orelse Color.black,
        .normal = parseColor(palette.outline) orelse Color.black,
        .urgent = parseColor(palette.error_color) orelse Color.black,
        .width = 2,
    };
}

/// Read committed `layout.border_*` fields, falling back per field to palette
/// roles and the Aqueous default width.
pub fn settings(snapshot: m.Value, palette: theme.Palette) Settings {
    var result = fallbackSettings(palette);
    result.focused = settingsColor(snapshot, "layout.border_focused") orelse result.focused;
    result.normal = settingsColor(snapshot, "layout.border_normal") orelse result.normal;
    result.urgent = settingsColor(snapshot, "layout.border_urgent") orelse result.urgent;
    if (m.field(snapshot, "layout.border_width")) |spec| {
        const raw = m.get(spec, "value");
        if (raw == .integer) {
            result.width = @intCast(std.math.clamp(raw.integer, 0, width_limit));
        }
    }
    return result;
}

fn settingsColor(snapshot: m.Value, id: []const u8) ?Color {
    const spec = m.field(snapshot, id) orelse return null;
    return parseColor(m.str(m.get(spec, "value")));
}

pub const RawBorder = struct {
    width: u32,
    edges: Edges,
    color: []const u8,
};

pub const Effective = struct {
    color: Color = Color.none,
    width: i32 = 0,
    edges: Edges = .{},
    /// False only for older-Aqueous maximized fallback where no border space is
    /// reserved; the titlebar tint/accent still uses the resolved color/width.
    ring: bool = true,
};

/// Prefer the resolved per-window decoration border; otherwise derive the state
/// color and width from committed settings for older Aqueous.
pub fn resolve(raw: ?RawBorder, focused: bool, urgent: bool, settings_value: Settings) Effective {
    const state_color = if (focused)
        settings_value.focused
    else if (urgent)
        settings_value.urgent
    else
        settings_value.normal;
    const raw_style = raw orelse return .{
        .color = state_color,
        .width = std.math.clamp(settings_value.width, 0, width_limit),
        .edges = if (settings_value.width > 0) Edges.all() else .{},
    };
    const width: i32 = @intCast(@min(raw_style.width, @as(u32, @intCast(width_limit))));
    return .{
        .color = parseColor(raw_style.color) orelse state_color,
        .width = width,
        .edges = raw_style.edges,
    };
}

// --- Frame geometry ---

pub const edge_top: u32 = 1;
pub const edge_bottom: u32 = 2;
pub const edge_left: u32 = 4;
pub const edge_right: u32 = 8;

pub const RectI = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

pub const FrameMetrics = struct {
    margin: i32,
    top_margin: i32,
    offset_x: i32,
    offset_y: i32,
    buffer_width: i32,
    buffer_height: i32,
    titlebar: RectI,
    content: RectI,
    ring_inner: RectI,
    ring_outer: RectI,
    border_width: i32,
    corner_radius: i32,
    outer_radius: i32,
    inner_radius: i32,
};

pub fn frameMetrics(width: i32, content_height: i32, bar_height: i32, grip: i32, corner_radius: i32, border_width: i32) FrameMetrics {
    const bw: i32 = std.math.clamp(border_width, 0, width_limit);
    const top: i32 = bw;
    const margin: i32 = @max(@max(@as(i32, 0), grip), bw);
    const w: i32 = @max(@as(i32, 0), width);
    const bar: i32 = @max(@as(i32, 0), bar_height);
    const content_h: i32 = @max(@as(i32, 0), content_height);
    const radius: i32 = @max(@as(i32, 0), corner_radius);
    const titlebar: RectI = .{ .x = margin, .y = top, .width = w, .height = bar };
    const content: RectI = .{ .x = margin, .y = top + bar, .width = w, .height = content_h };
    return .{
        .margin = margin,
        .top_margin = top,
        .offset_x = -margin,
        .offset_y = -(bar + top),
        .buffer_width = w + 2 * margin,
        .buffer_height = top + bar + content_h + margin,
        .titlebar = titlebar,
        .content = content,
        .ring_inner = .{ .x = margin, .y = top, .width = w, .height = bar + content_h },
        .ring_outer = .{ .x = margin - bw, .y = top - bw, .width = w + 2 * bw, .height = bar + content_h + 2 * bw },
        .border_width = bw,
        .corner_radius = radius,
        .outer_radius = radius + bw,
        .inner_radius = radius,
    };
}

pub fn useRounded(metrics: FrameMetrics, edges: Edges) bool {
    return metrics.corner_radius > 0 and edges.complete();
}

pub const EdgeRects = struct {
    top: RectI,
    right: RectI,
    bottom: RectI,
    left: RectI,
};

pub fn edgeRects(metrics: FrameMetrics, edges: Edges) EdgeRects {
    const area = metrics.ring_inner;
    const bw = metrics.border_width;
    var left: RectI = .{ .x = area.x - bw, .y = area.y, .width = bw, .height = area.height };
    var right: RectI = .{ .x = area.x + area.width, .y = area.y, .width = bw, .height = area.height };
    if (edges.top) {
        left.y -= bw;
        left.height += bw;
        right.y -= bw;
        right.height += bw;
    }
    if (edges.bottom) {
        left.height += bw;
        right.height += bw;
    }
    return .{
        .top = .{ .x = area.x, .y = area.y - bw, .width = area.width, .height = bw },
        .right = right,
        .bottom = .{ .x = area.x, .y = area.y + area.height, .width = area.width, .height = bw },
        .left = left,
    };
}

/// Resize edge bits for a frame-local pointer position. Only the ring around
/// the titlebar and content is meaningful input.
pub fn edgeHit(metrics: FrameMetrics, x: f64, y: f64) u32 {
    const margin: f64 = @floatFromInt(metrics.margin);
    const width: f64 = @floatFromInt(metrics.ring_inner.width);
    const top: f64 = @floatFromInt(metrics.top_margin + metrics.titlebar.height);
    const bottom: f64 = @floatFromInt(metrics.top_margin + metrics.ring_inner.height);
    var edges: u32 = 0;
    if (x < margin) edges |= edge_left;
    if (x >= margin + width) edges |= edge_right;
    if (y < top) edges |= edge_top;
    if (y >= bottom) edges |= edge_bottom;
    return edges;
}

test "ARGB parsing accepts canonical and palette forms and rejects garbage" {
    try std.testing.expectEqual(Color{ .r = 0xd0, .g = 0xbc, .b = 0xff, .a = 0xff }, parseColor("0xFFD0BCFF").?);
    try std.testing.expectEqual(Color{ .r = 0x88, .g = 0xc0, .b = 0xd0, .a = 0x40 }, parseColor("0x4088c0d0").?);
    try std.testing.expectEqual(Color{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 0xff }, parseColor("#112233").?);
    try std.testing.expect(parseColor("0xFFD0BC") == null);
    try std.testing.expect(parseColor("#xyzxyz") == null);
    try std.testing.expect(parseColor("red") == null);
}

test "settings resolve committed fields with per-field palette fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const snapshot = try m.parse(a,
        \\{"generation":"abc","fields":[
        \\{"id":"layout.border_focused","file":"layout","value":"0xFF112233"},
        \\{"id":"layout.border_normal","file":"layout","value":"bad"},
        \\{"id":"layout.border_width","file":"layout","value":4}]}
    , 4096);
    const resolved = settings(snapshot, theme.dark);
    try std.testing.expectEqual(Color{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 0xff }, resolved.focused);
    try std.testing.expectEqual(parseColor(theme.dark.outline).?, resolved.normal);
    try std.testing.expectEqual(parseColor(theme.dark.error_color).?, resolved.urgent);
    try std.testing.expectEqual(@as(i32, 4), resolved.width);

    const empty = try m.parse(a, "{\"generation\":\"abc\",\"fields\":[]}", 4096);
    const fallback = settings(empty, theme.light);
    try std.testing.expectEqual(parseColor(theme.light.primary).?, fallback.focused);
    try std.testing.expectEqual(@as(i32, 2), fallback.width);
}

test "effective border prefers published state and falls back to focused/urgent/normal" {
    const settings_value = Settings{
        .focused = .{ .r = 1, .g = 1, .b = 1, .a = 255 },
        .normal = .{ .r = 2, .g = 2, .b = 2, .a = 255 },
        .urgent = .{ .r = 3, .g = 3, .b = 3, .a = 255 },
        .width = 2,
    };
    const raw: RawBorder = .{
        .width = 3,
        .edges = .{ .top = true, .right = true, .bottom = false, .left = true },
        .color = "0x80112233",
    };
    const effective = resolve(raw, false, true, settings_value);
    try std.testing.expectEqual(Color{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 0x80 }, effective.color);
    try std.testing.expectEqual(@as(i32, 3), effective.width);
    try std.testing.expect(!effective.edges.bottom and effective.edges.left);

    const bad = resolve(.{ .width = 500, .edges = .{}, .color = "bad" }, false, true, settings_value);
    try std.testing.expectEqual(@as(i32, width_limit), bad.width);
    try std.testing.expectEqual(settings_value.urgent, bad.color);

    try std.testing.expectEqual(settings_value.focused, resolve(null, true, true, settings_value).color);
    try std.testing.expectEqual(settings_value.urgent, resolve(null, false, true, settings_value).color);
    try std.testing.expectEqual(settings_value.normal, resolve(null, false, false, settings_value).color);
    try std.testing.expect(resolve(null, false, false, settings_value).edges.complete());
    const zero = Settings{ .focused = settings_value.focused, .normal = settings_value.normal, .urgent = settings_value.urgent, .width = 0 };
    try std.testing.expect(!resolve(null, false, false, zero).edges.any());
}

test "tint blends boundedly and respects alpha; accent thickness clamps" {
    const base = Color{ .r = 0x21, .g = 0x1f, .b = 0x26, .a = 255 };
    const border = Color{ .r = 0xd0, .g = 0xbc, .b = 0xff, .a = 255 };
    const focused = titlebarFill(base, border, true, false);
    try std.testing.expectEqual(@as(u8, @intFromFloat(@round(0x21 + (0xd0 - 0x21) * tint_focused))), focused.r);
    try std.testing.expectEqual(@as(u8, 255), focused.a);
    try std.testing.expect(luminance(focused) > luminance(base));
    try std.testing.expect(luminance(focused) < luminance(border));
    const urgent = titlebarFill(base, border, false, true);
    try std.testing.expect(luminance(urgent) > luminance(titlebarFill(base, border, false, false)));
    const translucent = titlebarFill(base, .{ .r = 0xd0, .g = 0xbc, .b = 0xff, .a = 0x80 }, true, false);
    try std.testing.expect(luminance(translucent) < luminance(focused));
    try std.testing.expectEqual(@as(i32, 0), accentThickness(0));
    try std.testing.expectEqual(@as(i32, 2), accentThickness(2));
    try std.testing.expectEqual(@as(i32, accent_limit), accentThickness(10));
}

test "foreground selection keeps preferred contrast and recovers on poor fills" {
    const dark_text = parseColor(theme.dark.text).?;
    const dark_base = parseColor(theme.dark.container).?;
    try std.testing.expectEqual(dark_text, readable(dark_text, dark_base, theme.dark));
    const white_fill = Color.white;
    const chosen = readable(dark_text, white_fill, theme.dark);
    try std.testing.expect(contrastRatio(chosen, white_fill) >= contrast_target);
    try std.testing.expect(luminance(chosen) < 0.5);
    const black_fill = Color.black;
    const chosen_light = readable(dark_text, black_fill, theme.dark);
    try std.testing.expect(contrastRatio(chosen_light, black_fill) >= contrast_target);
}

test "frame metrics expand for the top ring and grip margins" {
    const none = frameMetrics(200, 100, 32, 6, 15, 0);
    try std.testing.expectEqual(@as(i32, 6), none.margin);
    try std.testing.expectEqual(@as(i32, 0), none.top_margin);
    try std.testing.expectEqual(@as(i32, -6), none.offset_x);
    try std.testing.expectEqual(@as(i32, -32), none.offset_y);
    try std.testing.expectEqual(@as(i32, 212), none.buffer_width);
    try std.testing.expectEqual(@as(i32, 138), none.buffer_height);
    try std.testing.expectEqual(RectI{ .x = 6, .y = 0, .width = 200, .height = 32 }, none.titlebar);
    try std.testing.expectEqual(RectI{ .x = 6, .y = 32, .width = 200, .height = 100 }, none.content);
    try std.testing.expectEqual(@as(i32, 15), none.inner_radius);

    const two = frameMetrics(200, 100, 32, 6, 15, 2);
    try std.testing.expectEqual(@as(i32, 6), two.margin);
    try std.testing.expectEqual(@as(i32, 2), two.top_margin);
    try std.testing.expectEqual(@as(i32, -6), two.offset_x);
    try std.testing.expectEqual(@as(i32, -34), two.offset_y);
    try std.testing.expectEqual(@as(i32, 140), two.buffer_height);
    try std.testing.expectEqual(RectI{ .x = 6, .y = 2, .width = 200, .height = 32 }, two.titlebar);
    try std.testing.expectEqual(RectI{ .x = 4, .y = 0, .width = 204, .height = 136 }, two.ring_outer);
    try std.testing.expectEqual(RectI{ .x = 6, .y = 2, .width = 200, .height = 132 }, two.ring_inner);
    try std.testing.expectEqual(@as(i32, 17), two.outer_radius);

    const wide = frameMetrics(200, 100, 32, 6, 15, 10);
    try std.testing.expectEqual(@as(i32, 10), wide.margin);
    try std.testing.expectEqual(@as(i32, 10), wide.top_margin);
    try std.testing.expectEqual(@as(i32, 220), wide.buffer_width);
    try std.testing.expectEqual(@as(i32, 152), wide.buffer_height);
    try std.testing.expectEqual(RectI{ .x = 0, .y = 0, .width = 220, .height = 152 }, wide.ring_outer);
}

test "edge hit testing and partial edge rectangles follow the ring" {
    const metrics = frameMetrics(200, 100, 32, 6, 15, 2);
    try std.testing.expectEqual(edge_top, edgeHit(metrics, 100, 1));
    try std.testing.expectEqual(edge_left, edgeHit(metrics, 1, 50));
    try std.testing.expectEqual(edge_right, edgeHit(metrics, 207, 50));
    try std.testing.expectEqual(edge_bottom, edgeHit(metrics, 100, 137));
    try std.testing.expectEqual(edge_top | edge_left, edgeHit(metrics, 1, 1));
    const edges: Edges = .{ .top = true, .right = true, .left = true, .bottom = false };
    try std.testing.expect(useRounded(metrics, Edges.all()));
    try std.testing.expect(!useRounded(metrics, edges));
    const rects = edgeRects(metrics, edges);
    try std.testing.expectEqual(RectI{ .x = 6, .y = 0, .width = 200, .height = 2 }, rects.top);
    try std.testing.expectEqual(RectI{ .x = 4, .y = 0, .width = 2, .height = 134 }, rects.left);
    try std.testing.expectEqual(RectI{ .x = 206, .y = 0, .width = 2, .height = 134 }, rects.right);
    try std.testing.expectEqual(@as(i32, 2), rects.bottom.height);
}
