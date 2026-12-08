//! Shareable appearance + layout bundles. Pure document transforms: the
//! service layer owns archive packing, wallpaper decoding and file installs.
//! A bundle carries the global appearance and the bar/dock layout only —
//! per-display overrides, pinned apps, clocks, launcher artwork and plugin
//! references stay with their owner, exactly like the shipped layout presets.
const std = @import("std");
const prefs = @import("preferences.zig");
const presets = @import("bar_dock_presets.zig");
const crop_policy = @import("crop_policy.zig");
const policy = @import("../desktop/policy.zig");
const compiler = @import("../theme/palette_resolver.zig");
const palette_model = @import("../theme/palette_model.zig");

pub const manifest_member = "appearance.json";
pub const palette_member = "palette-source.json";
pub const max_wallpaper_bytes = 12 * 1024 * 1024;
pub const extensions = [_][]const u8{ ".png", ".jpg", ".jpeg", ".webp", ".avif" };

pub const File = struct { path: []const u8, bytes: []const u8 };

/// The bundled image's framing as fractions; the path is re-keyed on import.
pub const Crop = struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 1,
    height: f32 = 1,
};

pub const Wallpaper = struct {
    mode: @FieldType(prefs.Wallpaper, "mode") = .gradient,
    color: []const u8 = "#141218",
    crop: ?Crop = null,
};

pub const Manifest = struct {
    schema_version: u32 = 1,
    name: []const u8,
    author: []const u8 = "",
    theme: prefs.Theme = .{},
    wallpaper: Wallpaper = .{},
    font: []const u8 = "",
    font_size: u8 = 14,
    density: @FieldType(prefs.Preferences, "density") = .normal,
    reduced_motion: bool = false,
    /// Keys are `prefs.Bar` / `prefs.Dock` field names, validated by the preset
    /// merge on import. User-owned fields are never exported.
    bar: ?std.json.Value = null,
    dock: ?std.json.Value = null,
    widgets: ?presets.Widgets = null,
    wallpaper_member: ?[]const u8 = null,
    palette_member: ?[]const u8 = null,
};

pub const Bundle = struct {
    manifest: Manifest,
    wallpaper: ?File = null,
    palette: ?[]const u8 = null,
};

pub const Image = struct { bytes: []const u8, extension: []const u8 };

fn builtin(id: []const u8) bool {
    return std.meta.stringToEnum(policy.Item, id) != null;
}

fn validText(text: []const u8, max: usize) bool {
    if (text.len == 0 or text.len > max or !std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |ch| if (ch < 32 or ch == 127) return false;
    return true;
}

fn extensionOf(name: []const u8) ?[]const u8 {
    for (extensions) |ext| if (std.mem.endsWith(u8, name, ext)) return ext;
    return null;
}

fn builtinWidgets(alloc: std.mem.Allocator, groups: policy.Groups) !presets.Widgets {
    const fields = [_][]const u8{ groups.left, groups.center, groups.right };
    var lists: [3]std.ArrayList([]const u8) = .{ .empty, .empty, .empty };
    for (fields, 0..) |text, index| {
        var references = std.mem.splitScalar(u8, text, ',');
        while (references.next()) |reference| {
            if (reference.len > 0 and builtin(reference)) try lists[index].append(alloc, reference);
        }
    }
    return .{
        .left = try lists[0].toOwnedSlice(alloc),
        .center = try lists[1].toOwnedSlice(alloc),
        .right = try lists[2].toOwnedSlice(alloc),
    };
}

/// Strip the user-owned keys from a exported bar/dock object.
fn layoutObject(alloc: std.mem.Allocator, value: anytype) !std.json.Value {
    const text = try std.json.Stringify.valueAlloc(alloc, value, .{});
    var parsed = try std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{ .allocate = .alloc_always });
    for ([_][]const u8{ "groups", "clocks", "launcher_icon" }) |key| {
        _ = parsed.object.swapRemove(key);
    }
    return parsed;
}

