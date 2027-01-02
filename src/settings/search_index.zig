//! Field-level search index for the settings navigation search box.
//!
//! Aqueous hits are derived from the live helper schema, so they cannot drift.
//! Pearl hits come from the static manifest below: drift is accepted for the
//! initial version and the structural fix (co-located metadata + coverage gate)
//! is deferred — see docs/SETTINGS_FIELD_SEARCH_PLAN.md.
const std = @import("std");
const nav = @import("../desktop/settings_navigation.zig");
const m = @import("../config/aqueous_model.zig");
const map = @import("../config/aqueous_presentation.zig");
const i18n = @import("i18n");

pub const Kind = enum { aqueous, pearl };

pub const Hit = struct {
    id: [:0]const u8,
    label: [:0]const u8,
    breadcrumb: [:0]const u8,
    route: nav.Route,
    /// Aqueous section id; null for Pearl, shared Advanced, and external Accessibility hits.
    section: ?[:0]const u8 = null,
    kind: Kind,
};

/// Case-insensitive substring match over the searchable text of a setting. The
/// needle must already be lowercased.
pub fn matches(needle_lower: []const u8, id: []const u8, label: []const u8, description: []const u8, keywords: []const u8) bool {
    if (needle_lower.len == 0) return false;
    return nav.containsIgnoreCase(id, needle_lower) or
        nav.containsIgnoreCase(label, needle_lower) or
        nav.containsIgnoreCase(description, needle_lower) or
        nav.containsIgnoreCase(keywords, needle_lower);
}

fn sectionTitle(section: []const u8) [:0]const u8 {
    if (std.mem.eql(u8, section, "appearance")) return i18n.mark("Window appearance");
    if (std.mem.eql(u8, section, "layouts")) return i18n.mark("Layouts");
    if (std.mem.eql(u8, section, "input")) return i18n.mark("Input");
    if (std.mem.eql(u8, section, "keybinds")) return i18n.mark("Shortcuts");
    if (std.mem.eql(u8, section, "rules")) return i18n.mark("Rules");
    if (std.mem.eql(u8, section, "displays")) return i18n.mark("Displays");
    return i18n.mark("Advanced");
}

/// Append every Aqueous schema field matching the needle. Strings are duplicated
/// into `alloc` so hits stay valid until the caller resets that arena.
pub fn collectAqueous(alloc: std.mem.Allocator, snapshot: m.Value, needle_lower: []const u8, out: *std.ArrayList(Hit)) !void {
    for (m.list(m.get(snapshot, "fields"))) |field| {
        const id = m.str(m.get(field, "id"));
        const label = map.fieldLabel(id, m.str(m.get(field, "label")));
        const description = i18n.aqueousField(id, .description, m.str(m.get(field, "description")));
        var option_match = false;
        for (m.list(m.get(field, "options"))) |option| {
            if (option == .string and nav.containsIgnoreCase(option.string, needle_lower)) {
                option_match = true;
                break;
            }
        }
        if (!option_match and !matches(needle_lower, id, label, description, "")) continue;
        const spec = map.spec(map.group(field));
        // The external Accessibility host owns these fields; the helper remains
        // their authority regardless of the helper's storage category.
        const accessibility = std.mem.startsWith(u8, id, "accessibility.");
        const advanced = !accessibility and std.mem.eql(u8, spec.page, "advanced");
        const breadcrumb = if (accessibility)
            try alloc.dupeSentinel(u8, i18n.tr(nav.Route.accessibility.title()), 0)
        else
            try std.fmt.allocPrintSentinel(alloc, "{s} › {s}", .{ i18n.tr(sectionTitle(spec.page)), i18n.tr(spec.en) }, 0);
        try out.append(alloc, .{
            .id = try alloc.dupeSentinel(u8, id, 0),
            .label = try alloc.dupeSentinel(u8, label, 0),
            .breadcrumb = breadcrumb,
            .route = if (accessibility) .accessibility else if (advanced) .advanced else .aqueous,
            .section = if (accessibility or advanced) null else try alloc.dupeSentinel(u8, spec.page, 0),
            .kind = .aqueous,
        });
    }
}

pub const PearlEntry = struct {
    id: []const u8,
    label: [:0]const u8,
    description: [:0]const u8,
    route: nav.Route,
    breadcrumb: [:0]const u8,
    keywords: []const u8 = "",
};

