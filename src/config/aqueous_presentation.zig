//! Presentation only. The live helper remains the authority for fields and values.
const std = @import("std");
const m = @import("aqueous_model.zig");
pub const Group = enum {
    borders,
    effects,
    effect_tuning,
    accessibility,
    screen_reader,
    accessibility_extra,
    typography,
    desktop,
    appearance_extra,
    layout,
    spacing,
    layout_behavior,
    slots,
    snap,
    legacy_zones,
    layouts_extra,
    keyboard,
    pointer,
    focus,
    input_options,
    input_extra,
    shortcuts,
    movement,
    workspaces,
    window_actions,
    layout_keys,
    shortcut_options,
    custom_shortcuts,
    keybinds_extra,
    rules,
    game,
    rule_sources,
    rules_extra,
    display_policy,
    display_sources,
    displays_extra,
    status,
    raw,
    request,
    receipts,
};
pub const count = @typeInfo(Group).@"enum".field_names.len;
pub const Spec = struct { page: []const u8, en: [:0]const u8, detail_en: [:0]const u8 = "", collapsed: bool = true };
/// Aqueous treats float, stack and stacking as one layout; Pearl calls it the floating layout,
/// so a rule does not read as floating next to its floating switch.
pub fn optionLabel(id: []const u8, value: []const u8) []const u8 {
    for ([_][]const u8{ "float", "floating", "stack", "stacking" }) |alias| if (std.mem.eql(u8, value, alias)) return @import("i18n").dtr("pearl", "Floating layout");
    return @import("i18n").aqueousOption(id, value);
}
pub fn fieldLabel(id: []const u8, fallback: []const u8) []const u8 {
    if (std.mem.eql(u8, id, "layout.options.float.placement")) return @import("i18n").dtr("pearl", "Floating placement");
    return @import("i18n").aqueousField(id, .label, fallback);
}
pub fn spec(g: Group) Spec {
    return switch (g) {
        .borders => .{ .page = "appearance", .en = @import("i18n").mark("Borders and decorations"), .collapsed = false },
        .effects => .{ .page = "appearance", .en = @import("i18n").mark("Window effects"), .collapsed = false },
        .effect_tuning => .{ .page = "appearance", .en = @import("i18n").mark("Effect tuning"), .detail_en = @import("i18n").mark("Borders, blur, opacity and transitions") },
        .accessibility => .{ .page = "accessibility", .en = @import("i18n").mark("Colorblind filter"), .detail_en = @import("i18n").mark("Daltonization for protanopia, deuteranopia and tritanopia, plus monochrome") },
        .screen_reader => .{ .page = "accessibility", .en = @import("i18n").mark("Screen reader"), .detail_en = @import("i18n").mark("Aqueous screen-reader policy") },
        .accessibility_extra => .{ .page = "accessibility", .en = @import("i18n").mark("More accessibility settings"), .detail_en = @import("i18n").mark("Additional settings supplied by this Aqueous helper") },
        .typography => .{ .page = "appearance", .en = @import("i18n").mark("Fonts and cursor"), .detail_en = @import("i18n").mark("Desktop typography and synchronization") },
        .desktop => .{ .page = "appearance", .en = @import("i18n").mark("Desktop behavior"), .detail_en = @import("i18n").mark("Reserved space, fullscreen and bell") },
        .appearance_extra => extra("appearance"),
        .layout => .{ .page = "layouts", .en = @import("i18n").mark("Default layout"), .collapsed = false },
        .spacing => .{ .page = "layouts", .en = @import("i18n").mark("Spacing"), .collapsed = false },
        .layout_behavior => .{ .page = "layouts", .en = @import("i18n").mark("Layout behavior"), .detail_en = @import("i18n").mark("Master area, per-layout options and inheritance") },
        .slots => .{ .page = "layouts", .en = @import("i18n").mark("Layout shortcuts"), .detail_en = @import("i18n").mark("Four slots for quick switching") },
        .snap => .{ .page = "layouts", .en = @import("i18n").mark("Snap layouts"), .detail_en = @import("i18n").mark("Named layouts, default selection and ordered zones") },
        .legacy_zones => .{ .page = "layouts", .en = @import("i18n").mark("Legacy snap zones"), .detail_en = @import("i18n").mark("Normalized geometry and source inventory") },
        .layouts_extra => extra("layouts"),
        .keyboard => .{ .page = "input", .en = @import("i18n").mark("Keyboard"), .collapsed = false },
        .pointer => .{ .page = "input", .en = @import("i18n").mark("Pointer and touchpad"), .collapsed = false },
        .focus => .{ .page = "input", .en = @import("i18n").mark("Focus behavior"), .detail_en = @import("i18n").mark("Pointer focus, new windows and raising") },
        .input_options => .{ .page = "input", .en = @import("i18n").mark("More input options"), .detail_en = @import("i18n").mark("Acceleration, handedness and XKB options") },
        .input_extra => extra("input"),
        .shortcuts => .{ .page = "keybinds", .en = @import("i18n").mark("Launch and session"), .collapsed = false },
        .movement => .{ .page = "keybinds", .en = @import("i18n").mark("Focus and movement"), .detail_en = @import("i18n").mark("Windows, columns and viewport") },
        .workspaces => .{ .page = "keybinds", .en = @import("i18n").mark("Workspaces and outputs"), .detail_en = @import("i18n").mark("Switch workspaces and move windows") },
        .window_actions => .{ .page = "keybinds", .en = @import("i18n").mark("Window sizing and snapping"), .detail_en = @import("i18n").mark("Floating, resizing, stacking and snap actions") },
        .layout_keys => .{ .page = "keybinds", .en = @import("i18n").mark("Layout selection"), .detail_en = @import("i18n").mark("Primary, secondary, tertiary and quaternary") },
        .shortcut_options => .{ .page = "keybinds", .en = @import("i18n").mark("Action commands"), .detail_en = @import("i18n").mark("Editing a command never executes it") },
        .custom_shortcuts => .{ .page = "keybinds", .en = @import("i18n").mark("Custom shortcuts"), .detail_en = @import("i18n").mark("Add, edit, delete and record custom bindings") },
        .keybinds_extra => extra("keybinds"),
        .rules => .{ .page = "rules", .en = @import("i18n").mark("Window rules"), .collapsed = false },
        .game => .{ .page = "rules", .en = @import("i18n").mark("Game mode"), .detail_en = @import("i18n").mark("Remainder layout, fallback and spacing") },
        .rule_sources => .{ .page = "rules", .en = @import("i18n").mark("Saved rule inventory"), .detail_en = @import("i18n").mark("Source order and preserved settings") },
        .rules_extra => extra("rules"),
        .display_policy => .{ .page = "displays", .en = @import("i18n").mark("Display policy"), .detail_en = @import("i18n").mark("Startup, reload, fallback and compatibility") },
        .display_sources => .{ .page = "displays", .en = @import("i18n").mark("Additional display configuration"), .detail_en = @import("i18n").mark("Connected and offline output declarations") },
        .displays_extra => extra("displays"),
        .status => .{ .page = "advanced", .en = @import("i18n").mark("Configuration status"), .collapsed = false },
        .raw => .{ .page = "advanced", .en = @import("i18n").mark("Raw configuration"), .detail_en = @import("i18n").mark("Six sources; raw edits own the complete file") },
        .request => .{ .page = "advanced", .en = @import("i18n").mark("Full draft request"), .detail_en = @import("i18n").mark("JSON and explicit user overrides") },
        .receipts => .{ .page = "advanced", .en = @import("i18n").mark("Operation details"), .detail_en = @import("i18n").mark("Candidate effects, receipts and display rollback") },
    };
}
fn extra(page: []const u8) Spec {
    return .{ .page = page, .en = @import("i18n").mark("Additional settings"), .detail_en = @import("i18n").mark("Further fields supplied by this Aqueous helper") };
}
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn one(id: []const u8, keys: []const []const u8) bool {
    for (keys) |key| if (eq(id, key)) return true;
    return false;
}
fn prefix(id: []const u8, keys: []const []const u8) bool {
    for (keys) |key| if (std.mem.startsWith(u8, id, key)) return true;
    return false;
}
pub fn group(field: m.Value) Group {
    const id = m.str(m.get(field, "id"));
    // Accessibility IDs own their presentation destination even when a newer
    // helper emits them under a different raw category. Keep unknown fields in
    // a visible fallback group rather than treating them as unknown categories.
    if (one(id, &.{ "accessibility.color_filter", "accessibility.color_filter_strength" })) return .accessibility;
    if (eq(id, "accessibility.screen_reader")) return .screen_reader;
    if (prefix(id, &.{"accessibility."})) return .accessibility_extra;
    const page = m.fieldCategory(field);
    if (eq(page, "appearance")) {
        if (one(id, &.{ "layout.border_width", "layout.border_focused", "decoration.corner_radius", "decoration.renderer" })) return .borders;
        if (one(id, &.{ "blur.enabled", "opacity.enabled" })) return .effects;
        if (prefix(id, &.{ "blur.", "opacity.", "workspace_transition.", "layout.border_" })) return .effect_tuning;
        if (prefix(id, &.{ "desktop.font.", "desktop.cursor." })) return .typography;
        if (prefix(id, &.{ "struts.", "state.", "bell." })) return .desktop;
        return .appearance_extra;
    }
    if (eq(page, "layouts")) {
        if (eq(id, "layout.default")) return .layout;
        if (one(id, &.{ "layout.gaps_inner", "layout.gaps_outer" })) return .spacing;
        if (prefix(id, &.{"layout.slots."})) return .slots;
        if (prefix(id, &.{"layout.options."}) or one(id, &.{ "layout.master_ratio", "layout.master_count", "layout.force_ssd", "layout.center_single_window", "layout.single_window_aspect_ratio" })) return .layout_behavior;
        return .layouts_extra;
    }
    if (eq(page, "input")) {
        if (one(id, &.{ "input.xkb_layout", "input.repeat_rate", "input.repeat_delay" })) return .keyboard;
        if (one(id, &.{ "input.mouse.natural_scroll", "input.touchpad.natural_scroll", "input.touchpad.tap", "input.mouse.rotation_angle", "input.touchpad.rotation_angle" })) return .pointer;
        if (one(id, &.{ "input.focus_follows_mouse", "input.mouse_follows_focus", "input.focus_new_windows", "input.focus_crosses_workspaces", "input.focus_at_boundary", "input.raise_on_focus", "input.raise_on_focus_delay_ms" })) return .focus;
        if (prefix(id, &.{ "input.mouse.", "input.touchpad.", "input.xkb_", "input.pointer_acceleration" })) return .input_options;
        return .input_extra;
    }
    if (eq(page, "keybinds")) {
        if (prefix(id, &.{"actions."})) return .shortcut_options;
        if (one(id, &.{ "toggle_start_menu", "spawn_terminal", "screenshot", "close_focused", "toggle_overview", "reload_config", "reload_rules", "lock_screen", "untrap_pointer" })) return .shortcuts;
        if (prefix(id, &.{ "focus_workspace_", "move_to_workspace_", "focus_output_", "move_to_output_", "focus_previous_workspace" })) return .workspaces;
        if (prefix(id, &.{"set_layout_"})) return .layout_keys;
        if (prefix(id, &.{ "cycle_focus", "window_switcher_", "focus_", "scroll_", "wheel_scroll_", "consume_window_", "expel_window_", "move_window_", "move_column_" })) return .movement;
        if (one(id, &.{"pin_focused_window"}) or prefix(id, &.{ "toggle_", "raise_", "lower_", "nudge_", "resize_", "shrink_", "snap_", "unsnap", "cycle_snap_", "fit_floating_", "move_floating_", "grow_floating_", "unminimize_" })) return .window_actions;
        return .keybinds_extra;
    }
    if (eq(page, "rules")) return if (prefix(id, &.{"game_mode."})) .game else .rules_extra;
    if (eq(page, "displays")) return if (prefix(id, &.{"display."})) .display_policy else .displays_extra;
    // Unexpected schema categories remain visible in Advanced rather than disappearing.
    return .request;
}
pub fn isAccessibilityGroup(id: Group) bool {
    return switch (id) {
        .accessibility, .screen_reader, .accessibility_extra => true,
        else => false,
    };
}
pub fn matches(query: []const u8, id: []const u8, label: []const u8, value: []const u8) bool {
    const q = std.mem.trim(u8, query, " \t\r\n");
    if (q.len == 0 or std.ascii.findIgnoreCase(id, q) != null or std.ascii.findIgnoreCase(label, q) != null or std.ascii.findIgnoreCase(value, q) != null) return true;
    // Labels show identifiers as words, so match queries typed with spaces.
    var buffer: [128]u8 = undefined;
    if (q.len > buffer.len or std.mem.indexOfScalar(u8, q, ' ') == null) return false;
    const underscored = buffer[0..q.len];
    for (q, underscored) |c, *out| out.* = if (c == ' ') '_' else c;
    return std.ascii.findIgnoreCase(id, underscored) != null;
}

