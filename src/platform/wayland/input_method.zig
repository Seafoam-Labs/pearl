//! Passive input-method observer for onscreen keyboard auto-show.
//!
//! Binds zwp_input_method_manager_v2 and watches activate/deactivate plus the
//! content purpose, but never grabs the keyboard and never commits text:
//! physical typing and third-party composition stay untouched. Aqueous allows
//! one input method per seat, so creating this observer claims the seat's IM
//! slot; the manager only starts it while `osk.auto_show` is enabled and stops
//! it (releasing the slot) when the preference turns off. GTK owns dispatch.
const std = @import("std");
const gdk = @import("gdk4");
const object = @import("gobject2");
const backend = @import("gdkwayland4");
const wl = @import("wayland").client.wl;
const zwp = @import("wayland").client.zwp;
const log = std.log.scoped(.platform);
const a = std.heap.c_allocator;

pub const Purpose = enum { normal, password, terminal };
pub const Event = union(enum) {
    /// A text input gained focus; double-buffered state applied on done.
    active: Purpose,
    /// No focused text input needs an input method any more.
    inactive,
    /// Another client owns the seat's IM slot, or the seat went away.
    unavailable,
};

pub const Observer = struct {
    display: *gdk.Display,
    context: ?*anyopaque = null,
    event: ?*const fn (*anyopaque, Event) void = null,
    registry: ?*wl.Registry = null,
    manager: ?*zwp.InputMethodManagerV2 = null,
    manager_name: ?u32 = null,
    seat: ?*wl.Seat = null,
    seat_name: ?u32 = null,
    im: ?*zwp.InputMethodV2 = null,
    pending_active: bool = false,
    pending_purpose: Purpose = .normal,

    pub fn create(display: *gdk.Display) !*Observer {
        const self = try a.create(Observer);
        errdefer a.destroy(self);
        self.* = .{ .display = display };
        try self.start();
        return self;
    }

    pub fn start(self: *Observer) !void {
        const wayland = object.ext.cast(backend.WaylandDisplay, self.display) orelse return error.NotWayland;
        const connection: *wl.Display = @ptrCast(wayland.getWlDisplay().?);
        self.registry = try connection.getRegistry();
        self.registry.?.setListener(*Observer, registryEvent, self);
        self.display.flush();
    }

    pub fn available(self: *const Observer) bool {
        return self.im != null;
    }

    /// Destroying the input method object releases the seat's IM slot.
    pub fn stop(self: *Observer) void {
        if (self.im) |im| im.destroy();
        self.im = null;
        if (self.seat) |seat| seat.release();
        self.seat = null;
        self.seat_name = null;
        if (self.manager) |manager| manager.destroy();
        self.manager = null;
        self.manager_name = null;
        if (self.registry) |registry| @as(*wl.Proxy, @ptrCast(registry)).destroy();
        self.registry = null;
        self.pending_active = false;
        self.pending_purpose = .normal;
    }

    pub fn destroy(self: *Observer) void {
        self.stop();
        a.destroy(self);
    }

    fn emit(self: *Observer, event: Event) void {
        if (self.event) |callback| callback(self.context.?, event);
    }

    fn registryEvent(_: *wl.Registry, event: wl.Registry.Event, self: *Observer) void {
        switch (event) {
            .global => |g| {
                if (std.mem.eql(u8, std.mem.span(g.interface), "zwp_input_method_manager_v2") and self.manager == null) {
                    self.manager = self.registry.?.bind(g.name, zwp.InputMethodManagerV2, 1) catch return;
                    self.manager_name = g.name;
                } else if (std.mem.eql(u8, std.mem.span(g.interface), "wl_seat") and self.seat == null and g.version >= 5) {
                    self.seat = self.registry.?.bind(g.name, wl.Seat, 5) catch return;
                    self.seat_name = g.name;
                    self.seat.?.setListener(*Observer, seatEvent, self);
                } else return;
                self.ensureIm();
            },
            .global_remove => |g| {
                if (self.manager_name == g.name or self.seat_name == g.name) {
                    self.stop();
                    self.emit(.unavailable);
                }
            },
        }
    }

    fn seatEvent(_: *wl.Seat, _: wl.Seat.Event, _: *Observer) void {}

    fn ensureIm(self: *Observer) void {
        if (self.im != null) return;
        const manager = self.manager orelse return;
        const seat = self.seat orelse return;
        const im = manager.getInputMethod(seat) catch |err| {
            log.warn("event=osk-input-method-unavailable error={s}", .{@errorName(err)});
            return;
        };
        self.im = im;
        im.setListener(*Observer, imEvent, self);
        self.display.flush();
        log.info("event=osk-input-method-observer-ready", .{});
    }

    fn imEvent(_: *zwp.InputMethodV2, event: zwp.InputMethodV2.Event, self: *Observer) void {
        switch (event) {
            .activate => self.pending_active = true,
            .deactivate => self.pending_active = false,
            .content_type => |c| {
                self.pending_purpose = switch (c.purpose) {
                    .password, .pin => .password,
                    .terminal => .terminal,
                    else => .normal,
                };
            },
            .done => {
                if (self.pending_active) self.emit(.{ .active = self.pending_purpose }) else self.emit(.inactive);
            },
            .unavailable => {
                // Another input method claimed the seat first; stay inert.
                if (self.im) |im| im.destroy();
                self.im = null;
                self.emit(.unavailable);
            },
            else => {},
        }
    }
};
