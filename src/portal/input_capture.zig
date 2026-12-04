//! org.freedesktop.impl.portal.InputCapture backend interface (issue #198).
//!
//! D-Bus marshalling, session table and restore-token shuttling live here.
//! Input interception, approval decisions, barrier geometry and the EIS
//! endpoint are owned by the Aqueous compositor and reached through the
//! private aqueous-input-capture-v1 Wayland bridge on GTK's connection.
//! This module never links libei and never sees input events; it only
//! forwards the EIS connection fd returned by the compositor.

const std = @import("std");
const ffi = @import("ffi.zig");
const backend = @import("backend.zig");
const contracts = @import("contracts.zig");
const Portal = @import("types.zig").Portal;
const Request = @import("types.zig").Request;
const object = @import("gobject2");
const gdkwayland = @import("gdkwayland4");
const wl = @import("wayland").client.wl;
const aq = @import("wayland").client.aqueous;
const i18n = @import("i18n");

const a = std.heap.c_allocator;
const linux = std.os.linux;
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

const iface = "org.freedesktop.impl.portal.InputCapture";
const session_iface = "org.freedesktop.impl.portal.Session";
const session_prefix = "/org/freedesktop/portal/desktop/session/";
const cap_keyboard: u32 = 1;
const cap_pointer: u32 = 2;
const cap_supported: u32 = cap_keyboard | cap_pointer;
const max_pending = 8;
const max_barriers = 64;

pub var bus: ?*ffi.GDBusConnection = null;
var wl_display: ?*wl.Display = null;
var registry: ?*wl.Registry = null;
var manager: ?*aq.InputCaptureManagerV1 = null;
var manager_global: ?u32 = null;
var authorized = false;
var sessions: ?*ffi.GHashTable = null;
var session_node: ?*ffi.GDBusNodeInfo = null;
var retry_source: ffi.guint = 0;

const Pending = struct {
    session: *Session,
    serial: u32,
    kind: enum { zones, barriers, enable, disable, release, connect_eis },
    invocation: ?*ffi.GDBusMethodInvocation = null,
    request: [*c]Request = null,
    local_failed: ?*ffi.GVariant = null,
};

const Session = struct {
    handle: [*:0]u8,
    app_id: [*:0]u8,
    bridge: ?*aq.InputCaptureSessionV1 = null,
    registration: ffi.guint = 0,
    started: bool = false,
    eis_connected: bool = false,
    capabilities: u32 = 0,
    serial: u32 = 0,
    pending: [max_pending]?*Pending = .{ null, null, null, null, null, null, null, null },
    start_request: [*c]Request = null,
    start_serial: u32 = 0,
    dialog: ?*ffi.GtkDialog = null,

    fn nextSerial(self: *Session) u32 {
        self.serial +%= 1;
        return self.serial;
    }

    fn storePending(self: *Session, pt: *Pending) bool {
        for (&self.pending) |*slot| {
            if (slot.* == null) {
                slot.* = pt;
                return true;
            }
        }
        return false;
    }

    fn takePending(self: *Session, serial: u32) ?*Pending {
        for (&self.pending) |*slot| {
            if (slot.*) |pt| {
                if (pt.serial == serial) {
                    slot.* = null;
                    return pt;
                }
            }
        }
        return null;
    }
};

fn flush() void {
    if (wl_display) |d| {
        _ = d.flush();
    }
}

fn ready() bool {
    return manager != null and authorized;
}

// ---------------------------------------------------------------------------
// Session records
// ---------------------------------------------------------------------------

fn sessionFree(data: ffi.gpointer) callconv(.c) void {
    const s: *Session = @ptrCast(@alignCast(data));
    for (&s.pending) |*slot| {
        if (slot.*) |pt| {
            slot.* = null;
            finishPending(pt, 2, null);
            a.destroy(pt);
        }
    }
    if (s.start_request != null) {
        backend.portal_complete(s.start_request, 2, null);
        s.start_request = null;
    }
    destroyDialog(s);
    if (s.bridge) |b| b.destroy();
    if (s.registration != 0 and bus != null) {
        _ = ffi.g_dbus_connection_unregister_object(bus, s.registration);
    }
    ffi.g_free(s.handle);
    ffi.g_free(s.app_id);
    a.destroy(s);
}

fn lookupSession(path: [*c]const u8) ?*Session {
    if (sessions == null or path == null) return null;
    const data = ffi.g_hash_table_lookup(sessions, path) orelse return null;
    return @ptrCast(@alignCast(data));
}

fn createSessionRecord(p: [*c]Portal, handle: [*c]const u8, app_id: [*c]const u8) ?*Session {
    if (ffi.strlen(handle) > 1024 or ffi.strlen(app_id) > 255 or
        ffi.g_str_has_prefix(handle, session_prefix) == 0 or
        ffi.g_hash_table_contains(sessions, handle) != 0)
    {
        return null;
    }
    if (ffi.g_hash_table_size(sessions) >= 16) return null;
    const bridge = manager.?.getSession() catch return null;
    const s = a.create(Session) catch {
        bridge.destroy();
        return null;
    };
    s.* = .{
        .handle = ffi.g_strdup(handle),
        .app_id = ffi.g_strdup(app_id),
        .bridge = bridge,
    };
    bridge.setListener(*Session, sessionEvent, s);
    var err: [*c]ffi.GError = null;
    s.registration = ffi.g_dbus_connection_register_object(p.*.bus, handle, session_node.?.*.f_interfaces.?[0], &session_vtable, s, null, &err);
    if (err != null) ffi.g_error_free(err);
    if (s.registration == 0) {
        bridge.destroy();
        ffi.g_free(s.handle);
        ffi.g_free(s.app_id);
        a.destroy(s);
        return null;
    }
    _ = ffi.g_hash_table_insert(sessions, s.handle, s);
    return s;
}

