//! Built-in `sticky_notes` bar button: sticky-note glyph, count badge, optional
//! store-recovery dot, tooltip/accessible name, left-click toggle, middle-click
//! new note, right-click/Menu-key popover. The bar owns the action mapping; this
//! widget only reports `Action`s so it stays testable and free of manager state.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const w = @import("libpearl").widgets;
const model = @import("../model.zig");
const tr = @import("../../desktop/text.zig").tr;
const i18n = @import("i18n");
const a = std.heap.c_allocator;

pub const Action = enum { board, open_board, new };
pub const Emit = *const fn (context: *anyopaque, action: Action) void;

pub const Widget = struct {
    button: *gtk.Button,
    overlay: *gtk.Overlay,
    badge: *gtk.Label,
    dot: *gtk.Widget,
    menu: ?*gtk.Popover = null,
    summary: model.Summary = .{},
    context: *anyopaque,
    emit: Emit,
    vertical: bool,

    pub fn root(self: *Widget) *gtk.Widget {
        return self.button.as(gtk.Widget);
    }

    pub fn setSummary(self: *Widget, summary: model.Summary, now: i64) void {
        self.summary = summary;
        if (summary.total == 0) {
            self.badge.as(gtk.Widget).setVisible(0);
        } else {
            var buf: [16]u8 = undefined;
            const text = if (summary.total > 99)
                "99+"
            else
                std.mem.printSentinel(&buf, "{d}", .{summary.total}, 0) catch "";
            self.badge.setText(text);
            self.badge.as(gtk.Widget).setVisible(1);
        }
        self.dot.setVisible(@intFromBool(summary.warning));
        self.refreshText(now);
    }

    /// Refresh the relative "next reminder" wording when the clock advances,
    /// without touching the stored summary.
    pub fn refreshText(self: *Widget, now: i64) void {
        const s = self.summary;
        var buf: [512]u8 = undefined;
        var len: usize = 0;
        if (s.total == 1) {
            append(&buf, &len, tr("Sticky Notes · 1 note"));
        } else {
            const text = i18n.fmt(buf[len..], "{s} · {d} notes", .{ tr("Sticky Notes"), s.total });
            len += text.len;
        }
        if (s.next_due) |due| {
            if (s.reminders > 0) {
                const delta = due - now;
                if (delta <= 0) {
                    append(&buf, &len, tr(" · Next reminder: due now"));
                } else if (delta < 60) {
                    append(&buf, &len, tr(" · Next reminder: in <1 min"));
                } else if (delta < 3600) {
                    const text = i18n.fmt(buf[len..], " · {s} {d} min", .{ tr("Next reminder:"), @divTrunc(delta, 60) });
                    len += text.len;
                } else if (delta < 86_400) {
                    const text = i18n.fmt(buf[len..], " · {s} {d} h", .{ tr("Next reminder:"), @divTrunc(delta, 3600) });
                    len += text.len;
                } else {
                    const text = i18n.fmt(buf[len..], " · {s} {d} d", .{ tr("Next reminder:"), @divTrunc(delta, 86_400) });
                    len += text.len;
                }
            }
        }
        if (s.warning) append(&buf, &len, tr(" · Notes store recovered; open the board for details"));
        const text = buf[0..len];
        var zbuf: [560]u8 = undefined;
        const z = std.mem.printSentinel(&zbuf, "{s}", .{text}, 0) catch return;
        self.button.as(gtk.Widget).setTooltipText(z);
        var abuf: [760]u8 = undefined;
        const accessible = std.mem.printSentinel(&abuf, "{s}. {s}", .{ z, tr("Activate to open the notes board") }, 0) catch return;
        w.name(self.button.as(gtk.Widget), accessible);
    }
};