/// Static Pearl manifest. `id` resolves to a live control (a bar_fields path, a
/// bar_view control id, "launchers", or "raw"); reveal falls back to the page
/// heading when a control cannot be resolved.
pub const pearl_manifest = [_]PearlEntry{
    .{ .id = "bar.presets", .label = "Layout presets", .description = "Start from a shipped bar and dock layout", .route = .bar, .breadcrumb = "Bar & dock › Layout presets", .keywords = "preset presets layout cupertino redmond taskbar menu bar dock" },
    .{ .id = "bar.widget.launcher", .label = "Launcher", .description = "Open your applications", .route = .bar, .breadcrumb = "Bar & dock › Widgets", .keywords = "launcher applications start menu app button" },
    .{ .id = "bar.icon.expand", .label = "Launcher icon", .description = "Change the launcher button icon", .route = .bar, .breadcrumb = "Bar & dock › Launcher", .keywords = "launcher icon image picture" },
    .{ .id = "launchers", .label = "Application launchers", .description = "Remove remembered launcher choices", .route = .bar, .breadcrumb = "Bar & dock › Application launchers", .keywords = "launcher remembered default applications choices" },
    .{ .id = "bar.mode", .label = "Bar visibility", .description = "Always show the bar or autohide it", .route = .bar, .breadcrumb = "Bar & dock", .keywords = "bar visibility autohide always" },
    .{ .id = "bar.edge", .label = "Bar edge", .description = "Screen edge for the bar", .route = .bar, .breadcrumb = "Bar & dock", .keywords = "bar edge top bottom left right" },
    .{ .id = "bar.size", .label = "Bar size", .description = "Bar thickness in pixels", .route = .bar, .breadcrumb = "Bar & dock", .keywords = "bar size height thickness" },
    .{ .id = "bar.radius", .label = "Bar corner radius", .description = "Round the bar corners", .route = .bar, .breadcrumb = "Bar & dock", .keywords = "bar radius corner rounded" },
    .{ .id = "bar.offset", .label = "Bar end offset", .description = "Inset the bar ends from the screen edges, attached or floating", .route = .bar, .breadcrumb = "Bar & dock", .keywords = "bar offset margin gap ends inset squish center horizontal" },
    .{ .id = "bar.background_opacity.percent", .label = "Bar background opacity", .description = "Bar background transparency", .route = .bar, .breadcrumb = "Bar & dock", .keywords = "bar opacity transparency background" },
    .{ .id = "dock.enabled", .label = "Show dock", .description = "Enable the dock", .route = .bar, .breadcrumb = "Bar & dock › Dock", .keywords = "dock enable show" },
    .{ .id = "dock.edge", .label = "Dock edge", .description = "Screen edge for the dock", .route = .bar, .breadcrumb = "Bar & dock › Dock", .keywords = "dock edge position" },
    .{ .id = "dock.mode", .label = "Dock visibility", .description = "Always, autohide or intelligent dock", .route = .bar, .breadcrumb = "Bar & dock › Dock", .keywords = "dock visibility autohide intelligent" },
    .{ .id = "dock.running_indicators", .label = "Running app indicators", .description = "Show dots for running applications", .route = .bar, .breadcrumb = "Bar & dock › Dock", .keywords = "dock running indicators dots open applications" },
    .{ .id = "dock.icon_size", .label = "Dock icon size", .description = "Dock icon size in pixels", .route = .bar, .breadcrumb = "Bar & dock › Dock", .keywords = "dock icon size" },
    .{ .id = "popup.placement", .label = "Flyout placement", .description = "Anchored or centered flyouts", .route = .bar, .breadcrumb = "Bar & dock › Flyouts", .keywords = "flyout popup placement anchored centered" },
    .{ .id = "popup.launcher_placement", .label = "Launcher placement", .description = "Centered or at the launcher button", .route = .bar, .breadcrumb = "Bar & dock › Flyouts", .keywords = "launcher search spotlight placement position centered button" },
    .{ .id = "raw", .label = "Pearl preferences JSON", .description = "Edit the full preferences document", .route = .advanced, .breadcrumb = "Advanced", .keywords = "json raw preferences config document advanced" },
    .{ .id = "background.provider", .label = "Background provider", .description = "Paint the desktop with Pearl or skwd-wall-v2", .route = .appearance, .breadcrumb = "Appearance › Background provider", .keywords = "skwd skwd-wall-v2 background video animated wallpaper provider" },
    .{ .id = "defaults.browser", .label = "Web browser", .description = "Opens web links and HTML files", .route = .defaults, .breadcrumb = "Default applications", .keywords = "browser web http https firefox zen chrome chromium default" },
    .{ .id = "defaults.files", .label = "File manager", .description = "Opens folders and drives", .route = .defaults, .breadcrumb = "Default applications", .keywords = "files folder directory manager phyto nemo nautilus default" },
    .{ .id = "defaults.terminal", .label = "Terminal", .description = "Runs command-line sessions", .route = .defaults, .breadcrumb = "Default applications", .keywords = "terminal console shell ghostty kitty foot wezterm default" },
    .{ .id = "defaults.mail", .label = "Mail", .description = "Composes messages for mailto links", .route = .defaults, .breadcrumb = "Default applications", .keywords = "mail email mailto thunderbird geary default" },
    .{ .id = "defaults.editor", .label = "Text editor", .description = "Opens plain-text documents", .route = .defaults, .breadcrumb = "Default applications", .keywords = "text editor plain documents zed gedit default" },
    .{ .id = "defaults.music", .label = "Music player", .description = "Plays audio files", .route = .defaults, .breadcrumb = "Default applications", .keywords = "music audio player songs default" },
    .{ .id = "defaults.video", .label = "Video player", .description = "Plays video files", .route = .defaults, .breadcrumb = "Default applications", .keywords = "video player movies mpv vlc default" },
    .{ .id = "users.name", .label = "Full name", .description = "Shown on the lock screen and in the greeter", .route = .users, .breadcrumb = "Users › Your account", .keywords = "name real full profile account" },
    .{ .id = "users.avatar", .label = "Profile picture", .description = "Used by the greeter, lock screen and system dialogs", .route = .users, .breadcrumb = "Users › Your account", .keywords = "avatar icon picture image photo profile" },
    .{ .id = "users.password", .label = "Password", .description = "Change your own password through the session", .route = .users, .breadcrumb = "Users › Your account", .keywords = "password change secret pam credentials" },
    .{ .id = "users.add", .label = "Add user", .description = "Create a new local account", .route = .users, .breadcrumb = "Users › Other users", .keywords = "add create account new user person" },
    .{ .id = "users.remove", .label = "Remove user", .description = "Remove an account and choose whether to keep its files", .route = .users, .breadcrumb = "Users › Other users", .keywords = "remove delete account user files" },
    .{ .id = "users.type", .label = "Account type", .description = "Standard or administrator", .route = .users, .breadcrumb = "Users › Other users", .keywords = "administrator admin standard type privilege account" },
    .{ .id = "osk.enabled", .label = "Onscreen keyboard", .description = "Make the onscreen keyboard available and show its triggers", .route = .accessibility, .breadcrumb = "Accessibility › Onscreen keyboard", .keywords = "osk onscreen on-screen keyboard virtual touch typing enable" },
    .{ .id = "osk.auto_show", .label = "Auto-show onscreen keyboard", .description = "Show the keyboard when a text field gains focus", .route = .accessibility, .breadcrumb = "Accessibility › Onscreen keyboard", .keywords = "osk onscreen keyboard auto show automatic focus text input typing" },
    .{ .id = "osk.size", .label = "Onscreen keyboard size", .description = "Comfortable or compact keys", .route = .accessibility, .breadcrumb = "Accessibility › Onscreen keyboard", .keywords = "osk onscreen keyboard size comfortable compact keys" },
    .{ .id = "osk.number_row", .label = "Onscreen keyboard number row", .description = "Show a number row above the letters", .route = .accessibility, .breadcrumb = "Accessibility › Onscreen keyboard", .keywords = "osk onscreen keyboard number row digits numbers" },
    .{ .id = "osk.follow_layout", .label = "Onscreen keyboard follows layout", .description = "Mirror the active keyboard layout", .route = .accessibility, .breadcrumb = "Accessibility › Onscreen keyboard", .keywords = "osk onscreen keyboard follow layout language mirror" },
    .{ .id = "screen_reader.status", .label = "Screen reader status", .description = "Read the Aqueous screen-reader owner and manager state", .route = .accessibility, .breadcrumb = "Accessibility › Screen reader", .keywords = "screen reader orca accessibility status running starting stopped" },
    .{ .id = "screen_reader.orca_preferences", .label = "Open Orca preferences", .description = "Open Orca's own preferences when it is available", .route = .accessibility, .breadcrumb = "Accessibility › Screen reader", .keywords = "orca preferences screen reader setup voice" },
    .{ .id = "speech.module", .label = "Speech output module", .description = "Speech Dispatcher output module used by text-to-speech clients", .route = .accessibility, .breadcrumb = "Accessibility › Speech", .keywords = "speech dispatcher module output tts synthesis" },
    .{ .id = "speech.voice_type", .label = "Speech voice type", .description = "Default Speech Dispatcher voice type", .route = .accessibility, .breadcrumb = "Accessibility › Speech", .keywords = "speech voice type dispatcher tts synthesis" },
    .{ .id = "speech.language", .label = "Speech language", .description = "Default Speech Dispatcher language", .route = .accessibility, .breadcrumb = "Accessibility › Speech", .keywords = "speech language dispatcher tts synthesis" },
    .{ .id = "speech.rate", .label = "Speech rate", .description = "Default speaking rate from minus 100 to 100", .route = .accessibility, .breadcrumb = "Accessibility › Speech", .keywords = "speech rate speed dispatcher tts synthesis" },
    .{ .id = "speech.pitch", .label = "Speech pitch", .description = "Default speaking pitch from minus 100 to 100", .route = .accessibility, .breadcrumb = "Accessibility › Speech", .keywords = "speech pitch dispatcher tts synthesis" },
    .{ .id = "speech.pitch_range", .label = "Speech pitch range", .description = "Default pitch range from minus 100 to 100", .route = .accessibility, .breadcrumb = "Accessibility › Speech", .keywords = "speech pitch range dispatcher tts synthesis" },
    .{ .id = "speech.volume", .label = "Speech volume", .description = "Default speech volume from minus 100 to 100", .route = .accessibility, .breadcrumb = "Accessibility › Speech", .keywords = "speech volume dispatcher tts synthesis" },
    .{ .id = "speech.apply", .label = "Apply speech defaults", .description = "Apply revision-checked Speech Dispatcher defaults", .route = .accessibility, .breadcrumb = "Accessibility › Speech", .keywords = "speech apply save dispatcher defaults" },
    .{ .id = "speech.test", .label = "Test speech", .description = "Speak a bounded Speech Dispatcher test phrase", .route = .accessibility, .breadcrumb = "Accessibility › Speech", .keywords = "speech test speak dispatcher tts synthesis" },
    .{ .id = "speech.reload", .label = "Reload speech configuration", .description = "Reload Speech Dispatcher defaults after an external edit", .route = .accessibility, .breadcrumb = "Accessibility › Speech", .keywords = "speech reload refresh dispatcher conflict" },
};

