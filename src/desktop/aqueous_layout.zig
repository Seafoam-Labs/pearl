//! Shared native presentation around the existing Aqueous editors.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const object = @import("gobject2");
const cairo = @import("cairo1");
const m = @import("../config/aqueous_model.zig");
pub const map = @import("../config/aqueous_presentation.zig");
const w = @import("libpearl").widgets;
pub const Action = enum { refresh, validate, rebase, appearance };
pub const Control = struct { id: []const u8, widget: *gtk.Widget };
pub const Section = struct {
    state: *State,
    id: map.Group,
    box: *gtk.Box,
    body: *gtk.Box,
    button: ?*gtk.ToggleButton = null,
    arrow: ?*gtk.Image = null,
    fn changed(button: *gtk.ToggleButton, self: *Section) callconv(.c) void {
        const active = button.getActive() != 0;
        if (!self.state.filtering) self.state.expanded[@backingInt(self.id)] = active;
        self.body.as(gtk.Widget).setVisible(@intFromBool(active));
        self.arrow.?.setFromIconName(if (active) "pan-down-symbolic" else "pan-end-symbolic");
        button.as(gtk.Accessible).updateState(.expanded, @as(c_int, @intFromBool(active)), @as(c_int, -1));
    }
    pub fn reveal(self: *Section) void {
        if (self.button) |b| b.setActive(1);
    }
};
pub const State = struct {
    expanded: [map.count]bool = @splat(false),
    sections: [map.count]?*Section = @splat(null),
    controls: std.ArrayList(Control) = .empty,
    previews: [2]?*gtk.DrawingArea = .{ null, null },
    preview_revision: ?u64 = null,
    preview_labels: [2]?*gtk.Label = .{ null, null },
    search: [256:0]u8 = @splat(0),
    search_entry: ?*gtk.Entry = null,
    search_result: ?*gtk.Label = null,
    status: ?*gtk.Label = null,
    actions: [3]?*gtk.Button = .{ null, null, null },
    raw_source: c_uint = 0,
    filtering: bool = false,
    pub fn clear(self: *State) void {
        for (self.previews) |p| if (p) |preview| preview.setDrawFunc(null, null, null);
        self.sections = @splat(null);
        self.controls = .empty;
        self.previews = .{ null, null };
        self.preview_revision = null;
        self.preview_labels = .{ null, null };
        self.search_entry = null;
        self.search_result = null;
        self.status = null;
        self.actions = .{ null, null, null };
    }
};
pub fn For(comptime View: type) type {
    return struct {
        const Callback = struct { view: *View, action: Action };
        const Preview = struct { view: *View, layout: bool };
        const Choices = struct {
            dropdown: *gtk.DropDown,
            /// Indexed like the dropdown's options.
            buttons: []*gtk.ToggleButton,
            /// Option indices in display order, for keyboard movement.
            order: []usize,
            fn changed(button: *gtk.ToggleButton, self: *Choices) callconv(.c) void {
                if (button.getActive() == 0) return;
                for (self.buttons, 0..) |item, i| if (item == button) {
                    self.dropdown.setSelected(@intCast(i));
                    break;
                };
            }
            fn key(_: *gtk.EventControllerKey, code: c_uint, _: c_uint, modifiers: gdk.ModifierType, self: *Choices) callconv(.c) c_int {
                if (modifiers.control_mask or modifiers.alt_mask or modifiers.super_mask) return 0;
                const current: usize = self.dropdown.getSelected();
                var at: usize = 0;
                for (self.order, 0..) |index, i| if (index == current) {
                    at = i;
                    break;
                };
                const n = self.order.len;
                const next = switch (code) {
                    gdk.KEY_Left, gdk.KEY_Up => (at + n - 1) % n,
                    gdk.KEY_Right, gdk.KEY_Down => (at + 1) % n,
                    gdk.KEY_Home => 0,
                    gdk.KEY_End => n - 1,
                    else => return 0,
                };
                const button = self.buttons[self.order[next]];
                button.setActive(1);
                _ = button.as(gtk.Widget).grabFocus();
                return 1;
            }
        };
        /// The hidden dropdown holds the value; the toggles only select in it.
        pub fn choices(view: *View, row: *gtk.Box, dropdown: *gtk.DropDown, field: m.Value) !*gtk.Widget {
            const alloc = view.arena.allocator();
            const diagram = @import("../ui/components/layout_diagram.zig");
            const options = m.list(m.get(field, "options"));
            const field_id = m.str(m.get(field, "id"));
            const data = try alloc.create(Choices);
            data.* = .{ .dropdown = dropdown, .buttons = try alloc.alloc(*gtk.ToggleButton, options.len), .order = try alloc.alloc(usize, options.len) };
            const placed = try alloc.alloc(bool, options.len);
            @memset(placed, false);
            const box = w.column(0);
            box.as(gtk.Widget).addCssClass("settings-layout-choices");
            var count: usize = 0;
            var first: ?*gtk.ToggleButton = null;
            var pairs: ?*gtk.FlowBox = null;
            for (0..diagram.groups.len + 1) |g| {
                const flow = diagram.gallery();
                const start = count;
                if (g < diagram.groups.len) {
                    for (diagram.groups[g].names) |known| for (options, 0..) |option, i| if (!placed[i] and std.mem.eql(u8, known, m.str(option))) {
                        data.order[count] = i;
                        placed[i] = true;
                        count += 1;
                    };
                } else for (0..options.len) |i| if (!placed[i]) {
                    data.order[count] = i;
                    placed[i] = true;
                    count += 1;
                };
                for (data.order[start..count]) |i| {
                    const name = m.str(options[i]);
                    const button = gtk.ToggleButton.new();
                    const caption = view.readable(map.optionLabel(field_id, name));
                    diagram.option(name, caption, button.as(gtk.Button));
                    // Flat keeps the card control fill off the option.
                    button.as(gtk.Widget).addCssClass("flat");
                    w.name(button.as(gtk.Widget), caption);
                    if (first) |leader| button.setGroup(leader) else first = button;
                    data.buttons[i] = button;
                    flow.insert(button.as(gtk.Widget), -1);
                    try view.layout.controls.append(alloc, .{ .id = try std.fmt.allocPrint(alloc, "aqueous.layout.{s}", .{name}), .widget = button.as(gtk.Widget) });
                }
                const shown = count - start;
                if (shown == 0) continue;
                if (g == diagram.groups.len) {
                    box.append(flow.as(gtk.Widget));
                    continue;
                }
                const section = w.column(0);
                section.append(w.label(@import("i18n").tr(diagram.groups[g].title), "settings-layout-group").as(gtk.Widget));
                section.append(flow.as(gtk.Widget));
                if (shown > 3) {
                    box.append(section.as(gtk.Widget));
                    continue;
                }
                flow.setMaxChildrenPerLine(@intCast(shown));
                if (pairs == null) {
                    pairs = w.flow(2);
                    pairs.?.setColumnSpacing(24);
                    pairs.?.setRowSpacing(0);
                    pairs.?.as(gtk.Widget).addCssClass("settings-layout-pairs");
                    box.append(pairs.?.as(gtk.Widget));
                }
                pairs.?.insert(section.as(gtk.Widget), -1);
            }
            data.buttons[dropdown.getSelected()].setActive(1);
            for (data.buttons) |button| view.form_signals.add(button.as(object.Object), gtk.ToggleButton.signals.toggled.connect(button, *Choices, Choices.changed, data, .{}));
            const keys = gtk.EventControllerKey.new();
            keys.as(gtk.EventController).setPropagationPhase(.capture);
            view.form_signals.add(keys.as(object.Object), gtk.EventControllerKey.signals.key_pressed.connect(keys, *Choices, Choices.key, data, .{}));
            box.as(gtk.Widget).addController(keys.as(gtk.EventController));
            dropdown.as(gtk.Widget).setVisible(0);
            row.append(dropdown.as(gtk.Widget));
            return box.as(gtk.Widget);
        }
        fn title(_: *View, id: map.Group) [:0]const u8 {
            const spec = map.spec(id);
            return @import("i18n").tr(spec.en);
        }
        fn hasExternalAccessibilityHost(view: *View) bool {
            return view.accessibility_host != null or view.screen_reader_host != null;
        }
        fn legacyAccessibility(view: *View) bool {
            return !hasExternalAccessibilityHost(view);
        }
        fn effectiveGroup(view: *View, field: m.Value) map.Group {
            const id = map.group(field);
            // With no external host, retain the former single Accessibility
            // card in Aqueous Appearance, including fields added by new helpers.
            if (legacyAccessibility(view) and map.isAccessibilityGroup(id)) return .accessibility;
            return id;
        }
        fn groupPage(view: *View, id: map.Group) []const u8 {
            if (!map.isAccessibilityGroup(id)) return map.spec(id).page;
            if (legacyAccessibility(view)) return "appearance";
            if (id == .screen_reader) {
                if (view.screen_reader_host != null) return "screen_reader";
                // Preserve the old single external host when only the
                // Colorblind host was mounted.
                if (view.accessibility_host != null) return "accessibility";
                return "appearance";
            }
            if (id == .accessibility) {
                if (view.accessibility_host != null) return "accessibility";
                return "appearance";
            }
            // Unknown accessibility fields use any available external host as
            // a visible fallback, or the legacy Appearance card with no hosts.
            if (view.accessibility_host != null) return "accessibility";
            if (view.screen_reader_host != null) return "screen_reader";
            return "appearance";
        }
        /// The physical host category used while building the current layout.
        pub fn renderPage(view: *View, field: m.Value) []const u8 {
            return groupPage(view, effectiveGroup(view, field));
        }
        pub fn isExternalPage(view: *View, page_name: []const u8) bool {
            return (std.mem.eql(u8, page_name, "accessibility") and view.accessibility_host != null) or
                (std.mem.eql(u8, page_name, "screen_reader") and view.screen_reader_host != null);
        }
        /// The logical Settings route for issue and search reveal. Both external
        /// Accessibility cards deliberately share Route.accessibility.
        pub fn page(view: *View, field: m.Value) []const u8 {
            const destination = renderPage(view, field);
            if (isExternalPage(view, destination)) return "accessibility";
            return destination;
        }
        fn isExternalHost(view: *View, host: *gtk.Box) bool {
            return (view.accessibility_host != null and view.accessibility_host.? == host) or
                (view.screen_reader_host != null and view.screen_reader_host.? == host);
        }
        pub fn group(view: *View, host: *gtk.Box, id: map.Group) !*gtk.Box {
            if (view.layout.sections[@backingInt(id)]) |s| return s.body;
            // The Settings page owns the outer card, heading and status rows.
            // External hosts are field bodies, not nested Aqueous cards.
            if (isExternalHost(view, host)) {
                const external = try view.arena.allocator().create(Section);
                external.* = .{ .state = &view.layout, .id = id, .box = host, .body = host };
                view.layout.sections[@backingInt(id)] = external;
                return host;
            }
            const spec = map.spec(id);
            const s = try view.arena.allocator().create(Section);
            const box = w.column(12);
            box.as(gtk.Widget).addCssClass("settings-card");
            box.as(gtk.Widget).addCssClass("aqueous-card");
            // `outer` holds heading and card, so search hides both.
            const outer = if (spec.collapsed) box else w.column(8);
            if (spec.collapsed) w.appendStacked(host, outer.as(gtk.Widget)) else host.append(outer.as(gtk.Widget));
            const body = w.column(12);
            s.* = .{ .state = &view.layout, .id = id, .box = outer, .body = body };
            view.layout.sections[@backingInt(id)] = s;
            const heading = w.column(4);
            heading.append(w.label(title(view, id), if (spec.collapsed) "pearl-section-title" else "settings-group-heading").as(gtk.Widget));
            if (spec.detail_en.len > 0) heading.append(w.label(@import("i18n").tr(spec.detail_en), "pearl-secondary").as(gtk.Widget));
            if (spec.collapsed) {
                box.as(gtk.Widget).addCssClass("aqueous-collapsible");
                body.as(gtk.Widget).addCssClass("settings-section-body");
                const toggle = gtk.ToggleButton.new();
                toggle.as(gtk.Widget).addCssClass("aqueous-disclosure");
                toggle.as(gtk.Widget).addCssClass("settings-disclosure-toggle");
                toggle.as(gtk.Widget).addCssClass("flat");
                const row = w.row(12);
                row.append(heading.as(gtk.Widget));
                const arrow = gtk.Image.newFromIconName("pan-end-symbolic");
                arrow.as(gtk.Widget).setValign(.center);
                row.append(arrow.as(gtk.Widget));
                toggle.as(gtk.Button).setChild(row.as(gtk.Widget));
                w.name(toggle.as(gtk.Widget), title(view, id));
                s.button = toggle;
                s.arrow = arrow;
                box.append(toggle.as(gtk.Widget));
                body.as(gtk.Widget).setVisible(0);
                view.form_signals.add(toggle.as(object.Object), gtk.ToggleButton.signals.toggled.connect(toggle, *Section, Section.changed, s, .{}));
                toggle.as(gtk.Accessible).updateState(.expanded, @as(c_int, 0), @as(c_int, -1));
                toggle.setActive(@intFromBool(view.layout.expanded[@backingInt(id)]));
                try view.layout.controls.append(view.arena.allocator(), .{ .id = try std.fmt.allocPrint(view.arena.allocator(), "aqueous.section.{s}", .{@tagName(id)}), .widget = toggle.as(gtk.Widget) });
            } else {
                outer.append(heading.as(gtk.Widget));
                outer.append(box.as(gtk.Widget));
            }
            box.append(body.as(gtk.Widget));
            return body;
        }
        pub fn render(view: *View, host: *gtk.Box, snapshot: m.Value, draft: m.Value, category: []const u8) !void {
            if (std.mem.eql(u8, category, "keybinds")) {
                const search = gtk.Entry.new();
                search.setMaxLength(255);
                search.setPlaceholderText(@import("i18n").dtr("pearl", "Search actions or shortcuts…"));
                search.as(gtk.Editable).setText(&view.layout.search);
                search.as(gtk.Widget).addCssClass("aqueous-search");
                w.name(search.as(gtk.Widget), @import("i18n").dtr("pearl", "Search shortcuts"));
                view.layout.search_entry = search;
                host.append(search.as(gtk.Widget));
                const result = w.label("", "pearl-secondary");
                view.layout.search_result = result;
                host.append(result.as(gtk.Widget));
                view.form_signals.add(search.as(object.Object), gtk.Editable.signals.changed.connect(search.as(gtk.Editable), *View, searched, view, .{}));
                try view.layout.controls.append(view.arena.allocator(), .{ .id = "aqueous.search", .widget = search.as(gtk.Widget) });
            }
            if (std.mem.eql(u8, category, "rules")) {
                const body = try group(view, host, .rules);
                if (view.rules_view == null) view.rules_view = try @import("../settings/window_rules_view.zig").For(View).create(view);
                try view.rules_view.?.render(body, snapshot);
            }
            var scalar_host = host;
            if (std.mem.eql(u8, category, "displays")) {
                if (@import("../config/aqueous_contract.zig").Capabilities.read(snapshot).display_mutations) {
                    try @import("aqueous_display_setup.zig").For(View).render(view, host, snapshot);
                } else try @import("aqueous_displays.zig").render(view, host, snapshot);
                scalar_host = view.display_advanced_box orelse host;
                const sources = try group(view, scalar_host, .display_sources);
                try view.inventory(sources, snapshot, "monitors", "Configured displays (including offline outputs)");
                try view.inventory(sources, snapshot, "live_outputs", "Connected displays and modes");
                if (!@import("../config/aqueous_contract.zig").Capabilities.read(snapshot).display_mutations) {
                    for (m.list(m.get(snapshot, "monitors"))) |monitor| try view.monitorEditor(sources, monitor, false);
                    for (m.list(m.get(snapshot, "live_outputs"))) |monitor| {
                        var configured = false;
                        for (m.list(m.get(snapshot, "monitors"))) |existing| if (std.mem.eql(u8, m.str(m.get(existing, "name")), m.str(m.get(monitor, "name")))) {
                            configured = true;
                            break;
                        };
                        if (!configured) try view.monitorEditor(sources, monitor, true);
                    }
                }
            }
            var decorations_unified = false;
            for (m.list(m.get(snapshot, "fields"))) |field| {
                if (std.mem.eql(u8, m.str(m.get(field, "id")), "decoration.renderer")) decorations_unified = true;
            }
            for (std.enums.values(map.Group)) |id| {
                if (legacyAccessibility(view) and map.isAccessibilityGroup(id) and id != .accessibility) continue;
                if (!std.mem.eql(u8, groupPage(view, id), category)) continue;
                var body: ?*gtk.Box = null;
                if (id == .borders and decorations_unified) {
                    body = try group(view, scalar_host, id);
                    try preview(view, body.?, false);
                    try view.decorationModeEditor(body.?, snapshot, draft);
                }
                for (m.list(m.get(snapshot, "fields"))) |field| {
                    const field_group = effectiveGroup(view, field);
                    if (!std.mem.eql(u8, groupPage(view, field_group), category) or field_group != id) continue;
                    const field_id = m.str(m.get(field, "id"));
                    // The derived "Window decorations" dropdown replaces these
                    // two separate editors; raw config still exposes them.
                    if (decorations_unified and (std.mem.eql(u8, field_id, "decoration.renderer") or std.mem.eql(u8, field_id, "layout.force_ssd"))) continue;
                    if (body == null) {
                        body = try group(view, scalar_host, id);
                        if (id == .borders or id == .spacing) try preview(view, body.?, id == .spacing);
                    }
                    try view.fieldEditor(body.?, field, draft, id);
                }
                if (body == null and !legacyAccessibility(view) and (id == .accessibility or id == .screen_reader)) {
                    body = try group(view, scalar_host, id);
                    body.?.append(w.label(@import("i18n").dtr("pearl", "This Aqueous helper does not expose this setting."), "pearl-secondary").as(gtk.Widget));
                }
                if (id == .borders and body != null) {
                    const link = w.wrappingButton(@import("i18n").dtr("pearl", "Border colors from Pearl Appearance…"));
                    link.as(gtk.Widget).setHalign(.start);
                    body.?.append(link.as(gtk.Widget));
                    const callback = try view.arena.allocator().create(Callback);
                    callback.* = .{ .view = view, .action = .appearance };
                    view.form_signals.add(link.as(object.Object), gtk.Button.signals.clicked.connect(link, *Callback, action, callback, .{}));
                    link.as(gtk.Widget).setSensitive(@intFromBool(view.open_appearance != null));
                    try view.layout.controls.append(view.arena.allocator(), .{ .id = "aqueous.pearl-appearance", .widget = link.as(gtk.Widget) });
                }
            }
            if (std.mem.eql(u8, category, "appearance")) {
                const fonts = try group(view, host, .typography);
                try view.inventory(fonts, view.client.value(), "desktop_typography", "Desktop font synchronization");
                try view.inventory(fonts, view.client.value(), "desktop_cursor", "Desktop cursor synchronization");
            }
            if (std.mem.eql(u8, category, "layouts")) {
                const snap = try group(view, host, .snap);
                try @import("aqueous_snap_layouts.zig").For(View).render(view, snap, snapshot);
                try view.inventory(snap, snapshot, "snap_layouts", "Snap layouts");
                const legacy = try group(view, host, .legacy_zones);
                try @import("aqueous_collections.zig").For(View).render(view, legacy, snapshot, category);
                try view.inventory(legacy, snapshot, "snap_zones", "Snap zones");
            }
            if (std.mem.eql(u8, category, "keybinds")) {
                const custom = try group(view, host, .custom_shortcuts);
                custom.append(w.label(@import("i18n").dtr("pearl", "Recording waits for Aqueous to inhibit shortcuts. Escape cancels."), "pearl-secondary").as(gtk.Widget));
                try @import("aqueous_collections.zig").For(View).render(view, custom, snapshot, category);
                try view.inventory(custom, snapshot, "custom_keybinds", "Custom bindings");
            }
            if (std.mem.eql(u8, category, "rules")) try view.inventory(try group(view, host, .rule_sources), snapshot, "window_rules", "Saved rule inventory");
        }
        pub fn status(view: *View, host: *gtk.Box) !void {
            const body = try group(view, host, .status);
            const text = w.label("", "pearl-secondary");
            text.setSelectable(1);
            body.append(text.as(gtk.Widget));
            view.layout.status = text;
            const actions = w.actionFlow(3);
            body.append(actions.as(gtk.Widget));
            for ([_]Action{ .refresh, .validate, .rebase }, 0..) |kind, i| {
                const button = w.wrappingButton(switch (kind) {
                    .refresh => @import("i18n").dtr("pearl", "Refresh status"),
                    .validate => @import("i18n").dtr("pearl", "Validate draft"),
                    .rebase => @import("i18n").dtr("pearl", "Rebase draft"),
                    else => unreachable,
                });
                actions.insert(button.as(gtk.Widget), -1);
                view.layout.actions[i] = button;
                const callback = try view.arena.allocator().create(Callback);
                callback.* = .{ .view = view, .action = kind };
                view.form_signals.add(button.as(object.Object), gtk.Button.signals.clicked.connect(button, *Callback, action, callback, .{}));
                try view.layout.controls.append(view.arena.allocator(), .{ .id = switch (kind) {
                    .refresh => "aqueous.refresh",
                    .validate => "aqueous.validate",
                    .rebase => "aqueous.rebase",
                    else => unreachable,
                }, .widget = button.as(gtk.Widget) });
            }
        }
        fn action(_: *gtk.Button, callback: *Callback) callconv(.c) void {
            callback.view.perform(callback.action);
        }
        fn searched(input: *gtk.Editable, view: *View) callconv(.c) void {
            const query = std.mem.span(input.getText());
            @memset(&view.layout.search, 0);
            var length = @min(query.len, 255);
            while (length > 0 and !std.unicode.utf8ValidateSlice(query[0..length])) length -= 1;
            @memcpy(view.layout.search[0..length], query[0..length]);
            filter(view);
        }
        pub fn filter(view: *View) void {
            const query = std.mem.sliceTo(&view.layout.search, 0);
            var matches: [map.count]usize = @splat(0);
            var total: usize = 0;
            for (view.editors.items) |editor| {
                if (!std.mem.eql(u8, m.fieldCategory(editor.field), "keybinds")) continue;
                const value = if (object.ext.cast(gtk.Entry, editor.widget)) |entry| std.mem.span(entry.as(gtk.Editable).getText()) else "";
                const visible = map.matches(query, m.str(m.get(editor.field, "id")), m.str(m.get(editor.field, "label")), value);
                if (editor.row) |row| row.as(gtk.Widget).setVisible(@intFromBool(visible));
                if (visible) {
                    matches[@backingInt(editor.group)] += 1;
                    total += 1;
                }
            }
            view.layout.filtering = true;
            defer view.layout.filtering = false;
            for (std.enums.values(map.Group), 0..) |id, i| {
                if (!std.mem.eql(u8, map.spec(id).page, "keybinds") or id == .custom_shortcuts) continue;
                if (view.layout.sections[i]) |s| {
                    s.box.as(gtk.Widget).setVisible(@intFromBool(matches[i] > 0));
                    if (s.button) |button| button.setActive(@intFromBool(if (query.len > 0) matches[i] > 0 else view.layout.expanded[i]));
                }
            }
            if (view.layout.search_result) |label| {
                var buffer: [160]u8 = undefined;
                label.setText(if (total == 0) @import("i18n").dtr("pearl", "No matching shortcuts. Clear the search to see all actions.") else @import("i18n").fmt(&buffer, "{d} matching actions", .{total}));
            }
        }
        fn preview(view: *View, body: *gtk.Box, layout: bool) !void {
            const label = w.label(@import("i18n").dtr("pearl", "Draft illustration · Not applied"), "pearl-secondary");
            body.append(label.as(gtk.Widget));
            const canvas = gtk.DrawingArea.new();
            canvas.setContentHeight(150);
            canvas.as(gtk.Widget).setHexpand(1);
            canvas.as(gtk.Widget).addCssClass("aqueous-preview");
            w.name(canvas.as(gtk.Widget), @import("i18n").dtr("pearl", "Draft illustration"));
            const data = try view.arena.allocator().create(Preview);
            data.* = .{ .view = view, .layout = layout };
            canvas.setDrawFunc(draw, data, null);
            body.append(canvas.as(gtk.Widget));
            view.layout.previews[@intFromBool(layout)] = canvas;
            view.layout.preview_labels[@intFromBool(layout)] = label;
        }
        fn draw(area: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
            const p: *Preview = @ptrCast(@alignCast(data.?));
            const view = p.view;
            var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer arena.deinit();
            const draft = m.parse(arena.allocator(), view.client.draft orelse "{}", m.max_request) catch .null;
            const base = view.client.baseValue();
            var color: gdk.RGBA = undefined;
            area.as(gtk.Widget).getColor(&color);
            const ww: f64 = @floatFromInt(width);
            const hh: f64 = @floatFromInt(height);
            cr.setSourceRgba(color.f_red, color.f_green, color.f_blue, 0.06);
            cr.paint();
            const mode = m.str(map.draftValue(base, draft, "layout.default"));
            const gap = if (p.layout) std.math.clamp(num(map.draftValue(base, draft, "layout.gaps_inner"), 8), 2, 28) else 14;
            const outer = if (p.layout) std.math.clamp(num(map.draftValue(base, draft, "layout.gaps_outer"), 12), 8, 28) else 18;
            const rows = std.mem.eql(u8, mode, "rows");
            const single = std.mem.eql(u8, mode, "monocle");
            const grid = p.layout and std.mem.eql(u8, mode, "grid");
            const split = p.layout and (std.mem.eql(u8, mode, "tile") or std.mem.endsWith(u8, mode, "dwindle"));
            const stack = p.layout and std.mem.eql(u8, mode, "stacking");
            const n: usize = if (p.layout and single) 1 else if (grid) 4 else if (split or stack) 3 else 2;
            for (0..n) |i| {
                const offset: f64 = @floatFromInt(i);
                var rw = if (p.layout and (rows or single)) ww - outer * 2 else (ww - outer * 2 - gap) / 2;
                var rh = if (p.layout and rows) (hh - outer * 2 - gap) / 2 else hh - outer * 2 - (if (p.layout) @as(f64, 0) else 16);
                var x = outer + (if (rows) @as(f64, 0) else offset * (rw + gap));
                var y = outer + (if (p.layout) (if (rows) offset * (rh + gap) else @as(f64, 0)) else offset * 16);
                if (grid or (split and i > 0)) {
                    rh = (hh - outer * 2 - gap) / 2;
                    x = outer + @as(f64, @floatFromInt(if (grid) i % 2 else 1)) * (rw + gap);
                    y = outer + @as(f64, @floatFromInt(if (grid) i / 2 else i - 1)) * (rh + gap);
                }
                if (split and std.mem.eql(u8, mode, "reverse-dwindle")) x = ww - x - rw;
                if (stack) {
                    rw = ww - outer * 2 - 32;
                    rh = hh - outer * 2 - 24;
                    x = outer + offset * 16;
                    y = outer + offset * 12;
                }
                cr.setSourceRgba(color.f_red, color.f_green, color.f_blue, if (i == 0) 0.18 else 0.10);
                cr.rectangle(x, y, rw, rh);
                cr.fill();
                var border = color;
                if (!p.layout) {
                    const value = map.draftValue(base, draft, if (i == 0) "layout.border_focused" else "layout.border_normal");
                    if (value == .string) {
                        if (value.string.len == 10 and std.mem.startsWith(u8, value.string, "0x")) {
                            if (std.fmt.parseInt(u32, value.string[2..], 16)) |argb| {
                                border = .{ .f_red = @as(f32, @floatFromInt((argb >> 16) & 255)) / 255, .f_green = @as(f32, @floatFromInt((argb >> 8) & 255)) / 255, .f_blue = @as(f32, @floatFromInt(argb & 255)) / 255, .f_alpha = @as(f32, @floatFromInt(argb >> 24)) / 255 };
                            } else |_| {}
                        } else {
                            const text = arena.allocator().dupeSentinel(u8, value.string, 0) catch return;
                            _ = border.parse(text);
                        }
                    }
                }
                cr.setSourceRgba(border.f_red, border.f_green, border.f_blue, border.f_alpha);
                cr.setLineWidth(if (p.layout) 1.5 else std.math.clamp(num(map.draftValue(base, draft, "layout.border_width"), 2), 0, 12));
                cr.rectangle(x + 1, y + 1, rw - 2, rh - 2);
                cr.stroke();
                cr.setSourceRgba(color.f_red, color.f_green, color.f_blue, 0.3);
                for (0..3) |line| {
                    if (18 + @as(f64, @floatFromInt(line)) * 12 + 3 > rh - 6) break;
                    cr.rectangle(x + 12, y + 18 + @as(f64, @floatFromInt(line)) * 12, @max(5, (rw - 24) * (if (line == 1) @as(f64, 0.55) else 0.8)), 3);
                    cr.fill();
                }
            }
        }
        fn num(value: m.Value, fallback: f64) f64 {
            return switch (value) {
                .integer => @floatFromInt(value.integer),
                .float => value.float,
                else => fallback,
            };
        }
        pub fn update(view: *View) void {
            if (view.layout.preview_revision == null or view.layout.preview_revision.? != view.client.revision) {
                view.layout.preview_revision = view.client.revision;
                for (view.layout.previews) |p| if (p) |preview_| preview_.as(gtk.Widget).queueDraw();
            }
            for (view.layout.actions) |b| if (b) |button| button.as(gtk.Widget).setSensitive(@intFromBool(view.client.job == null));
            if (view.layout.actions[2]) |button| button.as(gtk.Widget).setSensitive(@intFromBool(view.client.job == null and view.client.draft != null and !view.client.unresolved));
        }
    };
}