/// Build the bundle members from a committed document. `image` is required for
/// cover/contain wallpapers; `palette_source` carries a resolvable palette
/// document, without which a package theme falls back to static colors.
pub fn collect(alloc: std.mem.Allocator, document: prefs.Preferences, name: []const u8, author: []const u8, image: ?Image, palette_source: ?[]const u8) ![]File {
    if (!validText(name, 80)) return error.InvalidBundleName;
    if (author.len > 0 and !validText(author, 80)) return error.InvalidBundleName;
    var manifest: Manifest = .{
        .name = name,
        .author = author,
        .theme = document.theme,
        .font = document.font,
        .font_size = document.font_size,
        .density = document.density,
        .reduced_motion = document.reduced_motion,
        .bar = try layoutObject(alloc, document.bar),
        .dock = try layoutObject(alloc, document.dock),
        .widgets = try builtinWidgets(alloc, document.bar.groups),
    };
    manifest.theme.catalog_revision = "";
    manifest.theme.snapshot_digest = "";
    if (manifest.theme.mode == .package) {
        if (palette_source == null) {
            // The friend cannot resolve this package; keep the color intent.
            manifest.theme.mode = .static;
            manifest.theme.package_id = "";
            manifest.theme.palette_id = "";
            manifest.theme.style_id = "";
        } else {
            manifest.theme.package_id = "";
            manifest.theme.palette_id = "";
            manifest.theme.style_id = "";
        }
    }
    manifest.wallpaper = .{ .mode = document.wallpaper.mode, .color = document.wallpaper.color };
    var files: std.ArrayList(File) = .empty;
    if (document.wallpaper.mode == .cover or document.wallpaper.mode == .contain) {
        const wallpaper = image orelse return error.WallpaperImageRequired;
        const ext = extensionOf(wallpaper.extension) orelse return error.UnsupportedWallpaperFormat;
        if (wallpaper.bytes.len == 0 or wallpaper.bytes.len > max_wallpaper_bytes) return error.WallpaperTooLarge;
        const member = try std.fmt.allocPrint(alloc, "wallpaper{s}", .{ext});
        manifest.wallpaper_member = member;
        if (crop_policy.find(document.wallpaper.crops, document.wallpaper.path)) |crop| {
            manifest.wallpaper.crop = .{ .x = crop.x, .y = crop.y, .width = crop.width, .height = crop.height };
        }
        try files.append(alloc, .{ .path = member, .bytes = wallpaper.bytes });
    }
    if (palette_source) |source| {
        var diagnostic: palette_model.Diagnostic = .{};
        _ = compiler.compile(alloc, source, &diagnostic) catch return error.InvalidPaletteSource;
        manifest.palette_member = palette_member;
        try files.append(alloc, .{ .path = palette_member, .bytes = source });
    }
    const manifest_bytes = try std.json.Stringify.valueAlloc(alloc, manifest, .{ .whitespace = .indent_2 });
    if (manifest_bytes.len > prefs.max_bytes) return error.BundleTooLarge;
    try files.append(alloc, .{ .path = manifest_member, .bytes = manifest_bytes });
    return files.items;
}

fn objectOf(value: ?std.json.Value) !?std.json.ObjectMap {
    const found = value orelse return null;
    if (found != .object) return error.InvalidBundle;
    return found.object;
}

