const std = @import("std");

pub const Palette = struct {
    surface: []const u8,
    low: []const u8,
    container: []const u8,
    high: []const u8,
    text: []const u8,
    secondary: []const u8,
    primary: []const u8,
    on_primary: []const u8,
    primary_container: []const u8,
    on_container: []const u8,
    outline: []const u8,
    error_color: []const u8,
    error_container: []const u8,
};
pub const dark: Palette = .{
    .surface = "#141218",
    .low = "#1d1b20",
    .container = "#211f26",
    .high = "#2b2930",
    .text = "#e6e0e9",
    .secondary = "#cac4d0",
    .primary = "#d0bcff",
    .on_primary = "#381e72",
    .primary_container = "#4f378b",
    .on_container = "#eaddff",
    .outline = "#79747e",
    .error_color = "#ffb4ab",
    .error_container = "#601410",
};
pub const light: Palette = .{
    .surface = "#fdf7ff",
    .low = "#f7f2fa",
    .container = "#f3edf7",
    .high = "#ece6f0",
    .text = "#1d1b20",
    .secondary = "#49454f",
    .primary = "#6750a4",
    .on_primary = "#ffffff",
    .primary_container = "#eaddff",
    .on_container = "#21005d",
    .outline = "#79747e",
    .error_color = "#8c1d18",
    .error_container = "#f9dedc",
};
pub const spacing = [_]u8{ 2, 4, 8, 12, 16, 24 };
pub const radius = 12;
pub const motion_ms = 150;

/// Expand a scoped stylesheet for both palettes. Only background colors carry
/// state-layer alpha; foreground text and entire widget subtrees stay opaque.
pub fn css(allocator: std.mem.Allocator, template: []const u8) ![:0]u8 {
    return cssPalettes(allocator, template, dark, light);
}

/// Expand a scoped stylesheet for caller-supplied palettes, e.g. ones derived
/// from a wallpaper by matugen instead of the stock Material pair.
pub fn cssPalettes(allocator: std.mem.Allocator, template: []const u8, dark_palette: Palette, light_palette: Palette) ![:0]u8 {
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);
    inline for (.{ .{ "pearl-dark", dark_palette }, .{ "pearl-light", light_palette } }) |pair| {
        const sheet = try scopedCss(allocator, template, pair[0], pair[1]);
        defer allocator.free(sheet);
        try result.appendSlice(allocator, sheet);
    }
    return allocator.dupeSentinel(u8, result.items, 0);
}

/// The CSS name of a palette role, e.g. `on_primary` is `--pearl-on-primary`.
pub fn cssVar(comptime field: []const u8) []const u8 {
    comptime {
        const name = if (std.mem.eql(u8, field, "error_color")) "error" else field;
        var out: [name.len]u8 = undefined;
        for (name, 0..) |c, i| out[i] = if (c == '_') '-' else c;
        const final = out;
        return "--pearl-" ++ &final;
    }
}

/// Sheets read `var(--pearl-<role>)`; `$role$` from older theme packages maps to the same variable.
pub fn scopedCss(allocator: std.mem.Allocator, template: []const u8, scope: []const u8, palette: Palette) ![:0]u8 {
    var sheet = try std.mem.replaceOwned(u8, allocator, template, "$scope", scope);
    defer allocator.free(sheet);
    inline for (@typeInfo(Palette).@"struct".field_names) |field| {
        const next = try std.mem.replaceOwned(u8, allocator, sheet, "$" ++ field ++ "$", "var(" ++ comptime cssVar(field) ++ ")");
        allocator.free(sheet);
        sheet = next;
    }
    const vars = try paletteVars(allocator, scope, palette);
    defer allocator.free(vars);
    return std.mem.concatWithSentinel(allocator, u8, &.{ vars, sheet }, 0);
}

