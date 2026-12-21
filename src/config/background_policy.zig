//! Background provider selection, picker item mapping and still policy.
//! No GTK, filesystem, process or clock dependencies.
const std = @import("std");

pub const Provider = enum { pearl, skwd_wall_v2 };
pub const ItemKind = enum { static, video, we };

/// The last Pearl picker item passed to skwd. `path` is required for static and
/// video items; `we_id` is required for Wallpaper Engine items.
pub const Item = struct {
    kind: ItemKind = .static,
    path: []const u8 = "",
    we_id: []const u8 = "",
};

pub const Background = struct {
    provider: Provider = .pearl,
    item: ?Item = null,

    pub fn validate(self: Background) !void {
        if (self.item) |item| try validateItem(item);
    }
};

pub const max_path = 1024;
pub const max_output = 128;
pub const max_we_id = 128;

/// Eligible local video extensions for Pearl's picker when skwd-wall-v2 is
/// selected. Keep the list conservative and case-insensitive.
pub const video_extensions = [_][]const u8{
    ".mp4", ".webm", ".mkv", ".mov",  ".avi", ".m4v",
    ".flv", ".wmv",  ".mpg", ".mpeg", ".ogv", ".3gp",
    ".ts",
};

pub fn isVideoPath(path: []const u8) bool {
    for (video_extensions) |ext| {
        if (path.len <= ext.len) continue;
        const suffix = path[path.len - ext.len ..];
        var same = true;
        for (suffix, ext) |ch, expected| {
            if (std.ascii.toLower(ch) != expected) {
                same = false;
                break;
            }
        }
        if (same) return true;
    }
    return false;
}

pub fn safePath(path: []const u8) bool {
    if (path.len == 0 or path.len > max_path or path[0] != '/') return false;
    if (!std.unicode.utf8ValidateSlice(path)) return false;
    for (path) |ch| if (ch < 32 or ch == 127) return false;
    return true;
}

/// External identifiers accept ASCII letters/digits plus the separator set used
/// throughout Pearl's package and account identifiers.
pub fn safeIdentifier(value: []const u8, max: usize) bool {
    if (value.len == 0 or value.len > max or !std.ascii.isAlphanumeric(value[0])) return false;
    for (value) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.' and ch != ':') return false;
    return true;
}

pub fn validOutput(output: []const u8) bool {
    if (std.mem.eql(u8, output, "*")) return true;
    return safeIdentifier(output, max_output);
}

pub fn validateItem(item: Item) !void {
    switch (item.kind) {
        .static, .video => {
            if (!safePath(item.path)) return error.InvalidBackgroundPath;
            if (item.we_id.len != 0) return error.IncompatibleBackgroundItem;
        },
        .we => {
            if (!safeIdentifier(item.we_id, max_we_id)) return error.InvalidBackgroundWeId;
            if (item.path.len != 0) return error.IncompatibleBackgroundItem;
        },
    }
}

pub fn validate(prefs: Background) !void {
    try prefs.validate();
}

/// Packs a picker path into the item kind skwd will receive.
pub fn itemForPath(path: []const u8) Item {
    return if (isVideoPath(path))
        .{ .kind = .video, .path = path, .we_id = "" }
    else
        .{ .kind = .static, .path = path, .we_id = "" };
}

/// Serializes `wall.apply` params for one item. Only fields relevant to the
/// item kind are emitted.
pub fn applyParams(alloc: std.mem.Allocator, item: Item, output: []const u8) ![]const u8 {
    try validateItem(item);
    if (!validOutput(output)) return error.InvalidBackgroundOutput;
    return switch (item.kind) {
        .static => std.json.Stringify.valueAlloc(alloc, struct {
            type: []const u8,
            path: []const u8,
            output: []const u8,
        }{ .type = "static", .path = item.path, .output = output }, .{}),
        .video => std.json.Stringify.valueAlloc(alloc, struct {
            type: []const u8,
            path: []const u8,
            output: []const u8,
        }{ .type = "video", .path = item.path, .output = output }, .{}),
        .we => std.json.Stringify.valueAlloc(alloc, struct {
            type: []const u8,
            we_id: []const u8,
            output: []const u8,
        }{ .type = "we", .we_id = item.we_id, .output = output }, .{}),
    };
}

/// Runtime painting mode. `fallback` means skwd is selected but unusable, so
/// Pearl keeps painting its configured wallpaper.
pub const Renderer = enum { pearl, skwd, fallback };

/// Status shown in Settings and diagnostics.
pub const Availability = enum { pearl, checking, connected, unavailable, unsupported };

pub const OutputSummary = struct {
    connector: []const u8 = "",
    kind: []const u8 = "",
    path: []const u8 = "",
    we_id: []const u8 = "",
    fill: []const u8 = "",
    connected: bool = false,
    still_kind: []const u8 = "",
};