/// Validate bundle members without touching the filesystem. The wallpaper
/// bytes still need a decode check by the caller before they are installed.
pub fn parse(alloc: std.mem.Allocator, files: []const File) !Bundle {
    if (files.len == 0 or files.len > 3) return error.InvalidBundle;
    var manifest_file: ?File = null;
    var wallpaper: ?File = null;
    var palette: ?[]const u8 = null;
    for (files) |file| {
        if (std.mem.eql(u8, file.path, manifest_member)) {
            if (manifest_file != null) return error.InvalidBundle;
            manifest_file = file;
        } else if (std.mem.eql(u8, file.path, palette_member)) {
            if (palette != null) return error.InvalidBundle;
            palette = file.bytes;
        } else if (std.mem.startsWith(u8, file.path, "wallpaper") and extensionOf(file.path) != null) {
            if (wallpaper != null) return error.InvalidBundle;
            wallpaper = file;
        } else return error.InvalidBundle;
    }
    const manifest_bytes = (manifest_file orelse return error.InvalidBundle).bytes;
    if (manifest_bytes.len > prefs.max_bytes) return error.BundleTooLarge;
    const manifest = std.json.parseFromSliceLeaky(Manifest, alloc, manifest_bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" }) catch return error.InvalidBundle;
    if (manifest.schema_version != 1) return error.UnsupportedBundleVersion;
    if (!validText(manifest.name, 80)) return error.InvalidBundleName;
    if (manifest.author.len > 0 and !validText(manifest.author, 80)) return error.InvalidBundleName;
    const image_mode = manifest.wallpaper.mode == .cover or manifest.wallpaper.mode == .contain;
    if (image_mode != (manifest.wallpaper_member != null) or image_mode != (wallpaper != null)) return error.InvalidBundle;
    if (wallpaper) |file| {
        if (!std.mem.eql(u8, file.path, manifest.wallpaper_member.?)) return error.InvalidBundle;
        if (file.bytes.len == 0 or file.bytes.len > max_wallpaper_bytes) return error.WallpaperTooLarge;
    }
    if ((manifest.palette_member == null) != (palette == null)) return error.InvalidBundle;
    if (palette) |source| {
        if (!std.mem.eql(u8, manifest.palette_member.?, palette_member)) return error.InvalidBundle;
        var diagnostic: palette_model.Diagnostic = .{};
        _ = compiler.compile(alloc, source, &diagnostic) catch return error.InvalidPaletteSource;
    }
    if (manifest.theme.mode == .package and palette == null) return error.InvalidBundle;
    if (manifest.wallpaper.crop) |crop| {
        crop_policy.validate(&.{.{ .path = "/bundle", .x = crop.x, .y = crop.y, .width = crop.width, .height = crop.height }}) catch return error.InvalidBundle;
    }
    _ = try objectOf(manifest.bar);
    _ = try objectOf(manifest.dock);
    if (manifest.widgets) |widgets| {
        for ([_][]const []const u8{ widgets.left, widgets.center, widgets.right }) |list| {
            for (list) |reference| {
                if (reference.len == 0 or !builtin(reference)) return error.InvalidBundle;
            }
        }
    }
    return .{ .manifest = manifest, .wallpaper = wallpaper, .palette = palette };
}

/// Merge a bundle into a draft document. `wallpaper_path` is where the caller
/// installed the embedded image; `palette_id` the local palette it registered.
/// Everything the bundle does not name — display overrides, pinned apps,
/// clocks, launcher artwork, plugin references — is left alone.
pub fn applyToDraft(alloc: std.mem.Allocator, text: []const u8, bundle: Bundle, wallpaper_path: ?[]const u8, palette_id: ?[]const u8) ![]const u8 {
    var document = try prefs.parse(alloc, text);
    const manifest = bundle.manifest;
    document.theme = manifest.theme;
    document.theme.catalog_revision = "";
    document.theme.snapshot_digest = "";
    if (palette_id) |id| {
        document.theme.mode = .package;
        document.theme.palette_id = id;
        document.theme.package_id = "";
        document.theme.style_id = "";
    } else if (document.theme.mode == .package) {
        document.theme.mode = .static;
    }
    const image_mode = manifest.wallpaper.mode == .cover or manifest.wallpaper.mode == .contain;
    if (image_mode and wallpaper_path == null) return error.WallpaperImageRequired;
    document.wallpaper = .{
        .mode = manifest.wallpaper.mode,
        .path = if (image_mode) wallpaper_path.? else "",
        .color = manifest.wallpaper.color,
        .crops = &.{},
    };
    if (manifest.wallpaper.crop) |crop| {
        if (image_mode) {
            document.wallpaper.crops = try alloc.dupe(prefs.Crop, &.{.{
                .path = wallpaper_path.?,
                .x = crop.x,
                .y = crop.y,
                .width = crop.width,
                .height = crop.height,
            }});
        }
    }
    document.font = manifest.font;
    document.font_size = manifest.font_size;
    document.density = manifest.density;
    document.reduced_motion = manifest.reduced_motion;
    const layout: presets.Preset = .{
        .id = "appearance-bundle",
        .name = manifest.name,
        .bar = try objectOf(manifest.bar),
        .dock = try objectOf(manifest.dock),
        .widgets = manifest.widgets,
    };
    try presets.merge(alloc, &document, layout);
    // The layout came from a friend, not the shipped catalog.
    document.bar_dock_preset = "";
    try document.validate();
    const result = try std.json.Stringify.valueAlloc(alloc, document, .{ .whitespace = .indent_2 });
    if (result.len > prefs.max_bytes) return error.DocumentTooLarge;
    return result;
}

test "bundle roundtrip shares appearance and layout but keeps the friend's own content" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source: prefs.Preferences = .{
        .theme = .{ .mode = .dynamic, .variant = .light, .seed = "#a4dfb0", .source = .wallpaper, .scheme = .vibrant },
        .wallpaper = .{ .mode = .cover, .path = "/home/caro/Pictures/reef.jpg", .crops = &.{.{ .path = "/home/caro/Pictures/reef.jpg", .x = 0.25, .y = 0.125, .width = 0.5, .height = 0.75 }} },
        .font = "Inter",
        .font_size = 19,
        .density = .compact,
        .reduced_motion = true,
        .bar = .{ .edge = .bottom, .size = 40, .islands = false, .clocks = &.{.{ .id = "berlin", .timezone = "Europe/Berlin" }}, .launcher_icon = .{ .kind = .theme, .value = "start-here" }, .groups = .{ .left = "launcher,workspaces,plugin:demo/main", .center = "clock:berlin", .right = "tray,audio,clock" } },
        .dock = .{ .enabled = false, .icon_size = 32 },
        .weather = .{ .location = "Berlin" },
        .pinned_apps = &.{"org.example.App.desktop"},
        .outputs = &.{.{ .connector = "DP-1", .wallpaper = .{ .mode = .cover, .path = "/home/caro/Pictures/other.png" } }},
    };
    const files = try collect(a, source, "Reef look", "Caro", .{ .bytes = "fake-jpeg-bytes", .extension = ".jpg" }, null);
    const bundle = try parse(a, files);
    try t.expectEqualStrings("Reef look", bundle.manifest.name);
    try t.expectEqualStrings("wallpaper.jpg", bundle.wallpaper.?.path);
    // User-owned bar content never ships.
    try t.expect(!bundle.manifest.bar.?.object.contains("clocks"));
    try t.expect(!bundle.manifest.bar.?.object.contains("launcher_icon"));
    try t.expect(!bundle.manifest.bar.?.object.contains("groups"));
    try t.expectEqual(@as(usize, 2), bundle.manifest.widgets.?.left.len);
    try t.expectEqualStrings("launcher", bundle.manifest.widgets.?.left[0]);
    try t.expectEqualStrings("workspaces", bundle.manifest.widgets.?.left[1]);
    try t.expectEqual(@as(usize, 0), bundle.manifest.widgets.?.center.len);

    const friend: prefs.Preferences = .{
        .font_size = 12,
        .weather = .{ .location = "Portland" },
        .pinned_apps = &.{"org.friend.Editor.desktop"},
        .bar = .{ .clocks = &.{.{ .id = "home", .timezone = "America/Los_Angeles" }}, .groups = .{ .left = "launcher,plugin:friend/main", .center = "", .right = "clock" } },
        .outputs = &.{.{ .connector = "HDMI-1", .bar = .{ .size = 64 } }},
    };
    const friend_text = try std.json.Stringify.valueAlloc(a, friend, .{});
    const installed = "/home/friend/.local/share/pearl/wallpapers/abc.jpg";
    const after = try prefs.parse(a, try applyToDraft(a, friend_text, bundle, installed, null));
    // The shared look lands.
    try t.expectEqual(@as(u8, 19), after.font_size);
    try t.expectEqualStrings("Inter", after.font);
    try t.expectEqual(@FieldType(prefs.Theme, "mode").dynamic, after.theme.mode);
    try t.expectEqualStrings("#a4dfb0", after.theme.seed);
    try t.expectEqual(@FieldType(prefs.Wallpaper, "mode").cover, after.wallpaper.mode);
    try t.expectEqualStrings(installed, after.wallpaper.path);
    try t.expectEqual(@as(usize, 1), after.wallpaper.crops.len);
    try t.expectEqualStrings(installed, after.wallpaper.crops[0].path);
    try t.expectEqual(@as(f32, 0.25), after.wallpaper.crops[0].x);
    try t.expect(!after.wallpaper.slideshow.enabled);
    try t.expectEqual(prefs.Edge.bottom, after.bar.edge);
    try t.expectEqual(@as(u16, 40), after.bar.size);
    try t.expect(!after.bar.islands);
    try t.expect(!after.dock.enabled);
    try t.expectEqualStrings("", after.bar_dock_preset);
    // The friend's own content survives.
    try t.expectEqualStrings("Portland", after.weather.location);
    try t.expectEqualStrings("org.friend.Editor.desktop", after.pinned_apps[0]);
    try t.expectEqualStrings("home", after.bar.clocks[0].id);
    try t.expectEqualStrings("launcher,workspaces,plugin:friend/main", after.bar.groups.left);
    // The source's clock:berlin reference is user-owned and never ships.
    try t.expectEqualStrings("", after.bar.groups.center);
    try t.expectEqual(@as(u16, 64), after.forOutput("HDMI-1").size);
    try t.expectEqualStrings("/home/friend/.local/share/pearl/wallpapers/abc.jpg", after.wallpaperForOutput("HDMI-1").path);
}