test "spaced queries match underscored identifiers" {
    try std.testing.expect(matches("start menu", "toggle_start_menu", "toggle_start_menu", ""));
    try std.testing.expect(!matches("no such", "toggle_start_menu", "toggle_start_menu", ""));
}
pub const NumericRange = struct {
    min: f64,
    max: f64,
    max_exclusive: bool,
    step: f64,
    quantum: f64,
    digits: u32,

    fn formattedValue(self: NumericRange, value: f64, digits: u32) ?f64 {
        var buffer: [400]u8 = undefined;
        const text = std.fmt.float.render(&buffer, value, .{
            .mode = .decimal,
            .precision = digits,
        }) catch return null;
        const rounded = std.fmt.parseFloat(f64, text) catch return null;
        if (rounded < self.min or rounded >= self.max) return null;
        return rounded;
    }

    fn formattedBelowMax(self: NumericRange, value: f64, digits: u32) bool {
        return self.formattedValue(value, digits) != null;
    }

    /// GTK spin ranges are inclusive. Choose the greatest value on the UI's
    /// display quantum strictly below an exclusive maximum, so GTK cannot
    /// round the maximum to the forbidden bound. The backend still accepts
    /// full-precision fractions; this only limits the spin control's display.
    pub fn spinMax(self: NumericRange) f64 {
        if (!self.max_exclusive) return self.max;
        if (self.digits == 0) return @max(self.min, self.max - 1);
        if (self.max <= self.min) return self.min;
        var candidate = @floor(self.max / self.quantum) * self.quantum;
        if (candidate >= self.max) candidate -= self.quantum;
        if (candidate < self.min) candidate = self.min;
        if (self.formattedValue(candidate, self.digits)) |valid| return valid;
        // Very large or tiny exclusive bounds may need more decimal places
        // than the default display quantum can represent. Fall back to a
        // visible, valid step instead of rounding back to the bound.
        const fallback = @max(self.quantum, @abs(self.max) * 1e-12);
        return @max(self.min, self.max - fallback);
    }

    /// Keep the normal three-decimal display for rotation. Increase precision
    /// only for unusual ranges where the default quantum cannot represent a
    /// value strictly inside the exclusive bound.
    pub fn displayDigits(self: NumericRange) u32 {
        if (!self.max_exclusive or self.digits == 0) return self.digits;
        if (self.formattedBelowMax(self.spinMax(), self.digits)) return self.digits;
        var digits = self.digits + 1;
        while (digits <= 20) : (digits += 1) {
            if (self.formattedBelowMax(self.spinMax(), digits)) return digits;
        }
        return 20;
    }
};

