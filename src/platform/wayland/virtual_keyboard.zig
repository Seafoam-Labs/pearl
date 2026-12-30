//! Onscreen keyboard key injection through zwp_virtual_keyboard_v1.
//!
//! GTK owns the Wayland connection: this broker borrows its wl_display and
//! never reads or dispatches the socket (the effects.zig discipline). The
//! keyboard stays alive for the whole session — short-lived virtual keyboards
//! delivered unreliably in the private-session harness (docs/PROGRESS.md).
//! Keys use a generated ONE_LEVEL keymap with Unicode keysyms, so injection
//! works for GTK, terminal and Xwayland clients alike, and virtual keys bypass
//! input-method grabs in Aqueous (no feedback loop into the observer IM).
const std = @import("std");
const gdk = @import("gdk4");
const glib = @import("glib2");
const object = @import("gobject2");
const backend = @import("gdkwayland4");
const wl = @import("wayland").client.wl;
const zwp = @import("wayland").client.zwp;
const layout = @import("../../desktop/osk_layout.zig");
const log = std.log.scoped(.platform);
const a = std.heap.c_allocator;

/// Keycodes 8..250 are available for symbols; the keymap generator reserves
/// 251..254 for modifiers. Beyond that the map is rebuilt from scratch.
const max_symbols = 243;