fn closeSession(s: *Session) void {
    // Removing from the table runs sessionFree, which finishes pending calls.
    _ = ffi.g_hash_table_remove(sessions, s.handle);
}

pub fn cancelAll() callconv(.c) void {
    if (sessions == null) return;
    var keys: std.ArrayList([*:0]u8) = .empty;
    defer keys.deinit(a);
    var iter: ffi.GHashTableIter = undefined;
    var key: ffi.gpointer = undefined;
    var value: ffi.gpointer = undefined;
    ffi.g_hash_table_iter_init(&iter, sessions);
    while (ffi.g_hash_table_iter_next(&iter, &key, &value) != 0) {
        keys.append(a, @ptrCast(@alignCast(key))) catch continue;
    }
    for (keys.items) |k| _ = ffi.g_hash_table_remove(sessions, k);
}

// ---------------------------------------------------------------------------
// Pending call completion
// ---------------------------------------------------------------------------

fn finishPending(pt: *Pending, response: ffi.guint, results: ?*ffi.GVariant) void {
    if (pt.request != null) {
        backend.portal_complete(pt.request, response, results);
        return;
    }
    if (pt.invocation) |inv| {
        if (pt.kind == .connect_eis) {
            // The fd is delivered by the eis_fd handler, not here.
            backend.portal_error(inv, "Failed", "Input capture connection failed");
        } else {
            ffi.g_dbus_method_invocation_return_value(inv, ffi.g_variant_new("(u@a{sv})", response, if (results != null) results else backend.portal_empty()));
        }
        ffi.g_object_unref(inv);
        pt.invocation = null;
    }
    if (pt.local_failed) |v| ffi.g_variant_unref(v);
}

fn failInvocation(invocation: ?*ffi.GDBusMethodInvocation, name: [*c]const u8, message: [*c]const u8) void {
    backend.portal_error(invocation, name, message);
}

/// Session-based methods carry (o handle, o session_handle, s app_id,
/// s parent_window, ...) while the shared request helper expects
/// (o handle, s app_id, s parent_window, ...). Normalize before delegating.
fn sessionRequest(p: [*c]Portal, invocation: ?*ffi.GDBusMethodInvocation, params: ?*ffi.GVariant, method: [*c]const u8, options_index: ffi.guint, has_parent: bool) [*c]Request {
    var handle: [*c]const u8 = undefined;
    var app_id: [*c]const u8 = undefined;
    var parent: [*c]const u8 = "";
    ffi.g_variant_get_child(params, 0, "&o", &handle);
    ffi.g_variant_get_child(params, 2, "&s", &app_id);
    if (has_parent) ffi.g_variant_get_child(params, 3, "&s", &parent);
    const options = ffi.g_variant_get_child_value(params, options_index);
    defer if (options != null) ffi.g_variant_unref(options);
    const normalized = ffi.g_variant_new("(o&s&s@a{sv})", handle, app_id, parent, options);
    return backend.portal_request(p, invocation, normalized, method, 3);
}

// ---------------------------------------------------------------------------
// D-Bus method dispatch
// ---------------------------------------------------------------------------

pub fn call(p: [*c]Portal, member: [*c]const u8, params: ?*ffi.GVariant, invocation: ?*ffi.GDBusMethodInvocation) callconv(.c) void {
    if (ffi.strcmp(member, "CreateSession") == 0) {
        createSession(p, params, invocation, false);
    } else if (ffi.strcmp(member, "CreateSession2") == 0) {
        createSession(p, params, invocation, true);
    } else if (ffi.strcmp(member, "Start") == 0) {
        startSession(p, params, invocation);
    } else if (ffi.strcmp(member, "GetZones") == 0) {
        getZones(p, params, invocation);
    } else if (ffi.strcmp(member, "SetPointerBarriers") == 0) {
        setPointerBarriers(p, params, invocation);
    } else if (ffi.strcmp(member, "Enable") == 0 or ffi.strcmp(member, "Disable") == 0) {
        enableDisable(params, invocation, ffi.strcmp(member, "Enable") == 0);
    } else if (ffi.strcmp(member, "Release") == 0) {
        release(params, invocation);
    } else if (ffi.strcmp(member, "ConnectToEIS") == 0) {
        connectToEIS(params, invocation);
    } else {
        failInvocation(invocation, "UnknownMethod", "Unknown InputCapture method");
    }
}

fn requestedCapabilities(options: ?*ffi.GVariant) ?u32 {
    const caps = backend.portal_option(options, "capabilities", "u") orelse return null;
    defer ffi.g_variant_unref(caps);
    const value = ffi.g_variant_get_uint32(caps) & cap_supported;
    if (value == 0) return null;
    return value;
}