fn numeric(v: m.Value, fallback: f64) f64 {
    return switch (v) {
        .integer => @floatFromInt(v.integer),
        .float => v.float,
        .number_string => std.fmt.parseFloat(f64, v.number_string) catch fallback,
        else => fallback,
    };
}

pub fn numericRange(field: m.Value) NumericRange {
    const integer = eq(m.str(m.get(field, "type")), "integer");
    const exclusive = m.get(field, "max_exclusive");
    const numeric_exclusive = exclusive == .integer or exclusive == .float or exclusive == .number_string;
    const maximum = if (numeric_exclusive) exclusive else m.get(field, "max");
    return .{
        .min = numeric(m.get(field, "min"), -1000000),
        .max = numeric(maximum, 1000000),
        .max_exclusive = numeric_exclusive or (exclusive == .bool and exclusive.bool),
        .step = if (integer) 1 else 0.01,
        .quantum = if (integer) 1 else 0.001,
        .digits = if (integer) 0 else 3,
    };
}

pub fn boundedNumber(field: m.Value, value: f64) f64 {
    const range = numericRange(field);
    const finite = if (std.math.isFinite(value)) value else range.min;
    return std.math.clamp(finite, range.min, range.spinMax());
}

pub fn removableNumeric(field: m.Value) bool {
    const kind = m.str(m.get(field, "type"));
    return m.isRemovable(field) and (eq(kind, "integer") or eq(kind, "double"));
}