pub fn create(vertical: bool, context: *anyopaque, emit: Emit) !*Widget {
    const self = try a.create(Widget);
    errdefer a.destroy(self);
    const button = gtk.Button.new();
    button.as(gtk.Widget).addCssClass("pearl-bar-item");
    button.as(gtk.Widget).addCssClass("notes-bar-item");
    button.as(gtk.Widget).setTooltipText(tr("Sticky Notes · 0 notes"));
    w.name(button.as(gtk.Widget), tr("Sticky Notes · 0 notes. Activate to open the notes board"));

    const overlay = gtk.Overlay.new();
    const glyph = w.icon("pearl-sticky-notes-symbolic");
    overlay.setChild(glyph.as(gtk.Widget));
    const badge = gtk.Label.new("");
    badge.as(gtk.Widget).addCssClass("notes-bar-badge");
    badge.as(gtk.Widget).setHalign(.end);
    badge.as(gtk.Widget).setValign(.start);
    badge.as(gtk.Widget).setCanTarget(0);
    badge.as(gtk.Widget).setVisible(0);
    overlay.addOverlay(badge.as(gtk.Widget));
    const dot = gtk.Box.new(.horizontal, 0).as(gtk.Widget);
    dot.addCssClass("pearl-status-dot");
    dot.setHalign(.end);
    dot.setValign(.end);
    dot.setCanTarget(0);
    dot.setVisible(0);
    overlay.addOverlay(dot);
    button.setChild(overlay.as(gtk.Widget));

    self.* = .{
        .button = button,
        .overlay = overlay,
        .badge = badge,
        .dot = dot,
        .context = context,
        .emit = emit,
        .vertical = vertical,
    };
    _ = gtk.Button.signals.clicked.connect(button, *Widget, clicked, self, .{});

    const middle = gtk.GestureClick.new();
    middle.as(gtk.GestureSingle).setButton(2);
    _ = gtk.GestureClick.signals.pressed.connect(middle, *Widget, middleClick, self, .{});
    button.as(gtk.Widget).addController(middle.as(gtk.EventController));

    const secondary = gtk.GestureClick.new();
    secondary.as(gtk.GestureSingle).setButton(3);
    _ = gtk.GestureClick.signals.pressed.connect(secondary, *Widget, secondaryClick, self, .{});
    button.as(gtk.Widget).addController(secondary.as(gtk.EventController));

    const keys = gtk.EventControllerKey.new();
    keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Widget, key, self, .{});
    button.as(gtk.Widget).addController(keys.as(gtk.EventController));
    return self;
}

/// Free the widget struct. The button and overlays are owned by the bar
/// container and are destroyed when the bar clears its children; the popover
/// is parented to the button, so detach it first to avoid a finalize warning.
pub fn destroy(self: *Widget) void {
    if (self.menu) |menu| {
        menu.popdown();
        menu.as(gtk.Widget).unparent();
    }
    a.destroy(self);
}

/// Build the context menu on first open so the popover attaches to an already
/// realized button, matching the shell's other layer-surface menus.
fn ensureMenu(self: *Widget) *gtk.Popover {
    if (self.menu) |menu| return menu;
    const menu = gtk.Popover.new();
    menu.setAutohide(1);
    const items = gtk.Box.new(.vertical, 4);
    const new_item = w.menuItem("pearl-edit-copy-symbolic", tr("New note"));
    new_item.button.as(gtk.Widget).addCssClass("notes-menu-new");
    const board_item = w.menuItem("pearl-view-grid-symbolic", tr("Open notes board"));
    board_item.button.as(gtk.Widget).addCssClass("notes-menu-board");
    items.append(new_item.button.as(gtk.Widget));
    items.append(board_item.button.as(gtk.Widget));
    menu.setChild(items.as(gtk.Widget));
    menu.as(gtk.Widget).setParent(self.button.as(gtk.Widget));
    menu.setPosition(.bottom);
    _ = gtk.Button.signals.clicked.connect(new_item.button, *Widget, menuNew, self, .{});
    _ = gtk.Button.signals.clicked.connect(board_item.button, *Widget, menuBoard, self, .{});
    self.menu = menu;
    return menu;
}

fn append(buf: []u8, len: *usize, text: []const u8) void {
    const n = @min(buf.len - len.*, text.len);
    @memcpy(buf[len.* .. len.* + n], text[0..n]);
    len.* += n;
}

fn clicked(_: *gtk.Button, self: *Widget) callconv(.c) void {
    self.emit(self.context, .board);
}
fn menuNew(_: *gtk.Button, self: *Widget) callconv(.c) void {
    if (self.menu) |menu| menu.popdown();
    self.emit(self.context, .new);
}
fn menuBoard(_: *gtk.Button, self: *Widget) callconv(.c) void {
    if (self.menu) |menu| menu.popdown();
    self.emit(self.context, .open_board);
}
fn middleClick(gesture: *gtk.GestureClick, _: c_int, _: f64, _: f64, self: *Widget) callconv(.c) void {
    _ = gesture.as(gtk.Gesture).setState(.claimed);
    self.emit(self.context, .new);
}
fn secondaryClick(gesture: *gtk.GestureClick, _: c_int, _: f64, _: f64, self: *Widget) callconv(.c) void {
    _ = gesture.as(gtk.Gesture).setState(.claimed);
    _ = ensureMenu(self).popup();
}
fn key(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, modifiers: gdk.ModifierType, self: *Widget) callconv(.c) c_int {
    if (keyval == gdk.KEY_Menu or (keyval == gdk.KEY_F10 and modifiers.shift_mask)) {
        _ = ensureMenu(self).popup();
        return 1;
    }
    return 0;
}