/// One custom-property block per scope; nested scopes such as previews override it.
pub fn paletteVars(allocator: std.mem.Allocator, scope: []const u8, palette: Palette) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, ".{s} {{", .{scope});
    inline for (@typeInfo(Palette).@"struct".field_names) |field| try out.print(allocator, " " ++ comptime cssVar(field) ++ ": {s};", .{@field(palette, field)});
    try out.appendSlice(allocator, " }\n");
    return out.toOwnedSlice(allocator);
}
pub fn validate(p: Palette) !void {
    inline for (@typeInfo(Palette).@"struct".field_names) |field| if (!@import("../config/preferences.zig").hex(@field(p, field))) return error.InvalidPalette;
    for ([_][2][]const u8{ .{ p.text, p.surface }, .{ p.text, p.high }, .{ p.secondary, p.container }, .{ p.on_primary, p.primary }, .{ p.on_container, p.primary_container }, .{ p.error_color, p.error_container } }) |pair| {
        const x = luminance(pair[0]);
        const y = luminance(pair[1]);
        if ((@max(x, y) + 0.05) / (@min(x, y) + 0.05) < 4.5) return error.InsufficientContrast;
    }
}
pub fn matugenPalette(a: std.mem.Allocator, json: []const u8, variant: []const u8) !Palette {
    try @import("../config/preferences.zig").boundedJson(json, 131072, 8);
    const dom = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const colors = try member(dom, "colors");
    var palette: Palette = undefined;
    const roles = .{ "surface", "surface_container_low", "surface_container", "surface_container_high", "on_surface", "on_surface_variant", "primary", "on_primary", "primary_container", "on_primary_container", "outline", "error", "error_container" };
    inline for (@typeInfo(Palette).@"struct".field_names, roles) |field, role| {
        const value = try member(try member(try member(colors, role), variant), "color");
        if (value != .string) return error.InvalidPalette;
        @field(palette, field) = value.string;
    }
    try validate(palette);
    return palette;
}
fn member(v: std.json.Value, key: []const u8) !std.json.Value {
    if (v != .object) return error.InvalidPalette;
    return v.object.get(key) orelse error.InvalidPalette;
}

fn luminance(hex: []const u8) f64 {
    var rgb: [3]f64 = undefined;
    for (&rgb, 0..) |*value, i| {
        const channel = @as(f64, @floatFromInt(std.fmt.parseInt(u8, hex[1 + i * 2 ..][0..2], 16) catch unreachable)) / 255;
        value.* = if (channel <= 0.04045) channel / 12.92 else std.math.pow(f64, (channel + 0.055) / 1.055, 2.4);
    }
    return rgb[0] * 0.2126 + rgb[1] * 0.7152 + rgb[2] * 0.0722;
}
test "both palettes meet normal text and control contrast targets" {
    for ([_]Palette{ dark, light }) |p| {
        for ([_][2][]const u8{ .{ p.text, p.surface }, .{ p.text, p.high }, .{ p.secondary, p.container }, .{ p.on_primary, p.primary }, .{ p.on_container, p.primary_container }, .{ p.error_color, p.error_container } }) |pair| {
            const x = luminance(pair[0]);
            const y = luminance(pair[1]);
            try std.testing.expect((@max(x, y) + 0.05) / (@min(x, y) + 0.05) >= 4.5);
        }
        const x = luminance(p.primary);
        const y = luminance(p.surface);
        try std.testing.expect((@max(x, y) + 0.05) / (@min(x, y) + 0.05) >= 3);
    }
}

test "palette validation rejects missing roles, CSS injection and low contrast" {
    try validate(dark);
    try validate(light);
    var bad = dark;
    bad.primary = "red; color: pink";
    try std.testing.expectError(error.InvalidPalette, validate(bad));
    bad = dark;
    bad.text = bad.surface;
    try std.testing.expectError(error.InsufficientContrast, validate(bad));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidPalette, matugenPalette(arena.allocator(), "{\"colors\":{}}", "dark"));
    try std.testing.expectError(error.InvalidConfig, matugenPalette(arena.allocator(), @import("test_strings").string("[", 9), "dark"));
}

test "older theme placeholders read the same palette variables" {
    const sheet = try scopedCss(std.testing.allocator, ".pearl-root.$scope button { color: $on_primary$; background: $error_color$; }", "pearl-dark", dark);
    defer std.testing.allocator.free(sheet);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "color: var(--pearl-on-primary); background: var(--pearl-error);") != null);
    try std.testing.expect(std.mem.indexOf(u8, sheet, "--pearl-error: " ++ dark.error_color ++ ";") != null);
}