fn createSession(p: [*c]Portal, params: ?*ffi.GVariant, invocation: ?*ffi.GDBusMethodInvocation, v2: bool) void {
    var handle: [*c]const u8 = undefined;
    var session_handle: [*c]const u8 = undefined;
    var app_id: [*c]const u8 = undefined;
    var options: ?*ffi.GVariant = null;
    if (v2) {
        ffi.g_variant_get_child(params, 0, "&o", &session_handle);
        ffi.g_variant_get_child(params, 1, "&s", &app_id);
        options = ffi.g_variant_get_child_value(params, 2);
    } else {
        ffi.g_variant_get_child(params, 0, "&o", &handle);
        ffi.g_variant_get_child(params, 1, "&o", &session_handle);
        ffi.g_variant_get_child(params, 2, "&s", &app_id);
        options = ffi.g_variant_get_child_value(params, 4);
    }
    defer if (options != null) ffi.g_variant_unref(options);
    if (!ready()) {
        failInvocation(invocation, "Failed", "Input capture is unavailable in this session");
        return;
    }
    const caps: u32 = if (v2) 0 else (requestedCapabilities(options) orelse {
        failInvocation(invocation, "InvalidArgument", "capabilities is required and must be nonzero");
        return;
    });
    const s = createSessionRecord(p, session_handle, app_id) orelse {
        failInvocation(invocation, "InvalidArgument", "Invalid or duplicate session handle");
        return;
    };
    if (v2) {
        ffi.g_dbus_method_invocation_return_value(invocation, ffi.g_variant_new("(@a{sv})", backend.portal_empty()));
        return;
    }
    // Deprecated v1 path: create and start in one step.
    const r = sessionRequest(p, invocation, params, "CreateSession", 4, true);
    if (r == null) {
        closeSession(s);
        return;
    }
    const serial = s.nextSerial();
    s.start_request = r;
    s.start_serial = serial;
    s.bridge.?.start(serial, app_id, caps, "", 0, "", 0);
    flush();
}

fn startSession(p: [*c]Portal, params: ?*ffi.GVariant, invocation: ?*ffi.GDBusMethodInvocation) void {
    var session_handle: [*c]const u8 = undefined;
    ffi.g_variant_get_child(params, 1, "&o", &session_handle);
    const s = lookupSession(session_handle) orelse {
        failInvocation(invocation, "InvalidArgument", "Unknown session");
        return;
    };
    if (s.started or s.start_request != null) {
        failInvocation(invocation, "Failed", "Session already started");
        return;
    }
    if (!ready()) {
        failInvocation(invocation, "Failed", "Input capture is unavailable in this session");
        return;
    }
    const options = ffi.g_variant_get_child_value(params, 4);
    defer if (options != null) ffi.g_variant_unref(options);
    const caps = requestedCapabilities(options) orelse {
        failInvocation(invocation, "InvalidArgument", "capabilities is required and must be nonzero");
        return;
    };
    var persist: ffi.guint32 = 0;
    if (backend.portal_option(options, "persist_mode", "u")) |v| {
        persist = ffi.g_variant_get_uint32(v);
        ffi.g_variant_unref(v);
    }
    if (persist > 2) {
        failInvocation(invocation, "InvalidArgument", "Invalid persist_mode");
        return;
    }
    var vendor: [*c]const u8 = "";
    var version: ffi.guint32 = 0;
    var credential: [*c]const u8 = "";
    var private: ?*ffi.GVariant = null;
    if (ffi.g_variant_lookup(options, "restore_data", "(&suv)", &vendor, &version, &private) != 0) {
        defer if (private != null) ffi.g_variant_unref(private);
        if (private == null or ffi.g_variant_is_of_type(private, ffi.g_variant_type_checked_("s")) == 0) {
            vendor = "";
            version = 0;
        } else {
            credential = ffi.g_variant_get_string(private, null);
        }
    }
    const r = sessionRequest(p, invocation, params, "Start", 4, true);
    if (r == null) return;
    const serial = s.nextSerial();
    s.start_request = r;
    s.start_serial = serial;
    s.bridge.?.start(serial, s.app_id, caps, vendor, version, credential, persist);
    flush();
}

fn getZones(p: [*c]Portal, params: ?*ffi.GVariant, invocation: ?*ffi.GDBusMethodInvocation) void {
    var session_handle: [*c]const u8 = undefined;
    ffi.g_variant_get_child(params, 1, "&o", &session_handle);
    const s = lookupSession(session_handle) orelse {
        failInvocation(invocation, "InvalidArgument", "Unknown session");
        return;
    };
    if (!s.started) {
        failInvocation(invocation, "Failed", "Session not started");
        return;
    }
    const r = sessionRequest(p, invocation, params, "GetZones", 3, false);
    if (r == null) return;
    const pt = a.create(Pending) catch {
        backend.portal_complete(r, 2, null);
        return;
    };
    pt.* = .{ .session = s, .serial = s.nextSerial(), .kind = .zones, .request = r };
    if (!s.storePending(pt)) {
        a.destroy(pt);
        backend.portal_complete(r, 2, null);
        return;
    }
    s.bridge.?.getZones(pt.serial);
    flush();
}

