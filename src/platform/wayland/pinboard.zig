//! Pinboard overlay control on GTK's display. GTK is the only socket reader.
//! Shell window IDs from the IPC model are ext-foreign identifiers, so pin()
//! resolves a window ID through this client's own foreign-toplevel handles.
const std = @import("std");
const gdk = @import("gdk4");
const backend = @import("gdkwayland4");
const object = @import("gobject2");
const wl = @import("wayland").client.wl;
const ext = @import("wayland").client.ext;
const aq = @import("wayland").client.aqueous;
const Text = @import("../../services/policy.zig").Text;
const a = std.heap.c_allocator;
const Window = struct {
    broker: *Broker,
    proxy: *ext.ForeignToplevelHandleV1,
    id: Text(128) = .{},
    done: bool = false,
};
pub const Broker = struct {
    display: *gdk.Display,
    registry: *wl.Registry,
    manager: ?*aq.PinboardManagerV1 = null,
    manager_name: u32 = 0,
    list: ?*ext.ForeignToplevelListV1 = null,
    list_name: u32 = 0,
    seat: ?*wl.Seat = null,
    seat_name: u32 = 0,
    pin_seat: ?*aq.PinboardSeatV1 = null,
    /// Null until the seat object's initial shown/hidden event arrives;
    /// unknown is not hidden.
    shown: ?bool = null,
    pinned_handle: ?*ext.ForeignToplevelHandleV1 = null,
    windows: std.ArrayList(*Window) = .empty,
    context: ?*anyopaque = null,
    changed: ?*const fn (*anyopaque) void = null,
    pub fn create(display: *gdk.Display) !*Broker {
        const wayland = object.ext.cast(backend.WaylandDisplay, display) orelse return error.NotWayland;
        const connection: *wl.Display = @ptrCast(wayland.getWlDisplay() orelse return error.NotWayland);
        const registry = try connection.getRegistry();
        errdefer @as(*wl.Proxy, @ptrCast(registry)).destroy();
        const self = try a.create(Broker);
        self.* = .{ .display = display, .registry = registry };
        registry.setListener(*Broker, registryEvent, self);
        display.flush();
        return self;
    }
    pub fn destroy(self: *Broker) void {
        self.changed = null;
        self.dropPinSeat();
        if (self.seat) |seat| seat.release();
        self.seat = null;
        self.dropList();
        self.windows.deinit(a);
        if (self.manager) |manager| manager.destroy();
        self.manager = null;
        @as(*wl.Proxy, @ptrCast(self.registry)).destroy();
        self.display.flush();
        a.destroy(self);
    }
    /// Manager bound and a seat object exists: toggle/set_shown are usable.
    pub fn ready(self: *const Broker) bool {
        return self.manager != null and self.pin_seat != null;
    }
    /// Manager bound: pin/unpin requests are usable.
    pub fn available(self: *const Broker) bool {
        return self.manager != null;
    }
    pub fn shownState(self: *const Broker) ?bool {
        return self.shown;
    }
    /// Identifier of the pinned window, once the handle's identifier event
    /// has arrived; null when nothing is pinned or the identity is unknown.
    pub fn pinnedId(self: *const Broker) ?[]const u8 {
        const handle = self.pinned_handle orelse return null;
        for (self.windows.items) |window| if (window.proxy == handle and window.done and window.id.len > 0) return window.id.slice();
        return null;
    }
    pub fn toggle(self: *Broker) void {
        const seat = self.pin_seat orelse return;
        seat.toggle();
        self.display.flush();
    }
    pub fn setShown(self: *Broker, shown: bool) void {
        const seat = self.pin_seat orelse return;
        seat.setShown(@intFromBool(shown));
        self.display.flush();
    }
    pub fn pin(self: *Broker, window_id: []const u8) bool {
        const manager = self.manager orelse return false;
        const window = self.find(window_id) orelse return false;
        manager.pin(window.proxy);
        self.display.flush();
        return true;
    }
    pub fn unpin(self: *Broker) void {
        const manager = self.manager orelse return;
        manager.unpin();
        self.display.flush();
    }
    /// Pin then show in one flush; a successful pin starts hidden on every
    /// seat, so summoning is a separate set_shown request.
    pub fn pinAndSummon(self: *Broker, window_id: []const u8) bool {
        const manager = self.manager orelse return false;
        const seat = self.pin_seat orelse return false;
        const window = self.find(window_id) orelse return false;
        manager.pin(window.proxy);
        seat.setShown(1);
        self.display.flush();
        return true;
    }
    fn find(self: *const Broker, window_id: []const u8) ?*Window {
        if (window_id.len == 0) return null;
        var found: ?*Window = null;
        for (self.windows.items) |window| if (window.done and window.id.len > 0 and std.mem.eql(u8, window_id, window.id.slice())) {
            if (found != null) return null; // ambiguous identifier: refuse
            found = window;
        };
        return found;
    }
    fn notify(self: *Broker) void {
        if (self.changed) |f| f(self.context.?);
    }
    fn ensurePinSeat(self: *Broker) void {
        if (self.pin_seat != null) return;
        const manager = self.manager orelse return;
        const seat = self.seat orelse return;
        self.pin_seat = manager.getPinboardSeat(seat) catch return;
        self.pin_seat.?.setListener(*Broker, pinSeatEvent, self);
    }
    fn dropPinSeat(self: *Broker) void {
        if (self.pin_seat) |seat| seat.destroy();
        self.pin_seat = null;
        self.shown = null;
    }
    fn dropList(self: *Broker) void {
        for (self.windows.items) |window| {
            window.proxy.destroy();
            a.destroy(window);
        }
        self.windows.clearRetainingCapacity();
        self.pinned_handle = null;
        if (self.list) |list| list.destroy();
        self.list = null;
        self.list_name = 0;
    }
    fn registryEvent(registry: *wl.Registry, event: wl.Registry.Event, self: *Broker) void {
        switch (event) {
            .global => |g| {
                const name = std.mem.span(g.interface);
                if (std.mem.eql(u8, name, "aqueous_pinboard_manager_v1") and self.manager == null and g.version >= 1) {
                    self.manager = registry.bind(g.name, aq.PinboardManagerV1, 1) catch return;
                    self.manager_name = g.name;
                    self.manager.?.setListener(*Broker, managerEvent, self);
                    self.ensurePinSeat();
                    self.display.flush();
                    self.notify();
                } else if (std.mem.eql(u8, name, "ext_foreign_toplevel_list_v1") and self.list == null and g.version >= 1) {
                    self.list = registry.bind(g.name, ext.ForeignToplevelListV1, 1) catch return;
                    self.list_name = g.name;
                    self.list.?.setListener(*Broker, listEvent, self);
                    self.display.flush();
                } else if (std.mem.eql(u8, name, "wl_seat") and self.seat == null and g.version >= 5) {
                    self.seat = registry.bind(g.name, wl.Seat, 5) catch return;
                    self.seat_name = g.name;
                    self.seat.?.setListener(*Broker, seatEvent, self);
                    self.ensurePinSeat();
                    self.display.flush();
                }
            },
            .global_remove => |g| {
                if (g.name == self.manager_name and self.manager != null) {
                    self.dropPinSeat();
                    self.manager.?.destroy();
                    self.manager = null;
                    self.manager_name = 0;
                    self.pinned_handle = null;
                    self.notify();
                }
                if (g.name == self.list_name and self.list != null) {
                    self.dropList();
                    self.notify();
                }
                if (g.name == self.seat_name and self.seat != null) {
                    self.dropPinSeat();
                    self.seat.?.release();
                    self.seat = null;
                    self.seat_name = 0;
                }
            },
        }
    }
    fn seatEvent(_: *wl.Seat, _: wl.Seat.Event, _: *Broker) void {}
    fn managerEvent(_: *aq.PinboardManagerV1, event: aq.PinboardManagerV1.Event, self: *Broker) void {
        switch (event) {
            .pinned => |v| self.pinned_handle = v.window,
            .unpinned => |v| {
                if (self.pinned_handle == v.window) self.pinned_handle = null;
            },
            // The pin slot is unchanged; state observers re-read on notify.
            .pin_rejected => {},
        }
        self.notify();
    }
    fn pinSeatEvent(_: *aq.PinboardSeatV1, event: aq.PinboardSeatV1.Event, self: *Broker) void {
        switch (event) {
            .shown => self.shown = true,
            // Includes unsolicited hides (session_locked, seat_inactive).
            .hidden => self.shown = false,
        }
        self.notify();
    }
    fn listEvent(_: *ext.ForeignToplevelListV1, event: ext.ForeignToplevelListV1.Event, self: *Broker) void {
        switch (event) {
            .toplevel => |t| {
                if (self.windows.items.len >= 256) {
                    t.toplevel.destroy();
                    return;
                }
                const window = a.create(Window) catch {
                    t.toplevel.destroy();
                    return;
                };
                window.* = .{ .broker = self, .proxy = t.toplevel };
                self.windows.append(a, window) catch {
                    t.toplevel.destroy();
                    a.destroy(window);
                    return;
                };
                window.proxy.setListener(*Window, windowEvent, window);
            },
            .finished => {
                self.dropList();
                self.notify();
            },
        }
    }
    fn windowEvent(_: *ext.ForeignToplevelHandleV1, event: ext.ForeignToplevelHandleV1.Event, window: *Window) void {
        const self = window.broker;
        switch (event) {
            .identifier => |v| {
                const id = std.mem.span(v.identifier);
                if (id.len == 0 or id.len > 128) window.id.set("") else window.id.set(id);
            },
            .done => window.done = true,
            .closed => {
                // unpinned(window_closed) precedes this; clear defensively.
                if (self.pinned_handle == window.proxy) self.pinned_handle = null;
                for (self.windows.items, 0..) |v, i| if (v == window) {
                    _ = self.windows.orderedRemove(i);
                    break;
                };
                window.proxy.destroy();
                a.destroy(window);
            },
            else => {},
        }
        self.notify();
    }
};