pub const EditState = enum { device_default, custom };

fn lastFieldChange(draft: m.Value, id: []const u8) ?m.Value {
    var result: ?m.Value = null;
    for (m.list(m.get(draft, "changes"))) |change| {
        if (eq(m.str(m.get(change, "id")), id)) result = change;
    }
    return result;
}

pub fn fieldState(field: m.Value, draft: m.Value, id: []const u8) EditState {
    if (lastFieldChange(draft, id)) |change| {
        const desired = m.desiredValue(change);
        return if (m.isUnset(change) or desired == .null) .device_default else .custom;
    }
    if (m.get(field, "value") == .null) return .device_default;
    const configured = m.get(field, "configured");
    if (configured == .bool) return if (configured.bool) .custom else .device_default;
    return .custom;
}

pub fn draftFieldValue(field: m.Value, draft: m.Value, id: []const u8) m.Value {
    if (lastFieldChange(draft, id)) |change| return m.desiredValue(change);
    return m.get(field, "value");
}

pub fn draftValue(base: m.Value, draft: m.Value, id: []const u8) m.Value {
    return draftFieldValue(m.field(base, id) orelse .null, draft, id);
}
const pages = [_][]const u8{ "appearance", "layouts", "input", "keybinds", "rules", "displays", "accessibility", "advanced" };
const page_en = [_][:0]const u8{ @import("i18n").mark("Appearance"), @import("i18n").mark("Layouts"), @import("i18n").mark("Input"), @import("i18n").mark("Shortcuts"), @import("i18n").mark("Rules"), @import("i18n").mark("Displays"), @import("i18n").mark("Accessibility"), @import("i18n").mark("Advanced") };
const collections = [_][]const u8{ "display_declaration_changes", "monitor_changes", "raw_files", "custom_keybind_changes", "window_rule_changes", "snap_zone_changes", "snap_layouts", "default_snap_layout", "sync_typography", "sync_cursor", "normalize_stacking", "create_user_override" };
const advanced_page = pages.len - 1;
const collection_pages = [_]usize{ 5, 5, advanced_page, 3, 4, 1, 1, 1, 0, 0, 1, advanced_page };
fn pageIndex(field: m.Value, id: []const u8) usize {
    // A newer helper can retain a draft change before its schema field appears
    // in the base snapshot. The stable ID still identifies the destination.
    const page = if (field == .null and prefix(id, &.{"accessibility."}))
        "accessibility"
    else
        spec(group(field)).page;
    for (pages, 0..) |candidate, i| if (eq(page, candidate)) return i;
    return advanced_page;
}
fn changed(draft: m.Value, key: []const u8) bool {
    const v = m.get(draft, key);
    if (v == .null or m.equal(v, .{ .bool = false })) return false;
    if (v == .object and v.object.count() == 0) return false;
    if (v == .array and v.array.items.len == 0 and !eq(key, "snap_layouts")) return false;
    return true;
}
pub fn footer(a: std.mem.Allocator, base: m.Value, draft: m.Value) ![:0]const u8 {
    var affected: [pages.len]bool = @splat(false);
    var edits: usize = 0;
    for (m.list(m.get(draft, "changes"))) |change| {
        const id = m.str(m.get(change, "id"));
        affected[pageIndex(m.field(base, id) orelse .null, id)] = true;
        edits += 1;
    }
    for (collections, collection_pages) |key, page| if (changed(draft, key)) {
        affected[page] = true;
        edits += 1;
    };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var buffer: [128]u8 = undefined;
    try out.writer.writeAll(@import("i18n").fmt(&buffer, "{d} unsaved changes · ", .{edits}));
    var first = true;
    for (affected, 0..) |yes, i| if (yes) {
        if (!first) try out.writer.writeAll(", ");
        try out.writer.writeAll(@import("i18n").tr(page_en[i]));
        first = false;
    };
    if (first) try out.writer.writeAll(@import("i18n").dtr("pearl", "Review the full request"));
    return a.dupeSentinel(u8, out.written(), 0);
}
/// Human review includes display operations too; source metadata is not an edit.
pub fn summary(a: std.mem.Allocator, base: m.Value, draft: m.Value) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    for (m.list(m.get(draft, "changes"))) |change| {
        const id = m.str(m.get(change, "id"));
        const f = m.field(base, id) orelse .null;
        const title = if (f == .null) id else m.str(m.get(f, "label"));
        const page = pageIndex(f, id);
        const old_text = try std.json.Stringify.valueAlloc(a, m.get(f, "value"), .{});
        const next_text: []const u8 = if (m.isUnset(change))
            @import("i18n").dtr("pearl", "Device default")
        else
            try std.json.Stringify.valueAlloc(a, m.desiredValue(change), .{});
        try out.writer.print("• {s}: {s}\n  {s} → {s}\n", .{ @import("i18n").tr(page_en[page]), title, old_text, next_text });
    }
    const keys = [_][]const u8{ "display_declaration_changes", "monitor_changes", "raw_files", "custom_keybind_changes", "window_rule_changes", "snap_zone_changes", "snap_layouts", "default_snap_layout", "sync_typography", "sync_cursor", "normalize_stacking", "create_user_override" };
    const en = [_][:0]const u8{ @import("i18n").mark("Displays: declarations and profiles"), @import("i18n").mark("Displays: monitor settings"), @import("i18n").mark("Advanced: raw configuration files"), @import("i18n").mark("Shortcuts: custom bindings"), @import("i18n").mark("Rules: window rules"), @import("i18n").mark("Layouts: legacy snap zones"), @import("i18n").mark("Layouts: named snap layouts"), @import("i18n").mark("Layouts: default snap layout"), @import("i18n").mark("Appearance: font synchronization"), @import("i18n").mark("Appearance: cursor synchronization"), @import("i18n").mark("Layouts: normalize stacking aliases"), @import("i18n").mark("Advanced: create user override") };
    for (keys, 0..) |key, i| {
        if (!changed(draft, key)) continue;
        try out.writer.print("• {s}\n", .{@import("i18n").tr(en[i])});
    }
    if (out.written().len == 0) try out.writer.writeAll(@import("i18n").dtr("pearl", "Review the complete draft in Advanced."));
    return out.toOwnedSlice();
}
test "all pinned scalar fields have exactly one section and future fields remain reachable" {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(m.Value, a, @embedFile("aqueous_presentation_fixture"), .{});
    defer parsed.deinit();
    const fields = m.list(m.get(parsed.value, "fields"));
    try std.testing.expectEqual(@as(usize, 246), fields.len);
    var seen = std.StringHashMap(void).init(a);
    defer seen.deinit();
    for (fields) |f| {
        const id = m.str(m.get(f, "id"));
        errdefer std.debug.print("Failed presentation coverage for {s}\n", .{id});
        try std.testing.expect(!seen.contains(id));
        try seen.put(id, {});
        const expected_page = if (isAccessibilityGroup(group(f))) "accessibility" else m.fieldCategory(f);
        try std.testing.expectEqualStrings(expected_page, spec(group(f)).page);
        try std.testing.expect(!std.mem.endsWith(u8, @tagName(group(f)), "_extra"));
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const future = try m.parse(arena.allocator(), "{\"id\":\"future.setting\",\"category\":\"input\"}", 1024);
    try std.testing.expectEqual(Group.input_extra, group(future));
    const centering = try m.parse(arena.allocator(), "{\"id\":\"layout.options.grid.center_single_window\",\"category\":\"layouts\"}", 1024);
    try std.testing.expectEqual(Group.layout_behavior, group(centering));
    const corners = try m.parse(arena.allocator(), "{\"id\":\"decoration.corner_radius\",\"category\":\"appearance\"}", 1024);
    try std.testing.expectEqual(Group.borders, group(corners));
    const color_filter = try m.parse(arena.allocator(), "{\"id\":\"accessibility.color_filter\",\"category\":\"appearance\"}", 1024);
    try std.testing.expectEqual(Group.accessibility, group(color_filter));
    try std.testing.expectEqualStrings("Colorblind filter", spec(.accessibility).en);
    try std.testing.expectEqualStrings("Screen reader", spec(.screen_reader).en);
    try std.testing.expectEqualStrings("appearance", m.fieldCategory(color_filter));
    try std.testing.expectEqualStrings("accessibility", spec(group(color_filter)).page);
    const filter_strength = try m.parse(arena.allocator(), "{\"id\":\"accessibility.color_filter_strength\",\"category\":\"appearance\"}", 1024);
    try std.testing.expectEqual(Group.accessibility, group(filter_strength));
    const screen_reader = try m.parse(arena.allocator(), "{\"id\":\"accessibility.screen_reader\",\"category\":\"future\"}", 1024);
    try std.testing.expectEqual(Group.screen_reader, group(screen_reader));
    try std.testing.expectEqualStrings("accessibility", spec(group(screen_reader)).page);
    const future_accessibility = try m.parse(arena.allocator(), "{\"id\":\"accessibility.future_setting\",\"category\":\"future\"}", 1024);
    try std.testing.expectEqual(Group.accessibility_extra, group(future_accessibility));
    try std.testing.expectEqualStrings("accessibility", spec(group(future_accessibility)).page);
    const cursor_invert = try m.parse(arena.allocator(), "{\"id\":\"accessibility.cursor_invert\",\"category\":\"appearance\"}", 1024);
    try std.testing.expectEqual(Group.accessibility_extra, group(cursor_invert));
    try std.testing.expectEqualStrings("accessibility", spec(group(cursor_invert)).page);
    const unknown = try m.parse(arena.allocator(), "{\"id\":\"future.setting\",\"category\":\"future\"}", 1024);
    try std.testing.expectEqual(Group.request, group(unknown));
    try std.testing.expectEqualStrings("advanced", spec(group(unknown)).page);
}
test "new accessibility draft fields retain their route without base metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try m.parse(a, "{\"fields\":[]}", 1024);
    const draft = try m.parse(a, "{\"changes\":[{\"id\":\"accessibility.screen_reader\",\"value\":\"enabled\"}]}", 1024);
    try std.testing.expectEqualStrings("1 unsaved changes · Accessibility", try footer(a, base, draft));
    const review = try summary(a, base, draft);
    try std.testing.expect(std.mem.indexOf(u8, review, "• Accessibility: accessibility.screen_reader") != null);
}
test "accessibility review uses its presentation page and retains Advanced collections" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try m.parse(a, "{\"fields\":[{\"id\":\"accessibility.color_filter\",\"category\":\"appearance\",\"label\":\"Colorblind filter\",\"value\":\"off\"}]}", 1024);
    const draft = try m.parse(a, "{\"changes\":[{\"id\":\"accessibility.color_filter\",\"value\":\"deuteranopia\"}],\"raw_files\":{\"wm\":\"[accessibility]\\n\"}}", 1024);
    try std.testing.expectEqualStrings("2 unsaved changes · Accessibility, Advanced", try footer(a, base, draft));
    const review = try summary(a, base, draft);
    try std.testing.expect(std.mem.indexOf(u8, review, "• Accessibility: Colorblind filter") != null);
    try std.testing.expect(std.mem.indexOf(u8, review, "• Advanced: raw configuration files") != null);
}

