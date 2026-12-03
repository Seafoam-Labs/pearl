//! Pure dock visibility and identity rules. Geometry is global logical Aqueous state.
const std = @import("std");
const e = @import("../aqueous/entities.zig");
const p = @import("../ui/surfaces/policy.zig");
pub const Mode = enum { always, intelligent, autohide };
pub const Config = struct {
    enabled: bool = true,
    edge: p.Edge = .bottom,
    mode: Mode = .intelligent,
    /// Running-state dots under dock icons, including a dim dot for apps
    /// running only on other outputs.
    running_indicators: bool = true,
    icon_size: u8 = 40,
    margin: u8 = 8,
    /// Follow the bar's background opacity; when off, `background_opacity` applies.
    opacity_sync: bool = true,
    background_opacity: @import("bar_opacity.zig").Config = .{},
};
pub fn validate(c: Config) !void {
    if (c.icon_size < 24 or c.icon_size > 64 or c.margin < 4 or c.margin > 32) return error.InvalidDock;
    try c.background_opacity.validate();
}
pub fn desktopId(id: []const u8) bool {
    if (id.len < 9 or id.len > 1024 or !std.mem.endsWith(u8, id, ".desktop") or !std.unicode.utf8ValidateSlice(id)) return false;
    var chars = std.unicode.Utf8View.initUnchecked(id).iterator();
    while (chars.nextCodepoint()) |ch| if (ch < 32 or (ch >= 127 and ch <= 159) or ch == '/' or ch == '\\') return false;
    return true;
}
pub fn stem(id: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, id, ".desktop")) id[0 .. id.len - 8] else id;
}
/// Running-state glyph for a dock slot: a count for multi-window groups,
/// focus/minimize state, a plain dot for a single window, and the same dot
/// when the app runs only on other outputs (callers dim that case via CSS).
/// Empty when the group is idle or indicators are disabled. Multi-window
/// text is allocated; static glyphs are borrowed, so callers use an arena
/// and never free the result.
pub fn indicator(alloc: std.mem.Allocator, windows: usize, focused: bool, minimized: bool, elsewhere: usize, enabled: bool) ![:0]const u8 {
    if (!enabled) return "";
    if (windows > 1) return std.fmt.allocPrintSentinel(alloc, "{s} {d}", .{ if (focused) "●" else "•", windows }, 0);
    if (focused) return "●";
    if (minimized) return "◦";
    if (windows > 0 or elsewhere > 0) return "•";
    return "";
}
/// Grace window for the "app is opening" bounce: when the launched
/// application has not grown its dock group within this window the dock stops
/// animating the slot. Cosmetic feedback, not launch attribution: a false
/// positive costs one stopped bounce, so no compositor evidence is required.
pub const launch_timeout_ms: i64 = 15_000;
/// A pending launch resolves when the matching local group grows past the
/// window count recorded when the launch was requested, so "Open new window"
/// on a running group waits for the new window rather than resolving at once.
pub fn launchResolved(pending: []const u8, desktop: ?[]const u8, windows: usize, requested_with: usize) bool {
    return desktop != null and std.mem.eql(u8, pending, desktop.?) and windows > requested_with;
}
pub fn launchExpired(now: i64, deadline: i64) bool {
    return now >= deadline;
}
/// Icon size for the bar-embedded strip: the configured size clamped so the
/// icon plus the measured strip chrome fits the bar's inner cross thickness.
/// Callers subtract the floating panel's margins before passing `inner`.
pub fn embeddedIconSize(configured: u8, inner: i32, chrome: i32) u8 {
    const fit = @min(64, @max(16, inner - chrome));
    return @intCast(@min(@as(i32, configured), fit));
}
/// Left-clicking a focused single-window app minimizes it (KDE-style);
/// multi-window groups keep their cycling/chooser behavior.
pub fn minimizeOnClick(windows: usize, focused: bool, can_minimize: bool) bool {
    return windows == 1 and focused and can_minimize;
}
pub fn eligible(window: e.Window, output: []const u8) bool {
    return !window.skip_taskbar and window.output != null and std.mem.eql(u8, window.output.?, output);
}
pub fn overlaps(window: e.Window, output: []const u8, rect: p.Rect) bool {
    if (!window.visible or window.minimized or window.output == null or !std.mem.eql(u8, window.output.?, output)) return false;
    const r = window.outer_geometry;
    return r.width > 0 and r.height > 0 and r.x < @as(i64, rect.x) + rect.width and r.y < @as(i64, rect.y) + rect.height and r.x +| r.width > rect.x and r.y +| r.height > rect.y;
}
pub fn edge(requested: p.Edge, bar: p.Edge) p.Edge {
    if (requested != bar) return requested;
    return switch (bar) {
        .top => .bottom,
        .bottom => .top,
        .left => .right,
        .right => .left,
    };
}
pub const Reason = enum { disabled, locked, empty, fullscreen, autohide, overlap, visible, interaction };
pub fn visibility(config: Config, locked: bool, empty: bool, hover: bool, keyboard: bool, fullscreen: bool, obstructed: bool) Reason {
    if (!config.enabled) return .disabled;
    if (locked) return .locked;
    if (empty) return .empty;
    if (hover or keyboard) return .interaction;
    if (fullscreen) return .fullscreen;
    if (config.mode == .autohide) return .autohide;
    if (config.mode == .intelligent and obstructed) return .overlap;
    return .visible;
}
pub fn shown(reason: Reason) bool {
    return reason == .visible or reason == .interaction;
}
test "dock uses taskbar exclusion, output ownership and visible outer geometry" {
    var w = std.mem.zeroes(e.Window);
    w.output = "o";
    w.can_activate = true;
    try std.testing.expect(eligible(w, "o"));
    w.skip_switcher = true;
    try std.testing.expect(eligible(w, "o"));
    w.skip_taskbar = true;
    try std.testing.expect(!eligible(w, "o"));
    w.outer_geometry = .{ .x = -400, .y = 700, .width = 300, .height = 30 };
    const rect: p.Rect = .{ .x = -300, .y = 690, .width = 100, .height = 30 };
    try std.testing.expect(!overlaps(w, "o", rect));
    w.visible = true;
    try std.testing.expect(overlaps(w, "o", rect));
    w.minimized = true;
    try std.testing.expect(!overlaps(w, "o", rect));
    try std.testing.expectEqual(p.Edge.top, edge(.bottom, .bottom));
}
test "dock hiding gates override interaction and keep non-obscured output visible" {
    const t = std.testing;
    try t.expectEqual(Reason.locked, visibility(.{}, true, false, true, true, false, false));
    try t.expectEqual(Reason.overlap, visibility(.{}, false, false, false, false, false, true));
    try t.expectEqual(Reason.visible, visibility(.{}, false, false, false, false, false, false));
    try t.expectEqual(Reason.interaction, visibility(.{}, false, false, true, false, true, true));
    try t.expectEqual(Reason.autohide, visibility(.{ .mode = .autohide }, false, false, false, false, false, false));
    try t.expect(desktopId("org.example.App.desktop"));
    try t.expect(!desktopId("../App.desktop"));
    try t.expectError(error.InvalidDock, validate(.{ .icon_size = 90 }));
    try t.expect((Config{}).opacity_sync);
    try t.expectError(error.InvalidBarOpacity, validate(.{ .background_opacity = .{ .percent = 101 } }));
}

