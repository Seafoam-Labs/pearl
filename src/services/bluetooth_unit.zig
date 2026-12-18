//! systemd bluetooth.service companion: runtime and boot-state control.
//! Adapter radio power stays in bluetooth.zig; this module owns the unit and
//! shares the Bluetooth view leases so only an open, allowed page may act.
const std = @import("std");
const d = @import("dbus_peer.zig");
const policy = @import("bluetooth_unit_policy.zig");
const ownership = @import("view_ownership.zig");
const gio = d.gio;
const glib = d.glib;
const V = glib.Variant;
const Text = d.Text;
const log = std.log.scoped(.services);
const manager_path = "/org/freedesktop/systemd1";
const manager_if = "org.freedesktop.systemd1.Manager";
const unit_if = "org.freedesktop.systemd1.Unit";
const props_if = "org.freedesktop.DBus.Properties";
pub const Action = policy.Action;

pub const Unit = struct {
    app: *gio.Application,
    context: *anyopaque,
    changed: *const fn (*anyopaque, @import("audio.zig").Event) void,
    interest: *ownership.Interest,
    peer: d.Peer = undefined,
    unit_path: Text(512) = .{},
    active_state: Text(32) = .{},
    sub_state: Text(32) = .{},
    file_state: Text(32) = .{},
    found: bool = false,
    resolved: bool = false,
    resolving: bool = false,
    reading: bool = false,
    read_failed: bool = false,
    dirty: bool = false,
    pending: ?Action = null,
    sequence: u64 = 10,
    refresh_timer: c_uint = 0,
    deadline: c_uint = 0,
    err: ?[]const u8 = null,

    pub fn start(self: *Unit) void {
        self.peer = .{ .app = self.app, .context = self, .changed = ownerChanged, .name = "org.freedesktop.systemd1", .root = manager_path, .managed = false, .signal_received = signal };
        self.peer.start();
    }
    pub fn stop(self: *Unit) void {
        self.clearTimers();
        self.pending = null;
        self.peer.stop();
    }
    fn emit(self: *Unit) void {
        self.changed(self.context, .state);
    }
    fn clearTimers(self: *Unit) void {
        if (self.refresh_timer != 0) _ = glib.Source.remove(self.refresh_timer);
        self.refresh_timer = 0;
        if (self.deadline != 0) _ = glib.Source.remove(self.deadline);
        self.deadline = 0;
    }
    pub fn managerPresent(self: *const Unit) bool {
        return self.peer.owner.len != 0;
    }
    pub fn isActive(self: *const Unit) bool {
        return policy.active(self.active_state.slice());
    }
    pub fn isStarting(self: *const Unit) bool {
        return policy.starting(self.pending, self.active_state.slice());
    }
    pub fn bootEnabled(self: *const Unit) bool {
        return policy.bootEnabled(self.file_state.slice());
    }
    pub fn canStart(self: *const Unit) bool {
        return self.managerPresent() and policy.canStart(self.found, self.file_state.slice(), self.pending);
    }
    pub fn canBoot(self: *const Unit) bool {
        return self.managerPresent() and policy.canBoot(self.found, self.file_state.slice(), self.pending);
    }
    fn ownerChanged(data: *anyopaque, reset: bool) void {
        const self: *Unit = @ptrCast(@alignCast(data));
        if (reset) {
            self.clearTimers();
            self.unit_path = .{};
            self.active_state = .{};
            self.sub_state = .{};
            self.file_state = .{};
            self.found = false;
            self.resolved = false;
            self.resolving = false;
            self.reading = false;
            self.read_failed = false;
            self.dirty = false;
            self.pending = null;
            self.err = null;
            if (self.peer.owner.len != 0) {
                // systemd only delivers job and unit signals to subscribers.
                self.peer.call(1, manager_path, manager_if, "Subscribe", null, "()", 2000, subscribed) catch {};
                self.resolve();
            }
        }
        self.emit();
    }
    fn subscribed(_: *anyopaque, _: u64, value: ?*V, remote: ?[]const u8) void {
        if (value == null) log.debug("event=bluetooth-failed op=Subscribe error={s}", .{remote orelse "transport"});
    }
    /// LoadUnit also loads a unit file that is not in memory yet, so a disabled
    /// service still reports its real UnitFileState instead of NoSuchUnit.
    fn resolve(self: *Unit) void {
        if (self.resolving or self.peer.owner.len == 0) return;
        self.resolving = true;
        self.peer.call(2, manager_path, manager_if, "LoadUnit", d.tuple(&.{d.str(policy.unit_name)}), "(o)", 5000, unitDone) catch {
            self.resolving = false;
            self.resolved = true;
            self.err = "Could not read the Bluetooth service state.";
            self.emit();
        };
    }
    fn unitDone(data: *anyopaque, _: u64, value: ?*V, remote: ?[]const u8) void {
        const self: *Unit = @ptrCast(@alignCast(data));
        self.resolving = false;
        self.resolved = true;
        if (value) |v| {
            const path = v.getChildValue(0);
            defer path.unref();
            const raw = std.mem.span(path.getString(null));
            if (raw.len == 0 or raw.len > 512) {
                self.found = false;
                self.err = "Could not read the Bluetooth service state.";
            } else {
                self.unit_path.set(raw);
                self.found = true;
                self.err = null;
                self.scheduleRead();
            }
        } else {
            self.found = false;
            self.unit_path = .{};
            self.active_state = .{};
            self.sub_state = .{};
            self.file_state = .{};
            // An absent unit file is a real state, not a request failure.
            self.err = if (remote != null and std.mem.eql(u8, remote.?, "org.freedesktop.systemd1.NoSuchUnit")) null else policy.errorText(remote);
        }
        self.emit();
    }
    fn read(self: *Unit) void {
        if (self.reading or self.unit_path.len == 0 or self.peer.owner.len == 0) return;
        self.reading = true;
        self.peer.call(3, self.unit_path.z(), props_if, "GetAll", d.tuple(&.{d.str(unit_if)}), "(a{sv})", 5000, readDone) catch {
            self.reading = false;
            self.read_failed = true;
            self.err = "Bluetooth service state unavailable.";
            self.emit();
        };
    }
    fn readDone(data: *anyopaque, _: u64, value: ?*V, _: ?[]const u8) void {
        const self: *Unit = @ptrCast(@alignCast(data));
        self.reading = false;
        if (value) |v| {
            const props = v.getChildValue(0);
            defer props.unref();
            self.active_state.set(d.string(props, "ActiveState", "s").slice());
            self.sub_state.set(d.string(props, "SubState", "s").slice());
            self.file_state.set(d.string(props, "UnitFileState", "s").slice());
            self.found = true;
            // A recovered read clears read errors, never a failed request's error.
            if (self.read_failed) {
                self.read_failed = false;
                self.err = null;
            }
            if (self.pending) |action| if (policy.confirmed(action, self.active_state.slice(), self.file_state.slice())) self.finish(null);
        } else {
            self.read_failed = true;
            self.err = "Bluetooth service state unavailable.";
        }
        if (self.dirty) {
            self.dirty = false;
            self.read();
        }
        self.emit();
    }
    fn signal(data: *anyopaque, object_path: []const u8, iface: []const u8, method: []const u8, params: *V) void {
        const self: *Unit = @ptrCast(@alignCast(data));
        if (std.mem.eql(u8, iface, props_if) and std.mem.eql(u8, method, "PropertiesChanged") and self.unit_path.len != 0 and std.mem.eql(u8, object_path, self.unit_path.slice())) {
            self.scheduleRead();
            return;
        }
        if (!std.mem.eql(u8, object_path, manager_path) or !std.mem.eql(u8, iface, manager_if)) return;
        if (std.mem.eql(u8, method, "JobRemoved")) {
            if (params.nChildren() < 4) return;
            const unit = params.getChildValue(2);
            defer unit.unref();
            if (!std.mem.eql(u8, std.mem.span(unit.getString(null)), policy.unit_name)) return;
            const result = params.getChildValue(3);
            defer result.unref();
            if (self.pending != null and !std.mem.eql(u8, std.mem.span(result.getString(null)), "done")) {
                self.finish("The Bluetooth service job did not complete.");
                return;
            }
            self.scheduleRead();
        } else if (std.mem.eql(u8, method, "UnitNew") or std.mem.eql(u8, method, "UnitRemoved")) {
            if (params.nChildren() < 1) return;
            const unit = params.getChildValue(0);
            defer unit.unref();
            if (!std.mem.eql(u8, std.mem.span(unit.getString(null)), policy.unit_name)) return;
            if (std.mem.eql(u8, method, "UnitRemoved")) {
                self.unit_path = .{};
                self.found = false;
            }
            if (self.unit_path.len == 0) self.resolve();
        } else if (std.mem.eql(u8, method, "Reloading")) {
            if (params.nChildren() < 1) return;
            const reloading = params.getChildValue(0);
            defer reloading.unref();
            if (reloading.getBoolean() == 0) {
                self.unit_path = .{};
                self.resolve();
            }
        }
    }
    fn scheduleRead(self: *Unit) void {
        self.dirty = true;
        if (self.refresh_timer == 0) self.refresh_timer = glib.timeoutAdd(100, tick, self);
    }
    fn tick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Unit = @ptrCast(@alignCast(data.?));
        self.refresh_timer = 0;
        if (self.dirty and !self.reading) {
            self.dirty = false;
            self.read();
        }
        return 0;
    }
    pub fn request(self: *Unit, owner: ownership.Owner, epoch: u64, action: Action) !void {
        if (!self.interest.contains(owner) or epoch != self.peer.epoch or self.pending != null or self.peer.owner.len == 0) return error.Unavailable;
        switch (action) {
            .service_on => if (!policy.canStart(self.found, self.file_state.slice(), null)) return error.Unavailable,
            .service_off => if (!self.found) return error.Unavailable,
            .boot_on, .boot_off => if (!policy.canBoot(self.found, self.file_state.slice(), null)) return error.Unavailable,
        }
        self.sequence += 1;
        self.pending = action;
        self.err = null;
        self.read_failed = false;
        self.deadline = glib.timeoutAdd(15000, expired, self);
        const result = switch (action) {
            .service_on => self.peer.call(self.sequence, manager_path, manager_if, "StartUnit", d.tuple(&.{ d.str(policy.unit_name), d.str("replace") }), "(o)", 15000, actionDone),
            .service_off => self.peer.call(self.sequence, manager_path, manager_if, "StopUnit", d.tuple(&.{ d.str(policy.unit_name), d.str("replace") }), "(o)", 15000, actionDone),
            .boot_on => self.peer.call(self.sequence, manager_path, manager_if, "EnableUnitFiles", d.tuple(&.{ d.array("s", &.{d.str(policy.unit_name)}), V.newBoolean(0), V.newBoolean(0) }), "(ba(sss))", 15000, actionDone),
            .boot_off => self.peer.call(self.sequence, manager_path, manager_if, "DisableUnitFiles", d.tuple(&.{ d.array("s", &.{d.str(policy.unit_name)}), V.newBoolean(0) }), "(a(sss))", 15000, actionDone),
        };
        result catch |err| {
            self.finish(policy.errorText(null));
            return err;
        };
        self.emit();
    }
    fn actionDone(data: *anyopaque, token: u64, value: ?*V, remote: ?[]const u8) void {
        const self: *Unit = @ptrCast(@alignCast(data));
        if (token != self.sequence or self.pending == null) return;
        if (value == null) {
            log.debug("event=bluetooth-failed op=unit-request error={s}", .{remote orelse "transport"});
            self.finish(policy.errorText(remote));
            return;
        }
        // The job is queued (or the unit files changed); fresh properties confirm.
        self.scheduleRead();
    }
    fn finish(self: *Unit, err: ?[]const u8) void {
        self.pending = null;
        if (self.deadline != 0) _ = glib.Source.remove(self.deadline);
        self.deadline = 0;
        self.err = err;
        self.read_failed = false;
        self.scheduleRead();
        self.emit();
    }
    fn expired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Unit = @ptrCast(@alignCast(data.?));
        self.deadline = 0;
        if (self.pending != null) self.finish("The Bluetooth service request timed out.");
        return 0;
    }
};
