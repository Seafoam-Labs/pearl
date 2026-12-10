const std = @import("std");

test {
    _ = @import("pearl-themes").application_profiles;
    _ = @import("pearl-themes").discovery;
    _ = @import("libpearl").render_data;
    _ = @import("pearl-themes").asset_store;
}

test "appearance bundle survives a packed archive round-trip and bounded extraction" {
    const bundle = @import("config/appearance_bundle.zig");
    const writer = @import("pearl-themes").archive_writer;
    const install = @import("pearl-themes").install;
    const prefs = @import("config/preferences.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source: prefs.Preferences = .{
        .wallpaper = .{ .mode = .cover, .path = "/p/a.png" },
        .font_size = 18,
        .bar = .{ .edge = .bottom, .size = 40 },
    };
    const members = try bundle.collect(a, source, "Round trip", "", .{ .bytes = "png-bytes", .extension = ".png" }, null);
    const archive = try writer.pack(a, members);
    const extracted = try install.readFiles(a, archive, null);
    const files = try a.alloc(bundle.File, extracted.len);
    for (extracted, 0..) |member, i| files[i] = .{ .path = member.path, .bytes = member.bytes };
    const parsed = try bundle.parse(a, files);
    try std.testing.expectEqualStrings("Round trip", parsed.manifest.name);
    try std.testing.expectEqualStrings("png-bytes", parsed.wallpaper.?.bytes);
    const merged = try bundle.applyToDraft(a, "{}", parsed, "/installed/a.png", null);
    const after = try prefs.parse(a, merged);
    try std.testing.expectEqual(@as(u8, 18), after.font_size);
    try std.testing.expectEqual(prefs.Edge.bottom, after.bar.edge);
    try std.testing.expectEqual(@as(u16, 40), after.bar.size);
    try std.testing.expectEqualStrings("/installed/a.png", after.wallpaper.path);
    // Bytes that are not a gzip/tar archive are refused outright.
    try std.testing.expectError(error.ThemeArchive, install.readFiles(a, "not an archive", null));
}

fn ruleColor(sheet: []const u8, marker: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, sheet, marker) orelse return null;
    const open = std.mem.indexOfScalarPos(u8, sheet, start, '{') orelse return null;
    const close = std.mem.indexOfScalarPos(u8, sheet, open, '}') orelse return null;
    const decl = std.mem.trim(u8, sheet[open + 1 .. close], " ");
    if (!std.mem.startsWith(u8, decl, "color:")) return null;
    const value = std.mem.trim(u8, decl["color:".len..], " ;");
    if (!std.mem.startsWith(u8, value, "var(") or !std.mem.endsWith(u8, value, ")")) return value;
    var key: [64]u8 = undefined;
    const binding = std.fmt.bufPrint(&key, "{s}:", .{value["var(".len .. value.len - 1]}) catch return null;
    const at = std.mem.indexOf(u8, sheet, binding) orelse return null;
    const end = std.mem.indexOfScalarPos(u8, sheet, at, ';') orelse return null;
    return std.mem.trim(u8, sheet[at + binding.len .. end], " ");
}

test "checked button fills keep secondary text on the on-primary contrast role" {
    const theme = @import("libpearl").theme;
    const template = @embedFile("settings_base_style");
    inline for (.{ .{ "pearl-dark", theme.dark }, .{ "pearl-light", theme.light } }) |pair| {
        const sheet = try theme.scopedCss(std.testing.allocator, template, pair[0], pair[1]);
        defer std.testing.allocator.free(sheet);
        try std.testing.expect(std.mem.indexOf(u8, sheet, "button:checked:not(:disabled) .pearl-subtitle") != null);
        const color = ruleColor(sheet, "button:checked:not(:disabled) .pearl-secondary") orelse return error.MissingCheckedSecondaryRule;
        try std.testing.expectEqualStrings(pair[1].on_primary, color);
    }
}

test "checkbutton mode tiles own their radius instead of the system theme's" {
    // GtkCheckButton's CSS node is `checkbutton`, so the `button` radius scale
    // never matches it; without a class rule the system theme's pill radius
    // turns the tile border into a circle.
    const sheet = @embedFile("settings_layout");
    const marker = "border-radius: var(--settings-radius-inset);";
    const at = std.mem.indexOf(u8, sheet, marker) orelse return error.MissingInsetRadiusRule;
    const open = std.mem.lastIndexOfScalar(u8, sheet[0..at], '{') orelse return error.MissingInsetRadiusRule;
    const start = (std.mem.lastIndexOfScalar(u8, sheet[0..open], '}') orelse 0) + 1;
    const selectors = sheet[start..open];
    try std.testing.expect(std.mem.indexOf(u8, selectors, ".settings-window .appearance-mode,") != null);
    try std.testing.expect(std.mem.indexOf(u8, selectors, ".settings-window .assistant-mode,") != null);
}

test "container-filled checked mode tiles keep text on container contrast roles" {
    const theme = @import("libpearl").theme;
    const template = @embedFile("settings_colors");
    inline for (.{ .{ "pearl-dark", theme.dark }, .{ "pearl-light", theme.light } }) |pair| {
        const sheet = try theme.scopedCss(std.testing.allocator, template, pair[0], pair[1]);
        defer std.testing.allocator.free(sheet);
        inline for (.{ "appearance-mode", "assistant-mode" }) |mode| {
            const title = ruleColor(sheet, "button." ++ mode ++ ":checked:not(:disabled)") orelse return error.MissingModeForegroundRule;
            try std.testing.expectEqualStrings(pair[1].on_container, title);
            const secondary = ruleColor(sheet, "button." ++ mode ++ ":checked:not(:disabled) .pearl-secondary") orelse return error.MissingModeSecondaryRule;
            try std.testing.expectEqualStrings(pair[1].primary, secondary);
        }
    }
}