pub const VirtualKeyboard = struct {
    display: *gdk.Display,
    context: ?*anyopaque = null,
    changed: ?*const fn (*anyopaque) void = null,
    registry: ?*wl.Registry = null,
    manager: ?*zwp.VirtualKeyboardManagerV1 = null,
    manager_name: ?u32 = null,
    seat: ?*wl.Seat = null,
    seat_name: ?u32 = null,
    keyboard: ?*zwp.VirtualKeyboardV1 = null,
    /// Current keymap universe; the index of a keysym is its evdev keycode.
    symbols: std.ArrayList(u32) = .empty,
    /// Depressed left-modifier mask (Ctrl 4, Alt 8, Super 64) held for the
    /// toggleable OSK modifiers; restored after any keymap rebuild.
    held: u32 = 0,

    pub fn create(display: *gdk.Display) !*VirtualKeyboard {
        const self = try a.create(VirtualKeyboard);
        errdefer a.destroy(self);
        self.* = .{ .display = display };
        try self.start();
        return self;
    }

    pub fn start(self: *VirtualKeyboard) !void {
        const wayland = object.ext.cast(backend.WaylandDisplay, self.display) orelse return error.NotWayland;
        const connection: *wl.Display = @ptrCast(wayland.getWlDisplay().?);
        self.registry = try connection.getRegistry();
        self.registry.?.setListener(*VirtualKeyboard, registryEvent, self);
        self.display.flush();
    }

    pub fn available(self: *const VirtualKeyboard) bool {
        return self.keyboard != null;
    }

    pub fn stop(self: *VirtualKeyboard) void {
        if (self.keyboard) |keyboard| keyboard.destroy();
        self.keyboard = null;
        if (self.seat) |seat| seat.release();
        self.seat = null;
        self.seat_name = null;
        if (self.manager) |manager| manager.destroy();
        self.manager = null;
        self.manager_name = null;
        if (self.registry) |registry| @as(*wl.Proxy, @ptrCast(registry)).destroy();
        self.registry = null;
        self.symbols.deinit(a);
        self.symbols = .empty;
        self.held = 0;
    }

    pub fn destroy(self: *VirtualKeyboard) void {
        self.stop();
        a.destroy(self);
    }

    fn notify(self: *VirtualKeyboard) void {
        if (self.changed) |changed| changed(self.context.?);
    }

    fn registryEvent(_: *wl.Registry, event: wl.Registry.Event, self: *VirtualKeyboard) void {
        switch (event) {
            .global => |g| {
                if (std.mem.eql(u8, std.mem.span(g.interface), "zwp_virtual_keyboard_manager_v1") and self.manager == null) {
                    self.manager = self.registry.?.bind(g.name, zwp.VirtualKeyboardManagerV1, 1) catch return;
                    self.manager_name = g.name;
                } else if (std.mem.eql(u8, std.mem.span(g.interface), "wl_seat") and self.seat == null and g.version >= 5) {
                    self.seat = self.registry.?.bind(g.name, wl.Seat, 5) catch return;
                    self.seat_name = g.name;
                    self.seat.?.setListener(*VirtualKeyboard, seatEvent, self);
                } else return;
                self.ensureKeyboard();
            },
            .global_remove => |g| {
                if (self.manager_name == g.name) {
                    if (self.keyboard) |keyboard| keyboard.destroy();
                    self.keyboard = null;
                    if (self.manager) |manager| manager.destroy();
                    self.manager = null;
                    self.manager_name = null;
                    self.symbols.clearRetainingCapacity();
                    self.notify();
                } else if (self.seat_name == g.name) {
                    if (self.keyboard) |keyboard| keyboard.destroy();
                    self.keyboard = null;
                    if (self.seat) |seat| seat.release();
                    self.seat = null;
                    self.seat_name = null;
                    self.symbols.clearRetainingCapacity();
                    self.notify();
                }
            },
        }
    }

    fn seatEvent(_: *wl.Seat, _: wl.Seat.Event, _: *VirtualKeyboard) void {}

    fn ensureKeyboard(self: *VirtualKeyboard) void {
        if (self.keyboard != null) return;
        const manager = self.manager orelse return;
        const seat = self.seat orelse return;
        const keyboard = manager.createVirtualKeyboard(seat) catch |err| {
            log.warn("event=osk-virtual-keyboard-unavailable error={s}", .{@errorName(err)});
            return;
        };
        self.keyboard = keyboard;
        self.symbols.clearRetainingCapacity();
        // Seed both cases of every shipped layout key plus the functional keys
        // so ordinary typing and Shift/Caps never rebuild the map mid-word.
        for (&layout.layouts) |*l| {
            for (l.rows) |row| for (row) |key| {
                if (key.id.len == 0 or key.kind == .modifier) continue;
                for ([_]bool{ false, true }) |upper| {
                    const ks = layout.keysymForKey(key, upper);
                    if (ks != 0) self.appendSymbol(ks);
                }
            };
        }
        for (layout.rows(.symbols, &layout.layouts[0])) |row| for (row) |key| {
            if (key.id.len == 0 or key.kind == .modifier) continue;
            const ks = layout.keysymForKey(key, false);
            if (ks != 0) self.appendSymbol(ks);
        };
        for ([_]u32{ layout.keysym.Return, layout.keysym.BackSpace, layout.keysym.Tab, layout.keysym.Escape, layout.keysym.Left, layout.keysym.Up, layout.keysym.Right, layout.keysym.Down }) |ks| self.appendSymbol(ks);
        self.sendKeymap() catch |err| {
            log.err("event=osk-keymap-failed error={s}", .{@errorName(err)});
            keyboard.destroy();
            self.keyboard = null;
            return;
        };
        // Headless seats may have no other keyboard: establish keyboard focus
        // before the first key, exactly like the private-session harness.
        keyboard.modifiers(1, 0, 0, 0);
        keyboard.modifiers(0, 0, 0, 0);
        self.display.flush();
        log.info("event=osk-virtual-keyboard-ready symbols={d}", .{self.symbols.items.len});
        self.notify();
    }

    fn appendSymbol(self: *VirtualKeyboard, ks: u32) void {
        for (self.symbols.items) |existing| if (existing == ks) return;
        if (self.symbols.items.len >= max_symbols) return;
        self.symbols.append(a, ks) catch {};
    }

    fn sendKeymap(self: *VirtualKeyboard) !void {
        const keyboard = self.keyboard orelse return error.Unavailable;
        const text = try layout.keymapText(a, self.symbols.items);
        defer a.free(text);
        const fd = try std.posix.memfd_create("pearl-osk-keymap", std.posix.MFD.CLOEXEC);
        defer _ = std.c.close(fd);
        const written = std.c.write(fd, text.ptr, text.len);
        if (written != @as(isize, @intCast(text.len))) return error.KeymapWriteFailed;
        keyboard.keymap(1, fd, @intCast(text.len));
        // A fresh keymap resets compositor modifier state; re-depress whatever
        // the toggleable modifiers still hold.
        if (self.held != 0) self.applyModifiers(self.held);
    }

    fn applyModifiers(self: *VirtualKeyboard, mask: u32) void {
        const keyboard = self.keyboard orelse return;
        const time = stamp();
        for ([_]struct { bit: u32, code: u32 }{
            .{ .bit = 4, .code = 254 - 8 },
            .{ .bit = 8, .code = 252 - 8 },
            .{ .bit = 64, .code = 251 - 8 },
        }) |m| {
            if (mask & m.bit != 0) keyboard.key(time, m.code, 1);
        }
        keyboard.modifiers(mask, 0, 0, 0);
    }

    /// Hold or release the left Ctrl/Alt/Super modifiers (mask bits 4/8/64).
    /// While held, every injected key carries them, exactly like a physical
    /// keyboard with the modifier pressed.
    pub fn setModifiers(self: *VirtualKeyboard, mask: u32) void {
        const keyboard = self.keyboard orelse return;
        const time = stamp();
        for ([_]struct { bit: u32, code: u32 }{
            .{ .bit = 4, .code = 254 - 8 },
            .{ .bit = 8, .code = 252 - 8 },
            .{ .bit = 64, .code = 251 - 8 },
        }) |m| {
            const was = self.held & m.bit != 0;
            const now = mask & m.bit != 0;
            if (was != now) keyboard.key(time, m.code, @intFromBool(now));
        }
        self.held = mask;
        keyboard.modifiers(mask, 0, 0, 0);
        self.display.flush();
    }

    fn keycodeFor(self: *VirtualKeyboard, ks: u32) ?u32 {
        for (self.symbols.items, 0..) |existing, i| if (existing == ks) return @intCast(i);
        // A new symbol (emoji, an unshipped layout key) extends the map while
        // there is room; a full map restarts with just the requested symbol.
        // Rebuilding resets compositor keyboard state, so it stays rare.
        if (self.symbols.items.len >= max_symbols) self.symbols.clearRetainingCapacity();
        self.symbols.append(a, ks) catch return null;
        self.sendKeymap() catch |err| {
            log.err("event=osk-keymap-failed error={s}", .{@errorName(err)});
            return null;
        };
        self.display.flush();
        return @intCast(self.symbols.items.len - 1);
    }

    fn stamp() u32 {
        return @truncate(@as(u64, @intCast(glib.getMonotonicTime())) / 1000);
    }

    /// Press and release one keysym in the focused application. Held modifiers
    /// (see setModifiers) apply to it like physical modifier keys.
    pub fn tap(self: *VirtualKeyboard, ks: u32) void {
        const keyboard = self.keyboard orelse return;
        const code = self.keycodeFor(ks) orelse return;
        const time = stamp();
        keyboard.key(time, code, 1);
        keyboard.key(time, code, 0);
        self.display.flush();
    }
};
