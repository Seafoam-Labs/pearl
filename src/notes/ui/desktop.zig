//! Desktop note layer and window ownership. Notes are host-owned surfaces:
//! wlr-layer-shell bottom-layer surfaces with namespace `pearl:notes` and
//! on-demand keyboard when the compositor supports it (Pearl's Aqueous
//! session), otherwise ordinary undecorated GTK windows. A note explicitly
//! opened from the board or CLI is raised above apps until it loses focus,
//! then returns to the desktop layer. The board is an ordinary window
//! (`org.aqueous.Pearl.StickyNotes` when standalone).
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const gobject = @import("gobject2");
const glib = @import("glib2");
const layer = @import("gtk4layershell1");
const w = @import("libpearl").widgets;
const tr = @import("../../desktop/text.zig").tr;
const model = @import("../model.zig");
const service_mod = @import("../service.zig");
const editor_mod = @import("editor.zig");
const board_mod = @import("board.zig");
const common = @import("common.zig");
const visibility = @import("../visibility.zig");
const a = std.heap.c_allocator;

const Service = service_mod.Service;
const Editor = editor_mod.Editor;
const Board = board_mod.Board;

const MoveData = struct { win: *Win };
const ResizeData = struct { win: *Win };

const Win = struct {
    desktop: *Desktop,
    editor: *Editor,
    id: []u8,
    window: *gtk.Window,
    layered: bool,
    shown: bool = true,
    raised: bool = false,
    was_active: bool = false,
    remap_source: c_uint = 0,
    notify_signal: c_ulong = 0,
    geometry: model.Geometry,
    start_x: i32 = 0,
    start_y: i32 = 0,
    start_w: i32 = 0,
    start_h: i32 = 0,
    move: MoveData = undefined,
    resize: ResizeData = undefined,
};

