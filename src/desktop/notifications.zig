//! Retained notification cards: actions never borrow an evictable model record.
const std = @import("std");
const gtk = @import("gtk4");
const glib = @import("glib2");
const w = @import("../ui/components/widgets.zig");
const service = @import("../services/notifications.zig");
const tr = @import("text.zig").tr;
const log = std.log.scoped(.desktop);
const a = std.heap.c_allocator;
const Action = struct { view: *View, id: u32 = 0, key: service.policy.Action = .{}, button: *gtk.Button, dismiss: bool = false };
const Card = struct { view: *View, icon: *gtk.Image, box: *gtk.Box, header: *gtk.Label, title: *gtk.Label, body: *gtk.Label, progress: *gtk.ProgressBar, actions: [9]Action = undefined, id: u32 = 0 };
pub const View = struct {
    probe_focus: ?*gtk.Widget = null,
    service: *service.Notifications,
    host: *gtk.Box,
    toast: bool,
    revision: u64 = std.math.maxInt(u64),
    rows: [64]Card = undefined,
    count: usize = 0,
    display_limit: usize = 3,
    dnd: ?*gtk.Button = null,
    empty: ?*gtk.Label = null,
    pub fn create(host: *gtk.Box, notifications: *service.Notifications, toast: bool) !*View {
        const self = try a.create(View);
        self.* = .{ .host = host, .service = notifications, .toast = toast };
        var content = host;
        if (!toast) {
            host.append(w.label(@import("i18n").dtr("pearl", "Notifications"), "pearl-card-title").as(gtk.Widget));
            const controls = w.row(8);
            const dnd = gtk.Button.newWithLabel("");
            self.dnd = dnd;
            _ = gtk.Button.signals.clicked.connect(dnd, *View, toggleDnd, self, .{});
            controls.append(dnd.as(gtk.Widget));
            const clear = w.iconButton("pearl-edit-clear-all-symbolic", @import("i18n").dtr("pearl", "Clear history"));
            _ = gtk.Button.signals.clicked.connect(clear, *View, clearHistory, self, .{});
            controls.append(clear.as(gtk.Widget));
            host.append(controls.as(gtk.Widget));
            self.empty = w.label("", "pearl-secondary");
            host.append(self.empty.?.as(gtk.Widget));
            const scroll = gtk.ScrolledWindow.new();
            scroll.setPolicy(.never, .automatic);
            scroll.as(gtk.Widget).setVexpand(1);
            content = w.column(12);
            scroll.setChild(content.as(gtk.Widget));
            host.append(scroll.as(gtk.Widget));
        }
        self.count = if (toast) 3 else 64;
        for (self.rows[0..self.count]) |*row| {
            const box = w.card();
            box.setSpacing(8);
            box.as(gtk.Widget).addCssClass("pearl-notification-card");
            const header = w.label("", "pearl-secondary");
            const title = w.label("", "pearl-card-title");
            const body = w.label("", null);
            title.setLines(2);
            title.setEllipsize(.end);
            body.setLines(if (toast) 3 else 6);
            body.setEllipsize(.end);
            body.setMaxWidthChars(48);
            const heading = w.row(8);
            const icon = w.icon("pearl-notifications-symbolic");
            heading.append(icon.as(gtk.Widget));
            heading.append(header.as(gtk.Widget));
            box.append(heading.as(gtk.Widget));
            box.append(title.as(gtk.Widget));
            box.append(body.as(gtk.Widget));
            const progress = gtk.ProgressBar.new();
            progress.as(gtk.Widget).addCssClass("pearl-notification-progress");
            progress.as(gtk.Widget).setVisible(0);
            box.append(progress.as(gtk.Widget));
            row.* = .{ .view = self, .icon = icon, .box = box, .header = header, .title = title, .body = body, .progress = progress };
            // Pressing the card itself is the reserved action's activation route; a child
            // button claims its own sequence, so a pill press never reaches here.
            const press = gtk.GestureClick.new();
            press.as(gtk.GestureSingle).setButton(1);
            _ = gtk.GestureClick.signals.released.connect(press, *Card, activate, row, .{});
            box.as(gtk.Widget).addController(press.as(gtk.EventController));
            const buttons = w.flow(3);
            for (&row.actions, 0..) |*action, i| {
                const button = gtk.Button.newWithLabel(if (i == 8) @import("i18n").dtr("pearl", "Dismiss") else "");
                action.* = .{ .view = self, .button = button, .dismiss = i == 8 };
                _ = gtk.Button.signals.clicked.connect(button, *Action, clicked, action, .{});
                buttons.insert(button.as(gtk.Widget), -1);
            }
            box.append(buttons.as(gtk.Widget));
            content.append(box.as(gtk.Widget));
            box.as(gtk.Widget).setVisible(0);
        }
        self.update();
        return self;
    }
    pub fn probe(self: *View, window: *gtk.Window) void {
        const focus = window.getFocus();
        if (focus == self.probe_focus) return;
        self.probe_focus = focus;
        if (self.dnd) |button| if (focus == button.as(gtk.Widget)) {
            log.info("event=session-focus target=dnd", .{});
            return;
        };
        for (self.rows[0..self.count]) |*row| for (&row.actions) |*action| if (focus == action.button.as(gtk.Widget)) {
            log.info("event=session-focus target=notification-{s}", .{if (action.dismiss) "dismiss" else "action"});
            return;
        };
        log.info("event=session-focus target=other", .{});
    }
    pub fn destroy(self: *View) void {
        a.destroy(self);
    }
    pub fn update(self: *View) void {
        const model = &self.service.model;
        if (self.dnd) |button| button.setLabel(if (model.dnd) @import("i18n").dtr("pearl", "Do not disturb · On") else @import("i18n").dtr("pearl", "Do not disturb · Off"));
        if (self.empty) |label| label.setText(if (!self.service.available) @import("i18n").dtr("pearl", "Another notification service is active.") else "");
        if (self.revision == model.serial) return;
        self.revision = model.serial;
        var records: [64]*service.policy.Record = undefined;
        var count: usize = 0;
        for (&model.records) |*r| if (r.id != 0 and (!self.toast or r.toast_until > glib.getMonotonicTime()) and !model.locked) {
            records[count] = r;
            count += 1;
        };
        std.mem.sort(*service.policy.Record, records[0..count], {}, newer);
        // Keep application groups adjacent, with the newest group first.
        if (!self.toast) {
            var grouped: [64]*service.policy.Record = undefined;
            var used: [64]bool = @splat(false);
            var n: usize = 0;
            for (records[0..count], 0..) |r, i| {
                if (used[i]) continue;
                for (records[0..count], 0..) |other, j| if (!used[j] and std.mem.eql(u8, r.app.slice(), other.app.slice())) {
                    grouped[n] = other;
                    n += 1;
                    used[j] = true;
                };
            }
            records = grouped;
        }
        for (self.rows[0..self.count], 0..) |*row, i| {
            const visible = i < count and (!self.toast or i < self.display_limit);
            row.box.as(gtk.Widget).setVisible(@intFromBool(visible));
            if (!visible) continue;
            const r = records[i];
            row.id = r.id;
            row.box.as(gtk.Widget).setCursorFromName(if (r.active and r.default_key.len != 0) "pointer" else null);
            if (self.service.imageFor(r.id)) |image| row.icon.setFromPixbuf(image) else row.icon.setFromIconName(if (r.icon.len > 0) r.icon.z() else "pearl-notifications-symbolic");
            row.header.setText(if (r.app.len == 0) @import("i18n").dtr("pearl", "Application") else r.app.z());
            row.title.setText(r.summary.z());
            row.body.setText(r.body.z());
            row.body.as(gtk.Widget).setVisible(@intFromBool(r.body.len != 0));
            if (r.progress) |value| {
                row.progress.as(gtk.Widget).setVisible(1);
                if (value < 0) {
                    // Unknown total: a full trough pulsing via CSS, honest about
                    // not knowing the fraction while the body carries the bytes.
                    row.progress.setFraction(1);
                    row.progress.as(gtk.Widget).addCssClass("pearl-progress-indeterminate");
                } else {
                    row.progress.as(gtk.Widget).removeCssClass("pearl-progress-indeterminate");
                    row.progress.setFraction(value);
                }
            } else {
                row.progress.as(gtk.Widget).setVisible(0);
                row.progress.as(gtk.Widget).removeCssClass("pearl-progress-indeterminate");
            }
            for (&row.actions, 0..) |*action, j| {
                action.id = r.id;
                if (j < r.action_count) {
                    action.key = r.actions[j];
                    action.button.setLabel(action.key.label.z());
                }
                const show = r.active and (j == 8 or (j < r.action_count and (!self.toast or j < 2)));
                action.button.as(gtk.Widget).getParent().?.setVisible(@intFromBool(show));
                action.button.as(gtk.Widget).setVisible(@intFromBool(show));
                action.button.as(gtk.Widget).setSensitive(@intFromBool(r.active));
            }
        }
        if (self.empty) |label| if (count == 0 and self.service.available) label.setText(@import("i18n").dtr("pearl", "You're all caught up"));
    }
    fn newer(_: void, l: *service.policy.Record, r: *service.policy.Record) bool {
        return l.serial > r.serial;
    }
    /// Compiled only by the integration hook: measure the allocated cards. Rects are relative
    /// to `root`, offset by the window origin so the driver adds only the output origin.
    pub fn report(self: *View, alloc: std.mem.Allocator, root: *gtk.Widget, origin_x: f64, origin_y: f64) ![]const u8 {
        const Rect = struct { x: f64, y: f64, width: i32, height: i32 };
        const Measured = struct { id: u32, rect: Rect, dismiss: Rect };
        const at = struct {
            fn read(widget: *gtk.Widget, host: *gtk.Widget, dx: f64, dy: f64) Rect {
                var x: f64 = 0;
                var y: f64 = 0;
                _ = widget.translateCoordinates(host, 0, 0, &x, &y);
                return .{ .x = x + dx, .y = y + dy, .width = widget.getWidth(), .height = widget.getHeight() };
            }
        }.read;
        var cards: std.ArrayList(Measured) = .empty;
        for (self.rows[0..self.count]) |*row| {
            if (row.box.as(gtk.Widget).getVisible() == 0) continue;
            try cards.append(alloc, .{ .id = row.id, .rect = at(row.box.as(gtk.Widget), root, origin_x, origin_y), .dismiss = at(row.actions[8].button.as(gtk.Widget), root, origin_x, origin_y) });
        }
        return std.json.Stringify.valueAlloc(alloc, cards.items, .{});
    }
    fn clicked(_: *gtk.Button, action: *Action) callconv(.c) void {
        if (action.view.service.model.locked) return;
        if (action.dismiss) {
            _ = action.view.service.close(action.id, 2);
        } else action.view.service.invoke(action.id, action.key.key.slice()) catch {};
    }
    fn activate(_: *gtk.GestureClick, presses: c_int, _: f64, _: f64, row: *Card) callconv(.c) void {
        if (presses != 1 or row.view.service.model.locked) return;
        row.view.service.invoke(row.id, "default") catch {};
    }
    fn toggleDnd(_: *gtk.Button, self: *View) callconv(.c) void {
        self.service.setDnd(!self.service.model.dnd);
    }
    fn clearHistory(_: *gtk.Button, self: *View) callconv(.c) void {
        self.service.model.clearHistory();
        self.service.update();
    }
};