/// Append every Pearl manifest entry matching the needle. Labels and
/// breadcrumbs are localized; strings are duplicated into `alloc`.
pub fn collectPearl(alloc: std.mem.Allocator, needle_lower: []const u8, out: *std.ArrayList(Hit)) !void {
    for (pearl_manifest) |entry| {
        const label = i18n.dtr("pearl", entry.label);
        const description = i18n.dtr("pearl", entry.description);
        if (!matches(needle_lower, entry.id, label, description, entry.keywords)) continue;
        try out.append(alloc, .{
            .id = try alloc.dupeSentinel(u8, entry.id, 0),
            .label = try alloc.dupeSentinel(u8, label, 0),
            .breadcrumb = try alloc.dupeSentinel(u8, i18n.dtr("pearl", entry.breadcrumb), 0),
            .route = entry.route,
            .section = null,
            .kind = .pearl,
        });
    }
    // Shipped bar and dock layouts are catalog data, so their hits are derived
    // from the same source the picker renders and cannot drift from it.
    const breadcrumb = try alloc.dupeSentinel(u8, i18n.dtr("pearl", "Bar & dock › Layout presets"), 0);
    const catalog = @import("../config/bar_dock_presets.zig").catalog(alloc) catch return;
    for (catalog) |preset| {
        const label = i18n.dtr("pearl", try alloc.dupeSentinel(u8, preset.name, 0));
        const description = i18n.dtr("pearl", try alloc.dupeSentinel(u8, preset.description, 0));
        const id = try std.fmt.allocPrintSentinel(alloc, "bar.preset.{s}", .{preset.id}, 0);
        if (!matches(needle_lower, id, label, description, "preset layout bar dock")) continue;
        try out.append(alloc, .{ .id = id, .label = label, .breadcrumb = breadcrumb, .route = .bar, .section = null, .kind = .pearl });
    }
}