test "search uses id label or chord without rewriting field values" {
    try std.testing.expect(matches("TERMINAL", "spawn_terminal", @import("i18n").dtr("pearl", "Open terminal"), "Super+Return"));
    try std.testing.expect(matches("super+return", "spawn_terminal", @import("i18n").dtr("pearl", "Open terminal"), "Super+Return"));
    try std.testing.expect(!matches("missing", "spawn_terminal", @import("i18n").dtr("pearl", "Open terminal"), "Super+Return"));
}

test "review includes values and collection deletion without counting empty operation lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try m.parse(a, "{\"fields\":[{\"id\":\"input.repeat_rate\",\"category\":\"input\",\"label\":\"Repeat rate\",\"value\":25}]}", 1024);
    const draft = try m.parse(a, "{\"changes\":[{\"id\":\"input.repeat_rate\",\"value\":38}],\"monitor_changes\":[],\"raw_files\":{},\"snap_layouts\":[]}", 1024);
    try std.testing.expectEqualStrings("2 unsaved changes · Layouts, Input", try footer(a, base, draft));
    const review = try summary(a, base, draft);
    try std.testing.expect(std.mem.indexOf(u8, review, "25 → 38") != null);
    try std.testing.expect(std.mem.indexOf(u8, review, "named snap layouts") != null);
    try std.testing.expect(std.mem.indexOf(u8, review, "monitor settings") == null);
    try std.testing.expectEqual(@as(i64, 38), draftValue(base, draft, "input.repeat_rate").integer);
}

