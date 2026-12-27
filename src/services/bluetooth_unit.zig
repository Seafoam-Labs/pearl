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

fn remoteIs(remote: ?[]const u8, name: []const u8) bool {
    return remote != null and std.mem.eql(u8, remote.?, name);
}
fn missingUnitFile(remote: ?[]const u8) bool {
    // GetUnitFileState reports a missing file as FileNotFound; older or
    // synthetic peers may use systemd's NoSuchUnit error instead.
    return remoteIs(remote, "org.freedesktop.DBus.Error.FileNotFound") or remoteIs(remote, "org.freedesktop.systemd1.NoSuchUnit");
}
fn unitNotLoaded(remote: ?[]const u8) bool {
    return remoteIs(remote, "org.freedesktop.systemd1.NoSuchUnit");
}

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
    loaded: bool = false,
    resolved: bool = false,
    resolving: bool = false,
    resolve_again: bool = false,
    resolve_generation: u64 = 0,
    reading: bool = false,
    read_generation: u64 = 0,
    read_failed: bool = false,
    dirty: bool = false,
    pending: ?Action = null,
    action_accepted: bool = false,
    request_failed: bool = false,
    failed_action: ?Action = null,
    file_present: bool = false,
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
        self.action_accepted = false;
        self.request_failed = false;
        self.failed_action = null;
        self.file_present = false;
        self.read_failed = false;
        self.resolve_generation += 1;
        self.read_generation += 1;
        self.loaded = false;
        self.resolving = false;
        self.resolve_again = false;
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
        return self.managerPresent() and self.resolved and policy.canStart(self.found, self.file_state.slice(), self.pending);
    }
    pub fn canBoot(self: *const Unit) bool {
        return self.managerPresent() and self.resolved and policy.canBoot(self.found, self.file_state.slice(), self.pending);
    }
    fn ownerChanged(data: *anyopaque, reset: bool) void {
        const self: *Unit = @ptrCast(@alignCast(data));
        if (reset) {
            self.clearTimers();
            self.resolve_generation += 1;
            self.read_generation += 1;
            self.unit_path = .{};
            self.active_state = .{};
            self.sub_state = .{};
            self.file_state = .{};
            self.found = false;
            self.loaded = false;
            self.resolved = false;
            self.resolving = false;
            self.resolve_again = false;
            self.reading = false;
            self.read_failed = false;
            self.request_failed = false;
            self.failed_action = null;
            self.file_present = false;
            self.dirty = false;
            self.pending = null;
            self.action_accepted = false;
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
    /// Read unit-file and loaded-unit state without pinning an inactive unit.
    /// GetUnitFileState works for disabled and masked files; GetUnit only
    /// returns a path for a unit already in systemd's memory.
    fn resolve(self: *Unit) void {
        if (self.peer.owner.len == 0) return;
        if (self.resolving) {
            self.resolve_again = true;
            return;
        }
        self.read_generation += 1;
        self.reading = false;
        self.resolving = true;
        self.resolve_again = false;
        self.resolve_generation += 1;
        self.peer.call(self.resolve_generation, manager_path, manager_if, "GetUnitFileState", d.tuple(&.{d.str(policy.unit_name)}), "(s)", 5000, fileStateDone) catch {
            self.setReadError("Could not read the Bluetooth service state.");
            self.finishResolve();
        };
    }
    fn finishResolve(self: *Unit) void {
        self.resolving = false;
        const again = self.resolve_again;
        self.resolve_again = false;
        self.resolved = !again;
        self.emit();
        if (again) self.resolve();
    }
    fn clearReadError(self: *Unit) void {
        self.read_failed = false;
        if (!self.request_failed) self.err = null;
    }
    fn setReadError(self: *Unit, message: ?[]const u8) void {
        self.read_failed = true;
        if (!self.request_failed) self.err = message;
    }
    fn confirmPending(self: *Unit) void {
        if (!self.action_accepted) return;
        if (self.pending) |action| {
            if (policy.confirmed(action, self.active_state.slice(), self.file_state.slice())) self.finish(null);
        }
    }
    /// A failed request's error lingers until a fresh read shows the unit
    /// actually reached the state that request wanted.
    fn recoverRequestError(self: *Unit) void {
        if (!self.request_failed) return;
        const action = self.failed_action orelse return;
        if (policy.confirmed(action, self.active_state.slice(), self.file_state.slice())) {
            self.request_failed = false;
            self.failed_action = null;
            self.err = null;
        }
    }
    fn fileStateDone(data: *anyopaque, token: u64, value: ?*V, remote: ?[]const u8) void {
        const self: *Unit = @ptrCast(@alignCast(data));
        if (token != self.resolve_generation or !self.resolving) return;
        const v = value orelse {
            if (!missingUnitFile(remote)) {
                self.setReadError(policy.errorText(remote));
                self.finishResolve();
                return;
            }
            // An absent unit file is a real state, not a request failure. The
            // unit may still be loaded (running after its file was removed), so
            // ask GetUnit before deciding the service is gone.
            self.file_present = false;
            self.file_state = .{};
            self.clearReadError();
            self.peer.call(token, manager_path, manager_if, "GetUnit", d.tuple(&.{d.str(policy.unit_name)}), "(o)", 5000, unitDone) catch {
                self.setReadError("Could not read the Bluetooth service state.");
                self.finishResolve();
            };
            return;
        };
        if (!d.is(v, "(s)")) {
            self.setReadError("Could not read the Bluetooth service state.");
            self.finishResolve();
            return;
        }
        const state = v.getChildValue(0);
        defer state.unref();
        const raw = std.mem.span(state.getString(null));
        if (raw.len == 0 or raw.len > 32) {
            self.setReadError("Could not read the Bluetooth service state.");
            self.finishResolve();
            return;
        }
        self.file_state.set(raw);
        self.file_present = true;
        self.found = true;
        self.clearReadError();
        self.peer.call(token, manager_path, manager_if, "GetUnit", d.tuple(&.{d.str(policy.unit_name)}), "(o)", 5000, unitDone) catch {
            self.setReadError("Could not read the Bluetooth service state.");
            self.finishResolve();
        };
    }
    fn unitDone(data: *anyopaque, token: u64, value: ?*V, remote: ?[]const u8) void {
        const self: *Unit = @ptrCast(@alignCast(data));
        if (token != self.resolve_generation or !self.resolving) return;
        if (value) |v| {
            if (!d.is(v, "(o)")) {
                self.setReadError("Could not read the Bluetooth service state.");
                self.finishResolve();
                return;
            }
            const path = v.getChildValue(0);
            defer path.unref();
            const raw = std.mem.span(path.getString(null));
            if (raw.len == 0 or raw.len > 512) {
                self.setReadError("Could not read the Bluetooth service state.");
                self.finishResolve();
                return;
            }
            self.unit_path.set(raw);
            self.loaded = true;
            self.found = true;
            self.clearReadError();
            self.finishResolve();
            if (!self.resolving and self.loaded) self.scheduleRead();
        } else {
            self.loaded = false;
            self.read_generation += 1;
            self.reading = false;
            if (unitNotLoaded(remote)) {
                // Not in systemd's memory: a real inactive state when the file
                // exists, and truly gone only when the file is missing too.
                // Never load it just to display its runtime state.
                self.found = self.file_present;
                if (self.file_present) {
                    self.active_state.set("inactive");
                    self.sub_state.set("dead");
                } else {
                    self.unit_path = .{};
                    self.active_state = .{};
                    self.sub_state = .{};
                }
                self.clearReadError();
            } else {
                self.active_state = .{};
                self.sub_state = .{};
                self.setReadError(policy.errorText(remote));
            }
            self.confirmPending();
            self.recoverRequestError();
            self.finishResolve();
        }
    }
    fn read(self: *Unit) void {
        if (self.resolving or self.reading or !self.loaded or self.unit_path.len == 0 or self.peer.owner.len == 0) return;
        self.reading = true;
        self.read_generation += 1;
        self.peer.call(self.read_generation, self.unit_path.z(), props_if, "GetAll", d.tuple(&.{d.str(unit_if)}), "(a{sv})", 5000, readDone) catch {
            self.reading = false;
            self.setReadError("Bluetooth service state unavailable.");
            self.emit();
        };
    }
    fn readDone(data: *anyopaque, token: u64, value: ?*V, remote: ?[]const u8) void {
        const self: *Unit = @ptrCast(@alignCast(data));
        if (token != self.read_generation) return;
        self.reading = false;
        if (!self.loaded or self.unit_path.len == 0) return;
        var refresh = false;
        if (value) |v| {
            if (!d.is(v, "(a{sv})")) {
                self.setReadError("Bluetooth service state unavailable.");
            } else {
                const props = v.getChildValue(0);
                defer props.unref();
                self.active_state.set(d.string(props, "ActiveState", "s").slice());
                self.sub_state.set(d.string(props, "SubState", "s").slice());
                const file_state = d.string(props, "UnitFileState", "s");
                if (file_state.len != 0) self.file_state.set(file_state.slice());
                self.found = true;
                // A recovered read clears read errors, never a failed request's error.
                self.clearReadError();
                self.confirmPending();
                self.recoverRequestError();
            }
        } else if (unitNotLoaded(remote)) {
            self.loaded = false;
            self.active_state.set("inactive");
            self.sub_state.set("dead");
            self.clearReadError();
            self.confirmPending();
            self.recoverRequestError();
            refresh = true;
        } else {
            self.setReadError("Bluetooth service state unavailable.");
        }
        if (self.dirty) {
            self.dirty = false;
            if (self.loaded and self.unit_path.len != 0) self.read() else self.resolve();
        }
        if (refresh and !self.resolving) self.resolve();
        self.emit();
    }
    fn signal(data: *anyopaque, object_path: []const u8, iface: []const u8, method: []const u8, params: *V) void {
        const self: *Unit = @ptrCast(@alignCast(data));
        if (std.mem.eql(u8, iface, props_if) and std.mem.eql(u8, method, "PropertiesChanged") and self.unit_path.len != 0 and std.mem.eql(u8, object_path, self.unit_path.slice())) {
            if (self.loaded) self.scheduleRead() else self.resolve();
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
            self.read_generation += 1;
            self.reading = false;
            if (std.mem.eql(u8, method, "UnitRemoved")) {
                // Garbage collection is not a request to load the unit again.
                // Keep the last runtime state until a fresh read settles it;
                // systemd only collects inactive units, so it stays accurate.
                self.loaded = false;
            } else {
                self.loaded = true;
                self.unit_path = .{};
                self.found = true;
            }
            self.resolve();
        } else if (std.mem.eql(u8, method, "Reloading")) {
            if (params.nChildren() < 1) return;
            const reloading = params.getChildValue(0);
            defer reloading.unref();
            if (reloading.getBoolean() == 0) {
                self.loaded = false;
                self.read_generation += 1;
                self.reading = false;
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
        if (self.dirty and !self.reading and self.peer.owner.len != 0) {
            self.dirty = false;
            if (self.resolving) {
                self.resolve_again = true;
            } else if (self.loaded and self.unit_path.len != 0) self.read() else self.resolve();
        }
        return 0;
    }
    pub fn request(self: *Unit, owner: ownership.Owner, epoch: u64, action: Action) !void {
        if (!self.interest.contains(owner) or epoch != self.peer.epoch or self.pending != null or self.peer.owner.len == 0 or !self.resolved) return error.Unavailable;
        switch (action) {
            .service_on => if (!policy.canStart(self.found, self.file_state.slice(), null)) return error.Unavailable,
            .service_off => if (!self.found) return error.Unavailable,
            .boot_on, .boot_off => if (!policy.canBoot(self.found, self.file_state.slice(), null)) return error.Unavailable,
        }
        self.sequence += 1;
        self.pending = action;
        self.action_accepted = false;
        self.request_failed = false;
        self.failed_action = null;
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
        self.action_accepted = true;
        self.scheduleRead();
    }
    fn finish(self: *Unit, err: ?[]const u8) void {
        self.failed_action = if (err != null) self.pending else null;
        self.pending = null;
        self.action_accepted = false;
        if (self.deadline != 0) _ = glib.Source.remove(self.deadline);
        self.deadline = 0;
        self.err = err;
        self.request_failed = err != null;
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