fn setPointerBarriers(p: [*c]Portal, params: ?*ffi.GVariant, invocation: ?*ffi.GDBusMethodInvocation) void {
    var session_handle: [*c]const u8 = undefined;
    ffi.g_variant_get_child(params, 1, "&o", &session_handle);
    const s = lookupSession(session_handle) orelse {
        failInvocation(invocation, "InvalidArgument", "Unknown session");
        return;
    };
    if (!s.started) {
        failInvocation(invocation, "Failed", "Session not started");
        return;
    }
    const barriers = ffi.g_variant_get_child_value(params, 4);
    defer if (barriers != null) ffi.g_variant_unref(barriers);
    var zone_set: ffi.guint32 = 0;
    ffi.g_variant_get_child(params, 5, "u", &zone_set);
    const n = ffi.g_variant_n_children(barriers);
    if (n > max_barriers) {
        failInvocation(invocation, "InvalidArgument", "Too many barriers");
        return;
    }
    var records: std.ArrayList(u8) = .empty;
    defer records.deinit(a);
    var local_failed: ffi.GVariantBuilder = undefined;
    ffi.g_variant_builder_init(&local_failed, ffi.g_variant_type_checked_("au"));
    var have_local = false;
    var i: ffi.gsize = 0;
    while (i < n) : (i += 1) {
        const item = ffi.g_variant_get_child_value(barriers, i);
        defer if (item != null) ffi.g_variant_unref(item);
        var id: ffi.guint32 = 0;
        var x1: ffi.gint32 = 0;
        var y1: ffi.gint32 = 0;
        var x2: ffi.gint32 = 0;
        var y2: ffi.gint32 = 0;
        const have_id = ffi.g_variant_lookup(item, "barrier_id", "u", &id) != 0;
        const have_pos = ffi.g_variant_lookup(item, "position", "(iiii)", &x1, &y1, &x2, &y2) != 0;
        if (!have_id or !have_pos or id == 0) {
            if (have_id and id != 0) {
                ffi.g_variant_builder_add(&local_failed, "u", id);
                have_local = true;
            }
            continue;
        }
        var record: [20]u8 = undefined;
        std.mem.writeInt(u32, record[0..4], id, .little);
        std.mem.writeInt(i32, record[4..8], x1, .little);
        std.mem.writeInt(i32, record[8..12], y1, .little);
        std.mem.writeInt(i32, record[12..16], x2, .little);
        std.mem.writeInt(i32, record[16..20], y2, .little);
        records.appendSlice(a, &record) catch {
            ffi.g_variant_builder_add(&local_failed, "u", id);
            have_local = true;
        };
    }
    const r = sessionRequest(p, invocation, params, "SetPointerBarriers", 3, false);
    if (r == null) {
        ffi.g_variant_builder_clear(&local_failed);
        return;
    }
    const pt = a.create(Pending) catch {
        ffi.g_variant_builder_clear(&local_failed);
        backend.portal_complete(r, 2, null);
        return;
    };
    pt.* = .{
        .session = s,
        .serial = s.nextSerial(),
        .kind = .barriers,
        .request = r,
        .local_failed = if (have_local) ffi.g_variant_builder_end(&local_failed) else blk: {
            ffi.g_variant_builder_clear(&local_failed);
            break :blk null;
        },
    };
    if (!s.storePending(pt)) {
        if (pt.local_failed) |v| ffi.g_variant_unref(v);
        a.destroy(pt);
        backend.portal_complete(r, 2, null);
        return;
    }
    var array = wl.Array{ .size = records.items.len, .alloc = records.items.len, .data = records.items.ptr };
    s.bridge.?.setPointerBarriers(pt.serial, zone_set, &array);
    flush();
}

fn simplePending(s: *Session, invocation: ?*ffi.GDBusMethodInvocation, kind: @FieldType(Pending, "kind")) ?*Pending {
    const pt = a.create(Pending) catch {
        failInvocation(invocation, "Failed", "Out of memory");
        return null;
    };
    pt.* = .{
        .session = s,
        .serial = s.nextSerial(),
        .kind = kind,
        .invocation = @ptrCast(@alignCast(ffi.g_object_ref(@ptrCast(invocation)))),
    };
    if (!s.storePending(pt)) {
        ffi.g_object_unref(@ptrCast(invocation));
        a.destroy(pt);
        failInvocation(invocation, "Failed", "Too many pending calls");
        return null;
    }
    return pt;
}

fn enableDisable(params: ?*ffi.GVariant, invocation: ?*ffi.GDBusMethodInvocation, enable: bool) void {
    var session_handle: [*c]const u8 = undefined;
    ffi.g_variant_get_child(params, 0, "&o", &session_handle);
    const s = lookupSession(session_handle) orelse {
        failInvocation(invocation, "InvalidArgument", "Unknown session");
        return;
    };
    if (!s.started) {
        failInvocation(invocation, "Failed", "Session not started");
        return;
    }
    const pt = simplePending(s, invocation, if (enable) .enable else .disable) orelse return;
    if (enable) s.bridge.?.enable(pt.serial) else s.bridge.?.disable(pt.serial);
    flush();
}