test "pearl manifest ids are unique and resolve to a known route" {
    const t = std.testing;
    var seen = std.StringHashMap(void).init(t.allocator);
    defer seen.deinit();
    for (pearl_manifest) |entry| {
        try t.expect(!seen.contains(entry.id));
        try seen.put(entry.id, {});
        try t.expect(entry.label.len > 0 and entry.breadcrumb.len > 0);
    }
    // The launcher acceptance example must be covered.
    try t.expect(seen.contains("bar.widget.launcher"));
    try t.expect(seen.contains("bar.icon.expand"));
    try t.expect(seen.contains("launchers"));
}

test "shipped layout presets are searchable next to the static manifest" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var hits: std.ArrayList(Hit) = .empty;
    try collectPearl(alloc, "macos", &hits);
    var preset_found = false;
    for (hits.items) |hit| if (std.mem.eql(u8, hit.id, "bar.preset.macos")) {
        preset_found = true;
        try t.expectEqual(nav.Route.bar, hit.route);
        try t.expectEqual(Kind.pearl, hit.kind);
    };
    try t.expect(preset_found);
    hits.clearRetainingCapacity();
    try collectPearl(alloc, "layout", &hits);
    var manifest_found = false;
    for (hits.items) |hit| {
        if (std.mem.eql(u8, hit.id, "bar.presets")) manifest_found = true;
    }
    try t.expect(manifest_found);
}

