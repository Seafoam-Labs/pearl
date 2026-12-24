//! Pure desktop selection, ranking and bar configuration. Runtime IDs stay opaque.
const std = @import("std");
const Window = @import("../aqueous/entities.zig").Window;
pub const Layout = enum { tile, monocle, grid, rows, dwindle, @"reverse-dwindle", scrolling, float, @"game-mode", composable };
pub const Item = enum { window_switcher, running_apps, dock, clipboard, emoji, launcher, workspaces, title, clock, keyboard, osk, overview, pinboard, control, audio, battery, network, bluetooth, kdeconnect, resources, notifications, media, tray, wallpaper, scheduler, weather, theme, sticky_notes };
pub const Groups = struct {
    left: []const u8 = "launcher,workspaces,title",
    center: []const u8 = "clock",
    right: []const u8 = "media,tray,audio,network,battery,notifications,clipboard,keyboard,control",
    pub fn validate(self: Groups) !void {
        var plugins: [16][]const u8 = undefined;
        var plugin_count: usize = 0;
        var clocks: [8][]const u8 = undefined;
        var clock_count: usize = 0;
        var seen = std.EnumSet(Item).empty;
        for ([_][]const u8{ self.left, self.center, self.right }) |group| {
            if (group.len > 512) return error.InvalidGroups;
            if (group.len == 0) continue;
            var parts = std.mem.splitScalar(u8, group, ',');
            while (parts.next()) |part| {
                if (std.mem.startsWith(u8, part, "plugin:")) {
                    if (!@import("../plugins/model.zig").reference(part) or plugin_count == plugins.len) return error.InvalidGroups;
                    for (plugins[0..plugin_count]) |old| if (std.mem.eql(u8, old, part)) return error.InvalidGroups;
                    plugins[plugin_count] = part;
                    plugin_count += 1;
                    continue;
                }
                if (@import("clock_policy.zig").reference(part)) |id| {
                    if (clock_count == clocks.len) return error.InvalidGroups;
                    for (clocks[0..clock_count]) |old| if (std.mem.eql(u8, id, old)) return error.InvalidGroups;
                    clocks[clock_count] = id;
                    clock_count += 1;
                    continue;
                }
                const item = std.meta.stringToEnum(Item, part) orelse return error.InvalidGroups;
                if (seen.contains(item)) return error.InvalidGroups;
                seen.insert(item);
            }
        }
    }
};
pub fn eligible(w: Window) bool {
    // Hidden workspaces and minimized windows remain discoverable, with explicit
    // state subtitles; the compositor's switcher exclusion remains authoritative.
    return !w.skip_switcher and w.can_activate;
}
/// Inputs are Unicode-casefolded once by the GIO worker. All query words must match.
pub fn score(query: []const u8, name: []const u8, keywords: []const u8, recent: bool, running: bool, visible: bool) ?i32 {
    if (query.len == 0) return (if (recent) @as(i32, 200) else 0) + (if (running) @as(i32, 100) else 0) + (if (visible) @as(i32, 10) else 0);
    var result: i32 = 0;
    var words = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (words.next()) |word| {
        if (std.mem.eql(u8, name, word)) result += 1000 else if (std.mem.startsWith(u8, name, word)) result += 700 else if (std.mem.indexOf(u8, name, word) != null) result += 400 else if (std.mem.indexOf(u8, keywords, word) != null) result += 100 else return null;
    }
    return result + (if (running) @as(i32, 20) else 0) + (if (recent) @as(i32, 10) else 0);
}
test "bar groups reject duplicate and unknown widgets while every builtin stays optional" {
    try (Groups{}).validate();
    // Upstream defaults stay unchanged; sticky_notes is opt-in like every builtin.
    try std.testing.expectEqualStrings("launcher,workspaces,title", (Groups{}).left);
    try std.testing.expectEqualStrings("clock", (Groups{}).center);
    try std.testing.expectEqualStrings("media,tray,audio,network,battery,notifications,clipboard,keyboard,control", (Groups{}).right);
    try (Groups{ .right = "media,sticky_notes" }).validate();
    try (Groups{ .left = "sticky_notes", .center = "", .right = "" }).validate();
    try (Groups{ .center = "sticky_notes", .right = "audio" }).validate();
    try std.testing.expectError(error.InvalidGroups, (Groups{ .left = "sticky_notes", .center = "sticky_notes" }).validate());
    try std.testing.expectError(error.InvalidGroups, (Groups{ .center = "sticky_note" }).validate());
    try (Groups{ .left = "pinboard" }).validate();
    try (Groups{ .right = "media,resources,tray" }).validate();
    try (Groups{ .left = "workspaces" }).validate();
    try (Groups{ .left = "", .center = "", .right = "" }).validate();
    try std.testing.expectError(error.InvalidGroups, (Groups{ .right = "clock" }).validate());
    try std.testing.expectError(error.InvalidGroups, (Groups{ .left = "workspaces", .center = "workspaces" }).validate());
    try std.testing.expectError(error.InvalidGroups, (Groups{ .center = "forecast" }).validate());
}
test "ranking favors exact names and recent empty-query entries without conflating IDs" {
    try std.testing.expect(score("term", "term", "", false, false, false).? > score("term", "terminal", "", false, false, false).?);
    try std.testing.expect(score("photo edit", "photos", "image editor", false, false, false) != null);
    try std.testing.expect(score("photo music", "photos", "image editor", false, false, false) == null);
    try std.testing.expect(score("", "z", "", true, false, false).? > score("", "a", "", false, false, false).?);
}

test "launcher respects switcher policy and represents minimized windows separately from visibility" {
    var window = std.mem.zeroes(Window);
    window.can_activate = true;
    window.minimized = true;
    window.visible = false;
    try std.testing.expect(eligible(window));
    window.skip_taskbar = true;
    try std.testing.expect(eligible(window));
    window.skip_switcher = true;
    try std.testing.expect(!eligible(window));
    window.skip_switcher = false;
    window.can_activate = false;
    try std.testing.expect(!eligible(window));
}

test "plugin bar references remain distinct from builtins and may fill the bar alone" {
    try (Groups{ .center = "plugin:pearl.timer-c/main" }).validate();
    try (Groups{ .left = "plugin:demo/main", .center = "", .right = "" }).validate();
    try std.testing.expectError(error.InvalidGroups, (Groups{ .center = "plugin:../main" }).validate());
    try std.testing.expectError(error.InvalidGroups, (Groups{ .center = "plugin:demo/main", .right = "plugin:demo/main" }).validate());
}