fn release(params: ?*ffi.GVariant, invocation: ?*ffi.GDBusMethodInvocation) void {
    var session_handle: [*c]const u8 = undefined;
    ffi.g_variant_get_child(params, 0, "&o", &session_handle);
    const s = lookupSession(session_handle) orelse {
        failInvocation(invocation, "InvalidArgument", "Unknown session");
        return;
    };
    const options = ffi.g_variant_get_child_value(params, 2);
    defer if (options != null) ffi.g_variant_unref(options);
    var activation_id: ffi.guint32 = 0;
    if (backend.portal_option(options, "activation_id", "u")) |v| {
        activation_id = ffi.g_variant_get_uint32(v);
        ffi.g_variant_unref(v);
    }
    var x: f64 = 0;
    var y: f64 = 0;
    var have: ffi.guint32 = 0;
    if (backend.portal_option(options, "cursor_position", "(dd)")) |v| {
        ffi.g_variant_get(v, "(dd)", &x, &y);
        ffi.g_variant_unref(v);
        have = 1;
    }
    const pt = simplePending(s, invocation, .release) orelse return;
    s.bridge.?.release(pt.serial, activation_id, fixedFromDouble(x), fixedFromDouble(y), have);
    flush();
}

fn connectToEIS(params: ?*ffi.GVariant, invocation: ?*ffi.GDBusMethodInvocation) void {
    var session_handle: [*c]const u8 = undefined;
    ffi.g_variant_get_child(params, 0, "&o", &session_handle);
    const s = lookupSession(session_handle) orelse {
        failInvocation(invocation, "InvalidArgument", "Unknown session");
        return;
    };
    if (!s.started or s.eis_connected) {
        failInvocation(invocation, "Failed", "Session not started or EIS already connected");
        return;
    }
    const pt = simplePending(s, invocation, .connect_eis) orelse return;
    s.bridge.?.connectEis(pt.serial);
    flush();
}

fn fixedFromDouble(d: f64) wl.Fixed {
    const clamped = std.math.clamp(if (std.math.isFinite(d)) d else 0, -8_000_000, 8_000_000);
    return wl.Fixed.fromDouble(clamped);
}

// ---------------------------------------------------------------------------
// Bridge events
// ---------------------------------------------------------------------------