test "matches is case-insensitive across id label description and keywords" {
    const t = std.testing;
    try t.expect(matches("launcher", "bar.widget.launcher", "Launcher", "Open your applications", ""));
    try t.expect(matches("start menu", "toggle_start_menu", "Toggle start menu", "", "launcher"));
    try t.expect(matches("json", "raw", "Pearl preferences JSON", "", ""));
    try t.expect(!matches("missing", "bar.widget.launcher", "Launcher", "Open your applications", ""));
    try t.expect(!matches("", "raw", "Pearl preferences JSON", "", ""));
}

test "OSK manifest entries retain their IDs and target Accessibility" {
    const t = std.testing;
    const expected = [_][]const u8{ "osk.enabled", "osk.auto_show", "osk.size", "osk.number_row", "osk.follow_layout" };
    var found: usize = 0;
    for (expected) |id| {
        var match: ?PearlEntry = null;
        for (pearl_manifest) |entry| if (std.mem.eql(u8, entry.id, id)) {
            match = entry;
            break;
        };
        const entry = match orelse return error.MissingManifestEntry;
        found += 1;
        try t.expectEqual(nav.Route.accessibility, entry.route);
        try t.expectEqualStrings("Accessibility › Onscreen keyboard", entry.breadcrumb);
    }
    try t.expectEqual(expected.len, found);
}

test "speech and screen reader manifest entries target their Accessibility controls" {
    const t = std.testing;
    const expected = [_][]const u8{ "screen_reader.status", "screen_reader.orca_preferences", "speech.module", "speech.voice_type", "speech.language", "speech.rate", "speech.pitch", "speech.pitch_range", "speech.volume", "speech.apply", "speech.test", "speech.reload" };
    for (expected) |id| {
        var found = false;
        for (pearl_manifest) |entry| if (std.mem.eql(u8, entry.id, id)) {
            found = true;
            try t.expectEqual(nav.Route.accessibility, entry.route);
            try t.expect(std.mem.startsWith(u8, entry.breadcrumb, "Accessibility"));
            break;
        };
        try t.expect(found);
    }
}

test "Aqueous accessibility fields search to Accessibility without a section" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const snapshot = try m.parse(alloc, "{\"fields\":[{\"id\":\"accessibility.color_filter\",\"category\":\"appearance\",\"label\":\"Colorblind filter\",\"description\":\"Daltonization filter\",\"options\":[\"off\",\"deuteranopia\"]},{\"id\":\"accessibility.screen_reader\",\"category\":\"appearance\",\"label\":\"Screen reader\",\"description\":\"Orca policy\"},{\"id\":\"decoration.corner_radius\",\"category\":\"appearance\",\"label\":\"Corner radius\",\"description\":\"Window corners\"}]}", 4096);
    var hits: std.ArrayList(Hit) = .empty;
    try collectAqueous(alloc, snapshot, "accessibility.", &hits);
    try t.expectEqual(@as(usize, 2), hits.items.len);
    for (hits.items) |hit| {
        try t.expectEqual(nav.Route.accessibility, hit.route);
        try t.expectEqualStrings("Accessibility", hit.breadcrumb);
        try t.expect(hit.section == null);
        try t.expectEqual(Kind.aqueous, hit.kind);
    }

    hits.clearRetainingCapacity();
    try collectAqueous(alloc, snapshot, "deuteranopia", &hits);
    try t.expectEqual(@as(usize, 1), hits.items.len);
    try t.expectEqualStrings("accessibility.color_filter", hits.items[0].id);
    try t.expectEqual(nav.Route.accessibility, hits.items[0].route);

    hits.clearRetainingCapacity();
    try collectAqueous(alloc, snapshot, "corner", &hits);
    try t.expectEqual(@as(usize, 1), hits.items.len);
    try t.expectEqual(nav.Route.aqueous, hits.items[0].route);
    try t.expectEqualStrings("appearance", hits.items[0].section.?);
}