test "workspace transition axis maps to effect tuning and preserves options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try m.parse(a, "{\"fields\":[{\"id\":\"workspace_transition.axis\",\"category\":\"appearance\",\"type\":\"select\",\"options\":[\"horizontal\",\"vertical\"],\"value\":\"horizontal\",\"default\":\"horizontal\"}]}", 1024);
    const field = m.field(base, "workspace_transition.axis").?;
    try std.testing.expectEqual(Group.effect_tuning, group(field));
    try std.testing.expectEqualStrings("appearance", spec(group(field)).page);
    const options = m.list(m.get(field, "options"));
    try std.testing.expectEqual(@as(usize, 2), options.len);
    try std.testing.expectEqualStrings("horizontal", m.str(options[0]));
    try std.testing.expectEqualStrings("vertical", m.str(options[1]));
    try std.testing.expectEqualStrings("horizontal", m.str(m.get(field, "default")));
}

test "rotation fields join the pointer and touchpad group" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try m.parse(a, "{\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"category\":\"input\"},{\"id\":\"input.touchpad.rotation_angle\",\"category\":\"input\"}]}", 1024);
    for ([_][]const u8{ "input.mouse.rotation_angle", "input.touchpad.rotation_angle" }) |id| {
        try std.testing.expectEqual(Group.pointer, group(m.field(base, id).?));
    }
}