test "gradient wallpapers ship no image and package themes need a palette" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source: prefs.Preferences = .{ .wallpaper = .{ .mode = .gradient } };
    const files = try collect(a, source, "Plain", "", null, null);
    try t.expectEqual(@as(usize, 1), files.len);
    const bundle = try parse(a, files);
    try t.expect(bundle.wallpaper == null);
    const after = try prefs.parse(a, try applyToDraft(a, "{\"wallpaper\":{\"mode\":\"cover\",\"path\":\"/old.png\"}}", bundle, null, null));
    try t.expectEqual(@FieldType(prefs.Wallpaper, "mode").gradient, after.wallpaper.mode);
    try t.expectEqualStrings("", after.wallpaper.path);
    // A cover wallpaper without bytes is refused at export.
    try t.expectError(error.WallpaperImageRequired, collect(a, .{ .wallpaper = .{ .mode = .cover, .path = "/p/a.png" } }, "X", "", null, null));
    // An unresolvable package theme falls back to static, keeping the variant.
    const package: prefs.Preferences = .{ .theme = .{ .mode = .package, .package_id = "github.some.theme", .variant = .light } };
    const downgraded = try parse(a, try collect(a, package, "X", "", null, null));
    try t.expectEqual(@FieldType(prefs.Theme, "mode").static, downgraded.manifest.theme.mode);
    try t.expectEqual(@FieldType(prefs.Theme, "variant").light, downgraded.manifest.theme.variant);
}