fn sessionEvent(_: *aq.InputCaptureSessionV1, ev: aq.InputCaptureSessionV1.Event, s: *Session) void {
    switch (ev) {
        .started => |v| {
            destroyDialog(s);
            const r = s.start_request;
            s.start_request = null;
            s.started = v.response == .success;
            s.capabilities = v.capabilities;
            if (r == null) return;
            var results: ffi.GVariantBuilder = undefined;
            ffi.g_variant_builder_init(&results, ffi.g_variant_type_checked_("a{sv}"));
            if (v.response == .success) {
                ffi.g_variant_builder_add(&results, "{sv}", @constCast("capabilities"), ffi.g_variant_new_uint32(v.capabilities));
                ffi.g_variant_builder_add(&results, "{sv}", @constCast("clipboard_enabled"), ffi.g_variant_new_boolean(0));
                if (v.restore_vendor[0] != 0) {
                    ffi.g_variant_builder_add(&results, "{sv}", @constCast("restore_data"), ffi.g_variant_new("(suv)", v.restore_vendor, v.restore_version, ffi.g_variant_new_string(v.restore_credential)));
                }
            }
            backend.portal_complete(r, @as(ffi.guint, @intCast(@backingInt(v.response))), ffi.g_variant_builder_end(&results));
        },
        .approval_pending => |v| {
            showApproval(s, v.capabilities);
        },
        .zones => |v| {
            const pt = s.takePending(v.serial) orelse return;
            defer a.destroy(pt);
            var zones: ffi.GVariantBuilder = undefined;
            ffi.g_variant_builder_init(&zones, ffi.g_variant_type_checked_("a(uuii)"));
            const bytes = v.zones.slice(u8);
            var i: usize = 0;
            while (i + 16 <= bytes.len) : (i += 16) {
                const w = std.mem.readInt(u32, bytes[i..][0..4], .little);
                const h = std.mem.readInt(u32, bytes[i + 4 ..][0..4], .little);
                const x = std.mem.readInt(i32, bytes[i + 8 ..][0..4], .little);
                const y = std.mem.readInt(i32, bytes[i + 12 ..][0..4], .little);
                ffi.g_variant_builder_add(&zones, "(uuii)", w, h, x, y);
            }
            var results: ffi.GVariantBuilder = undefined;
            ffi.g_variant_builder_init(&results, ffi.g_variant_type_checked_("a{sv}"));
            ffi.g_variant_builder_add(&results, "{sv}", @constCast("zones"), ffi.g_variant_builder_end(&zones));
            ffi.g_variant_builder_add(&results, "{sv}", @constCast("zone_set"), ffi.g_variant_new_uint32(v.zone_set));
            finishPending(pt, 0, ffi.g_variant_builder_end(&results));
        },
        .barriers_result => |v| {
            const pt = s.takePending(v.serial) orelse return;
            defer a.destroy(pt);
            var failed: ffi.GVariantBuilder = undefined;
            ffi.g_variant_builder_init(&failed, ffi.g_variant_type_checked_("au"));
            if (pt.local_failed) |lf| {
                var j: ffi.gsize = 0;
                while (j < ffi.g_variant_n_children(lf)) : (j += 1) {
                    const idv = ffi.g_variant_get_child_value(lf, j);
                    defer if (idv != null) ffi.g_variant_unref(idv);
                    ffi.g_variant_builder_add(&failed, "u", ffi.g_variant_get_uint32(idv));
                }
            }
            const bytes = v.failed.slice(u8);
            var i: usize = 0;
            while (i + 4 <= bytes.len) : (i += 4) {
                ffi.g_variant_builder_add(&failed, "u", std.mem.readInt(u32, bytes[i..][0..4], .little));
            }
            var results: ffi.GVariantBuilder = undefined;
            ffi.g_variant_builder_init(&results, ffi.g_variant_type_checked_("a{sv}"));
            ffi.g_variant_builder_add(&results, "{sv}", @constCast("failed_barriers"), ffi.g_variant_builder_end(&failed));
            finishPending(pt, 0, ffi.g_variant_builder_end(&results));
        },
        .result => |v| {
            const pt = s.takePending(v.serial) orelse return;
            defer a.destroy(pt);
            finishPending(pt, @as(ffi.guint, @intCast(@backingInt(v.response))), null);
        },
        .eis_fd => |v| {
            const pt = s.takePending(v.serial) orelse {
                _ = std.c.close(v.connection);
                return;
            };
            defer a.destroy(pt);
            const inv = pt.invocation;
            pt.invocation = null;
            if (inv == null) {
                _ = std.c.close(v.connection);
                return;
            }
            defer ffi.g_object_unref(@ptrCast(inv));
            const list = ffi.GUnixFDList.new();
            defer ffi.g_object_unref(@ptrCast(list));
            var err: [*c]ffi.GError = null;
            const index = ffi.GUnixFDList.append(list, v.connection, &err);
            _ = std.c.close(v.connection);
            if (err != null or index < 0) {
                if (err != null) ffi.g_error_free(err);
                backend.portal_error(inv, "Failed", "Could not transfer the EIS connection");
                return;
            }
            s.eis_connected = true;
            ffi.g_dbus_method_invocation_return_value_with_unix_fd_list(inv, ffi.g_variant_new("(h)", index), list);
        },
        .activated => |v| {
            var options: ffi.GVariantBuilder = undefined;
            ffi.g_variant_builder_init(&options, ffi.g_variant_type_checked_("a{sv}"));
            ffi.g_variant_builder_add(&options, "{sv}", @constCast("activation_id"), ffi.g_variant_new_uint32(v.activation_id));
            ffi.g_variant_builder_add(&options, "{sv}", @constCast("cursor_position"), ffi.g_variant_new("(dd)", v.cursor_x.toDouble(), v.cursor_y.toDouble()));
            if (v.barrier_id != 0) {
                ffi.g_variant_builder_add(&options, "{sv}", @constCast("barrier_id"), ffi.g_variant_new_uint32(v.barrier_id));
            }
            emitSignal(s, "Activated", ffi.g_variant_builder_end(&options));
        },
        .deactivated => |v| {
            var options: ffi.GVariantBuilder = undefined;
            ffi.g_variant_builder_init(&options, ffi.g_variant_type_checked_("a{sv}"));
            ffi.g_variant_builder_add(&options, "{sv}", @constCast("activation_id"), ffi.g_variant_new_uint32(v.activation_id));
            ffi.g_variant_builder_add(&options, "{sv}", @constCast("cursor_position"), ffi.g_variant_new("(dd)", v.cursor_x.toDouble(), v.cursor_y.toDouble()));
            emitSignal(s, "Deactivated", ffi.g_variant_builder_end(&options));
        },
        .zones_changed => {
            emitSignal(s, "ZonesChanged", backend.portal_empty());
        },
        .disabled => {
            emitSignal(s, "Disabled", backend.portal_empty());
        },
        .closed => {
            if (bus != null) {
                _ = ffi.g_dbus_connection_emit_signal(bus, null, s.handle, session_iface, "Closed", null, null);
            }
            closeSession(s);
        },
    }
}

fn emitSignal(s: *Session, name: [*:0]const u8, options: ?*ffi.GVariant) void {
    if (bus == null) return;
    _ = ffi.g_dbus_connection_emit_signal(bus, null, s.handle, iface, name, ffi.g_variant_new("(o@a{sv})", s.handle, if (options != null) options else backend.portal_empty()), null);
}

fn managerEvent(_: *aq.InputCaptureManagerV1, ev: aq.InputCaptureManagerV1.Event, _: ?*anyopaque) void {
    switch (ev) {
        .authorization => |v| {
            authorized = v.status == .available;
        },
        else => {},
    }
}

// ---------------------------------------------------------------------------
// Approval dialog (presentation only; the compositor decides from physical keys)
// ---------------------------------------------------------------------------