test "removable numeric state distinguishes device default zero and fractions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mouse = "input.mouse.rotation_angle";
    const touchpad = "input.touchpad.rotation_angle";
    const base = try m.parse(a, "{\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"category\":\"input\",\"type\":\"double\",\"removable\":true,\"value\":null,\"configured\":false},{\"id\":\"input.touchpad.rotation_angle\",\"category\":\"input\",\"type\":\"double\",\"removable\":true,\"value\":0,\"configured\":true}]}", 1024);
    const empty = try m.parse(a, "{\"changes\":[]}", 1024);
    try std.testing.expectEqual(EditState.device_default, fieldState(m.field(base, mouse).?, empty, mouse));
    try std.testing.expect(draftValue(base, empty, mouse) == .null);
    try std.testing.expectEqual(EditState.custom, fieldState(m.field(base, touchpad).?, empty, touchpad));
    try std.testing.expectEqual(@as(i64, 0), draftValue(base, empty, touchpad).integer);

    const custom = try m.parse(a, "{\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"set\",\"value\":45.5},{\"id\":\"input.touchpad.rotation_angle\",\"operation\":\"unset\",\"value\":99}]}", 1024);
    try std.testing.expectEqual(EditState.custom, fieldState(m.field(base, mouse).?, custom, mouse));
    try std.testing.expectEqual(@as(f64, 45.5), draftValue(base, custom, mouse).float);
    try std.testing.expectEqual(EditState.device_default, fieldState(m.field(base, touchpad).?, custom, touchpad));
    try std.testing.expect(draftValue(base, custom, touchpad) == .null);

    const zero = try m.parse(a, "{\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"set\",\"value\":0}]}", 1024);
    try std.testing.expectEqual(EditState.custom, fieldState(m.field(base, mouse).?, zero, mouse));
    try std.testing.expectEqual(@as(i64, 0), draftValue(base, zero, mouse).integer);
}