pub const Desktop = struct {
    service: *Service,
    standalone: bool,
    board_win: ?*Board = null,
    entries: std.ArrayList(*Win) = .empty,
    destroyed: bool = false,
    syncing: bool = false,
    /// Optional host hook that applies shell theme classes to each surface.
    style_window: ?*const fn (ctx: *anyopaque, window: *gtk.Window) void = null,
    style_ctx: ?*anyopaque = null,
    /// Optional hook fired after desktop visibility changes so the standalone
    /// host can quit once no note or board window is visible.
    visibility_changed: ?*const fn (ctx: *anyopaque) void = null,
    visibility_ctx: ?*anyopaque = null,

    pub fn create(service: *Service, standalone: bool, app: ?*gtk.Application) !*Desktop {
        const self = try a.create(Desktop);
        errdefer a.destroy(self);
        self.* = .{ .service = service, .standalone = standalone };
        const board = Board.create(service, standalone, app) catch |err| {
            a.destroy(self);
            return err;
        };
        self.board_win = board;
        board.hidden_cb = boardHidden;
        board.hidden_ctx = self;
        return self;
    }

    pub fn destroy(self: *Desktop) void {
        if (self.destroyed) return;
        self.destroyed = true;
        for (self.entries.items) |win| self.destroyWin(win);
        self.entries.deinit(a);
        if (self.board_win) |board| board.destroy();
        a.destroy(self);
    }

    pub fn boardWindow(self: *Desktop) ?*Board {
        return self.board_win;
    }

    pub fn hasVisibleWindow(self: *Desktop) bool {
        if (self.board_win) |board| {
            if (!board.destroyed and board.window.as(gtk.Widget).getVisible() != 0) return true;
        }
        for (self.entries.items) |win| {
            if (win.window.as(gtk.Widget).getVisible() != 0) return true;
        }
        return false;
    }

    fn notifyVisibility(self: *Desktop) void {
        if (self.visibility_changed) |cb| if (self.visibility_ctx) |ctx| cb(ctx);
    }

    fn destroyWin(self: *Desktop, win: *Win) void {
        _ = self;
        cancelRemap(win);
        if (win.notify_signal != 0 and gobject.signalHandlerIsConnected(win.window.as(gobject.Object), win.notify_signal) != 0) {
            gobject.signalHandlerDisconnect(win.window.as(gobject.Object), win.notify_signal);
        }
        win.window.destroy();
        win.editor.deinit();
        if (win.geometry.output.len > 0) a.free(@constCast(win.geometry.output));
        a.free(win.id);
        a.destroy(win);
    }

    /// Present the board (`null`) or the given note. Missing notes fall back
    /// to the board with a short message.
    pub fn present(self: *Desktop, note_id: ?[]const u8) void {
        if (self.destroyed or self.service.locked) return;
        if (note_id) |id| {
            if (self.service.noteExists(id)) {
                if (self.ensureWin(id)) |win| {
                    win.shown = true;
                    if (self.applyGeometry(win) or !self.geometryMatchesDoc(win)) self.persistGeometry(win);
                    self.presentWin(win);
                }
            } else if (self.board_win) |board| {
                self.lowerRaised(null);
                board.present();
                board.showMessage(tr("Note not found"));
            }
            return;
        }
        self.lowerRaised(null);
        if (self.board_win) |board| board.present();
    }

    /// Explicitly opened notes sit above tiled/fullscreen windows while
    /// focused, then drop back to the desktop layer on focus loss.
    fn presentWin(self: *Desktop, win: *Win) void {
        self.raiseWin(win);
        // On-demand layer surfaces only gain keyboard focus from the compositor
        // on map or click. Remap an already-visible inactive surface so explicit
        // opens (board Open, CLI, notification) focus the existing note.
        if (win.layered and win.window.isActive() == 0 and win.window.as(gtk.Widget).getVisible() != 0) {
            win.window.as(gtk.Widget).setVisible(0);
            if (win.remap_source == 0) win.remap_source = glib.timeoutAdd(16, remapTick, win);
            return;
        }
        win.window.present();
        _ = win.editor.view.as(gtk.Widget).grabFocus();
    }

    fn raiseWin(self: *Desktop, win: *Win) void {
        self.lowerRaised(win);
        if (!win.layered) return;
        win.raised = true;
        layer.setLayer(win.window, .overlay);
    }

    fn lowerWin(self: *Desktop, win: *Win) void {
        _ = self;
        win.was_active = false;
        if (!win.layered or !win.raised) return;
        win.raised = false;
        layer.setLayer(win.window, .bottom);
    }

    fn lowerRaised(self: *Desktop, except: ?*Win) void {
        for (self.entries.items) |win| {
            if (except == win) continue;
            self.lowerWin(win);
        }
    }

    pub fn toggleBoard(self: *Desktop) void {
        if (self.destroyed or self.service.locked) return;
        if (self.board_win) |board| board.toggle();
    }

    pub fn showMessage(self: *Desktop, text: []const u8) void {
        if (self.board_win) |board| board.showMessage(text);
    }

    fn findWin(self: *Desktop, id: []const u8) ?*Win {
        for (self.entries.items) |win| {
            if (std.mem.eql(u8, win.id, id)) return win;
        }
        return null;
    }

    fn ensureWin(self: *Desktop, id: []const u8) ?*Win {
        if (self.findWin(id)) |win| return win;
        const index = model.find(self.service.core.doc, id) orelse return null;
        const note = self.service.core.doc.notes[index];
        var geom = note.geometry;
        if (geom.w <= 0) geom.w = model.default_note_width;
        if (geom.h <= 0) geom.h = model.default_note_height;
        if (geom.output.len > 0) {
            geom.output = a.dupe(u8, geom.output) catch "";
        } else {
            geom.output = "";
        }

        const window = gtk.Window.new();
        window.setTitle(noteTitle(note));
        window.setDefaultSize(geom.w, geom.h);

        // gtk4-layer-shell asserts on non-Wayland displays, so probe the
        // backend before asking it whether the protocol is available.
        const layered = if (gdk.Display.getDefault()) |display|
            gobject.ext.cast(@import("gdkwayland4").WaylandDisplay, display) != null and layer.isSupported() != 0
        else
            false;
        if (layered) {
            layer.initForWindow(window);
            layer.setNamespace(window, "pearl:notes");
            layer.setLayer(window, .bottom);
            layer.setKeyboardMode(window, .on_demand);
            layer.setExclusiveZone(window, 0);
            layer.setAnchor(window, .top, 1);
            layer.setAnchor(window, .left, 1);
            layer.setAnchor(window, .right, 0);
            layer.setAnchor(window, .bottom, 0);
        } else {
            window.setDecorated(0);
            window.setResizable(0);
        }

        const win = a.create(Win) catch {
            a.free(@constCast(geom.output));
            window.destroy();
            return null;
        };
        win.* = .{
            .desktop = self,
            .editor = undefined,
            .id = a.dupe(u8, id) catch {
                a.free(@constCast(geom.output));
                a.destroy(win);
                window.destroy();
                return null;
            },
            .window = window,
            .layered = layered,
            .geometry = geom,
        };
        win.move = .{ .win = win };
        win.resize = .{ .win = win };

        const editor = Editor.create(.{
            .service = self.service,
            .context = self,
            .new_note = editorNewNote,
        }, window, id) catch {
            a.free(@constCast(win.geometry.output));
            a.free(win.id);
            a.destroy(win);
            window.destroy();
            return null;
        };
        win.editor = editor;
        if (self.style_window) |style| if (self.style_ctx) |ctx| style(ctx, window);

        // Drag the header to move, drag the grip to resize.
        const move = gtk.GestureDrag.new();
        _ = gtk.GestureDrag.signals.drag_begin.connect(move, *MoveData, moveBegin, &win.move, .{});
        _ = gtk.GestureDrag.signals.drag_update.connect(move, *MoveData, moveUpdate, &win.move, .{});
        _ = gtk.GestureDrag.signals.drag_end.connect(move, *MoveData, moveEnd, &win.move, .{});
        editor.header.as(gtk.Widget).addController(move.as(gtk.EventController));

        const resize = gtk.GestureDrag.new();
        _ = gtk.GestureDrag.signals.drag_begin.connect(resize, *ResizeData, resizeBegin, &win.resize, .{});
        _ = gtk.GestureDrag.signals.drag_update.connect(resize, *ResizeData, resizeUpdate, &win.resize, .{});
        _ = gtk.GestureDrag.signals.drag_end.connect(resize, *ResizeData, resizeEnd, &win.resize, .{});
        editor.grip.as(gtk.Widget).addController(resize.as(gtk.EventController));

        _ = gtk.Window.signals.close_request.connect(window, *Win, closeRequest, win, .{});
        win.notify_signal = gobject.Object.signals.notify.connect(window.as(gobject.Object), *Win, activeChanged, win, .{ .detail = "is-active" });

        _ = self.applyGeometry(win);
        self.entries.append(a, win) catch {
            a.free(@constCast(win.geometry.output));
            window.destroy();
            editor.deinit();
            a.free(win.id);
            a.destroy(win);
            return null;
        };
        return win;
    }

    /// Clamp to the chosen monitor and record its connector as the owned
    /// `geometry.output`. Returns whether any field changed so callers can
    /// persist clamped or migrated geometry.
    fn applyGeometry(self: *Desktop, win: *Win) bool {
        const monitor = self.monitorFor(win.geometry.output, win.geometry.x, win.geometry.y) orelse {
            win.window.setDefaultSize(win.geometry.w, win.geometry.h);
            return false;
        };
        defer @as(*gobject.Object, @ptrCast(@alignCast(monitor))).unref();
        var rect: gdk.Rectangle = undefined;
        monitor.getGeometry(&rect);
        const before = win.geometry;
        var next = model.clampGeometry(before, rect.f_width, rect.f_height);
        var changed = before.x != next.x or before.y != next.y or before.w != next.w or before.h != next.h;
        if (monitor.getConnector()) |conn| {
            const connector = std.mem.span(conn);
            if (!std.mem.eql(u8, before.output, connector)) {
                if (a.dupe(u8, connector)) |owned| {
                    if (before.output.len > 0) a.free(@constCast(before.output));
                    next.output = owned;
                    changed = true;
                } else |_| {}
            }
        }
        win.geometry = next;
        win.window.setDefaultSize(win.geometry.w, win.geometry.h);
        if (win.layered) {
            layer.setMonitor(win.window, monitor);
            layer.setMargin(win.window, .left, @max(0, win.geometry.x));
            layer.setMargin(win.window, .top, @max(0, win.geometry.y));
        }
        return changed;
    }

    fn monitorFor(_: *Desktop, output: []const u8, x: i32, y: i32) ?*gdk.Monitor {
        const display = gdk.Display.getDefault() orelse return null;
        const monitors = display.getMonitors();
        const n: usize = @intCast(gio.ListModel.getNItems(monitors.as(gio.ListModel)));
        if (n == 0) return null;
        var chosen: ?usize = null;
        var first: ?usize = null;
        var containing: ?usize = null;
        var named: ?usize = null;
        for (0..n) |i| {
            const raw = gio.ListModel.getItem(monitors.as(gio.ListModel), @intCast(i)) orelse continue;
            const monitor: *gdk.Monitor = @ptrCast(@alignCast(raw));
            defer @as(*gobject.Object, @ptrCast(@alignCast(monitor))).unref();
            if (first == null) first = i;
            if (named == null and output.len > 0) {
                if (monitor.getConnector()) |conn| {
                    if (std.mem.eql(u8, std.mem.span(conn), output)) named = i;
                }
            }
            if (containing == null) {
                var rect: gdk.Rectangle = undefined;
                monitor.getGeometry(&rect);
                if (x >= rect.f_x and x < rect.f_x + rect.f_width and y >= rect.f_y and y < rect.f_y + rect.f_height) {
                    containing = i;
                }
            }
        }
        chosen = named orelse containing orelse first;
        const index = chosen orelse return null;
        const raw = gio.ListModel.getItem(monitors.as(gio.ListModel), @intCast(index)) orelse return null;
        return @ptrCast(@alignCast(raw));
    }

    fn persistGeometry(self: *Desktop, win: *Win) void {
        self.service.setGeometry(win.id, win.geometry) catch {};
    }

    fn geometryMatchesDoc(self: *Desktop, win: *Win) bool {
        const index = model.find(self.service.core.doc, win.id) orelse return true;
        return sameGeometry(self.service.core.doc.notes[index].geometry, win.geometry);
    }

    /// Service document changed: refresh open editors, drop windows for
    /// deleted notes, create windows for document notes, hide everything
    /// while locked, and refresh the board.
    pub fn sync(self: *Desktop) void {
        if (self.destroyed or self.syncing) return;
        self.syncing = true;
        defer self.syncing = false;
        if (self.board_win) |board| {
            if (!self.service.locked) board.refresh();
            const mapped = board.window.as(gtk.Widget).getVisible() != 0;
            switch (visibility.action(board.shown, mapped, self.service.locked)) {
                .present => board.window.present(),
                .hide => board.window.as(gtk.Widget).setVisible(0),
                .none => {},
            }
        }
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const win = self.entries.items[i];
            if (model.find(self.service.core.doc, win.id) == null) {
                _ = self.entries.orderedRemove(i);
                self.destroyWin(win);
                continue;
            }
            i += 1;
        }
        // The desktop shell shows a window for every note. The standalone
        // board host only opens note windows on demand via `present`.
        if (!self.standalone) {
            var ni: usize = 0;
            while (ni < self.service.core.doc.notes.len) : (ni += 1) {
                const id = self.service.core.doc.notes[ni].id;
                if (self.findWin(id) == null) _ = self.ensureWin(id);
            }
        }
        for (self.entries.items) |win| {
            win.editor.refresh();
            const geometry_changed = self.applyGeometry(win);
            // Do not write to the store while the session is locked; any
            // clamped or re-homed geometry is persisted on the next unlocked
            // sync because the document still differs from the window.
            if (!self.service.locked and (geometry_changed or !self.geometryMatchesDoc(win))) self.persistGeometry(win);
            const visible = win.window.as(gtk.Widget).getVisible() != 0;
            switch (visibility.action(win.shown, visible, self.service.locked)) {
                .present => win.window.present(),
                .hide => {
                    cancelRemap(win);
                    win.window.as(gtk.Widget).setVisible(0);
                    self.lowerWin(win);
                },
                .none => {},
            }
        }
        self.notifyVisibility();
    }

    /// Re-clamp and re-home open note windows after a monitor geometry or
    /// output-list change; migrated geometry is persisted under the guard.
    pub fn reapplyGeometry(self: *Desktop) void {
        if (self.destroyed or self.syncing) return;
        self.syncing = true;
        defer self.syncing = false;
        for (self.entries.items) |win| {
            if (self.applyGeometry(win) and !self.service.locked) self.persistGeometry(win);
        }
    }
};

