const std = @import("std");
const gtk = @import("gtk4");
const glib = @import("glib2");
const object = @import("gobject2");
const w = @import("../ui/components/widgets.zig");
const Lifecycle = @import("../services/lifecycle.zig").Lifecycle;
const Agent = @import("../services/polkit.zig").Agent;
const a = std.heap.c_allocator;
const focus_state = @import("focus_state.zig");
pub const View = struct {
    service: *Lifecycle,
    power_actions: *@import("services.zig").PowerActions,
    confirmation: ?u64 = null,
    auth: *Agent,
    label: *gtk.Label,
    buttons: [7]*gtk.Button,
    signals: [7]c_ulong,
    rows: [7]Row,
    const Row = struct { view: *View, index: usize };
    const labels = [_][:0]const u8{ "Lock", "Suspend", "Hibernate", "Log out", "Pause automatic idle", "Confirm", "Cancel" };
    /// The idle inhibitor is the Overview's Keep awake tile, not a menu row.
    pub fn create(host: *gtk.Box, service: *Lifecycle, auth: *Agent, power: *@import("../services/power.zig").Power) !*View {
        const self = try a.create(View);
        errdefer a.destroy(self);
        const menu = w.column(2);
        menu.as(gtk.Widget).addCssClass("pearl-session-menu");
        host.append(menu.as(gtk.Widget));
        self.* = .{ .service = service, .auth = auth, .power_actions = undefined, .label = w.label("", "pearl-menu-note"), .buttons = undefined, .signals = undefined, .rows = undefined };
        self.label.setWrap(1);
        menu.append(self.label.as(gtk.Widget));
        const confirm_row = w.row(6);
        confirm_row.as(gtk.Widget).addCssClass("pearl-menu-confirm");
        menu.append(confirm_row.as(gtk.Widget));
        const symbols = [_]?[*:0]const u8{ "pearl-system-lock-screen-symbolic", "pearl-sleep-symbolic", "pearl-weather-snow-symbolic", "pearl-system-log-out-symbolic" };
        const ending = w.column(2);
        for (labels, 0..) |text, i| {
            const button = switch (i) {
                0...2 => w.menuItem(symbols[i], text).button,
                3 => w.menuItem(symbols[i], @import("i18n").dtr("pearl", "Log out…")).button,
                else => w.wrappingButton(text),
            };
            focus_state.tag(button.as(gtk.Widget), "lifecycle:{d}", .{i});
            button.ref();
            self.buttons[i] = button;
            self.rows[i] = .{ .view = self, .index = i };
            self.signals[i] = gtk.Button.signals.clicked.connect(button, *Row, clicked, &self.rows[i], .{});
            switch (i) {
                0...2 => menu.append(button.as(gtk.Widget)),
                3 => ending.append(button.as(gtk.Widget)),
                // Keep awake is the Overview tile; this button stays unparented.
                4 => {
                    _ = button.as(object.Object).refSink();
                    button.unref();
                },
                else => confirm_row.append(button.as(gtk.Widget)),
            }
        }
        errdefer {
            for (self.buttons, self.signals) |button, id| object.signalHandlerDisconnect(button.as(object.Object), id);
            for (self.buttons) |button| button.unref();
        }
        const separator = gtk.Separator.new(.horizontal);
        menu.append(separator.as(gtk.Widget));
        menu.append(w.label(@import("i18n").dtr("pearl", "End this session"), "pearl-menu-caption").as(gtk.Widget));
        menu.append(ending.as(gtk.Widget));
        self.power_actions = try @import("services.zig").PowerActions.createList(ending, power);
        self.update();
        return self;
    }
    pub fn destroy(self: *View) void {
        self.power_actions.destroy();
        for (self.buttons, self.signals) |button, id| object.signalHandlerDisconnect(button.as(object.Object), id);
        for (self.buttons) |button| button.unref();
        if (self.confirmation == self.service.confirmation and self.service.pending != null) self.service.act("cancel", null) catch {};
        a.destroy(self);
    }
    /// Closing the menu drops armed confirmations.
    pub fn dismiss(self: *View) void {
        self.power_actions.confirmation.action = null;
        if (self.confirmation != null and self.confirmation == self.service.confirmation and self.service.pending != null) self.service.act("cancel", null) catch {};
        self.confirmation = null;
        self.update();
    }
    pub fn update(self: *View) void {
        self.power_actions.update();
        const s = self.service;
        // Adopting the confirmation here (rather than from the click handler)
        // keeps destroy() able to cancel a confirmation the pane showed, even
        // though clicks now run after the emission that may close the pane.
        if (s.pending != null) self.confirmation = s.confirmation;
        var buffer: [768]u8 = undefined;
        const text = if (s.pending) |action| std.mem.printSentinel(&buffer, "Confirm {s}? This confirmation expires after 20 seconds.", .{@tagName(action)}, 0) catch "Confirm session action?" else if (s.err) |err| std.mem.printSentinel(&buffer, "{s}", .{err}, 0) catch "Session action failed" else if (self.auth.err) |err| std.mem.printSentinel(&buffer, "{s}", .{err}, 0) catch "Authentication unavailable" else if (s.gate.requesting) "Acquiring native session lock…" else "Pearl lock · Automatic idle follows your AC/battery policy";
        self.label.setText(text);
        // The idle default only restates policy; the menu shows real state.
        self.label.as(gtk.Widget).setVisible(@intFromBool(s.pending != null or s.err != null or self.auth.err != null or s.gate.requesting));
        self.buttons[0].as(gtk.Widget).setSensitive(@intFromBool(s.gate.available and s.lock_supported and !s.gate.requesting));
        self.buttons[1].as(gtk.Widget).setSensitive(@intFromBool(s.gate.active and s.lock_supported and s.can_suspend and s.delay_fd >= 0 and !s.action_busy));
        self.buttons[2].as(gtk.Widget).setSensitive(@intFromBool(s.gate.active and s.lock_supported and s.can_hibernate and s.delay_fd >= 0 and !s.action_busy));
        self.buttons[3].as(gtk.Widget).setSensitive(@intFromBool(s.gate.active and s.gate.available and s.client.capabilities.commands and !s.gate.locked));
        self.buttons[4].setLabel(if (s.idle_held) @import("i18n").dtr("pearl", "Resume automatic idle") else @import("i18n").dtr("pearl", "Pause automatic idle"));
        self.buttons[5].as(gtk.Widget).setVisible(@intFromBool(s.pending != null));
        self.buttons[6].as(gtk.Widget).setVisible(@intFromBool(s.pending != null));
        self.buttons[5].as(gtk.Widget).getParent().?.setVisible(@intFromBool(s.pending != null));
    }
    /// For the Keep awake tile: GTK ignores activate() on the unrealized idle button.
    pub fn toggleIdle(self: *View) void {
        const s = self.service;
        queue(s, if (s.idle_held) "uninhibit" else "inhibit", null);
    }
    fn clicked(_: *gtk.Button, row: *Row) callconv(.c) void {
        const s = row.view.service;
        queue(s, switch (row.index) {
            0 => "lock",
            1 => "suspend",
            2 => "hibernate",
            3 => "logout",
            4 => if (s.idle_held) "uninhibit" else "inhibit",
            5 => "confirm",
            else => "cancel",
        }, if (row.index == 5) s.confirmation else null);
    }
    fn queue(service: *Lifecycle, command: [:0]const u8, confirmation: ?u64) void {
        // A lifecycle action can synchronously destroy this popup from inside
        // the button's own emission: requesting the lock inhibits the bar, and
        // the manager's reaction closes and frees the pane. Running the action
        // from an idle keeps every widget alive until the emission returns, so
        // the lock trigger can never be lost to a freed view.
        const p = a.create(Pending) catch return;
        p.* = .{ .service = service, .command = command, .confirmation = confirmation };
        _ = glib.idleAdd(run, p);
    }
    const Pending = struct { service: *Lifecycle, command: [:0]const u8, confirmation: ?u64 };
    fn run(data: ?*anyopaque) callconv(.c) c_int {
        const p: *Pending = @ptrCast(@alignCast(data.?));
        defer a.destroy(p);
        p.service.act(p.command, p.confirmation) catch {
            p.service.err = "Session action unavailable.";
        };
        p.service.changed(p.service.context);
        return 0;
    }
};
