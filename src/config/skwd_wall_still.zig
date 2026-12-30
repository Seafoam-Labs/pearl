//! Pure skwd still resolution: static originals, video preview/thumb fallbacks,
//! Wallpaper Engine thumbs, and the published lock/greeter manifest schema.
const std = @import("std");
const background = @import("background_policy.zig");
const protocol = @import("skwd_wall_protocol.zig");

pub const Source = enum {
    none,
    static_original,
    video_preview,
    video_thumb,
    we_thumb,
    sibling_poster,
};

pub const Choice = struct {
    source: Source = .none,
    /// Absolute source path for static/video/we resolutions. Empty when the
    /// caller should probe sibling poster candidates (`.sibling_poster`).
    path: []const u8 = "",
};

fn kindOf(output: protocol.Output) background.ItemKind {
    if (std.mem.eql(u8, output.kind, "video")) return .video;
    if (std.mem.eql(u8, output.kind, "we")) return .we;
    if (output.kind.len == 0 and background.isVideoPath(output.path)) return .video;
    return .static;
}

pub fn outputKind(output: protocol.Output) background.ItemKind {
    return kindOf(output);
}

/// Resolves one output's still source. Static outputs use the original file;
/// videos prefer the matching `wall.list` item's `preview` over `thumb`;
/// Wallpaper Engine items use the matching item's `thumb`. When the library
/// has no match, `.sibling_poster` asks the runtime to probe same-stem image
/// files next to a local video.
pub fn resolveOutput(output: protocol.Output, items: []const protocol.WallItem) Choice {
    switch (kindOf(output)) {
        .static => {
            if (background.safePath(output.path)) return .{ .source = .static_original, .path = output.path };
            return .{};
        },
        .video => {
            if (output.path.len == 0) return .{};
            for (items) |item| {
                const match = (item.video_file.len > 0 and std.mem.eql(u8, item.video_file, output.path)) or
                    (item.path.len > 0 and std.mem.eql(u8, item.path, output.path));
                if (!match) continue;
                if (background.safePath(item.preview)) return .{ .source = .video_preview, .path = item.preview };
                if (background.safePath(item.thumb)) return .{ .source = .video_thumb, .path = item.thumb };
                if (background.safePath(item.thumb_sm)) return .{ .source = .video_thumb, .path = item.thumb_sm };
                return .{};
            }
            return .{ .source = .sibling_poster, .path = output.path };
        },
        .we => {
            if (output.we_id.len == 0) return .{};
            for (items) |item| {
                if (!std.mem.eql(u8, item.we_id, output.we_id)) continue;
                if (background.safePath(item.thumb)) return .{ .source = .we_thumb, .path = item.thumb };
                if (background.safePath(item.thumb_sm)) return .{ .source = .we_thumb, .path = item.thumb_sm };
                return .{};
            }
            return .{};
        },
    }
}

/// Ordered candidates for an output: for videos, `preview` then `thumb` (and
/// `thumb_sm`), then sibling poster probing; for WE, `thumb` then `thumb_sm`.
/// The runtime stops at the first readable, decodable, bounded image.
pub fn resolveCandidates(alloc: std.mem.Allocator, output: protocol.Output, items: []const protocol.WallItem) ![]Choice {
    var out: std.ArrayList(Choice) = .empty;
    switch (kindOf(output)) {
        .static => {
            if (background.safePath(output.path)) try out.append(alloc, .{ .source = .static_original, .path = output.path });
        },
        .video => {
            if (output.path.len > 0) {
                for (items) |item| {
                    const match = (item.video_file.len > 0 and std.mem.eql(u8, item.video_file, output.path)) or
                        (item.path.len > 0 and std.mem.eql(u8, item.path, output.path));
                    if (!match) continue;
                    if (background.safePath(item.preview)) try out.append(alloc, .{ .source = .video_preview, .path = item.preview });
                    if (background.safePath(item.thumb)) try out.append(alloc, .{ .source = .video_thumb, .path = item.thumb });
                    if (background.safePath(item.thumb_sm)) try out.append(alloc, .{ .source = .video_thumb, .path = item.thumb_sm });
                }
                try out.append(alloc, .{ .source = .sibling_poster, .path = output.path });
            }
        },
        .we => {
            if (output.we_id.len > 0) {
                for (items) |item| {
                    if (!std.mem.eql(u8, item.we_id, output.we_id)) continue;
                    if (background.safePath(item.thumb)) try out.append(alloc, .{ .source = .we_thumb, .path = item.thumb });
                    if (background.safePath(item.thumb_sm)) try out.append(alloc, .{ .source = .we_thumb, .path = item.thumb_sm });
                }
            }
        },
    }
    return out.items;
}

