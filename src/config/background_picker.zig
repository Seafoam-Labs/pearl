//! Shared picker semantics for Pearl and skwd-wall-v2. Mutates preference
//! models only; persistence and RPC live in the runtime service.
const std = @import("std");
const prefs_model = @import("preferences.zig");
const policy = @import("background_policy.zig");

/// Applies a picker selection to a preference document.
/// - Pearl keeps the existing wallpaper path/fit behavior.
/// - skwd records the item kind in `background.item`; static images also keep
///   Pearl's wallpaper path/fit aligned for fallback, lock fallback and colors.
///   Video items never enter Pearl's PNG/JPEG wallpaper path.
pub fn select(prefs: *prefs_model.Preferences, path: []const u8) !void {
    if (prefs.background.provider == .skwd_wall_v2) {
        const item = policy.itemForPath(path);
        try policy.validateItem(item);
        prefs.background.item = item;
        if (item.kind == .static) {
            prefs.wallpaper.path = path;
            if (prefs.wallpaper.mode != .cover and prefs.wallpaper.mode != .contain) prefs.wallpaper.mode = .cover;
        }
        return;
    }
    prefs.wallpaper.path = path;
    if (prefs.wallpaper.mode != .cover and prefs.wallpaper.mode != .contain) prefs.wallpaper.mode = .cover;
}

/// The path the picker outlines as current. In skwd mode a video/WE item
/// shadows Pearl's fallback image.
pub fn selectedPath(prefs: prefs_model.Preferences) []const u8 {
    if (prefs.background.provider == .skwd_wall_v2) if (prefs.background.item) |item| {
        if (item.path.len > 0) return item.path;
        return "";
    };
    return prefs.wallpaper.path;
}

/// Maps a wallpaper override path to a static item for per-output skwd apply
/// initialization. Returns null unless the edge is an image fit with a path.
pub fn staticItemForWallpaper(w: prefs_model.Wallpaper) ?policy.Item {
    if ((w.mode != .cover and w.mode != .contain) or w.path.len == 0) return null;
    const item: policy.Item = .{ .kind = .static, .path = w.path };
    policy.validateItem(item) catch return null;
    return item;
}

pub const Target = struct {
    output: []const u8,
    item: policy.Item,
};

/// Computes the apply plan for the current preferences. A saved picker item is
/// authoritative globally. Without one, valid Pearl static wallpapers (global
/// and per-display overrides) initialize skwd. `targets` is filled with slice
/// strings borrowed from `prefs`.
pub fn targets(alloc: std.mem.Allocator, prefs: prefs_model.Preferences, out: *std.ArrayList(Target)) !void {
    out.clearRetainingCapacity();
    if (prefs.background.provider != .skwd_wall_v2) return;
    if (prefs.background.item) |item| {
        try policy.validateItem(item);
        try out.append(alloc, .{ .output = "*", .item = item });
        return;
    }
    if (staticItemForWallpaper(prefs.wallpaper)) |item| {
        try out.append(alloc, .{ .output = "*", .item = item });
    }
    for (prefs.outputs) |o| {
        const override = o.wallpaper orelse continue;
        const item = staticItemForWallpaper(override) orelse continue;
        // A matching global image was already sent to every output.
        if (prefs.wallpaper.mode == .cover or prefs.wallpaper.mode == .contain) {
            if (std.mem.eql(u8, prefs.wallpaper.path, override.path)) continue;
        }
        const known = for (out.items) |existing| {
            if (std.mem.eql(u8, existing.output, o.connector)) break true;
        } else false;
        if (!known) try out.append(alloc, .{ .output = o.connector, .item = item });
    }
}

test "picker selects static and video items without poisoning Pearl's fallback path" {
    const t = std.testing;
    var prefs: prefs_model.Preferences = .{ .wallpaper = .{ .mode = .contain, .path = "/p/fallback.jpg" } };
    try select(&prefs, "/p/a.png");
    try t.expectEqualStrings("/p/a.png", prefs.wallpaper.path);
    try t.expectEqual(@as(@TypeOf(prefs.wallpaper.mode), .contain), prefs.wallpaper.mode);
    try t.expect(prefs.background.item == null);

    prefs.background.provider = .skwd_wall_v2;
    try select(&prefs, "/p/clip.mp4");
    try t.expectEqual(policy.ItemKind.video, prefs.background.item.?.kind);
    try t.expectEqualStrings("/p/clip.mp4", prefs.background.item.?.path);
    try t.expectEqualStrings("/p/a.png", prefs.wallpaper.path);
    try t.expectEqualStrings("/p/clip.mp4", selectedPath(prefs));

    try select(&prefs, "/p/b.png");
    try t.expectEqual(policy.ItemKind.static, prefs.background.item.?.kind);
    try t.expectEqualStrings("/p/b.png", prefs.wallpaper.path);
    try select(&prefs, "/p/c.webm");
    try t.expectEqualStrings("/p/b.png", prefs.wallpaper.path);
    try t.expectEqual(policy.ItemKind.video, prefs.background.item.?.kind);
}

test "apply targets prefer the saved picker item and initialize from Pearl static overrides" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(Target) = .empty;

    var pearl: prefs_model.Preferences = .{ .wallpaper = .{ .mode = .cover, .path = "/p/a.png" } };
    try targets(a, pearl, &list);
    try t.expectEqual(@as(usize, 0), list.items.len);

    pearl.background.provider = .skwd_wall_v2;
    pearl.outputs = &.{
        .{ .connector = "DP-1", .wallpaper = .{ .mode = .cover, .path = "/p/one.png" } },
        .{ .connector = "DP-2", .wallpaper = .{ .mode = .cover, .path = "/p/a.png" } },
        .{ .connector = "HDMI-A-1", .wallpaper = .{ .mode = .solid, .color = "#000000" } },
    };
    try targets(a, pearl, &list);
    try t.expectEqual(@as(usize, 2), list.items.len);
    try t.expectEqualStrings("*", list.items[0].output);
    try t.expectEqualStrings("/p/a.png", list.items[0].item.path);
    try t.expectEqualStrings("DP-1", list.items[1].output);
    try t.expectEqualStrings("/p/one.png", list.items[1].item.path);

    pearl.background.item = .{ .kind = .video, .path = "/p/clip.mp4" };
    try targets(a, pearl, &list);
    try t.expectEqual(@as(usize, 1), list.items.len);
    try t.expectEqualStrings("*", list.items[0].output);
    try t.expectEqual(policy.ItemKind.video, list.items[0].item.kind);
}