fn sameGeometry(lhs: model.Geometry, rhs: model.Geometry) bool {
    return lhs.x == rhs.x and lhs.y == rhs.y and lhs.w == rhs.w and lhs.h == rhs.h and std.mem.eql(u8, lhs.output, rhs.output);
}

fn noteTitle(note: model.Note) [:0]const u8 {
    _ = note;
    return tr("Sticky Note");
}

/// Ctrl+N on a focused note: create a yellow note on the same output and
/// bring it forward.
fn editorNewNote(context: *anyopaque, output: []const u8) void {
    const self: *Desktop = @ptrCast(@alignCast(context));
    if (self.destroyed or self.service.locked) return;
    const id = self.service.createNote(.yellow, output, null) catch |err| {
        self.showMessage(if (err == error.TooManyNotes) tr("You have reached the note limit") else tr("Could not create a note"));
        return;
    };
    defer a.free(id);
    self.present(id);
}

fn moveBegin(_: *gtk.GestureDrag, _: f64, _: f64, data: *MoveData) callconv(.c) void {
    data.win.start_x = data.win.geometry.x;
    data.win.start_y = data.win.geometry.y;
}

fn moveUpdate(_: *gtk.GestureDrag, ox: f64, oy: f64, data: *MoveData) callconv(.c) void {
    const win = data.win;
    win.geometry.x = win.start_x + @as(i32, @intFromFloat(@round(ox)));
    win.geometry.y = win.start_y + @as(i32, @intFromFloat(@round(oy)));
    _ = win.desktop.applyGeometry(win);
}

