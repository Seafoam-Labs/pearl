const std = @import("std");
const glib = @import("glib2");
const gtk = @import("gtk4");

/// Reapply the existing search paths to force a reload on the next lookup.
/// GTK's lazy mtime checks cover root-level writes; this also invalidates
/// already-loaded nested directories without changing search/resource entries.
pub fn reload(theme: *gtk.IconTheme) bool {
    const paths = theme.getSearchPath() orelse return false;
    defer glib.strfreev(@ptrCast(paths));
    theme.setSearchPath(@ptrCast(paths));
    return true;
}

fn writeTestFile(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    return dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn expectVector(expected: anytype, actual: anytype) !void {
    const expected_paths: [*:null]const ?[*:0]const u8 = @ptrCast(expected);
    const actual_paths: [*:null]const ?[*:0]const u8 = @ptrCast(actual);
    var index: usize = 0;
    while (true) : (index += 1) {
        const expected_path = expected_paths[index];
        const actual_path = actual_paths[index];
        if (expected_path == null or actual_path == null) {
            try std.testing.expect(expected_path == null and actual_path == null);
            return;
        }
        try std.testing.expectEqualStrings(std.mem.span(expected_path.?), std.mem.span(actual_path.?));
    }
}

fn expectReload(theme: *gtk.IconTheme, search_paths: anytype, resource_paths: anytype) !void {
    try std.testing.expect(reload(theme));
    try std.testing.expect(theme.hasIcon("pearl-reload-alpha") != 0);
    try std.testing.expect(theme.hasIcon("pearl-reload-beta") != 0);
    const actual_search = theme.getSearchPath().?;
    defer glib.strfreev(@ptrCast(actual_search));
    const actual_resource = theme.getResourcePath().?;
    defer glib.strfreev(@ptrCast(actual_resource));
    try expectVector(search_paths, actual_search);
    try expectVector(resource_paths, actual_resource);
}

test "same-list reload preserves paths and finds nested icons" {
    const testing = std.testing;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(testing.io, "icons/hicolor/16x16/apps");
    const index_theme =
        \\[Icon Theme]
        \\Name=hicolor
        \\Directories=16x16/apps
        \\
        \\[16x16/apps]
        \\Size=16
        \\Context=Applications
        \\Type=Fixed
        \\
    ;
    try writeTestFile(temporary.dir, "icons/hicolor/index.theme", index_theme);
    try writeTestFile(temporary.dir, "icons/hicolor/16x16/apps/pearl-reload-alpha.png", "");
    const root = try temporary.dir.realPathFileAlloc(testing.io, "icons", testing.allocator);
    defer testing.allocator.free(root);
    const custom = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/custom", .{root}, 0);
    defer testing.allocator.free(custom);

    const theme = gtk.IconTheme.new();
    defer theme.unref();
    theme.setThemeName("hicolor");
    const search_paths = [_:null]?[*:0]const u8{ root.ptr, custom.ptr, root.ptr };
    theme.setSearchPath(@ptrCast(&search_paths));
    const resource_paths = [_:null]?[*:0]const u8{ "/org/pearl/reload-icons", "/org/pearl/reload-icons" };
    theme.setResourcePath(@ptrCast(&resource_paths));
    try testing.expect(theme.hasIcon("pearl-reload-alpha") != 0);

    const initial_search = theme.getSearchPath().?;
    defer glib.strfreev(@ptrCast(initial_search));
    const initial_resource = theme.getResourcePath().?;
    defer glib.strfreev(@ptrCast(initial_resource));
    try expectVector(&search_paths, initial_search);
    try expectVector(&resource_paths, initial_resource);

    try writeTestFile(temporary.dir, "icons/hicolor/16x16/apps/pearl-reload-beta.png", "");
    try testing.expect(theme.hasIcon("pearl-reload-beta") == 0);
    for (0..8) |_| try expectReload(theme, initial_search, initial_resource);
}