/// Same-stem image files skwd/desktop tooling may leave next to a local video.
/// The runtime checks each in order for a regular, decodable, bounded image.
pub fn siblingPosterCandidates(alloc: std.mem.Allocator, video_path: []const u8) ![][]const u8 {
    if (!background.safePath(video_path)) return &.{};
    const dot = std.mem.lastIndexOfScalar(u8, video_path, '.') orelse return &.{};
    const slash = std.mem.lastIndexOfScalar(u8, video_path, '/') orelse return &.{};
    if (dot <= slash + 1) return &.{};
    const stem = video_path[0..dot];
    const candidates = [_][]const u8{ ".webp", ".png", ".jpg", ".jpeg" };
    var out: std.ArrayList([]const u8) = .empty;
    for (candidates) |ext| {
        const candidate = try std.fmt.allocPrint(alloc, "{s}{s}", .{ stem, ext });
        if (background.safePath(candidate) and candidate.len <= background.max_path) try out.append(alloc, candidate);
    }
    return out.items;
}

/// Picks the primary/default connected output for the single-asset greeter and
/// manifest default entry. `preferred` honors desktop_icons.output when set.
pub fn primaryIndex(outputs: []const protocol.Output, preferred: ?[]const u8) ?usize {
    if (preferred) |name| if (name.len > 0) {
        for (outputs, 0..) |output, i| {
            if (output.connected and std.mem.eql(u8, output.connector(), name)) return i;
        }
    };
    for (outputs, 0..) |output, i| if (output.connected and output.current.len > 0) return i;
    for (outputs, 0..) |output, i| if (output.connected) return i;
    return null;
}

pub const ManifestEntry = struct {
    connector: []const u8 = "",
    kind: background.ItemKind = .static,
    still: []const u8 = "",
    source: []const u8 = "",
    fingerprint: []const u8 = "",
    fill: []const u8 = "fill",
};

pub const Manifest = struct {
    version: u8 = 1,
    available: bool = true,
    default: ?ManifestEntry = null,
    outputs: []const ManifestEntry = &.{},
};

pub const max_manifest_bytes = 256 * 1024;

fn hex64(value: []const u8) bool {
    if (value.len != 64) return false;
    for (value) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

fn validEntry(entry: ManifestEntry) !void {
    if (!background.safeIdentifier(entry.connector, background.max_output)) return error.InvalidManifest;
    if (!background.safePath(entry.still) or entry.still.len > 2048) return error.InvalidManifest;
    if (entry.source.len > 2048 or !std.unicode.utf8ValidateSlice(entry.source)) return error.InvalidManifest;
    for (entry.source) |ch| if (ch < 32 or ch == 127) return error.InvalidManifest;
    if (!hex64(entry.fingerprint)) return error.InvalidManifest;
    if (entry.fill.len > 32 or !std.unicode.utf8ValidateSlice(entry.fill)) return error.InvalidManifest;
    for (entry.fill) |ch| if (ch < 32 or ch == 127) return error.InvalidManifest;
}

pub fn parseManifest(alloc: std.mem.Allocator, bytes: []const u8) !Manifest {
    if (bytes.len > max_manifest_bytes or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidManifest;
    @import("preferences.zig").boundedJson(bytes, max_manifest_bytes, 8) catch return error.InvalidManifest;
    const doc = std.json.parseFromSliceLeaky(Manifest, alloc, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = true, .duplicate_field_behavior = .@"error" }) catch return error.InvalidManifest;
    if (doc.version != 1 or doc.outputs.len > protocol.max_outputs) return error.InvalidManifest;
    for (doc.outputs, 0..) |entry, i| {
        try validEntry(entry);
        for (doc.outputs[0..i]) |previous| if (std.mem.eql(u8, previous.connector, entry.connector)) return error.InvalidManifest;
    }
    if (doc.default) |entry| {
        try validEntry(entry);
        var found = false;
        for (doc.outputs) |output| if (std.mem.eql(u8, output.connector, entry.connector)) {
            found = true;
        };
        if (!found) return error.InvalidManifest;
    } else if (doc.outputs.len > 0) return error.InvalidManifest;
    return doc;
}

/// The published still must be a flat file directly inside Pearl's stills
/// directory; callers still validate regular-file, size, PNG and bounds.
pub fn validStillPath(still: []const u8, stills_dir: []const u8) bool {
    if (!background.safePath(still) or still.len > 2048) return false;
    if (stills_dir.len == 0 or still.len <= stills_dir.len + 1) return false;
    if (!std.mem.startsWith(u8, still, stills_dir) or still[stills_dir.len] != '/') return false;
    const name = still[stills_dir.len + 1 ..];
    if (name.len == 0 or name.len > 128) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return false;
    return true;
}

pub fn entryForConnector(manifest: Manifest, connector: []const u8) ?ManifestEntry {
    for (manifest.outputs) |entry| if (std.mem.eql(u8, entry.connector, connector)) return entry;
    return null;
}

test "still resolution prefers static original, video preview then thumb, and WE thumb" {
    const t = std.testing;
    const items = [_]protocol.WallItem{
        .{ .kind = "video", .video_file = "/p/v.mp4", .preview = "/cache/v.webp", .thumb = "/cache/v.thumb.webp" },
        .{ .kind = "video", .video_file = "/p/only-thumb.mp4", .preview = "", .thumb = "/cache/t.webp" },
        .{ .kind = "we", .we_id = "42", .thumb = "/cache/we.webp" },
    };
    const still = resolveOutput(.{ .kind = "static", .path = "/p/a.png" }, &items);
    try t.expectEqual(Source.static_original, still.source);
    try t.expectEqualStrings("/p/a.png", still.path);
    const video = resolveOutput(.{ .kind = "video", .path = "/p/v.mp4" }, &items);
    try t.expectEqual(Source.video_preview, video.source);
    try t.expectEqualStrings("/cache/v.webp", video.path);
    const thumb = resolveOutput(.{ .kind = "video", .path = "/p/only-thumb.mp4" }, &items);
    try t.expectEqual(Source.video_thumb, thumb.source);
    try t.expectEqualStrings("/cache/t.webp", thumb.path);
    const we = resolveOutput(.{ .kind = "we", .we_id = "42" }, &items);
    try t.expectEqual(Source.we_thumb, we.source);
    try t.expectEqualStrings("/cache/we.webp", we.path);
    const unlisted = resolveOutput(.{ .kind = "video", .path = "/p/unlisted.mp4" }, &items);
    try t.expectEqual(Source.sibling_poster, unlisted.source);
    try t.expectEqualStrings("/p/unlisted.mp4", unlisted.path);
    const missing_we = resolveOutput(.{ .kind = "we", .we_id = "99" }, &items);
    try t.expectEqual(Source.none, missing_we.source);
    const missing_static = resolveOutput(.{ .kind = "static", .path = "" }, &items);
    try t.expectEqual(Source.none, missing_static.source);
}

test "sibling poster candidates stay in the video's directory and preserve stem" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try siblingPosterCandidates(a, "/p/clip.mp4");
    try t.expectEqual(@as(usize, 4), list.len);
    try t.expectEqualStrings("/p/clip.webp", list[0]);
    try t.expectEqualStrings("/p/clip.png", list[1]);
    try t.expectEqualStrings("/p/clip.jpg", list[2]);
    try t.expectEqualStrings("/p/clip.jpeg", list[3]);
    try t.expectEqual(@as(usize, 0), (try siblingPosterCandidates(a, "relative.mp4")).len);
}