pub const Status = struct {
    provider: Provider = .pearl,
    effective: Renderer = .pearl,
    availability: Availability = .pearl,
    version: []const u8 = "",
    @"error": []const u8 = "",
    item: ?Item = null,
    applied_item: ?Item = null,
    applying: bool = false,
    outputs: []const OutputSummary = &.{},
    updated_ms: i64 = 0,
};

/// Which background surface an output needs.
pub const SurfacePlan = enum { wallpaper, desktop, none };

pub fn surfacePlan(provider: Provider, effective: Renderer, desktop_icons_enabled: bool) SurfacePlan {
    if (provider != .skwd_wall_v2 or effective != .skwd) return .wallpaper;
    return if (desktop_icons_enabled) .desktop else .none;
}

pub const Fit = enum { cover, contain };

/// Maps skwd's display fill mode onto the greeter's single-image fit.
pub fn greeterFit(fill: []const u8) Fit {
    if (std.mem.eql(u8, fill, "fit") or std.mem.eql(u8, fill, "center")) return .contain;
    return .cover;
}

test "background defaults, validation and item roundtrip" {
    const t = std.testing;
    try t.expectEqual(Provider.pearl, (Background{}).provider);
    try t.expect((Background{}).item == null);
    try t.expectEqual(Renderer.pearl, Renderer.pearl);
    try t.expectEqual(SurfacePlan.wallpaper, surfacePlan(.pearl, .pearl, true));
    try t.expectEqual(SurfacePlan.wallpaper, surfacePlan(.skwd_wall_v2, .fallback, true));
    try t.expectEqual(SurfacePlan.desktop, surfacePlan(.skwd_wall_v2, .skwd, true));
    try t.expectEqual(SurfacePlan.none, surfacePlan(.skwd_wall_v2, .skwd, false));

    try validate(.{ .provider = .skwd_wall_v2, .item = .{ .kind = .static, .path = "/p/a.png" } });
    try validate(.{ .provider = .skwd_wall_v2, .item = .{ .kind = .video, .path = "/p/a.webm" } });
    try validate(.{ .provider = .skwd_wall_v2, .item = .{ .kind = .we, .we_id = "4242" } });

    try t.expectError(error.InvalidBackgroundPath, validate(.{ .item = .{ .kind = .static, .path = "relative.png" } }));
    try t.expectError(error.InvalidBackgroundPath, validate(.{ .item = .{ .kind = .video, .path = "/p/a\n.webm" } }));
    try t.expectError(error.InvalidBackgroundWeId, validate(.{ .item = .{ .kind = .we, .we_id = "" } }));
    try t.expectError(error.InvalidBackgroundWeId, validate(.{ .item = .{ .kind = .we, .we_id = "../bad" } }));
    try t.expectError(error.IncompatibleBackgroundItem, validate(.{ .item = .{ .kind = .static, .path = "/p/a.png", .we_id = "42" } }));
    try t.expectError(error.IncompatibleBackgroundItem, validate(.{ .item = .{ .kind = .we, .we_id = "42", .path = "/p/a.png" } }));
}

test "video eligibility is case-insensitive and bounded" {
    const t = std.testing;
    for ([_][]const u8{ "a.mp4", "a.MP4", "clip.webm", "movie.mkv", "x.mov", "x.avi" }) |path| try t.expect(isVideoPath(path));
    for ([_][]const u8{ "a.png", "a.jpg", "a.webp", "mp4", ".mp4", "a.txt" }) |path| try t.expect(!isVideoPath(path));
    try t.expect(safePath("/p/a.mp4"));
    try t.expect(!safePath("/p/a\x00.mp4"));
    try t.expect(!safePath("a.mp4"));
}

test "item to wall.apply params emits only relevant fields" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("{\"type\":\"static\",\"path\":\"/p/a.png\",\"output\":\"*\"}", try applyParams(a, .{ .kind = .static, .path = "/p/a.png" }, "*"));
    try t.expectEqualStrings("{\"type\":\"video\",\"path\":\"/p/a.mp4\",\"output\":\"DP-1\"}", try applyParams(a, .{ .kind = .video, .path = "/p/a.mp4" }, "DP-1"));
    try t.expectEqualStrings("{\"type\":\"we\",\"we_id\":\"4242\",\"output\":\"*\"}", try applyParams(a, .{ .kind = .we, .we_id = "4242" }, "*"));
    try t.expectError(error.InvalidBackgroundOutput, applyParams(a, .{ .kind = .static, .path = "/p/a.png" }, "bad/output"));
    try t.expectEqual(Item{ .kind = .video, .path = "/p/a.mp4" }, itemForPath("/p/a.mp4"));
    try t.expectEqual(Item{ .kind = .static, .path = "/p/a.png" }, itemForPath("/p/a.png"));
}

test "skwd fill maps to greeter fit" {
    const t = std.testing;
    try t.expectEqual(Fit.contain, greeterFit("fit"));
    try t.expectEqual(Fit.contain, greeterFit("center"));
    try t.expectEqual(Fit.cover, greeterFit("fill"));
    try t.expectEqual(Fit.cover, greeterFit(""));
}