fn moveEnd(gesture: *gtk.GestureDrag, ox: f64, oy: f64, data: *MoveData) callconv(.c) void {
    moveUpdate(gesture, ox, oy, data);
    data.win.desktop.persistGeometry(data.win);
}

fn resizeBegin(_: *gtk.GestureDrag, _: f64, _: f64, data: *ResizeData) callconv(.c) void {
    data.win.start_w = data.win.geometry.w;
    data.win.start_h = data.win.geometry.h;
}

fn resizeUpdate(_: *gtk.GestureDrag, ox: f64, oy: f64, data: *ResizeData) callconv(.c) void {
    const win = data.win;
    win.geometry.w = win.start_w + @as(i32, @intFromFloat(@round(ox)));
    win.geometry.h = win.start_h + @as(i32, @intFromFloat(@round(oy)));
    _ = win.desktop.applyGeometry(win);
}

fn resizeEnd(gesture: *gtk.GestureDrag, ox: f64, oy: f64, data: *ResizeData) callconv(.c) void {
    resizeUpdate(gesture, ox, oy, data);
    data.win.desktop.persistGeometry(data.win);
}

fn cancelRemap(win: *Win) void {
    if (win.remap_source != 0) {
        _ = glib.Source.remove(win.remap_source);
        win.remap_source = 0;
    }
}

fn remapTick(data: ?*anyopaque) callconv(.c) c_int {
    const win: *Win = @ptrCast(@alignCast(data.?));
    win.remap_source = 0;
    if (win.desktop.destroyed or !win.shown or win.desktop.service.locked) return 0;
    win.window.present();
    _ = win.editor.view.as(gtk.Widget).grabFocus();
    return 0;
}

fn activeChanged(_: *gobject.Object, _: *gobject.ParamSpec, win: *Win) callconv(.c) void {
    if (win.window.isActive() != 0) {
        win.was_active = true;
    } else if (win.was_active) {
        win.desktop.lowerWin(win);
    }
}

fn closeRequest(_: *gtk.Window, win: *Win) callconv(.c) c_int {
    win.shown = false;
    cancelRemap(win);
    win.desktop.lowerWin(win);
    win.window.as(gtk.Widget).setVisible(0);
    win.desktop.notifyVisibility();
    return 1;
}

fn boardHidden(context: *anyopaque) void {
    const self: *Desktop = @ptrCast(@alignCast(context));
    self.notifyVisibility();
}