test "parse rejects malformed, oversized and foreign bundle members" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try collect(a, .{ .wallpaper = .{ .mode = .cover, .path = "/p/a.png" } }, "Look", "", .{ .bytes = "image-bytes", .extension = ".png" }, null);
    try t.expectError(error.InvalidBundle, parse(a, &.{}));
    try t.expectError(error.InvalidBundle, parse(a, good[1..]));
    try t.expectError(error.InvalidBundle, parse(a, &.{ good[0], good[0] }));
    try t.expectError(error.InvalidBundle, parse(a, &.{ good[0], good[1], .{ .path = "extra.txt", .bytes = "x" } }));
    // Unknown manifest fields and future schemas are refused, not ignored.
    const foreign = try std.fmt.allocPrint(a, "{{\"schema_version\":2,\"name\":\"X\"}}", .{});
    try t.expectError(error.UnsupportedBundleVersion, parse(a, &.{.{ .path = manifest_member, .bytes = foreign }}));
    const unknown = try std.fmt.allocPrint(a, "{{\"schema_version\":1,\"name\":\"X\",\"future\":true}}", .{});
    try t.expectError(error.InvalidBundle, parse(a, &.{.{ .path = manifest_member, .bytes = unknown }}));
    // A cover manifest without its image member is inconsistent.
    const stripped = try std.fmt.allocPrint(a, "{{\"schema_version\":1,\"name\":\"X\",\"wallpaper\":{{\"mode\":\"cover\"}}}}", .{});
    try t.expectError(error.InvalidBundle, parse(a, &.{.{ .path = manifest_member, .bytes = stripped }}));
    // Widget lists may only name builtin items.
    const plugin = try std.fmt.allocPrint(a, "{{\"schema_version\":1,\"name\":\"X\",\"widgets\":{{\"left\":[\"plugin:demo/main\"],\"center\":[],\"right\":[]}}}}", .{});
    try t.expectError(error.InvalidBundle, parse(a, &.{.{ .path = manifest_member, .bytes = plugin }}));
    // Bad crop rectangles never reach the document.
    const crop = try std.fmt.allocPrint(a, "{{\"schema_version\":1,\"name\":\"X\",\"wallpaper\":{{\"mode\":\"gradient\",\"crop\":{{\"x\":0.75,\"width\":0.5}}}}}}", .{});
    try t.expectError(error.InvalidBundle, parse(a, &.{.{ .path = manifest_member, .bytes = crop }}));
    try t.expectError(error.InvalidBundleName, collect(a, .{}, "", "", null, null));
    try t.expectError(error.InvalidBundleName, collect(a, .{}, "bad\nname", "", null, null));
    try t.expectError(error.UnsupportedWallpaperFormat, collect(a, .{ .wallpaper = .{ .mode = .cover, .path = "/p/a.svg" } }, "X", "", .{ .bytes = "x", .extension = ".svg" }, null));
}