test "duplicate raw operations use the last effective field state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "input.mouse.rotation_angle";
    const base = try m.parse(a, "{\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"category\":\"input\",\"type\":\"double\",\"removable\":true,\"value\":null,\"configured\":false}]}", 1024);
    const field_spec = m.field(base, id).?;
    const custom = try m.parse(a, "{\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"set\",\"value\":10},{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"unset\"},{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"set\",\"value\":45.5}]}", 1024);
    try std.testing.expectEqual(EditState.custom, fieldState(field_spec, custom, id));
    try std.testing.expectEqual(@as(f64, 45.5), draftValue(base, custom, id).float);

    const removed = try m.parse(a, "{\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"set\",\"value\":10},{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"unset\"}]}", 1024);
    try std.testing.expectEqual(EditState.device_default, fieldState(field_spec, removed, id));
    try std.testing.expect(draftValue(base, removed, id) == .null);
}

test "rotation review uses device default and counts each operation once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try m.parse(a, "{\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"category\":\"input\",\"label\":\"Mouse rotation\",\"type\":\"double\",\"removable\":true,\"value\":90},{\"id\":\"input.touchpad.rotation_angle\",\"category\":\"input\",\"label\":\"Touchpad rotation\",\"type\":\"double\",\"removable\":true,\"value\":45.5}]}", 1024);
    const draft = try m.parse(a, "{\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"unset\",\"value\":12},{\"id\":\"input.touchpad.rotation_angle\",\"operation\":\"set\",\"value\":0}],\"monitor_changes\":[],\"raw_files\":{}}", 1024);
    const expected =
        "• Input: Mouse rotation\n" ++
        "  90 → Device default\n" ++
        "• Input: Touchpad rotation\n" ++
        "  45.5 → 0\n";
    try std.testing.expectEqualStrings(expected, try summary(a, base, draft));
    try std.testing.expectEqualStrings("2 unsaved changes · Input", try footer(a, base, draft));
    try std.testing.expect(draftValue(base, draft, "input.mouse.rotation_angle") == .null);
    try std.testing.expectEqual(@as(i64, 0), draftValue(base, draft, "input.touchpad.rotation_angle").integer);
}

test "numeric ranges preserve zero fractions and enforce exclusive maxima" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rotation = try m.parse(a, "{\"id\":\"input.mouse.rotation_angle\",\"category\":\"input\",\"type\":\"double\",\"removable\":true,\"min\":0,\"max_exclusive\":360}", 1024);
    const range = numericRange(rotation);
    try std.testing.expect(removableNumeric(rotation));
    try std.testing.expectEqual(@as(f64, 0), range.min);
    try std.testing.expectEqual(@as(f64, 360), range.max);
    try std.testing.expect(range.max_exclusive);
    try std.testing.expectEqual(@as(f64, 359.999), range.spinMax());
    try std.testing.expectEqual(@as(u32, 3), range.displayDigits());
    try std.testing.expect(range.formattedBelowMax(range.spinMax(), range.displayDigits()));
    try std.testing.expectEqual(@as(f64, 0), boundedNumber(rotation, -1));
    try std.testing.expectEqual(@as(f64, 0), boundedNumber(rotation, 0));
    try std.testing.expectEqual(@as(f64, 45.5), boundedNumber(rotation, 45.5));
    try std.testing.expectEqual(@as(f64, 359.999), boundedNumber(rotation, 359.9995));
    try std.testing.expectEqual(range.spinMax(), boundedNumber(rotation, 360));
    try std.testing.expect(boundedNumber(rotation, 360) < 360);

    const inclusive = try m.parse(a, "{\"id\":\"gap\",\"category\":\"layouts\",\"type\":\"integer\",\"min\":0,\"max\":10}", 1024);
    try std.testing.expectEqual(@as(f64, 10), numericRange(inclusive).spinMax());
    try std.testing.expectEqual(@as(f64, 10), boundedNumber(inclusive, 11));
    const exclusive_integer = try m.parse(a, "{\"id\":\"gap\",\"category\":\"layouts\",\"type\":\"integer\",\"min\":0,\"max_exclusive\":10}", 1024);
    try std.testing.expectEqual(@as(f64, 9), numericRange(exclusive_integer).spinMax());
    try std.testing.expectEqual(@as(u32, 0), numericRange(exclusive_integer).displayDigits());
}