test "embedded dock icons clamp to the inner bar thickness" {
    const t = std.testing;
    try t.expectEqual(@as(u8, 31), embeddedIconSize(40, 46, 15));
    // A floating panel loses 4px per side, so the same bar fits smaller icons.
    try t.expectEqual(@as(u8, 23), embeddedIconSize(40, 38, 15));
    try t.expectEqual(@as(u8, 23), embeddedIconSize(24, 38, 15));
    try t.expectEqual(@as(u8, 16), embeddedIconSize(40, 24, 15));
    try t.expectEqual(@as(u8, 64), embeddedIconSize(64, 100, 15));
    // Indicators off: only padding remains, so icons grow back.
    try t.expectEqual(@as(u8, 33), embeddedIconSize(40, 38, 5));
}

test "left click minimizes only a focused single-window app that supports it" {
    const t = std.testing;
    try t.expect(minimizeOnClick(1, true, true));
    try t.expect(!minimizeOnClick(1, false, true));
    try t.expect(!minimizeOnClick(1, true, false));
    try t.expect(!minimizeOnClick(2, true, true));
    try t.expect(!minimizeOnClick(0, false, false));
}

test "dock running indicators cover local, remote and disabled states" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const t = std.testing;
    try t.expect((Config{}).running_indicators);
    try t.expectEqualStrings("", try indicator(alloc, 0, false, false, 0, true));
    try t.expectEqualStrings("•", try indicator(alloc, 1, false, false, 0, true));
    try t.expectEqualStrings("●", try indicator(alloc, 1, true, false, 0, true));
    try t.expectEqualStrings("◦", try indicator(alloc, 1, false, true, 0, true));
    try t.expectEqualStrings("• 3", try indicator(alloc, 3, false, false, 0, true));
    try t.expectEqualStrings("● 2", try indicator(alloc, 2, true, false, 0, true));
    try t.expectEqualStrings("•", try indicator(alloc, 0, false, false, 2, true));
    try t.expectEqualStrings("", try indicator(alloc, 0, false, false, 2, false));
    try t.expectEqualStrings("", try indicator(alloc, 3, true, false, 0, false));
}

test "opening animations resolve only when the group grows and expire at the deadline" {
    const t = std.testing;
    // An idle pin resolves when its own group gains a window.
    try t.expect(launchResolved("App.desktop", "App.desktop", 1, 0));
    // "Open new window" on a running group resolves only past the launch-time count.
    try t.expect(!launchResolved("App.desktop", "App.desktop", 1, 1));
    try t.expect(launchResolved("App.desktop", "App.desktop", 2, 1));
    // Unrelated groups, ungrouped windows and the idle group never resolve it.
    try t.expect(!launchResolved("App.desktop", "Other.desktop", 3, 0));
    try t.expect(!launchResolved("App.desktop", null, 3, 0));
    try t.expect(!launchResolved("App.desktop", "App.desktop", 0, 0));
    try t.expect(!launchExpired(1000, 1001));
    try t.expect(launchExpired(1001, 1001));
    try t.expect(launchExpired(1002, 1001));
    try t.expectEqual(@as(i64, 15_000), launch_timeout_ms);
}

test "desktop IDs accept installed names without allowing paths or control characters" {
    for ([_][]const u8{ "Custom App.desktop", "Éditeur 私用.desktop", @import("test_strings").string("a", 1016) ++ ".desktop" }) |id| try std.testing.expect(desktopId(id));
    for ([_][]const u8{ "", ".desktop", "App", "App.desktop/other", "../App.desktop", "C:\\App.desktop", "bad\x00.desktop", "bad\n.desktop", "bad\x7f.desktop", "bad\xc2\x85.desktop", "bad\xff.desktop", @import("test_strings").string("a", 1017) ++ ".desktop" }) |id| try std.testing.expect(!desktopId(id));
}
