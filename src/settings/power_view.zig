//! Persistent Power controls; telemetry updates never rebuild editable widgets.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const cairo = @import("cairo1");
const w = @import("libpearl").widgets;
const ui = @import("live_protocol.zig");
const model = @import("../services/power_presentation.zig");
const patch = @import("../config/power_patch.zig");
const Editor = @import("editor.zig").Editor;
const a = std.heap.c_allocator;
const Connection = struct { obj: *object.Object, id: c_ulong };
pub const Control = struct { id: []const u8, widget: *gtk.Widget };
const Binding = struct { view: *View, index: usize };
const profile_names = [_][]const u8{ "power-saver", "balanced", "performance" };
const Action = struct { view: *View, button: *gtk.Button, id: []const u8, spec: ?ui.Control = null, caption: ?*gtk.Label = null };
fn setCaption(action: *Action, text: [*:0]const u8) void {
    if (action.caption) |caption| caption.setText(text) else action.button.setLabel(text);
}
const durations = [_]u32{ 0, 60, 300, 600, 900, 1800, 3600 };

pub const View = struct {
    editor: *Editor,
    window: *gtk.Window,
    lease: u64,
    root: *gtk.Box,
    status: *gtk.Label,
    battery: *gtk.Box,
    percentage: *gtk.Label,
    charge: *gtk.Label,
    estimate: *gtk.Label,
    battery_icon: *gtk.LevelBar,
    charge_row: *gtk.FlowBox = undefined,
    charge_value_row: *gtk.FlowBox = undefined,
    charge_switch: *gtk.Switch = undefined,
    charge_scale: *gtk.Scale = undefined,
    charge_percent: *gtk.Label = undefined,
    charge_wanted: ?u8 = null,
    charge_timer: c_uint = 0,
    charge_deadline: i64 = 0,
    health: *gtk.Label,
    history_label: *gtk.Label,
    chart: *gtk.DrawingArea,
    modes: [3]*gtk.CheckButton = undefined,
    profile_bindings: [3]Binding = undefined,
    profile_wanted: ?usize = null,
    profile_sent: ?usize = null,
    profile_timer: c_uint = 0,
    profile_deadline: i64 = 0,
    mode_detail: *gtk.Label,
    brightness: *gtk.Scale,
    display_picker: *gtk.DropDown = undefined,
    display_signature: u64 = 0,
    percent: *gtk.Label,
    brightness_detail: *gtk.Label,
    dim: *gtk.Switch,
    screensaver: *gtk.DropDown = undefined,
    source_row: *gtk.FlowBox,
    source: *gtk.DropDown,
    timeouts: [4]*gtk.DropDown = undefined,
    time_bindings: [4]Binding = undefined,
    custom: [4]?u32 = @splat(null),
    saver_row: *gtk.FlowBox,
    saver: *gtk.DropDown,
    sleep_status: *gtk.Label,
    actions: [11]Action = undefined,
    action_detail: *gtk.Label,
    action_popover: ?*gtk.Popover = null,
    connections: std.ArrayList(Connection) = .empty,
    controls: std.ArrayList(Control) = .empty,
    arena: std.heap.ArenaAllocator,
    snapshot: model.Snapshot = .{},
    battery_selected: bool = false,
    initialized: bool = false,
    filling: bool = false,
    wanted: ?u8 = null,
    brightness_target: ?u8 = null,
    wanted_generation: u64 = 0,
    timer: c_uint = 0,
    deadline: i64 = 0,

    fn card() *gtk.Box {
        const box = w.column(12);
        box.as(gtk.Widget).addCssClass("power-card");
        return box;
    }
    fn section(self: *View, en: [:0]const u8) *gtk.Box {
        const box = w.column(8);
        box.append(w.label(en, "settings-group-heading").as(gtk.Widget));
        self.root.append(box.as(gtk.Widget));
        return box;
    }
    fn row(host: *gtk.Box, title: [:0]const u8, widget: *gtk.Widget) *gtk.FlowBox {
        return w.formLine(host, title, null, widget);
    }
    fn control(self: *View, id: []const u8, widget: *gtk.Widget) !void {
        try self.controls.append(a, .{ .id = id, .widget = widget });
    }
    fn remember(self: *View, widget: anytype, id: c_ulong) !void {
        try self.connections.append(a, .{ .obj = widget.as(object.Object), .id = id });
    }

    pub fn create(host: *gtk.Box, window: *gtk.Window, editor: *Editor) !*View {
        const self = try a.create(View);
        const root = w.column(16);
        root.as(gtk.Widget).addCssClass("power-view");
        const battery = card();
        battery.as(gtk.Widget).addCssClass("settings-hero");
        const percentage = w.label("", "power-percentage");
        const charge = w.label("", "settings-row-title");
        const estimate = w.label("", "pearl-secondary");
        const health = w.label("", "pearl-secondary");
        const history_label = w.label("", "pearl-secondary");
        const chart = gtk.DrawingArea.new();
        chart.setContentHeight(70);
        chart.as(gtk.Widget).addCssClass("power-chart");
        const battery_icon = gtk.LevelBar.newForInterval(0, 100);
        battery_icon.as(gtk.Widget).addCssClass("power-battery-icon");
        const status = w.label("", "pearl-secondary");
        status.as(gtk.Widget).addCssClass("settings-notice");
        const mode_detail = w.label("", "pearl-secondary");
        const brightness = gtk.Scale.newWithRange(.horizontal, 0, 100, 1);
        brightness.setDrawValue(0);
        brightness.as(gtk.Widget).setHexpand(1);
        const percent = w.label("", null);
        percent.setWrap(0);
        percent.as(gtk.Widget).setHexpand(0);
        const brightness_detail = w.label("", "pearl-secondary");
        const dim = gtk.Switch.new();
        const source = gtk.DropDown.newFromStrings(@ptrCast(&[_]?[*:0]const u8{ @import("i18n").dtr("pearl", "On battery"), @import("i18n").dtr("pearl", "Plugged in"), null }));
        const saver = gtk.DropDown.newFromStrings(@ptrCast(&[_]?[*:0]const u8{ @import("i18n").dtr("pearl", "Off"), @import("i18n").dtr("pearl", "Below 10%"), @import("i18n").dtr("pearl", "Below 20%"), @import("i18n").dtr("pearl", "Below 30%"), null }));
        const sleep_status = w.label("", "pearl-secondary");
        const action_detail = w.label("", "pearl-secondary");
        self.* = .{ .editor = editor, .window = window, .lease = editor.view, .root = root, .status = status, .battery = battery, .percentage = percentage, .charge = charge, .estimate = estimate, .health = health, .history_label = history_label, .chart = chart, .battery_icon = battery_icon, .mode_detail = mode_detail, .brightness = brightness, .percent = percent, .brightness_detail = brightness_detail, .dim = dim, .source = source, .source_row = undefined, .saver = saver, .saver_row = undefined, .sleep_status = sleep_status, .action_detail = action_detail, .arena = .init(a) };
        host.append(root.as(gtk.Widget));
        errdefer {
            self.destroy();
            host.remove(root.as(gtk.Widget));
        }
        root.append(status.as(gtk.Widget));
        root.append(battery.as(gtk.Widget));
        try self.control("power/battery", battery.as(gtk.Widget));
        const battery_layout = w.flow(2);
        battery_layout.setHomogeneous(1);
        const summary = w.column(6);
        const hero = w.row(18);
        battery_icon.as(gtk.Widget).setSizeRequest(100, 32);
        battery_icon.as(gtk.Widget).setValign(.center);
        hero.append(battery_icon.as(gtk.Widget));
        hero.append(percentage.as(gtk.Widget));
        summary.append(hero.as(gtk.Widget));
        summary.append(charge.as(gtk.Widget));
        summary.append(estimate.as(gtk.Widget));
        battery_layout.insert(summary.as(gtk.Widget), -1);
        const history = w.column(8);
        history.append(history_label.as(gtk.Widget));
        history.append(chart.as(gtk.Widget));
        history.append(health.as(gtk.Widget));
        battery_layout.insert(history.as(gtk.Widget), -1);
        battery.append(battery_layout.as(gtk.Widget));
        chart.setDrawFunc(draw, self, null);
        const charge_switch = gtk.Switch.new();
        self.charge_switch = charge_switch;
        self.charge_row = row(battery, @import("i18n").dtr("pearl", "Enable battery charge limit"), charge_switch.as(gtk.Widget));
        const charge_slider = w.row(12);
        const charge_scale = gtk.Scale.newWithRange(.horizontal, 50, 100, 1);
        charge_scale.setDrawValue(0);
        charge_scale.as(gtk.Widget).setHexpand(1);
        self.charge_scale = charge_scale;
        self.charge_percent = w.label("", null);
        self.charge_percent.setWrap(0);
        self.charge_percent.as(gtk.Widget).setHexpand(0);
        charge_slider.append(charge_scale.as(gtk.Widget));
        charge_slider.append(self.charge_percent.as(gtk.Widget));
        self.charge_value_row = row(battery, @import("i18n").dtr("pearl", "Battery charge limit"), charge_slider.as(gtk.Widget));
        // formLine end-aligns controls at natural width; the cap slider needs
        // the remaining row width like the brightness slider gets.
        charge_slider.as(gtk.Widget).setHalign(.fill);
        charge_slider.as(gtk.Widget).setHexpand(1);
        w.name(charge_switch.as(gtk.Widget), @import("i18n").dtr("pearl", "Enable battery charge limit"));
        w.name(charge_scale.as(gtk.Widget), @import("i18n").dtr("pearl", "Battery charge limit"));
        try self.control("power/charge-limit", charge_switch.as(gtk.Widget));
        try self.control("power/charge-limit-value", charge_scale.as(gtk.Widget));
        try self.remember(charge_switch, object.Object.signals.notify.connect(charge_switch.as(object.Object), *View, chargeToggled, self, .{ .detail = "active" }));
        try self.remember(charge_scale, gtk.Range.signals.value_changed.connect(charge_scale.as(gtk.Range), *View, chargeChanged, self, .{}));
        const modes = self.section(@import("i18n").dtr("pearl", "Power mode"));
        const mode_flow = w.row(12);
        mode_flow.setHomogeneous(1);
        const titles = [_][:0]const u8{ @import("i18n").dtr("pearl", "Power saver"), @import("i18n").dtr("pearl", "Balanced"), @import("i18n").dtr("pearl", "Performance") };
        const details = [_][:0]const u8{ @import("i18n").dtr("pearl", "Extend battery life"), @import("i18n").dtr("pearl", "Performance when you need it"), @import("i18n").dtr("pearl", "Prioritize speed") };
        for (0..3) |i| {
            const button = gtk.CheckButton.new();
            if (i > 0) button.setGroup(self.modes[0]);
            const labels = w.column(5);
            const title = w.label(titles[i], "settings-row-title");
            title.setWrap(1);
            const detail = w.label(details[i], "pearl-secondary");
            detail.setWrap(1);
            labels.append(title.as(gtk.Widget));
            labels.append(detail.as(gtk.Widget));
            button.setChild(labels.as(gtk.Widget));
            button.as(gtk.Widget).addCssClass("power-mode");
            button.as(gtk.Widget).setHexpand(1);
            mode_flow.append(button.as(gtk.Widget));
            self.modes[i] = button;
            self.profile_bindings[i] = .{ .view = self, .index = i };
            try self.remember(button, gtk.CheckButton.signals.toggled.connect(button, *Binding, modeChanged, &self.profile_bindings[i], .{}));
            try self.control(([_][]const u8{ "power/power-saver", "power/balanced", "power/performance" })[i], button.as(gtk.Widget));
            w.name(button.as(gtk.Widget), titles[i]);
        }
        modes.append(mode_flow.as(gtk.Widget));
        modes.append(mode_detail.as(gtk.Widget));
        const display = card();
        self.section(@import("i18n").dtr("pearl", "Display")).append(display.as(gtk.Widget));
        const slider = w.row(12);
        slider.append(w.icon("pearl-display-brightness-symbolic").as(gtk.Widget));
        const brightness_label = w.label(@import("i18n").dtr("pearl", "Brightness"), null);
        brightness_label.as(gtk.Widget).setHexpand(0);
        brightness_label.setWrap(0);
        slider.append(brightness_label.as(gtk.Widget));
        slider.append(brightness.as(gtk.Widget));
        slider.append(percent.as(gtk.Widget));
        display.append(slider.as(gtk.Widget));
        display.append(brightness_detail.as(gtk.Widget));
        self.display_picker = gtk.DropDown.new(null, null);
        display.prepend(self.display_picker.as(gtk.Widget));
        w.name(self.display_picker.as(gtk.Widget), @import("i18n").dtr("pearl", "Display"));
        try self.control("power/display", self.display_picker.as(gtk.Widget));
        try self.remember(self.display_picker, object.Object.signals.notify.connect(self.display_picker.as(object.Object), *View, displaySelected, self, .{ .detail = "selected" }));
        _ = w.formLine(display, @import("i18n").dtr("pearl", "Dim screen when inactive"), @import("i18n").dtr("pearl", "Reduce brightness before the screen turns off"), dim.as(gtk.Widget));
        self.screensaver = gtk.DropDown.newFromStrings(@ptrCast(&[_]?[*:0]const u8{ @import("i18n").dtr("pearl", "Off"), @import("i18n").dtr("pearl", "Starfield"), @import("i18n").dtr("pearl", "Matrix"), @import("i18n").dtr("pearl", "Mystify"), @import("i18n").dtr("pearl", "Pipes"), @import("i18n").dtr("pearl", "Qix"), @import("i18n").dtr("pearl", "Maze"), @import("i18n").dtr("pearl", "Life"), @import("i18n").dtr("pearl", "Ocean Fall"), null }));
        _ = w.formLine(display, @import("i18n").dtr("pearl", "Screensaver when inactive"), @import("i18n").dtr("pearl", "Animates the screen at the turn-off timeout instead of blanking it."), self.screensaver.as(gtk.Widget));
        w.name(brightness.as(gtk.Widget), @import("i18n").dtr("pearl", "Brightness"));
        try self.control("power/brightness", brightness.as(gtk.Widget));
        try self.control("power/dim", dim.as(gtk.Widget));
        try self.control("power/screensaver", self.screensaver.as(gtk.Widget));
        try self.remember(brightness, gtk.Range.signals.value_changed.connect(brightness.as(gtk.Range), *View, brightnessChanged, self, .{}));
        try self.remember(dim, object.Object.signals.notify.connect(dim.as(object.Object), *View, dimChanged, self, .{ .detail = "active" }));
        try self.remember(self.screensaver, object.Object.signals.notify.connect(self.screensaver.as(object.Object), *View, screensaverChanged, self, .{ .detail = "selected" }));
        const sleep = card();
        self.section(@import("i18n").dtr("pearl", "Sleep & lock")).append(sleep.as(gtk.Widget));
        self.source_row = row(sleep, @import("i18n").dtr("pearl", "Settings for"), source.as(gtk.Widget));
        try self.control("power/source", source.as(gtk.Widget));
        try self.remember(source, object.Object.signals.notify.connect(source.as(object.Object), *View, sourceChanged, self, .{ .detail = "selected" }));
        const timeout_labels = [_][:0]const u8{ @import("i18n").dtr("pearl", "Turn screen off after"), @import("i18n").dtr("pearl", "Lock after"), @import("i18n").dtr("pearl", "Suspend after"), @import("i18n").dtr("pearl", "Turn display off during screensaver") };
        const timeout_ids = [_][]const u8{ "power/screen-off", "power/lock-after", "power/suspend-after", "power/panel-off" };
        for (0..4) |i| {
            self.timeouts[i] = gtk.DropDown.newFromStrings(@ptrCast(&[_]?[*:0]const u8{ @import("i18n").dtr("pearl", "Never"), @import("i18n").dtr("pearl", "1 minute"), @import("i18n").dtr("pearl", "5 minutes"), @import("i18n").dtr("pearl", "10 minutes"), @import("i18n").dtr("pearl", "15 minutes"), @import("i18n").dtr("pearl", "30 minutes"), @import("i18n").dtr("pearl", "1 hour"), @import("i18n").dtr("pearl", "Custom"), null }));
            self.time_bindings[i] = .{ .view = self, .index = i };
            _ = row(sleep, timeout_labels[i], self.timeouts[i].as(gtk.Widget));
            try self.control(timeout_ids[i], self.timeouts[i].as(gtk.Widget));
            try self.remember(self.timeouts[i], object.Object.signals.notify.connect(self.timeouts[i].as(object.Object), *Binding, timeoutChanged, &self.time_bindings[i], .{ .detail = "selected" }));
        }
        self.saver_row = row(sleep, @import("i18n").dtr("pearl", "Automatic power saver"), saver.as(gtk.Widget));
        try self.control("power/automatic-saver", saver.as(gtk.Widget));
        try self.remember(saver, object.Object.signals.notify.connect(saver.as(object.Object), *View, saverChanged, self, .{ .detail = "selected" }));
        sleep.append(sleep_status.as(gtk.Widget));
        const actions = card();
        self.section(@import("i18n").dtr("pearl", "Session")).append(actions.as(gtk.Widget));
        // Natural-width row: hidden confirmation buttons collapse instead of
        // leaving stretched empty cells like the homogeneous flow did.
        const action_flow = w.row(8);
        const tiles = w.flow(3);
        tiles.setColumnSpacing(8);
        tiles.setRowSpacing(8);
        tiles.as(gtk.Widget).setHalign(.start);
        const more = gtk.MenuButton.new();
        more.as(gtk.Widget).setHexpand(0);
        more.setChild(w.sessionContent("pearl-power-symbolic", @import("i18n").dtr("pearl", "More")).box.as(gtk.Widget));
        if (more.as(gtk.Widget).getFirstChild()) |inner| inner.addCssClass("settings-session-tile");
        const popover = gtk.Popover.new();
        const menu = w.column(2);
        popover.setChild(menu.as(gtk.Widget));
        more.setPopover(popover);
        self.action_popover = popover;
        for ([_][]const u8{ "lock", "suspend", "hibernate", "logout", "inhibit", "shutdown", "reboot", "confirm", "cancel", "power-cancel", "power-confirm" }, 0..) |id, i| {
            const tile: ?w.SessionTile = if (i == 0) w.sessionTile("pearl-system-lock-screen-symbolic", "") else if (i == 1) w.sessionTile("pearl-sleep-symbolic", "") else null;
            const item: ?w.MenuItem = if (i >= 2 and i < 7) w.menuItem(([_][*:0]const u8{ "pearl-weather-snow-symbolic", "pearl-system-log-out-symbolic", "pearl-display-brightness-symbolic", "pearl-system-shutdown-symbolic", "pearl-system-reboot-symbolic" })[i - 2], "") else null;
            const button = if (tile) |t| t.button else if (item) |m| m.button else w.wrappingButton("");
            if (tile != null) button.as(gtk.Widget).setHexpand(0);
            self.actions[i] = .{ .view = self, .button = button, .id = id, .caption = if (tile) |t| t.caption else if (item) |m| m.label else null };
            if (i < 2) tiles.insert(button.as(gtk.Widget), -1) else if (i >= 7) action_flow.append(button.as(gtk.Widget)) else menu.append(button.as(gtk.Widget));
            try self.remember(button, gtk.Button.signals.clicked.connect(button, *Action, actionClicked, &self.actions[i], .{}));
            try self.control(([_][]const u8{ "session/lock", "session/suspend", "session/hibernate", "session/logout", "session/inhibit", "session/shutdown", "session/reboot", "session/confirm", "session/cancel", "session/power-cancel", "session/power-confirm" })[i], button.as(gtk.Widget));
        }
        tiles.insert(more.as(gtk.Widget), -1);
        actions.append(tiles.as(gtk.Widget));
        actions.append(action_flow.as(gtk.Widget));
        actions.append(action_detail.as(gtk.Widget));
        try self.control("session/more", more.as(gtk.Widget));
        return self;
    }
    pub fn cancel(self: *View) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.timer = 0;
        self.wanted = null;
        self.brightness_target = null;
        self.cancelCharge();
        self.cancelProfile();
    }
    fn cancelProfile(self: *View) void {
        if (self.profile_timer != 0) _ = glib.Source.remove(self.profile_timer);
        self.profile_timer = 0;
        self.profile_wanted = null;
        self.profile_sent = null;
    }
    fn cancelCharge(self: *View) void {
        if (self.charge_timer != 0) _ = glib.Source.remove(self.charge_timer);
        self.charge_timer = 0;
        self.charge_wanted = null;
    }
    pub fn destroy(self: *View) void {
        self.cancel();
        self.chart.setDrawFunc(null, null, null);
        for (self.connections.items) |c| object.signalHandlerDisconnect(c.obj, c.id);
        self.connections.deinit(a);
        self.controls.deinit(a);
        self.arena.deinit();
        a.destroy(self);
    }
    fn visibility(self: *View, widget: *gtk.Widget, visible: bool) void {
        if (!visible) if (self.window.getFocus()) |focus| if (focus == widget or focus.isAncestor(widget) != 0) {
            _ = self.modes[1].as(gtk.Widget).grabFocus();
        };
        widget.setVisible(@intFromBool(visible));
    }
    pub fn update(self: *View, snapshot: model.Snapshot, rows: []const ui.Row) void {
        self.filling = true;
        defer self.filling = false;
        var next = std.heap.ArenaAllocator.init(a);
        const alloc = next.allocator();
        const encoded = std.json.Stringify.valueAlloc(alloc, snapshot, .{}) catch {
            next.deinit();
            return;
        };
        const copied = std.json.parseFromSliceLeaky(model.Snapshot, alloc, encoded, .{}) catch {
            next.deinit();
            return;
        };
        self.arena.deinit();
        self.arena = next;
        self.snapshot = copied;
        const s = self.snapshot;
        if (!self.initialized) self.battery_selected = s.battery_present and s.on_battery;
        if (!s.battery_present) self.battery_selected = false;
        self.initialized = true;
        self.visibility(self.battery.as(gtk.Widget), s.battery_present);
        self.visibility(self.source_row.as(gtk.Widget), s.battery_present);
        self.visibility(self.saver_row.as(gtk.Widget), s.battery_present);
        const charge_visible = s.battery_present and s.charge_limit_supported;
        self.visibility(self.charge_row.as(gtk.Widget), charge_visible);
        self.visibility(self.charge_value_row.as(gtk.Widget), charge_visible);
        self.charge_switch.setActive(@intFromBool(s.charge_limit_enabled));
        self.charge_switch.as(gtk.Widget).setSensitive(@intFromBool(!s.charge_limit_pending));
        if (self.charge_wanted == null and !s.charge_limit_pending) self.charge_scale.as(gtk.Range).setValue(@floatFromInt(s.charge_limit));
        // Stay sensitive while a write is pending: insensitivity would drop
        // keyboard focus mid-drag, like the brightness slider avoids.
        self.charge_scale.as(gtk.Widget).setSensitive(@intFromBool(s.charge_limit_enabled));
        var charge_buf: [16]u8 = undefined;
        self.charge_percent.setText(std.mem.printSentinel(&charge_buf, "{d:.0}%", .{self.charge_scale.as(gtk.Range).getValue()}, 0) catch "");
        var buf: [512]u8 = undefined;
        self.percentage.setText(if (s.percentage) |n| std.mem.printSentinel(&buf, "{d:.0}%", .{n}, 0) catch "" else @import("i18n").dtr("pearl", "Charge unavailable"));
        self.battery_icon.setValue(s.percentage orelse 0);
        self.battery_icon.as(gtk.Widget).setVisible(@intFromBool(s.percentage != null));
        self.charge.setText(switch (s.state) {
            1 => @import("i18n").dtr("pearl", "Charging"),
            2 => @import("i18n").dtr("pearl", "On battery"),
            4 => @import("i18n").dtr("pearl", "Fully charged"),
            else => @import("i18n").dtr("pearl", "Battery"),
        });
        self.estimate.setText(if (s.estimate > 0) (if (s.state == 1) @import("i18n").fmt(&buf, "About {d} h {d} min until full", .{ @divTrunc(s.estimate, 3600), @divTrunc(@mod(s.estimate, 3600), 60) }) else @import("i18n").fmt(&buf, "About {d} h {d} min remaining", .{ @divTrunc(s.estimate, 3600), @divTrunc(@mod(s.estimate, 3600), 60) })) else "");
        self.health.setText(if (s.health) |n| @import("i18n").fmt(&buf, "Battery health: {s} ({d:.0}%)", .{ if (n >= 80) @import("i18n").dtr("pearl", "Good") else @import("i18n").dtr("pearl", "Reduced"), n }) else @import("i18n").dtr("pearl", "Battery health unavailable"));
        const span = if (s.history.len > 1) s.history[s.history.len - 1].seconds - s.history[0].seconds else 0;
        self.history_label.setText(if (span >= 60) @import("i18n").fmt(&buf, "Last {d} minutes · this session", .{@divTrunc(span, 60)}) else @import("i18n").dtr("pearl", "Collecting battery history…"));
        w.name(self.chart.as(gtk.Widget), self.history_label.getText());
        self.chart.as(gtk.Widget).queueDraw();
        self.showProfile();
        for (self.modes, 0..) |mode, i| {
            // Stay sensitive while a mode is applied, to keep the keyboard focus.
            mode.as(gtk.Widget).setSensitive(@intFromBool(s.profiles[i]));
            mode.as(gtk.Widget).setTooltipText(if (s.profiles[i]) null else @import("i18n").dtr("pearl", "This power mode is unavailable"));
        }
        self.mode_detail.setText(alloc.dupeSentinel(u8, if (s.profile_pending) @import("i18n").dtr("pearl", "Applying power mode…") else s.degraded, 0) catch "");
        self.mode_detail.as(gtk.Widget).setVisible(@intFromBool(s.profile_pending or s.degraded.len > 0));
        var display_hash = std.hash.Wyhash.init(0);
        for (s.displays) |d| {
            display_hash.update(d.id);
            display_hash.update(d.name);
        }
        if (display_hash.final() != self.display_signature) {
            const names = gtk.StringList.new(null);
            defer names.unref();
            for (s.displays) |d| names.append(alloc.dupeSentinel(u8, d.name, 0) catch "");
            self.display_picker.setModel(names.as(@import("gio2").ListModel));
            self.display_signature = display_hash.final();
        }
        for (s.displays, 0..) |d, i| if (std.mem.eql(u8, d.id, s.selected_display)) {
            self.display_picker.setSelected(@intCast(i));
        };
        const generation = std.fmt.parseInt(u64, s.brightness_generation, 10) catch 0;
        if (self.brightness_target != null and generation != self.wanted_generation) self.cancel();
        if (self.brightness_target) |target| {
            if (glib.getMonotonicTime() > self.deadline or (self.wanted == null and !s.brightness_pending and self.editor.live_command == null and s.brightness == target)) self.brightness_target = null;
        }
        if (self.brightness_target == null and self.wanted == null and !s.brightness_pending and self.editor.live_command == null) self.brightness.as(gtk.Range).setValue(@floatFromInt(s.brightness));
        self.brightness.as(gtk.Widget).setSensitive(@intFromBool(s.brightness_available));
        self.percent.setText(std.mem.printSentinel(&buf, "{d:.0}%", .{self.brightness.as(gtk.Range).getValue()}, 0) catch "");
        self.brightness_detail.setText(if (s.brightness_available) "" else @import("i18n").dtr("pearl", "Brightness control is unavailable for this display"));
        var detail: []const u8 = if (s.brightness_available) "" else @import("i18n").dtr("pearl", "Brightness control is unavailable for this display");
        for (s.displays) |d| if (std.mem.eql(u8, d.id, s.selected_display)) {
            if (d.reason.len != 0) detail = d.reason;
        };
        self.brightness_detail.setText(alloc.dupeSentinel(u8, detail, 0) catch "");
        self.brightness_detail.as(gtk.Widget).setVisible(@intFromBool(detail.len != 0));
        self.source.setSelected(if (self.battery_selected) 0 else 1);
        self.updateSettings();
        for (&self.actions) |*action| {
            action.spec = null;
            action.button.as(gtk.Widget).setVisible(0);
        }
        for (rows) |r| if (std.mem.eql(u8, r.id, "session")) {
            self.action_detail.setText(alloc.dupeSentinel(u8, r.detail, 0) catch "");
            self.action_detail.as(gtk.Widget).setVisible(@intFromBool(r.detail.len > 0));
            for (r.controls) |spec| for (&self.actions) |*action| if (std.mem.eql(u8, action.id, spec.id) or (std.mem.eql(u8, action.id, "inhibit") and std.mem.eql(u8, spec.id, "uninhibit"))) {
                const params = alloc.dupe(u8, spec.params) catch continue;
                action.spec = spec;
                action.spec.?.params = params;
                setCaption(action, alloc.dupeSentinel(u8, self.actionLabel(spec), 0) catch "");
                action.button.as(gtk.Widget).setVisible(1);
                action.button.as(gtk.Widget).setSensitive(@intFromBool(spec.enabled));
                if (spec.op == .@"power.action") {
                    const confirmation = std.json.parseFromSliceLeaky(struct { confirmation: ?[]const u8 = null, cancel: bool = false }, alloc, params, .{ .ignore_unknown_fields = true }) catch continue;
                    if (confirmation.confirmation != null and !confirmation.cancel) {
                        const confirm = &self.actions[10];
                        confirm.spec = action.spec;
                        confirm.button.setLabel(alloc.dupeSentinel(u8, self.actionLabel(spec), 0) catch "");
                        confirm.button.as(gtk.Widget).setVisible(1);
                        confirm.button.as(gtk.Widget).setSensitive(@intFromBool(spec.enabled));
                        action.button.as(gtk.Widget).setVisible(0);
                    }
                }
                break;
            };
        };
        for (self.actions[0..2]) |action| action.button.as(gtk.Widget).getParent().?.setVisible(action.button.as(gtk.Widget).getVisible());
        var pending = false;
        for (self.actions[7..]) |action| pending = pending or action.button.as(gtk.Widget).getVisible() != 0;
        self.actions[7].button.as(gtk.Widget).getParent().?.setVisible(@intFromBool(pending));
        const message = if (s.saving) @import("i18n").dtr("pearl", "Saving power settings…") else if (s.error_message.len > 0) s.error_message else if (!s.available) @import("i18n").dtr("pearl", "Battery service unavailable") else "";
        self.status.setText(alloc.dupeSentinel(u8, message, 0) catch "");
        self.status.as(gtk.Widget).setVisible(@intFromBool(message.len > 0));
    }
    fn updateSettings(self: *View) void {
        const s = self.snapshot;
        const timers = if (self.battery_selected) s.config.battery else s.config.ac;
        self.dim.setActive(@intFromBool(timers.dim));
        self.dim.as(gtk.Widget).setSensitive(@intFromBool(!s.saving and s.brightness_available and s.display_power_available and s.idle_available));
        self.screensaver.setSelected(@backingInt(s.config.screensaver));
        self.screensaver.as(gtk.Widget).setSensitive(@intFromBool(!s.saving and s.idle_available));
        for ([_]u32{ timers.screen_off_seconds, timers.lock_seconds, timers.suspend_seconds, timers.panel_off_seconds }, 0..) |seconds, i| {
            var index: u32 = durations.len;
            for (durations, 0..) |duration, j| if (seconds == duration) {
                index = @intCast(j);
                break;
            };
            if (self.custom[i] == null or (index == durations.len and self.custom[i].? != seconds)) {
                self.custom[i] = seconds;
                var buffer: [80]u8 = undefined;
                const label = @import("i18n").fmt(&buffer, "Custom: {d} seconds", .{seconds});
                const labels = [_]?[*:0]const u8{ @import("i18n").dtr("pearl", "Never"), @import("i18n").dtr("pearl", "1 minute"), @import("i18n").dtr("pearl", "5 minutes"), @import("i18n").dtr("pearl", "10 minutes"), @import("i18n").dtr("pearl", "15 minutes"), @import("i18n").dtr("pearl", "30 minutes"), @import("i18n").dtr("pearl", "1 hour"), label, null };
                const strings = gtk.StringList.new(@ptrCast(&labels));
                self.timeouts[i].setModel(strings.as(gio.ListModel));
                strings.unref();
            }
            self.timeouts[i].setSelected(index);
            const needs_power = i == 0 or i == 3;
            const usable = !s.saving and s.idle_available and (!needs_power or s.display_power_available) and (i != 3 or s.config.screensaver != .off);
            self.timeouts[i].as(gtk.Widget).setSensitive(@intFromBool(usable));
        }
        self.saver.setSelected(s.config.automatic_saver / 10);
        self.saver.as(gtk.Widget).setSensitive(@intFromBool(!s.saving and s.profiles[0]));
        const message = if (!s.idle_available) @import("i18n").dtr("pearl", "Idle notifications unavailable") else if (!s.display_power_available) @import("i18n").dtr("pearl", "Screen power control unavailable") else if (timers.suspend_seconds > 0 and timers.lock_seconds == 0) @import("i18n").dtr("pearl", "Suspend needs a lock timeout first.") else "";
        self.sleep_status.setText(message);
        self.sleep_status.as(gtk.Widget).setVisible(@intFromBool(message.len > 0));
    }
    fn send(self: *View, op: ui.Op, value: anytype) bool {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const params = std.json.parseFromSliceLeaky(std.json.Value, alloc, std.json.Stringify.valueAlloc(alloc, value, .{}) catch return false, .{}) catch return false;
        self.editor.liveAction(op, params) catch |err| {
            self.editor.error_code.set(@errorName(err));
            return false;
        };
        self.editor.error_code = .{};
        return true;
    }
    fn save(self: *View, field: patch.Field, value: u32) void {
        if (self.filling) return;
        _ = self.send(.@"power.settings", .{ .revision = self.snapshot.revision, .source = if (self.battery_selected) patch.Source.battery else patch.Source.ac, .field = field, .value = value });
        // Keep observed committed values until the backend acknowledges the save.
        self.filling = true;
        defer self.filling = false;
        self.updateSettings();
    }
    fn modeChanged(button: *gtk.CheckButton, binding: *Binding) callconv(.c) void {
        const self = binding.view;
        if (self.filling or button.getActive() == 0) return;
        self.profile_wanted = binding.index;
        self.profile_deadline = glib.getMonotonicTime() + 5_000_000;
        self.showProfile();
        if (self.profile_timer != 0) _ = glib.Source.remove(self.profile_timer) else if (dispatchProfile(self) == 0) return;
        self.profile_timer = glib.timeoutAdd(80, dispatchProfile, self);
    }
    fn showProfile(self: *View) void {
        const filling = self.filling;
        self.filling = true;
        defer self.filling = filling;
        const profile = if (self.profile_wanted) |index| profile_names[index] else self.snapshot.profile;
        for (self.modes, profile_names) |mode, name| {
            const active = std.mem.eql(u8, profile, name);
            mode.setActive(@intFromBool(active));
            if (active) mode.as(gtk.Widget).addCssClass("power-selected") else mode.as(gtk.Widget).removeCssClass("power-selected");
        }
    }
    fn dispatchProfile(data: ?*anyopaque) callconv(.c) c_int {
        const self: *View = @ptrCast(@alignCast(data.?));
        if (self.sendProfile()) return 1;
        self.profile_timer = 0;
        self.profile_wanted = null;
        self.profile_sent = null;
        self.showProfile();
        return 0;
    }
    /// Whether the wanted mode still has to be sent or confirmed.
    fn sendProfile(self: *View) bool {
        const wanted = self.profile_wanted orelse return false;
        if (!self.editor.online or self.editor.suspended or self.editor.state.locked or self.editor.view != self.lease or self.editor.target.page != .power or glib.getMonotonicTime() > self.profile_deadline) return false;
        if (self.editor.live_command != null or self.snapshot.profile_pending) return true;
        const err = self.editor.error_code.slice();
        if (self.profile_sent != null and err.len > 0 and !std.mem.eql(u8, err, "Busy")) return false;
        if (self.profile_sent == null or self.profile_sent.? == wanted) {
            if (std.mem.eql(u8, self.snapshot.profile, profile_names[wanted])) return false;
            if (self.profile_sent != null) return true;
        }
        if (!self.send(.@"profile.set", .{ .generation = self.snapshot.profile_generation, .profile = profile_names[wanted] })) return std.mem.eql(u8, self.editor.error_code.slice(), "Busy");
        self.profile_sent = wanted;
        return true;
    }
    fn sourceChanged(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (self.filling) return;
        self.battery_selected = self.snapshot.battery_present and self.source.getSelected() == 0;
        self.filling = true;
        defer self.filling = false;
        self.updateSettings();
    }
    fn dimChanged(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        self.save(.dim, @intFromBool(self.dim.getActive() != 0));
    }
    fn chargeToggled(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (self.filling) return;
        self.cancelCharge();
        _ = self.send(.@"charge-limit.set", .{ .generation = self.snapshot.charge_limit_generation, .enabled = self.charge_switch.getActive() != 0, .percent = @as(u8, @intFromFloat(self.charge_scale.as(gtk.Range).getValue())) });
    }
    fn chargeChanged(range: *gtk.Range, self: *View) callconv(.c) void {
        if (self.filling) return;
        self.charge_wanted = @intFromFloat(range.getValue());
        self.charge_deadline = glib.getMonotonicTime() + 5_000_000;
        var buffer: [16]u8 = undefined;
        self.charge_percent.setText(std.mem.printSentinel(&buffer, "{d}%", .{self.charge_wanted.?}, 0) catch "");
        if (self.charge_timer == 0) self.charge_timer = glib.timeoutAdd(80, dispatchCharge, self);
    }
    fn dispatchCharge(data: ?*anyopaque) callconv(.c) c_int {
        const self: *View = @ptrCast(@alignCast(data.?));
        if (!self.editor.online or self.editor.suspended or self.editor.state.locked or self.editor.view != self.lease or self.editor.target.page != .power or glib.getMonotonicTime() > self.charge_deadline) {
            self.charge_timer = 0;
            self.charge_wanted = null;
            return 0;
        }
        if (self.editor.live_command != null or self.snapshot.charge_limit_pending) return 1;
        // Rejections arrive as operation receipts, not as send failures, so
        // keep polling until the snapshot confirms the wanted cap.
        const err = self.editor.error_code.slice();
        if (err.len > 0 and !std.mem.eql(u8, err, "Busy")) {
            self.charge_timer = 0;
            self.charge_wanted = null;
            return 0;
        }
        if (self.charge_wanted) |value| {
            if (self.snapshot.charge_limit == value) {
                self.charge_wanted = null;
                self.charge_timer = 0;
                return 0;
            }
            _ = self.send(.@"charge-limit.set", .{ .generation = self.snapshot.charge_limit_generation, .enabled = true, .percent = value });
            return 1;
        }
        self.charge_timer = 0;
        return 0;
    }
    fn saverChanged(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        self.save(.automatic_saver, self.saver.getSelected() * 10);
    }
    fn screensaverChanged(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        self.save(.screensaver, self.screensaver.getSelected());
    }
    fn lockingField(index: usize) @import("../config/power_patch.zig").Field {
        return switch (index) {
            0 => .screen_off_seconds,
            1 => .lock_seconds,
            2 => .suspend_seconds,
            else => .panel_off_seconds,
        };
    }
    fn timeoutChanged(_: *object.Object, _: *object.ParamSpec, b: *Binding) callconv(.c) void {
        const index = b.view.timeouts[b.index].getSelected();
        if (index >= durations.len) return;
        b.view.save(lockingField(b.index), durations[index]);
    }
    fn displaySelected(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (self.filling) return;
        const index = self.display_picker.getSelected();
        if (index >= self.snapshot.displays.len) return;
        self.cancel();
        _ = self.send(.@"brightness.set", .{ .generation = self.snapshot.brightness_generation, .target = self.snapshot.displays[index].id });
    }
    fn brightnessChanged(range: *gtk.Range, self: *View) callconv(.c) void {
        if (self.filling) return;
        self.wanted = @intFromFloat(range.getValue());
        self.brightness_target = self.wanted;
        self.wanted_generation = std.fmt.parseInt(u64, self.snapshot.brightness_generation, 10) catch return;
        self.deadline = glib.getMonotonicTime() + 5_000_000;
        var buffer: [16]u8 = undefined;
        self.percent.setText(std.mem.printSentinel(&buffer, "{d}%", .{self.wanted.?}, 0) catch "");
        if (self.timer == 0) self.timer = glib.timeoutAdd(80, dispatch, self);
    }
    fn dispatch(data: ?*anyopaque) callconv(.c) c_int {
        const self: *View = @ptrCast(@alignCast(data.?));
        if (!self.editor.online or self.editor.suspended or self.editor.state.locked or self.editor.view != self.lease or self.editor.target.page != .power or glib.getMonotonicTime() > self.deadline) {
            self.timer = 0;
            self.wanted = null;
            return 0;
        }
        if (self.editor.live_command != null) return 1;
        if (self.wanted) |value| {
            if (!self.send(.@"brightness.set", .{ .generation = @import("editor_protocol.zig").num(self.wanted_generation), .percent = value, .target = self.snapshot.selected_display }) and std.mem.eql(u8, self.editor.error_code.slice(), "Busy")) return 1;
        }
        self.wanted = null;
        self.timer = 0;
        return 0;
    }
    fn actionClicked(_: *gtk.Button, action: *Action) callconv(.c) void {
        const spec = action.spec orelse return;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const params = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), spec.params, .{}) catch return;
        action.view.editor.liveAction(spec.op, params) catch |err| {
            action.view.editor.error_code.set(@errorName(err));
        };
        if (action.view.action_popover) |popover| popover.popdown();
    }
    fn actionLabel(_: *const View, spec: ui.Control) []const u8 {
        return spec.label;
    }
    fn draw(area: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *View = @ptrCast(@alignCast(data.?));
        const points = self.snapshot.history;
        var color: gdk.RGBA = undefined;
        area.as(gtk.Widget).getColor(&color);
        const wide: f64 = @floatFromInt(width);
        const tall: f64 = @floatFromInt(height);
        cr.setSourceRgba(color.f_red, color.f_green, color.f_blue, 0.2);
        cr.setLineWidth(1);
        for ([_]f64{ 0, 0.5, 1 }) |fraction| {
            cr.moveTo(0, 2 + fraction * (tall - 4));
            cr.lineTo(wide, 2 + fraction * (tall - 4));
        }
        cr.stroke();
        if (points.len < 2) return;
        const span = @max(60, points[points.len - 1].seconds - points[0].seconds);
        cr.setSourceRgba(color.f_red, color.f_green, color.f_blue, 1);
        cr.setLineWidth(2);
        for (points, 0..) |point, i| {
            const x = 2 + @as(f64, @floatFromInt(point.seconds - points[0].seconds)) / @as(f64, @floatFromInt(span)) * (wide - 4);
            const y = 2 + (1 - point.percent / 100) * (tall - 4);
            if (i == 0 or point.seconds - points[i - 1].seconds > 300) cr.moveTo(x, y) else cr.lineTo(x, y);
        }
        cr.stroke();
    }
};
