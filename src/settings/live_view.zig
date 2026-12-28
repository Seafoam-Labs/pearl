//! Normal-window live-service controls and owner-scoped transient prompts.
const std = @import("std");
const gtk = @import("gtk4");
const gio = @import("gio2");
const gdk = @import("gdk4");
const glib = @import("glib2");
const object = @import("gobject2");
const e = @import("../aqueous/entities.zig");
const ui = @import("live_protocol.zig");
const nav = @import("../desktop/settings_navigation.zig");
const Editor = @import("editor.zig").Editor;
const w = @import("libpearl").widgets;
const a = std.heap.c_allocator;
const Prompt = struct { service: []const u8, serial: []const u8, kind: []const u8, title: []const u8, challenge: []const u8, secret: bool, editable: bool };
const Page = struct { kdeconnect: ?ui.KdeConnectPage = null, accessibility: ?ui.ScreenReaderStatus = null, speech: ?ui.SpeechSnapshot = null, power: ?@import("../services/power_presentation.zig").Snapshot = null, sound: ?ui.Sound = null, network: ?@import("../services/network_presentation.zig").Snapshot = null, notification_header: ?ui.Row = null, summary: []const u8, pending: bool, truncated: bool, rows: []const ui.Row, offset: []const u8, next_offset: ?[]const u8 = null, prompt: ?Prompt = null };
const Binding = struct { view: *View, spec: ui.Control, widget: *gtk.Widget, id: []const u8, signal: c_ulong };
pub const View = struct {
    power_view: ?*@import("power_view.zig").View = null,
    sound_view: ?*@import("sound_view.zig").View = null,
    network_view: ?*@import("network_view.zig").View = null,
    kdeconnect_view: ?*@import("kdeconnect_view.zig").View = null,
    network_request: ?struct { action: @import("../services/network_presentation.zig").Action, path: @import("../services/policy.zig").Text(512), generation: u64, view: u64, deadline: i64 } = null,
    network_timer: c_uint = 0,
    editor: *Editor,
    route: nav.Route,
    window: *gtk.Window,
    host: *gtk.Box,
    header_host: ?*gtk.Box = null,
    context: *anyopaque,
    invalidate: *const fn (*anyopaque, nav.Route) void,
    arena: std.heap.ArenaAllocator,
    bindings: std.ArrayList(*Binding) = .empty,
    shown: ?[64]u8 = null,
    filling: bool = false,
    prompt: ?*gtk.Dialog = null,
    secret: ?*gtk.PasswordEntry = null,
    prompt_serial: u64 = 0,
    prompt_service: enum { network, bluetooth } = .network,
    prompt_message: ?*gtk.Label = null,
    next_offset: ?u64 = null,
    offset: u64 = 0,
    /// Output shown by the workspace layout card when there are several.
    layout_output: @import("../services/policy.zig").Text(128) = .{},
    pub fn create(host: *gtk.Box, window: *gtk.Window, editor: *Editor, route: nav.Route, context: *anyopaque, invalidate: *const fn (*anyopaque, nav.Route) void) !*View {
        const self = try a.create(View);
        self.* = .{ .editor = editor, .route = route, .window = window, .host = host, .context = context, .invalidate = invalidate, .arena = .init(a) };
        host.append(w.label(@import("i18n").dtr("pearl", "Loading service state…"), "pearl-secondary").as(gtk.Widget));
        return self;
    }
    fn clear(self: *View) void {
        if (self.power_view) |view| view.destroy();
        self.power_view = null;
        if (self.sound_view) |view| view.destroy();
        self.sound_view = null;
        self.cancelNetworkRequest();
        if (self.network_view) |view| view.destroy();
        self.network_view = null;
        if (self.kdeconnect_view) |view| view.destroy();
        self.kdeconnect_view = null;
        self.invalidate(self.context, self.route);
        // A menu binding has no handler of its own; its choices carry them.
        for (self.bindings.items) |binding| if (binding.signal != 0) object.signalHandlerDisconnect(binding.widget.as(object.Object), binding.signal);
        if (self.header_host) |header| while (header.as(gtk.Widget).getFirstChild()) |child| header.remove(child);
        while (self.host.as(gtk.Widget).getFirstChild()) |child| self.host.remove(child);
        self.bindings.clearRetainingCapacity();
        self.arena.deinit();
        self.arena = .init(a);
    }
    pub fn destroy(self: *View) void {
        self.closePrompt();
        self.clear();
        self.bindings.deinit(a);
        self.arena.deinit();
        a.destroy(self);
    }
    pub fn closePrompt(self: *View) void {
        const restore = self.prompt != null;
        if (self.secret) |entry| entry.as(gtk.Editable).setText("");
        self.secret = null;
        if (self.prompt) |dialog| {
            self.prompt = null;
            dialog.as(gtk.Window).destroy();
            dialog.unref();
        }
        self.prompt_serial = 0;
        self.prompt_message = null;
        if (restore) if (self.network_view) |view| view.restoreFocus();
    }
    pub fn update(self: *View) void {
        if (self.editor.target.page != self.route or !self.editor.online or self.editor.state.locked or self.editor.suspended) {
            if (self.power_view) |view| view.cancel();
            if (self.sound_view) |view| view.cancel();
            self.cancelNetworkRequest();
            self.closePrompt();
            self.shown = null;
            if (self.header_host) |header| header.as(gtk.Widget).setSensitive(0);
            self.host.as(gtk.Widget).setSensitive(0);
            return;
        }
        if (self.header_host) |header| header.as(gtk.Widget).setSensitive(1);
        self.host.as(gtk.Widget).setSensitive(1);
        if (self.editor.needs_snapshot) return;
        const bytes = self.editor.live orelse return;
        const digest = @import("editor_protocol.zig").digest(bytes);
        if (self.shown) |shown| if (std.mem.eql(u8, &shown, &digest)) return;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        const value = std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{}) catch return;
        const data = e.read(Page, alloc, value) catch return;
        self.showPrompt(data.prompt);
        if (self.route == .power) if (data.power) |power| {
            if (self.power_view) |view| if (view.lease != self.editor.view) self.clear();
            if (self.power_view == null) {
                self.clear();
                self.power_view = @import("power_view.zig").View.create(self.host, self.window, self.editor) catch return;
            }
            self.power_view.?.update(power, data.rows);
            self.shown = digest;
            return;
        };
        if (self.route == .sound) if (data.sound) |sound| {
            if (self.sound_view) |view| if (view.lease != self.editor.view) self.clear();
            if (self.sound_view == null) {
                self.clear();
                self.sound_view = @import("sound_view.zig").View.create(self.host, self.window, self.editor) catch return;
            }
            self.sound_view.?.update(sound);
            self.shown = digest;
            return;
        };
        if (self.route == .network) if (data.network) |network| {
            if (self.network_view == null) {
                self.clear();
                self.network_view = @import("network_view.zig").View.create(self.host, false, self, networkRequested) catch return;
            }
            self.network_view.?.update(network);
            self.network_view.?.root.as(gtk.Widget).setSensitive(@intFromBool(self.network_request == null));
            self.shown = digest;
            return;
        };
        if (self.route == .kdeconnect) if (data.kdeconnect) |page| {
            if (self.kdeconnect_view == null) {
                self.clear();
                self.kdeconnect_view = @import("kdeconnect_view.zig").View.create(self.host, self.window, self.editor) catch return;
            }
            self.kdeconnect_view.?.update(page);
            self.shown = digest;
            return;
        };
        var focused: @import("../services/policy.zig").Text(1024) = .{};
        var focused_text: @import("../services/policy.zig").Text(128) = .{};
        var focused_params: ?[64]u8 = null;
        var cursor: c_int = 0;
        if (self.window.getFocus()) |focus| for (self.bindings.items) |binding| {
            if (focus == binding.widget or focus.isAncestor(binding.widget) != 0) {
                focused.set(binding.id);
                if (binding.spec.kind == .number) {
                    const editable = object.ext.cast(gtk.SpinButton, binding.widget).?.as(gtk.Editable);
                    focused_text.set(std.mem.span(editable.getText()));
                    cursor = editable.getPosition();
                    focused_params = @import("editor_protocol.zig").digest(binding.spec.params);
                }
                break;
            }
        };
        self.filling = true;
        defer self.filling = false;
        self.clear();
        self.shown = digest;
        const arena = self.arena.allocator();
        const page = e.read(Page, arena, std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return) catch return;
        self.offset = std.fmt.parseInt(u64, page.offset, 10) catch 0;
        self.next_offset = if (page.next_offset) |offset| std.fmt.parseInt(u64, offset, 10) catch null else null;
        self.host.append(w.label(arena.dupeSentinel(u8, page.summary, 0) catch return, "settings-group-heading").as(gtk.Widget));
        if (page.pending) self.host.append(w.label(@import("i18n").dtr("pearl", "Request in progress…"), "pearl-secondary").as(gtk.Widget));
        if (page.truncated) self.host.append(w.label(@import("i18n").dtr("pearl", "The service reported more items than it can expose. This list is incomplete."), "pearl-secondary").as(gtk.Widget));
        var shown_rows: std.ArrayList(ui.Row) = .empty;
        if (self.header_host != null) if (page.notification_header) |row| shown_rows.append(arena, row) catch return;
        for (page.rows) |row| {
            if (self.header_host != null and page.notification_header != null and std.mem.eql(u8, row.id, "notifications")) continue;
            shown_rows.append(arena, row) catch return;
        }
        var layout_rows: std.ArrayList(ui.Row) = .empty;
        for (shown_rows.items) |row| if (isLayoutRow(row)) layout_rows.append(arena, row) catch return;
        var layout_shown = false;
        var lists: [2]?*gtk.Box = .{ null, null };
        var section: []const u8 = "";
        for (shown_rows.items) |row| {
            if (row.hidden) continue;
            if (!std.mem.eql(u8, row.section, section)) {
                section = row.section;
                lists[0] = null;
                if (section.len > 0) self.host.append(w.label(arena.dupeSentinel(u8, section, 0) catch continue, "settings-group-heading").as(gtk.Widget));
            }
            // Session and workspace layout rows get their own cards.
            if (std.mem.eql(u8, row.id, "session")) {
                self.sessionCard(arena, row) catch {};
                continue;
            }
            if (isLayoutRow(row)) {
                if (!layout_shown) self.layoutCard(arena, layout_rows.items) catch {};
                layout_shown = true;
                continue;
            }
            const line = w.flow(2);
            line.setHomogeneous(0);
            line.setColumnSpacing(16);
            line.setRowSpacing(8);
            line.as(gtk.Widget).addCssClass("settings-form-row");
            line.as(gtk.Widget).addCssClass("settings-live-row");
            const heading = w.column(2);
            heading.as(gtk.Widget).setValign(.center);
            heading.append(w.label(arena.dupeSentinel(u8, row.title, 0) catch continue, "settings-row-title").as(gtk.Widget));
            if (row.detail.len > 0) {
                // Details can be user content, such as notification bodies.
                const detail = w.label(arena.dupeSentinel(u8, row.detail, 0) catch continue, "pearl-secondary");
                detail.as(gtk.Widget).addCssClass("settings-row-description");
                detail.setWrap(1);
                detail.setMaxWidthChars(64);
                heading.append(detail.as(gtk.Widget));
            }
            if (row.icon.len > 0) {
                const titled = w.row(12);
                const glyph = w.icon(arena.dupeSentinel(u8, row.icon, 0) catch continue);
                glyph.as(gtk.Widget).addCssClass("settings-live-row-icon");
                glyph.as(gtk.Widget).setValign(.center);
                titled.append(glyph.as(gtk.Widget));
                titled.append(heading.as(gtk.Widget));
                line.insert(titled.as(gtk.Widget), -1);
            } else line.insert(heading.as(gtk.Widget), -1);
            const actions = w.actionFlow(3);
            // Cap the line at the row's controls: a flow box sizes for its full maximum.
            var icons: usize = 0;
            var shown: usize = 0;
            for (row.controls) |spec| if (!spec.hidden) {
                shown += 1;
                if (spec.icon.len > 0 or spec.kind == .toggle or spec.kind == .menu) icons += 1;
            };
            actions.setMaxChildrenPerLine(@intCast(@max(1, @min(@as(usize, if (icons > 0) 6 else 3), shown))));
            actions.as(gtk.Widget).addCssClass("settings-live-actions");
            actions.as(gtk.Widget).setHalign(.end);
            actions.as(gtk.Widget).setValign(.center);
            for (row.controls) |spec| {
                if (spec.hidden) continue;
                const binding = arena.create(Binding) catch continue;
                const label = w.readable(arena, spec.label);
                const widget = switch (spec.kind) {
                    // Wrapping labels make the flow box reserve word-per-line heights.
                    .button => if (spec.icon.len > 0) w.iconButton(arena.dupeSentinel(u8, spec.icon, 0) catch continue, label).as(gtk.Widget) else gtk.Button.newWithLabel(label).as(gtk.Widget),
                    .number => gtk.SpinButton.newWithRange(spec.min, spec.max, if (std.mem.eql(u8, spec.field, "position")) 1000000 else 1).as(gtk.Widget),
                    .toggle => blk: {
                        const toggle = gtk.Switch.new();
                        toggle.setActive(@intFromBool(spec.value != 0));
                        toggle.as(gtk.Widget).setValign(.center);
                        break :blk toggle.as(gtk.Widget);
                    },
                    .menu => blk: {
                        const menu = gtk.MenuButton.new();
                        menu.setIconName("pearl-view-more-symbolic");
                        menu.as(gtk.Widget).addCssClass("pearl-icon");
                        menu.as(gtk.Widget).setTooltipText(label);
                        const items = w.column(2);
                        for (spec.choices) |choice| {
                            const item = gtk.Button.newWithLabel(w.readable(arena, choice.label));
                            item.as(gtk.Widget).addCssClass("flat");
                            const entry = arena.create(Binding) catch continue;
                            var copy = spec;
                            copy.kind = .button;
                            copy.params = choice.value;
                            entry.* = .{ .view = self, .spec = copy, .widget = item.as(gtk.Widget), .id = std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ row.id, spec.id, choice.label }) catch continue, .signal = 0 };
                            entry.signal = gtk.Button.signals.clicked.connect(item, *Binding, clicked, entry, .{});
                            self.bindings.append(a, entry) catch continue;
                            items.append(item.as(gtk.Widget));
                        }
                        const popover = gtk.Popover.new();
                        popover.setChild(items.as(gtk.Widget));
                        menu.setPopover(popover);
                        break :blk menu.as(gtk.Widget);
                    },
                    .choice => blk: {
                        const names = arena.alloc(?[*:0]const u8, spec.choices.len + 1) catch continue;
                        for (spec.choices, 0..) |choice, i| names[i] = w.readable(arena, choice.label);
                        names[spec.choices.len] = null;
                        break :blk gtk.DropDown.newFromStrings(@ptrCast(names.ptr)).as(gtk.Widget);
                    },
                };
                w.name(widget, arena.dupeSentinel(u8, std.fmt.allocPrint(arena, "{s}: {s}", .{ row.title, label }) catch continue, 0) catch continue);
                widget.setSensitive(@intFromBool(spec.enabled));
                if (spec.kind == .number) object.ext.cast(gtk.SpinButton, widget).?.setValue(spec.value);
                if (spec.kind == .choice) for (spec.choices, 0..) |choice, i| {
                    if ((std.fmt.parseFloat(f64, choice.value) catch -1) == spec.value) object.ext.cast(gtk.DropDown, widget).?.setSelected(@intCast(i));
                };
                binding.* = .{ .view = self, .spec = spec, .widget = widget, .id = std.fmt.allocPrint(arena, "{s}/{s}", .{ row.id, spec.id }) catch continue, .signal = 0 };
                binding.signal = switch (spec.kind) {
                    .button => gtk.Button.signals.clicked.connect(object.ext.cast(gtk.Button, widget).?, *Binding, clicked, binding, .{}),
                    .toggle => object.Object.signals.notify.connect(widget.as(object.Object), *Binding, selected, binding, .{ .detail = "active" }),
                    .menu => 0,
                    .number => gtk.SpinButton.signals.value_changed.connect(object.ext.cast(gtk.SpinButton, widget).?, *Binding, numbered, binding, .{}),
                    .choice => object.Object.signals.notify.connect(widget.as(object.Object), *Binding, selected, binding, .{ .detail = "selected" }),
                };
                self.bindings.append(a, binding) catch {
                    if (binding.signal != 0) object.signalHandlerDisconnect(widget.as(object.Object), binding.signal);
                    continue;
                };
                if (spec.kind == .number or spec.kind == .choice) {
                    const field = w.column(4);
                    field.append(w.label(arena.dupeSentinel(u8, spec.label, 0) catch continue, "pearl-secondary").as(gtk.Widget));
                    field.append(widget);
                    actions.insert(field.as(gtk.Widget), -1);
                } else actions.insert(widget, -1);
            }
            line.insert(actions.as(gtk.Widget), -1);
            const header = std.mem.eql(u8, row.id, "notifications") and self.header_host != null;
            const slot = &lists[@intFromBool(header)];
            if (slot.* == null) {
                const card = w.column(0);
                card.as(gtk.Widget).addCssClass("settings-card");
                card.as(gtk.Widget).addCssClass("settings-live-card");
                (if (header) self.header_host.? else self.host).append(card.as(gtk.Widget));
                slot.* = card;
            }
            slot.*.?.append(line.as(gtk.Widget));
        }
        const pagination = w.row(8);
        const previous = w.wrappingButton(@import("i18n").dtr("pearl", "Previous items"));
        const next = w.wrappingButton(@import("i18n").dtr("pearl", "More items"));
        previous.as(gtk.Widget).setSensitive(@intFromBool(self.offset > 0));
        next.as(gtk.Widget).setSensitive(@intFromBool(self.next_offset != null));
        _ = gtk.Button.signals.clicked.connect(previous, *View, previousClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(next, *View, nextClicked, self, .{});
        pagination.append(previous.as(gtk.Widget));
        pagination.append(next.as(gtk.Widget));
        self.host.append(pagination.as(gtk.Widget));
        pagination.as(gtk.Widget).setVisible(@intFromBool(self.offset > 0 or self.next_offset != null));
        if (focused.len > 0) for (self.bindings.items) |binding| {
            if (std.mem.eql(u8, focused.slice(), binding.id)) {
                if (focused_params) |params| if (binding.spec.kind == .number and std.mem.eql(u8, &params, &@import("editor_protocol.zig").digest(binding.spec.params))) {
                    const editable = object.ext.cast(gtk.SpinButton, binding.widget).?.as(gtk.Editable);
                    editable.setText(focused_text.z());
                    editable.setPosition(cursor);
                };
                _ = binding.widget.grabFocus();
                break;
            }
        };
    }
    /// Keeps the generic card's "<row>: <label>" accessible name for tests and assistive technology.
    fn bindButton(self: *View, arena: std.mem.Allocator, row: ui.Row, spec: ui.Control, button: *gtk.Button) void {
        const label = w.readable(arena, spec.label);
        w.name(button.as(gtk.Widget), arena.dupeSentinel(u8, std.fmt.allocPrint(arena, "{s}: {s}", .{ row.title, label }) catch return, 0) catch return);
        button.as(gtk.Widget).setSensitive(@intFromBool(spec.enabled));
        const binding = arena.create(Binding) catch return;
        binding.* = .{ .view = self, .spec = spec, .widget = button.as(gtk.Widget), .id = std.fmt.allocPrint(arena, "{s}/{s}", .{ row.id, spec.id }) catch return, .signal = 0 };
        binding.signal = gtk.Button.signals.clicked.connect(button, *Binding, clicked, binding, .{});
        self.bindings.append(a, binding) catch object.signalHandlerDisconnect(button.as(object.Object), binding.signal);
    }
    fn sessionCard(self: *View, arena: std.mem.Allocator, row: ui.Row) !void {
        const i18n = @import("i18n");
        const card = w.column(0);
        // Not a settings-card: its control fills would override this card's own.
        card.as(gtk.Widget).addCssClass("settings-session-card");
        card.append(w.label(try arena.dupeSentinel(u8, row.title, 0), "pearl-card-title").as(gtk.Widget));
        card.append(w.label(i18n.dtr("pearl", "Lock the screen, sleep, or end this session."), "pearl-secondary").as(gtk.Widget));
        if (row.detail.len > 0) card.append(w.label(try arena.dupeSentinel(u8, row.detail, 0), "settings-notice").as(gtk.Widget));
        const body = w.flow(2);
        body.setColumnSpacing(28);
        body.setRowSpacing(4);
        body.as(gtk.Widget).addCssClass("settings-session-body");
        const quick = w.flow(3);
        quick.setColumnSpacing(10);
        quick.setRowSpacing(10);
        const ends = w.flow(3);
        ends.setColumnSpacing(10);
        ends.setRowSpacing(10);
        var idle: ?ui.Control = null;
        var power_confirm: ?ui.Control = null;
        var session_confirm: ?ui.Control = null;
        var session_cancel: ?ui.Control = null;
        var power_cancel: ?ui.Control = null;
        for (row.controls) |spec| {
            const id = spec.id;
            if (std.mem.eql(u8, id, "inhibit") or std.mem.eql(u8, id, "uninhibit")) {
                idle = spec;
            } else if (std.mem.eql(u8, id, "confirm")) {
                session_confirm = spec;
            } else if (std.mem.eql(u8, id, "cancel")) {
                session_cancel = spec;
            } else if (std.mem.eql(u8, id, "power-cancel")) {
                power_cancel = spec;
            } else if (std.mem.eql(u8, id, "lock") or std.mem.eql(u8, id, "suspend") or std.mem.eql(u8, id, "hibernate")) {
                const tile = if (std.mem.eql(u8, id, "lock"))
                    w.sessionTile("pearl-system-lock-screen-symbolic", i18n.dtr("pearl", "Lock")).button
                else if (std.mem.eql(u8, id, "suspend"))
                    w.sessionTile("pearl-sleep-symbolic", i18n.dtr("pearl", "Suspend")).button
                else
                    w.sessionTile("pearl-weather-snow-symbolic", i18n.dtr("pearl", "Hibernate")).button;
                self.bindButton(arena, row, spec, tile);
                quick.insert(tile.as(gtk.Widget), -1);
            } else {
                // A pending shutdown or restart arrives as the same control
                // carrying a confirmation serial.
                if (spec.op == .@"power.action") {
                    const parsed = std.json.parseFromSliceLeaky(struct { confirmation: ?std.json.Value = null, cancel: bool = false }, arena, spec.params, .{ .ignore_unknown_fields = true }) catch null;
                    if (parsed) |p| if (p.confirmation != null and !p.cancel) {
                        power_confirm = spec;
                        continue;
                    };
                }
                const tile = if (std.mem.eql(u8, id, "logout"))
                    w.sessionTile("pearl-system-log-out-symbolic", i18n.dtr("pearl", "Log out…")).button
                else if (std.mem.eql(u8, id, "reboot"))
                    w.sessionTile("pearl-system-reboot-symbolic", i18n.dtr("pearl", "Restart…")).button
                else if (std.mem.eql(u8, id, "shutdown"))
                    w.sessionTile("pearl-system-shutdown-symbolic", i18n.dtr("pearl", "Power off…")).button
                else
                    w.sessionTile("pearl-system-log-out-symbolic", w.readable(arena, spec.label)).button;
                tile.as(gtk.Widget).addCssClass("settings-session-end");
                if (!std.mem.eql(u8, id, "logout")) tile.as(gtk.Widget).addCssClass("settings-danger");
                self.bindButton(arena, row, spec, tile);
                ends.insert(tile.as(gtk.Widget), -1);
            }
        }
        const safe = w.column(0);
        safe.append(w.label(i18n.dtr("pearl", "Lock and sleep"), "settings-layout-group").as(gtk.Widget));
        safe.append(quick.as(gtk.Widget));
        body.insert(safe.as(gtk.Widget), -1);
        if (power_confirm != null or session_confirm != null) {
            // Keep the group caption, so the strip lines up with the tiles.
            const group = w.column(0);
            group.append(w.label(i18n.dtr("pearl", "End this session"), "settings-layout-group").as(gtk.Widget));
            // Power and session confirmations can be pending together.
            const strips = w.column(8);
            group.append(strips.as(gtk.Widget));
            ends.as(gtk.Widget).setVisible(0);
            group.append(ends.as(gtk.Widget));
            const pending = [_]struct { spec: ?ui.Control, cancel: ?ui.Control, power: bool }{
                .{ .spec = power_confirm, .cancel = power_cancel, .power = true },
                .{ .spec = session_confirm, .cancel = session_cancel, .power = false },
            };
            for (pending) |item| {
                const spec = item.spec orelse continue;
                const reboot = item.power and std.mem.eql(u8, spec.id, "reboot");
                const confirm = w.row(10);
                confirm.as(gtk.Widget).addCssClass("settings-session-confirm");
                const message = if (reboot)
                    i18n.dtr("pearl", "Restart this computer? Unsaved work in open apps may be lost.")
                else if (item.power)
                    i18n.dtr("pearl", "Power off this computer? Unsaved work in open apps may be lost.")
                else
                    i18n.dtr("pearl", "Confirm the session action. The request expires after 20 seconds.");
                const text = w.label(message, null);
                text.setWrap(1);
                text.as(gtk.Widget).setHexpand(1);
                confirm.append(text.as(gtk.Widget));
                if (item.cancel) |c| {
                    const button = gtk.Button.newWithLabel(i18n.dtr("pearl", "Cancel"));
                    self.bindButton(arena, row, c, button);
                    button.as(gtk.Widget).setValign(.center);
                    confirm.append(button.as(gtk.Widget));
                }
                const go = gtk.Button.newWithLabel(if (reboot) i18n.dtr("pearl", "Restart") else if (item.power) i18n.dtr("pearl", "Power off") else i18n.dtr("pearl", "Confirm"));
                go.as(gtk.Widget).addCssClass("settings-session-go");
                go.as(gtk.Widget).setValign(.center);
                self.bindButton(arena, row, spec, go);
                confirm.append(go.as(gtk.Widget));
                strips.append(confirm.as(gtk.Widget));
            }
            body.insert(group.as(gtk.Widget), -1);
        } else {
            const group = w.column(0);
            group.as(gtk.Widget).addCssClass("settings-session-ends");
            group.append(w.label(i18n.dtr("pearl", "End this session"), "settings-layout-group").as(gtk.Widget));
            group.append(ends.as(gtk.Widget));
            body.insert(group.as(gtk.Widget), -1);
        }
        card.append(body.as(gtk.Widget));
        if (idle) |spec| {
            const line = w.row(14);
            line.as(gtk.Widget).addCssClass("settings-session-awake");
            const text = w.column(2);
            text.as(gtk.Widget).setHexpand(1);
            text.append(w.label(i18n.dtr("pearl", "Keep awake"), "settings-row-title").as(gtk.Widget));
            text.append(w.label(i18n.dtr("pearl", "Pause automatic dimming, locking and sleep until you turn this off."), "pearl-secondary").as(gtk.Widget));
            line.append(text.as(gtk.Widget));
            const toggle = gtk.Switch.new();
            toggle.as(gtk.Widget).setValign(.center);
            // Set the state before connecting, so building never sends it.
            toggle.setActive(@intFromBool(std.mem.eql(u8, spec.id, "uninhibit")));
            w.name(toggle.as(gtk.Widget), try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}: {s}", .{ row.title, w.readable(arena, spec.label) }), 0));
            toggle.as(gtk.Widget).setSensitive(@intFromBool(spec.enabled));
            const binding = try arena.create(Binding);
            // One id for both states keeps focus on the switch across refills.
            binding.* = .{ .view = self, .spec = spec, .widget = toggle.as(gtk.Widget), .id = try std.fmt.allocPrint(arena, "{s}/idle", .{row.id}), .signal = 0 };
            binding.signal = object.Object.signals.notify.connect(toggle.as(object.Object), *Binding, switched, binding, .{ .detail = "active" });
            self.bindings.append(a, binding) catch object.signalHandlerDisconnect(toggle.as(object.Object), binding.signal);
            line.append(toggle.as(gtk.Widget));
            card.append(line.as(gtk.Widget));
        }
        self.host.append(card.as(gtk.Widget));
    }
    fn switched(_: *object.Object, _: *object.ParamSpec, binding: *Binding) callconv(.c) void {
        issue(binding);
    }
    fn isLayoutRow(row: ui.Row) bool {
        for (row.controls) |spec| if (spec.op == .@"layout.set") return true;
        return false;
    }
    fn layoutCard(self: *View, arena: std.mem.Allocator, rows: []const ui.Row) !void {
        const i18n = @import("i18n");
        const card = w.column(0);
        // Not a settings-card: its control fills would override this card's own.
        card.as(gtk.Widget).addCssClass("settings-layout-card");
        const head = w.row(12);
        const title = w.label(i18n.dtr("pearl", "Workspace layout"), "pearl-card-title");
        title.as(gtk.Widget).setHexpand(1);
        head.append(title.as(gtk.Widget));
        const stack = gtk.Stack.new();
        stack.setVhomogeneous(0);
        stack.setTransitionType(.none);
        var shown: usize = 0;
        for (rows, 0..) |row, i| if (std.mem.eql(u8, outputName(row), self.layout_output.slice())) {
            shown = i;
        };
        const outputs = w.row(2);
        outputs.as(gtk.Widget).addCssClass("settings-layout-outputs");
        outputs.as(gtk.Widget).setVisible(@intFromBool(rows.len > 1));
        var first: ?*gtk.ToggleButton = null;
        const refreshes = w.row(0);
        for (rows, 0..) |row, i| {
            const name = try arena.dupeSentinel(u8, outputName(row), 0);
            const page = w.column(0);
            var current: ?[]const u8 = null;
            for (row.controls) |spec| if (spec.op == .@"layout.set" and std.mem.eql(u8, spec.label, row.detail)) {
                current = spec.label;
            };
            // Without a reading the backend explains the card in its detail;
            // anything else (an error) is worth showing.
            if (current == null and row.detail.len > 0 and !std.mem.startsWith(u8, row.detail, "Choose a layout")) page.append(w.label(try arena.dupeSentinel(u8, row.detail, 0), "settings-notice").as(gtk.Widget));
            var placed = std.ArrayList([]const u8).empty;
            var pairs: ?*gtk.FlowBox = null;
            for (@import("../ui/components/layout_diagram.zig").groups) |group| {
                const gallery = @import("../ui/components/layout_diagram.zig").gallery();
                var count: usize = 0;
                for (group.names) |layout_name| for (row.controls) |spec| if (spec.op == .@"layout.set" and std.mem.eql(u8, spec.label, layout_name)) {
                    gallery.insert((try self.layoutOption(arena, row, spec, current)).as(gtk.Widget), -1);
                    try placed.append(arena, spec.label);
                    count += 1;
                };
                if (count == 0) continue;
                const section = w.column(0);
                section.append(w.label(i18n.tr(group.title), "settings-layout-group").as(gtk.Widget));
                section.append(gallery.as(gtk.Widget));
                if (count > 3) {
                    page.append(section.as(gtk.Widget));
                    continue;
                }
                gallery.setMaxChildrenPerLine(@intCast(count));
                if (pairs == null) {
                    pairs = w.flow(2);
                    pairs.?.setColumnSpacing(24);
                    pairs.?.setRowSpacing(0);
                    pairs.?.as(gtk.Widget).addCssClass("settings-layout-pairs");
                    page.append(pairs.?.as(gtk.Widget));
                }
                pairs.?.insert(section.as(gtk.Widget), -1);
            }
            const others = @import("../ui/components/layout_diagram.zig").gallery();
            var extra = false;
            for (row.controls) |spec| if (spec.op == .@"layout.set") {
                for (placed.items) |known| {
                    if (std.mem.eql(u8, known, spec.label)) break;
                } else {
                    others.insert((try self.layoutOption(arena, row, spec, current)).as(gtk.Widget), -1);
                    extra = true;
                }
            };
            if (extra) page.append(others.as(gtk.Widget));
            _ = stack.addNamed(page.as(gtk.Widget), name);
            // A row can lack a layout.get control, so match by pointer, not order.
            var own_refresh: ?*gtk.Widget = null;
            for (row.controls) |spec| if (spec.op == .@"layout.get") {
                const refresh = w.iconButton("pearl-view-refresh-symbolic", i18n.dtr("pearl", "Read the current layout"));
                refresh.as(gtk.Widget).addCssClass("flat");
                refresh.as(gtk.Widget).setValign(.center);
                self.bindButton(arena, row, spec, refresh);
                refresh.as(gtk.Widget).setVisible(@intFromBool(i == shown and own_refresh == null));
                refreshes.append(refresh.as(gtk.Widget));
                if (own_refresh == null) own_refresh = refresh.as(gtk.Widget);
            };
            const toggle = gtk.ToggleButton.newWithLabel(name);
            if (first) |group| toggle.setGroup(group) else first = toggle;
            toggle.setActive(@intFromBool(i == shown));
            const choice = try arena.create(OutputChoice);
            choice.* = .{ .view = self, .stack = stack, .refreshes = refreshes, .refresh = own_refresh, .name = name };
            _ = gtk.ToggleButton.signals.toggled.connect(toggle, *OutputChoice, outputToggled, choice, .{});
            outputs.append(toggle.as(gtk.Widget));
        }
        stack.setVisibleChildName(try arena.dupeSentinel(u8, outputName(rows[shown]), 0));
        head.append(refreshes.as(gtk.Widget));
        card.append(head.as(gtk.Widget));
        card.append(w.label(i18n.dtr("pearl", "How windows arrange on this display's active workspace. Changes take effect immediately."), "pearl-secondary").as(gtk.Widget));
        outputs.as(gtk.Widget).setHalign(.start);
        card.append(outputs.as(gtk.Widget));
        card.append(stack.as(gtk.Widget));
        self.host.append(card.as(gtk.Widget));
    }
    const OutputChoice = struct { view: *View, stack: *gtk.Stack, refreshes: *gtk.Box, refresh: ?*gtk.Widget, name: [:0]const u8 };
    fn outputToggled(toggle: *gtk.ToggleButton, choice: *OutputChoice) callconv(.c) void {
        if (toggle.getActive() == 0) return;
        choice.view.layout_output.set(choice.name);
        choice.stack.setVisibleChildName(choice.name);
        var child = choice.refreshes.as(gtk.Widget).getFirstChild();
        while (child) |widget| : (child = widget.getNextSibling()) widget.setVisible(@intFromBool(widget == choice.refresh));
    }
    /// The backend titles layout rows "<connector> · Workspace layout".
    fn outputName(row: ui.Row) []const u8 {
        return if (std.mem.indexOf(u8, row.title, " · ")) |end| row.title[0..end] else row.title;
    }
    fn layoutOption(self: *View, arena: std.mem.Allocator, row: ui.Row, spec: ui.Control, current: ?[]const u8) !*gtk.Button {
        const button = gtk.Button.new();
        @import("../ui/components/layout_diagram.zig").option(spec.label, w.readable(arena, spec.label), button);
        self.bindButton(arena, row, spec, button);
        if (current) |name| if (std.mem.eql(u8, name, spec.label)) {
            button.as(gtk.Widget).addCssClass("current");
            button.as(gtk.Widget).setTooltipText(@import("i18n").dtr("pearl", "Current layout"));
        };
        return button;
    }
    fn issue(binding: *Binding) void {
        const self = binding.view;
        // Refilling rebuilds widgets, so value-reading controls could sample a
        // stale one; buttons carry static params and must never be dropped, or
        // a Lock click vanishes with the pane rebuilding around it.
        if (self.filling and binding.spec.kind != .button) return;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        var params = std.json.parseFromSliceLeaky(std.json.Value, alloc, binding.spec.params, .{}) catch return;
        switch (binding.spec.kind) {
            .number => {
                const scale: f64 = if (binding.spec.op == .@"media.action" and std.mem.eql(u8, binding.spec.field, "position")) 1_000_000 else 1;
                const value = object.ext.cast(gtk.SpinButton, binding.widget).?.getValue() * scale;
                params.object.put(alloc, binding.spec.field, .{ .integer = @intFromFloat(@min(9007199254740991, @max(-9007199254740991, value))) }) catch return;
            },
            .choice => {
                const index = object.ext.cast(gtk.DropDown, binding.widget).?.getSelected();
                if (index >= binding.spec.choices.len) return;
                const number = std.fmt.parseInt(i64, binding.spec.choices[index].value, 10) catch return;
                params.object.put(alloc, binding.spec.field, .{ .integer = number }) catch return;
            },
            .button, .toggle, .menu => {},
        }
        self.editor.liveAction(binding.spec.op, params) catch |err| {
            self.editor.error_code.set(@errorName(err));
            // A refused toggle goes back to the state it shows, and the next
            // snapshot redraws even when it has not changed.
            if (binding.spec.kind == .toggle) {
                object.signalHandlerBlock(binding.widget.as(object.Object), binding.signal);
                object.ext.cast(gtk.Switch, binding.widget).?.setActive(@intFromBool(binding.spec.value != 0));
                object.signalHandlerUnblock(binding.widget.as(object.Object), binding.signal);
            }
            self.shown = null;
        };
    }
    fn networkRequested(context: *anyopaque, request: @import("network_view.zig").Request) void {
        const self: *View = @ptrCast(@alignCast(context));
        if (self.network_request != null) return;
        if (self.editor.live_command != null) {
            self.network_request = .{ .action = request.action, .path = .{}, .generation = request.generation, .view = self.editor.view, .deadline = glib.getMonotonicTime() + 5_000_000 };
            self.network_request.?.path.set(request.path);
            self.network_timer = glib.timeoutAdd(100, networkDeferred, self);
            if (self.network_view) |view| view.root.as(gtk.Widget).setSensitive(0);
            return;
        }
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        const bytes = std.json.Stringify.valueAlloc(alloc, .{ .generation = @import("editor_protocol.zig").num(request.generation), .path = request.path, .action = @tagName(request.action) }, .{}) catch return;
        const params = std.json.parseFromSliceLeaky(std.json.Value, alloc, if (request.action == .editor) "{}" else bytes, .{}) catch return;
        self.editor.liveAction(if (request.action == .editor) .@"network.editor" else .@"network.action", params) catch |err| {
            self.editor.error_code.set(@errorName(err));
            return;
        };
        self.editor.error_code = .{};
    }
    fn cancelNetworkRequest(self: *View) void {
        if (self.network_timer != 0) _ = glib.Source.remove(self.network_timer);
        self.network_timer = 0;
        self.network_request = null;
    }
    fn networkDeferred(data: ?*anyopaque) callconv(.c) c_int {
        const self: *View = @ptrCast(@alignCast(data.?));
        const request = self.network_request orelse {
            self.network_timer = 0;
            return 0;
        };
        const valid = self.editor.online and !self.editor.suspended and !self.editor.state.locked and self.editor.target.page == .network and self.editor.view == request.view;
        const expired = glib.getMonotonicTime() >= request.deadline;
        if (valid and !expired and self.editor.live_command != null) return 1;
        self.network_request = null;
        self.network_timer = 0;
        if (self.network_view) |view| view.root.as(gtk.Widget).setSensitive(@intFromBool(valid));
        if (valid and !expired) networkRequested(self, .{ .action = request.action, .generation = request.generation, .path = request.path.slice() }) else if (expired) self.editor.error_code.set("Busy");
        return 0;
    }
    fn clicked(_: *gtk.Button, binding: *Binding) callconv(.c) void {
        issue(binding);
    }
    fn numbered(_: *gtk.SpinButton, binding: *Binding) callconv(.c) void {
        issue(binding);
    }
    fn selected(_: *object.Object, _: *object.ParamSpec, binding: *Binding) callconv(.c) void {
        issue(binding);
    }
    fn nextClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        if (self.next_offset) |offset| self.editor.livePage(offset);
    }
    fn previousClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.editor.livePage(self.offset -| 16);
    }
    fn showPrompt(self: *View, value: ?Prompt) void {
        const data = value orelse {
            self.closePrompt();
            return;
        };
        const serial = std.fmt.parseInt(u64, data.serial, 10) catch return;
        if (self.prompt_serial == serial and self.prompt != null) {
            if (self.prompt_message) |label| {
                const text = std.fmt.allocPrintSentinel(a, "{s}\n{s}", .{ data.title, data.challenge }, 0) catch return;
                defer a.free(text);
                label.setText(text);
            }
            return;
        }
        self.closePrompt();
        self.prompt_serial = serial;
        self.prompt_service = if (std.mem.eql(u8, data.service, "network")) .network else .bluetooth;
        const dialog = gtk.Dialog.new();
        _ = dialog.ref();
        self.prompt = dialog;
        dialog.as(gtk.Window).setTitle(if (self.prompt_service == .network) @import("i18n").dtr("pearl", "Network authentication") else @import("i18n").dtr("pearl", "Bluetooth pairing"));
        dialog.as(gtk.Window).setTransientFor(self.window);
        dialog.as(gtk.Window).setModal(1);
        dialog.as(gtk.Window).setDefaultSize(420, 220);
        const content = dialog.getContentArea();
        content.as(gtk.Widget).setMarginStart(20);
        content.as(gtk.Widget).setMarginEnd(20);
        content.as(gtk.Widget).setMarginTop(20);
        content.as(gtk.Widget).setMarginBottom(20);
        const text = std.fmt.allocPrintSentinel(a, "{s}\n{s}", .{ data.title, data.challenge }, 0) catch return;
        defer a.free(text);
        self.prompt_message = w.label(text, null);
        content.append(self.prompt_message.?.as(gtk.Widget));
        if (data.secret) {
            const entry = gtk.PasswordEntry.new();
            entry.setShowPeekIcon(1);
            self.secret = entry;
            _ = gtk.PasswordEntry.signals.activate.connect(entry, *View, passwordActivated, self, .{});
            w.name(entry.as(gtk.Widget), @import("i18n").dtr("pearl", "Password, PIN or passkey"));
            content.append(entry.as(gtk.Widget));
        }
        _ = dialog.addButton("Cancel", @backingInt(gtk.ResponseType.cancel));
        if (data.editable) _ = dialog.addButton(if (self.prompt_service == .network) @import("i18n").dtr("pearl", "Connect") else "Confirm", @backingInt(gtk.ResponseType.accept));
        _ = gtk.Dialog.signals.response.connect(dialog, *View, answered, self, .{});
        dialog.as(gtk.Window).present();
        if (self.secret) |entry| _ = entry.as(gtk.Widget).grabFocus();
    }
    fn passwordActivated(_: *gtk.PasswordEntry, self: *View) callconv(.c) void {
        if (self.prompt) |dialog| dialog.response(@backingInt(gtk.ResponseType.accept));
    }
    fn answered(_: *gtk.Dialog, response: c_int, self: *View) callconv(.c) void {
        var memory: [32768]u8 = undefined;
        defer std.crypto.secureZero(u8, &memory);
        var scratch = std.heap.FixedBufferAllocator.init(&memory);
        const alloc = scratch.allocator();
        const text = if (self.secret) |entry| std.mem.span(entry.as(gtk.Editable).getText()) else "";
        if (text.len > 1024) {
            if (self.prompt_message) |label| label.setText(@import("i18n").dtr("pearl", "The answer is too long. Please try again."));
            if (self.secret) |entry| entry.as(gtk.Editable).setText("");
            return;
        }
        const serial = self.prompt_serial;
        const encoded = std.json.Stringify.valueAlloc(alloc, .{ .service = self.prompt_service, .prompt = @import("editor_protocol.zig").num(serial), .accept = response == @backingInt(gtk.ResponseType.accept), .text = text }, .{}) catch return;
        defer std.crypto.secureZero(u8, encoded);
        const params = std.json.parseFromSliceLeaky(std.json.Value, alloc, encoded, .{}) catch return;
        self.editor.liveAction(.@"prompt.answer", params) catch |err| {
            self.editor.error_code.set(@errorName(err));
            if (self.prompt_message) |label| label.setText(@import("i18n").dtr("pearl", "The answer could not be sent. Please try again."));
            if (self.secret) |entry| entry.as(gtk.Editable).setText("");
            return;
        };
        self.closePrompt();
        self.shown = null;
    }
};
pub fn launchNetworkEditor(window: *gtk.Window) !void {
    const app = @import("giounix2").DesktopAppInfo.new("nm-connection-editor.desktop") orelse return error.NetworkEditorMissing;
    defer app.unref();
    const context = window.as(gtk.Widget).getDisplay().getAppLaunchContext();
    defer context.unref();
    var err: ?*glib.Error = null;
    defer if (err) |value| value.free();
    if (app.as(gio.AppInfo).launch(null, context.as(gio.AppLaunchContext), &err) == 0) return error.NetworkEditorLaunchFailed;
}