fn destroyDialog(s: *Session) void {
    if (s.dialog) |d| {
        _ = ffi.g_signal_handlers_disconnect_matched(@ptrCast(d), ffi.G_SIGNAL_MATCH_DATA, 0, 0, null, null, s);
        ffi.gtk_window_destroy(@ptrCast(d));
        ffi.g_object_unref(@ptrCast(d));
        s.dialog = null;
    }
}

fn approvalResponse(_: [*c]ffi.GtkDialog, response: ffi.gint, data: ffi.gpointer) callconv(.c) void {
    const s: *Session = @ptrCast(@alignCast(data));
    if (response == ffi.GTK_RESPONSE_ACCEPT) return;
    if (s.bridge) |b| {
        b.cancelStart(s.start_serial);
        flush();
    }
}

fn showApproval(s: *Session, caps: u32) void {
    if (ffi.gdk_display_get_default() == null) return;
    var title_buf: [128]u8 = undefined;
    const title = i18n.dfmt("pearl", &title_buf, "Input capture request", .{});
    const dialog: [*c]ffi.GtkDialog = @ptrCast(ffi.gtk_dialog_new());
    s.dialog = dialog;
    _ = ffi.g_object_ref_sink(@ptrCast(dialog));
    ffi.gtk_window_set_title(@ptrCast(dialog), title.ptr);
    ffi.gtk_window_set_default_size(@ptrCast(dialog), 480, -1);
    // Approval is decided by physical keys at compositor ingress; the prompt
    // must not take keyboard focus (virtual input could otherwise activate
    // its buttons).
    ffi.g_object_set(@ptrCast(dialog), "accept-focus", @as(ffi.gboolean, 0), @as(?*anyopaque, null));
    ffi.gtk_widget_add_css_class(@ptrCast(dialog), "pearl-portal");
    const body = ffi.gtk_dialog_get_content_area(dialog);
    ffi.gtk_box_set_spacing(@ptrCast(body), 12);
    ffi.gtk_widget_set_margin_start(body, 24);
    ffi.gtk_widget_set_margin_end(body, 24);
    ffi.gtk_widget_set_margin_top(body, 24);
    ffi.gtk_widget_set_margin_bottom(body, 24);
    const name = backend.portal_caller_name(s.app_id);
    defer if (name != null) ffi.g_free(name);
    var caller_buf: [1024]u8 = undefined;
    const caller = i18n.dfmt("pearl", &caller_buf, "Requested by {s}", .{std.mem.span(name)});
    ffi.gtk_box_append(@ptrCast(body), backend.portal_label(caller.ptr));
    var what_buf: [256]u8 = undefined;
    const what = if (caps & cap_keyboard != 0 and caps & cap_pointer != 0)
        i18n.dfmt("pearl", &what_buf, "This application wants to capture pointer and keyboard input.", .{})
    else if (caps & cap_keyboard != 0)
        i18n.dfmt("pearl", &what_buf, "This application wants to capture keyboard input.", .{})
    else
        i18n.dfmt("pearl", &what_buf, "This application wants to capture pointer input.", .{});
    ffi.gtk_box_append(@ptrCast(body), backend.portal_label(what.ptr));
    var how_buf: [256]u8 = undefined;
    const how = i18n.dfmt("pearl", &how_buf, "Press Enter to allow, R to remember this decision, or Escape to cancel.", .{});
    const how_label = backend.portal_label(how.ptr);
    ffi.gtk_widget_add_css_class(how_label, "dim-label");
    ffi.gtk_box_append(@ptrCast(body), how_label);
    var cancel_buf: [64]u8 = undefined;
    const cancel = i18n.dfmt("pearl", &cancel_buf, "Cancel", .{});
    _ = ffi.gtk_dialog_add_button(dialog, cancel.ptr, ffi.GTK_RESPONSE_CANCEL);
    _ = ffi.g_signal_connect_data(@ptrCast(dialog), "response", @as(ffi.GCallback, @ptrCast(&approvalResponse)), s, null, 0);
    ffi.gtk_window_present(@ptrCast(dialog));
}

// ---------------------------------------------------------------------------
// Session object (Close)
// ---------------------------------------------------------------------------

fn sessionMethod(_: ?*ffi.GDBusConnection, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, member: [*c]const u8, _: ?*ffi.GVariant, invocation: ?*ffi.GDBusMethodInvocation, data: ffi.gpointer) callconv(.c) void {
    const s: *Session = @ptrCast(@alignCast(data));
    if (ffi.strcmp(member, "Close") == 0) {
        ffi.g_dbus_method_invocation_return_value(invocation, null);
        closeSession(s);
        return;
    }
    backend.portal_error(invocation, "UnknownMethod", "Unknown session method");
}

const session_vtable: ffi.GDBusInterfaceVTable = .{
    .method_call = sessionMethod,
    .get_property = null,
    .set_property = null,
    .padding = std.mem.zeroes([8]ffi.gpointer),
};

// ---------------------------------------------------------------------------
// Wayland bridge setup and authorization bootstrap
// ---------------------------------------------------------------------------