test "primary output prefers the configured connector and connected current outputs" {
    const t = std.testing;
    const outputs = [_]protocol.Output{
        .{ .name = "DP-1", .connected = true, .current = "static:/p/a.png" },
        .{ .name = "DP-2", .connected = true, .current = "static:/p/b.png" },
        .{ .name = "HDMI-A-1", .connected = false },
    };
    try t.expectEqual(@as(?usize, 0), primaryIndex(&outputs, null));
    try t.expectEqual(@as(?usize, 1), primaryIndex(&outputs, "DP-2"));
    try t.expectEqual(@as(?usize, 0), primaryIndex(&outputs, "HDMI-A-1"));
    try t.expect(primaryIndex(&.{}, "DP-1") == null);
}

test "manifest schema validates default, bounds and still path confinement" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fingerprint = "0000000000000000000000000000000000000000000000000000000000000000";
    const text =
        \\{"version":1,"available":true,"default":{"connector":"DP-1","kind":"static","still":"/run/user/1/pearl/skwd-stills/dp1.png","source":"/p/a.png","fingerprint":"0000000000000000000000000000000000000000000000000000000000000000","fill":"fit"},"outputs":[{"connector":"DP-1","kind":"static","still":"/run/user/1/pearl/skwd-stills/dp1.png","source":"/p/a.png","fingerprint":"0000000000000000000000000000000000000000000000000000000000000000","fill":"fit"}]}
    ;
    const manifest = try parseManifest(a, text);
    try t.expectEqual(@as(usize, 1), manifest.outputs.len);
    try t.expectEqual(background.ItemKind.static, manifest.default.?.kind);
    try t.expect(entryForConnector(manifest, "DP-1") != null);
    try t.expect(entryForConnector(manifest, "DP-2") == null);
    try t.expect(validStillPath(manifest.default.?.still, "/run/user/1/pearl/skwd-stills"));
    try t.expect(!validStillPath("/run/user/1/pearl/skwd-stills/../evil.png", "/run/user/1/pearl/skwd-stills"));
    try t.expect(!validStillPath("/run/user/1/pearl/other/x.png", "/run/user/1/pearl/skwd-stills"));
    const wrong = std.mem.replaceOwned(u8, a, text, fingerprint, "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz") catch unreachable;
    try t.expectError(error.InvalidManifest, parseManifest(a, wrong));
    try t.expectError(error.InvalidManifest, parseManifest(a, "{\"version\":2,\"outputs\":[]}"));
    const missing_default = try std.mem.replaceOwned(u8, a, text, "\"default\":{\"connector\":\"DP-1\",\"kind\":\"static\",\"still\":\"/run/user/1/pearl/skwd-stills/dp1.png\",\"source\":\"/p/a.png\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"fill\":\"fit\"},", "");
    try t.expectError(error.InvalidManifest, parseManifest(a, missing_default));
}