fn registryEvent(_: *wl.Registry, event: wl.Registry.Event, _: ?*anyopaque) void {
    switch (event) {
        .global => |g| {
            if (std.mem.eql(u8, std.mem.span(g.interface), "aqueous_input_capture_manager_v1") and manager == null) {
                manager = registry.?.bind(g.name, aq.InputCaptureManagerV1, 1) catch return;
                manager_global = g.name;
                manager.?.setListener(?*anyopaque, managerEvent, null);
                tryAuthorize();
                flush();
            }
        },
        .global_remove => |g| {
            if (manager_global == g.name) {
                authorized = false;
                if (manager) |m| m.destroy();
                manager = null;
                manager_global = null;
                cancelAll();
            }
        },
    }
}

fn retryAuthorize(_: ffi.gpointer) callconv(.c) ffi.gboolean {
    ensureBridge();
    tryAuthorize();
    return 1;
}

/// Attach to GTK's Wayland connection once GTK has been initialized elsewhere
/// (appearance startup or the first dialog). This module must not call
/// gtk_init_check itself: the pinned extern lacks argc/argv and a fresh call
/// site would pass garbage registers to GTK.
fn ensureBridge() void {
    if (wl_display != null) return;
    const display = ffi.gdk_display_get_default() orelse {
        return;
    };
    const wayland = object.ext.cast(gdkwayland.WaylandDisplay, display) orelse {
        return;
    };
    wl_display = @ptrCast(wayland.getWlDisplay() orelse return);
    registry = wl_display.?.getRegistry() catch {
        wl_display = null;
        return;
    };
    registry.?.setListener(?*anyopaque, registryEvent, null);
    flush();
}

/// Connect to the compositor's input-capture.sock, receive the single-use
/// sealed capability and consume it through the bridge authorize request.
fn tryAuthorize() void {
    if (authorized or manager == null) {
        return;
    }
    const ipc_z = getenv("AQUEOUS_SOCKET") orelse return;
    const ipc = std.mem.span(ipc_z);
    const slash = std.mem.lastIndexOfScalar(u8, ipc, '/') orelse return;
    var path_buf: [108]u8 = undefined;
    const suffix = "/input-capture.sock";
    if (slash + suffix.len >= path_buf.len) return;
    @memcpy(path_buf[0..slash], ipc[0..slash]);
    @memcpy(path_buf[slash .. slash + suffix.len], suffix);
    path_buf[slash + suffix.len] = 0;

    const sock_rc: isize = @bitCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    if (sock_rc < 0) return;
    const sock: c_int = @intCast(sock_rc);
    defer _ = std.c.close(sock);
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = undefined };
    @memcpy(addr.path[0 .. slash + suffix.len], path_buf[0 .. slash + suffix.len]);
    addr.path[slash + suffix.len] = 0;
    if (linux.connect(sock, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)) != 0) {
        return;
    }

    // The compositor verifies the peer in a bounded worker before sending.
    var pfd = [_]std.posix.pollfd{.{ .fd = sock, .events = std.posix.POLL.IN, .revents = 0 }};
    if ((std.posix.poll(&pfd, 3000) catch 0) == 0) return;

    const IOVec = extern struct { base: [*]u8, len: usize };
    var byte: [1]u8 = undefined;
    var iov = [_]IOVec{.{ .base = &byte, .len = 1 }};
    var control: [24]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    @memset(&control, 0);
    var msg: linux.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = @ptrCast(&iov),
        .iovlen = 1,
        .control = &control,
        .controllen = control.len,
        .flags = 0,
    };
    const rc: isize = @bitCast(linux.recvmsg(sock, &msg, 0));
    if (rc != 1 or msg.controllen < 20) return;
    const hdr: *linux.cmsghdr = @ptrCast(&control);
    if (hdr.len < 20 or hdr.level != linux.SOL.SOCKET or hdr.type != linux.SCM.RIGHTS) return;
    const cap_fd: c_int = @as(*c_int, @ptrCast(@alignCast(control[16..20]))).*;
    manager.?.authorize(cap_fd);
    flush();
}

pub fn init(p: [*c]Portal) void {
    bus = p.*.bus;
    sessions = ffi.g_hash_table_new_full(ffi.g_str_hash, ffi.g_str_equal, null, sessionFree);
    var err: [*c]ffi.GError = null;
    session_node = ffi.g_dbus_node_info_new_for_xml(&contracts.xml_Session, &err);
    if (err != null) ffi.g_error_free(err);
    if (session_node == null) return;
    // GTK may not be initialized yet; the retry timer attaches the bridge as
    // soon as a display exists and keeps retrying authorization.
    ensureBridge();
    tryAuthorize();
    retry_source = ffi.g_timeout_add_seconds(3, retryAuthorize, null);
}

pub fn stop() void {
    if (retry_source != 0) {
        _ = ffi.g_source_remove(retry_source);
        retry_source = 0;
    }
    cancelAll();
    if (sessions != null) {
        ffi.g_hash_table_unref(sessions);
        sessions = null;
    }
    if (manager) |m| m.destroy();
    manager = null;
    authorized = false;
    if (registry) |r| @as(*wl.Proxy, @ptrCast(r)).destroy();
    registry = null;
    wl_display = null;
    if (session_node != null) {
        ffi.g_dbus_node_info_unref(session_node);
        session_node = null;
    }
    bus = null;
}
