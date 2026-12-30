const std = @import("std");
const glib = @import("glib2");
const gio2 = @import("gio2");
const gobject2 = @import("gobject2");
const service_mod = @import("services/kdeconnect.zig");
const transport_mod = @import("kdeconnect/transport.zig");
const cert = @import("kdeconnect/cert.zig");
const protocol = @import("kdeconnect/protocol.zig");
const link = @import("kdeconnect/link.zig");
const clipboard_plugin = @import("kdeconnect/plugins/clipboard.zig");
const basic_plugin = @import("kdeconnect/plugins/basic.zig");
const sms_model = @import("kdeconnect/sms_model.zig");
const payload_mod = @import("kdeconnect/payload.zig");
const device_mod = @import("kdeconnect/device.zig");
const store_mod = @import("kdeconnect/store.zig");

test {
    _ = service_mod;
    _ = @import("kdeconnect/transport.zig");
}

const Stage = struct {
    identity_seen: bool = false,
    identity_count: usize = 0,
    packet_seen: bool = false,
    transport: ?*transport_mod.Transport = null,
    expected_peer: []const u8,
};

fn stageIdentity(ptr: ?*anyopaque, _: *const protocol.Identity, _: *const cert.Certificate) transport_mod.IdentityDecision {
    const stage: *Stage = @ptrCast(@alignCast(ptr.?));
    stage.identity_seen = true;
    stage.identity_count += 1;
    return .accept_trusted;
}

fn stagePacket(ptr: ?*anyopaque, _: []const u8, _: []const u8, _: *const cert.Certificate) void {
    const stage: *Stage = @ptrCast(@alignCast(ptr.?));
    stage.packet_seen = true;
}

fn pump(predicate: *const fn (*Stage, *Stage) bool, a: *Stage, b: *Stage) bool {
    var iterations: usize = 0;
    while (iterations < 8000) : (iterations += 1) {
        while (glib.MainContext.iteration(glib.MainContext.default(), 0) != 0) {}
        if (predicate(a, b)) return true;
        glib.usleep(1000);
    }
    return false;
}

fn bothIdentities(a: *Stage, b: *Stage) bool {
    return a.identity_seen and b.identity_seen;
}

fn packetSeen(_: *Stage, b: *Stage) bool {
    return b.packet_seen;
}

fn releaseBusName(connection: *@import("gio2").DBusConnection) void {
    const args = [_]*glib.Variant{glib.Variant.newString("org.kde.kdeconnect")};
    const params = glib.Variant.newTuple(&args, 1);
    _ = params.refSink();
    defer params.unref();
    const reply_type = glib.VariantType.new("(u)");
    defer reply_type.free();
    var err: ?*glib.Error = null;
    const reply = @import("gio2").DBusConnection.callSync(connection, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ReleaseName", params, reply_type, .{}, 500, null, &err);
    if (err) |e| e.free();
    if (reply) |value| value.unref();
}

test "transport exchanges TLS identities and packets over loopback discovery" {
    const testing = std.testing;
    const seed_a: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(11);
    const seed_b: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(12);
    const id_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const id_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const identity_a = try cert.generateDeterministic(seed_a, id_a);
    const identity_b = try cert.generateDeterministic(seed_b, id_b);
    var stage_a: Stage = .{ .expected_peer = id_b };
    var stage_b: Stage = .{ .expected_peer = id_a };
    const addresses_a = [_][]const u8{"127.0.0.1:19717"};
    const addresses_b = [_][]const u8{"127.0.0.1:19716"};
    const result_a = transport_mod.start(.{
        .device_id = id_a,
        .device_name = "Alpha",
        .incoming_capabilities = &.{ "kdeconnect.ping", protocol.packet_battery },
        .outgoing_capabilities = &.{ "kdeconnect.ping", protocol.packet_battery },
        .ports = .{ .discovery = 19716, .control = 1760, .broadcast = false, .test_loopback = true },
        .custom_addresses = &addresses_a,
    }, &identity_a, .{ .context = &stage_a, .identity = stageIdentity, .packet = stagePacket }) catch |err| return err;
    const transport_a = switch (result_a) {
        .running => |value| value,
        .conflict => return error.TransportConflict,
    };
    stage_a.transport = transport_a;
    defer transport_a.stop();
    const result_b = transport_mod.start(.{
        .device_id = id_b,
        .device_name = "Beta",
        .incoming_capabilities = &.{ "kdeconnect.ping", protocol.packet_battery },
        .outgoing_capabilities = &.{ "kdeconnect.ping", protocol.packet_battery },
        .ports = .{ .discovery = 19717, .control = 1761, .broadcast = false, .test_loopback = true },
        .custom_addresses = &addresses_b,
    }, &identity_b, .{ .context = &stage_b, .identity = stageIdentity, .packet = stagePacket }) catch |err| return err;
    const transport_b = switch (result_b) {
        .running => |value| value,
        .conflict => return error.TransportConflict,
    };
    stage_b.transport = transport_b;
    defer transport_b.stop();
    transport_a.refresh();
    transport_b.refresh();
    try testing.expect(pump(bothIdentities, &stage_a, &stage_b));
    const ping = try protocol.encodePacket(testing.allocator, 1, protocol.packet_ping, .{}, null, null);
    defer testing.allocator.free(ping);
    try transport_a.sendPacket(id_b, ping);
    try testing.expect(pump(packetSeen, &stage_a, &stage_b));
}

test "ready links cancel the handshake timeout" {
    const testing = std.testing;
    const seed_a: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(13);
    const seed_b: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(14);
    const id_a = "cccccccccccccccccccccccccccccccc";
    const id_b = "dddddddddddddddddddddddddddddddd";
    const identity_a = try cert.generateDeterministic(seed_a, id_a);
    const identity_b = try cert.generateDeterministic(seed_b, id_b);
    var stage_a: Stage = .{ .expected_peer = id_b };
    var stage_b: Stage = .{ .expected_peer = id_a };
    // Only A discovers B: bidirectional discovery can open two links at once,
    // which is intentionally converged later but makes identity counts racy
    // here. This test targets handshake-timeout cancellation on a ready link.
    const addresses_a = [_][]const u8{"127.0.0.1:19752"};
    const result_a = try transport_mod.start(.{
        .device_id = id_a,
        .device_name = "Alpha",
        .incoming_capabilities = &.{"kdeconnect.ping"},
        .outgoing_capabilities = &.{"kdeconnect.ping"},
        .ports = .{ .discovery = 19751, .control = 1717, .broadcast = false, .test_loopback = true },
        .custom_addresses = &addresses_a,
        .handshake_timeout_ms = 1000,
    }, &identity_a, .{ .context = &stage_a, .identity = stageIdentity, .packet = stagePacket });
    const transport_a = switch (result_a) {
        .running => |value| value,
        .conflict => return error.TransportConflict,
    };
    stage_a.transport = transport_a;
    defer transport_a.stop();
    const result_b = try transport_mod.start(.{
        .device_id = id_b,
        .device_name = "Beta",
        .incoming_capabilities = &.{"kdeconnect.ping"},
        .outgoing_capabilities = &.{"kdeconnect.ping"},
        .ports = .{ .discovery = 19752, .control = 1718, .broadcast = false, .test_loopback = true },
        .handshake_timeout_ms = 1000,
    }, &identity_b, .{ .context = &stage_b, .identity = stageIdentity, .packet = stagePacket });
    const transport_b = switch (result_b) {
        .running => |value| value,
        .conflict => return error.TransportConflict,
    };
    stage_b.transport = transport_b;
    defer transport_b.stop();
    transport_a.refresh();
    transport_b.refresh();
    try testing.expect(pump(bothIdentities, &stage_a, &stage_b));
    const identities_a = stage_a.identity_count;
    const identities_b = stage_b.identity_count;
    // Pump past the handshake deadline; a ready link must not time out.
    var iterations: usize = 0;
    while (iterations < 1500) : (iterations += 1) {
        while (glib.MainContext.iteration(glib.MainContext.default(), 0) != 0) {}
        glib.usleep(1000);
    }
    try testing.expectEqual(identities_a, stage_a.identity_count);
    try testing.expectEqual(identities_b, stage_b.identity_count);
    const ping = try protocol.encodePacket(testing.allocator, 2, protocol.packet_ping, .{}, null, null);
    defer testing.allocator.free(ping);
    try transport_a.sendPacket(id_b, ping);
    try testing.expect(pump(packetSeen, &stage_a, &stage_b));
}

test "occupied control port enters explicit conflict" {
    const testing = std.testing;
    const seed: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(21);
    const id = "cccccccccccccccccccccccccccccccc";
    const identity = try cert.generateDeterministic(seed, id);
    const listener = @import("gio2").SocketListener.new();
    defer listener.unref();
    var err: ?*glib.Error = null;
    const added = @import("gio2").SocketListener.addInetPort(listener, 1762, null, &err);
    try testing.expect(added != 0);
    const result = try transport_mod.start(.{
        .device_id = id,
        .device_name = "Conflict",
        .ports = .{ .discovery = 19718, .control = 1762, .broadcast = false, .test_loopback = true },
    }, &identity, .{});
    switch (result) {
        .conflict => |reason| try testing.expectEqualStrings("tcp_port_occupied", reason),
        .running => |transport| {
            transport.stop();
            return error.ExpectedConflict;
        },
    }
}

test "occupied discovery port enters explicit conflict" {
    const testing = std.testing;
    const gio = @import("gio2");
    var err: ?*glib.Error = null;
    const socket = gio.Socket.new(.ipv4, .datagram, .udp, &err) orelse return error.SocketUnavailable;
    defer socket.unref();
    const inet = gio.InetAddress.newFromString("0.0.0.0") orelse return error.InvalidAddress;
    defer @import("gobject2").ext.as(@import("gobject2").Object, inet).unref();
    const address = gio.InetSocketAddress.new(inet, 19719);
    defer @import("gobject2").ext.as(@import("gobject2").Object, address).unref();
    try testing.expect(socket.bind(@import("gobject2").ext.as(gio.SocketAddress, address), 0, &err) != 0);
    const seed: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(22);
    const id = "dddddddddddddddddddddddddddddddd";
    const identity = try cert.generateDeterministic(seed, id);
    const result = try transport_mod.start(.{
        .device_id = id,
        .device_name = "Conflict UDP",
        .ports = .{ .discovery = 19719, .control = 1763, .broadcast = false, .test_loopback = true },
    }, &identity, .{});
    switch (result) {
        .conflict => |reason| try testing.expectEqualStrings("udp_port_occupied", reason),
        .running => |transport| {
            transport.stop();
            return error.ExpectedConflict;
        },
    }
}

fn requestKdeBusName(connection: *gio2.DBusConnection) bool {
    var err: ?*glib.Error = null;
    const args = [_]*glib.Variant{ glib.Variant.newString("org.kde.kdeconnect"), glib.Variant.newUint32(0) };
    const params = glib.Variant.newTuple(&args, 2);
    _ = params.refSink();
    defer params.unref();
    const reply_type = glib.VariantType.new("(u)");
    defer reply_type.free();
    const reply = gio2.DBusConnection.callSync(connection, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName", params, reply_type, .{}, 500, null, &err) orelse {
        if (err) |e| e.free();
        return false;
    };
    defer reply.unref();
    return reply.getChildValue(0).getUint32() == 1;
}

const ConflictProbe = struct {
    seen: bool = false,
    transport: ?*transport_mod.Transport = null,
    reason: [64]u8 = @splat(0),
    reason_len: usize = 0,
};

fn probeConflict(context: ?*anyopaque, reason: []const u8) void {
    const probe: *ConflictProbe = @ptrCast(@alignCast(context.?));
    probe.seen = true;
    probe.reason_len = copyInto(&probe.reason, reason);
    if (probe.transport) |transport| {
        probe.transport = null;
        transport.stop();
    }
}

fn probeSawConflict(probe: *ConflictProbe) bool {
    return probe.seen;
}

test "competitor appearing after startup enters conflict and retry succeeds" {
    const testing = std.testing;
    var err: ?*glib.Error = null;
    const connection = gio2.busGetSync(.session, null, &err) orelse {
        if (err) |e| e.free();
        return;
    };
    defer gobject2.ext.as(gobject2.Object, connection).unref();
    if (!requestKdeBusName(connection)) return;
    releaseBusName(connection);
    const seed: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(41);
    const id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const identity = try cert.generateDeterministic(seed, id);
    var probe: ConflictProbe = .{};
    const first = try transport_mod.start(.{
        .device_id = id,
        .device_name = "Competitor",
        .ports = .{ .discovery = 19725, .control = 1748, .broadcast = false, .test_loopback = true },
    }, &identity, .{ .context = &probe, .conflict = probeConflict });
    const transport = switch (first) {
        .running => |value| value,
        .conflict => return error.UnexpectedConflict,
    };
    probe.transport = transport;
    errdefer if (probe.transport) |value| {
        value.stop();
    };
    if (!requestKdeBusName(connection)) {
        transport.stop();
        return;
    }
    defer releaseBusName(connection);
    try testing.expect(pumpUntil(*ConflictProbe, &probe, probeSawConflict));
    try testing.expectEqualStrings("bus_name_occupied", probe.reason[0..probe.reason_len]);
    releaseBusName(connection);
    const second = try transport_mod.start(.{
        .device_id = id,
        .device_name = "Competitor",
        .ports = .{ .discovery = 19725, .control = 1748, .broadcast = false, .test_loopback = true },
    }, &identity, .{});
    switch (second) {
        .running => |value| value.stop(),
        .conflict => |reason| {
            std.debug.print("retry conflict: {s}\n", .{reason});
            return error.RetryConflict;
        },
    }
}

test "service retry_conflict restarts after the occupied control port is freed" {
    const testing = std.testing;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle});
    defer testing.allocator.free(root);
    const cache = try std.fmt.allocPrint(testing.allocator, "{s}/cache", .{root});
    defer testing.allocator.free(cache);
    const listener = gio2.SocketListener.new();
    var err: ?*glib.Error = null;
    try testing.expect(gio2.SocketListener.addInetPort(listener, 1749, null, &err) != 0);
    var service = service_mod.KdeConnect.init(testing.allocator, null, null);
    defer service.deinit();
    service.ports = .{ .discovery = 19726, .control = 1749, .broadcast = false, .test_loopback = true };
    try service.startWithRoots(testing.io, root, cache);
    service.startTransport();
    if (service.state != .conflict) {
        listener.unref();
        return error.ExpectedConflict;
    }
    try testing.expectEqualStrings("tcp_port_occupied", service.conflict_reason.?);
    listener.unref();
    const owner = try service.acquireView();
    defer service.releaseView(owner);
    try service.action(owner, service.generation, null, .retry_conflict, null);
    if (service.state != .running) {
        std.debug.print("retry conflict: {?s}\n", .{service.conflict_reason});
        return error.ExpectedRunning;
    }
}

test "known session bus owner enters explicit conflict" {
    const testing = std.testing;
    const gio = @import("gio2");
    const gobject = @import("gobject2");
    var err: ?*glib.Error = null;
    const connection = gio.busGetSync(.session, null, &err) orelse {
        if (err) |e| e.free();
        return; // No session bus in this environment.
    };
    defer gobject.ext.as(gobject.Object, connection).unref();
    const reply_type = glib.VariantType.new("(b)");
    defer reply_type.free();
    const check_args = [_]*glib.Variant{glib.Variant.newString("org.kde.kdeconnect")};
    const check_params = glib.Variant.newTuple(&check_args, 1);
    _ = check_params.refSink();
    defer check_params.unref();
    const check_reply = gio.DBusConnection.callSync(connection, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner", check_params, reply_type, .{}, 500, null, &err) orelse return error.BusUnavailable;
    defer check_reply.unref();
    const already_owned = check_reply.getChildValue(0).getBoolean() != 0;
    var requested_here = false;
    if (!already_owned) {
        const request_args = [_]*glib.Variant{ glib.Variant.newString("org.kde.kdeconnect"), glib.Variant.newUint32(0) };
        const request_params = glib.Variant.newTuple(&request_args, 2);
        _ = request_params.refSink();
        defer request_params.unref();
        const request_type = glib.VariantType.new("(u)");
        defer request_type.free();
        const reply = gio.DBusConnection.callSync(connection, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName", request_params, request_type, .{}, 500, null, &err) orelse return error.BusUnavailable;
        defer reply.unref();
        requested_here = reply.getChildValue(0).getUint32() == 1;
        if (!requested_here) return; // Another queued owner; not a conflict fixture.
    }
    defer if (requested_here) releaseBusName(connection);
    const seed: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(23);
    const id = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee";
    const identity = try cert.generateDeterministic(seed, id);
    const result = try transport_mod.start(.{
        .device_id = id,
        .device_name = "Conflict Bus",
        .ports = .{ .discovery = 19720, .control = 1764, .broadcast = false, .test_loopback = true },
    }, &identity, .{});
    switch (result) {
        .conflict => |reason| try testing.expectEqualStrings("bus_name_occupied", reason),
        .running => |transport| {
            transport.stop();
            return error.ExpectedConflict;
        },
    }
}

test "link roles and backoff remain deterministic" {
    try std.testing.expect(link.Role.control_connector.tlsServer());
}

const PayloadServerThread = struct {
    listener: *gio2.SocketListener,
    cert: *gio2.TlsCertificate,
    payload: []const u8,
    finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn acceptCertificate(_: *gio2.TlsConnection, _: *gio2.TlsCertificate, _: gio2.TlsCertificateFlags, _: *PayloadServerThread) callconv(.c) c_int {
        return 1;
    }

    fn run(self: *PayloadServerThread) void {
        defer self.finished.store(true, .release);
        var err: ?*glib.Error = null;
        const base = self.listener.accept(null, null, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        defer gio2.SocketConnection.unref(base);
        var glib_error: ?*glib.Error = null;
        const server = gio2.TlsServerConnection.new(gobject2.ext.as(gio2.IOStream, base), self.cert, &glib_error) orelse {
            if (glib_error) |e| e.free();
            return;
        };
        const tls = gobject2.ext.as(gio2.TlsConnection, server);
        defer gio2.TlsConnection.unref(tls);
        var value = std.mem.zeroes(gobject2.Value);
        _ = value.init(gio2.TlsAuthenticationMode.getGObjectType());
        defer value.unset();
        value.setEnum(@backingInt(gio2.TlsAuthenticationMode.required));
        gobject2.ext.as(gobject2.Object, server).setProperty("authentication-mode", &value);
        _ = gio2.TlsConnection.signals.accept_certificate.connect(tls, *PayloadServerThread, acceptCertificate, self, .{});
        if (gio2.TlsConnection.handshake(tls, null, &glib_error) == 0) {
            if (glib_error) |e| e.free();
            return;
        }
        const out = gio2.IOStream.getOutputStream(gobject2.ext.as(gio2.IOStream, tls));
        var written: usize = 0;
        _ = gio2.OutputStream.writeAll(out, @constCast(self.payload.ptr), self.payload.len, &written, null, &glib_error);
        if (glib_error) |e| e.free();
        _ = gio2.IOStream.close(gobject2.ext.as(gio2.IOStream, tls), null, null);
    }
};

const PayloadOutcomeState = struct {
    done: bool = false,
    ok: bool = false,
    size: u64 = 0,
    path: [512]u8 = @splat(0),
    path_len: usize = 0,
    bytes: [512]u8 = @splat(0),
    bytes_len: usize = 0,
    reason: [128]u8 = @splat(0),
    reason_len: usize = 0,
};

fn payloadOutcome(context: ?*anyopaque, outcome: payload_mod.Outcome) void {
    const state: *PayloadOutcomeState = @ptrCast(@alignCast(context.?));
    state.done = true;
    switch (outcome) {
        .file => |file| {
            state.ok = true;
            state.size = file.size;
            state.path_len = copyInto(&state.path, file.path);
        },
        .memory => |memory| {
            state.ok = true;
            state.size = memory.bytes.len;
            state.bytes_len = copyInto(&state.bytes, memory.bytes);
        },
        .failed => |reason| {
            state.reason_len = copyInto(&state.reason, reason);
        },
    }
}

fn payloadDone(state: *PayloadOutcomeState) bool {
    return state.done;
}

fn fileExists(path: [:0]const u8) bool {
    return std.c.access(path, std.c.F_OK) == 0;
}

fn directoryHasPartFile(directory: [:0]const u8) bool {
    const handle = std.c.opendir(directory) orelse return false;
    defer _ = std.c.closedir(handle);
    while (std.c.readdir(handle)) |entry| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
        if (std.mem.startsWith(u8, name, ".pearl-kdeconnect-")) return true;
    }
    return false;
}

fn runPayloadReceive(
    port: u16,
    identity_receiver: *const cert.Identity,
    identity_sender: *const cert.Identity,
    payload: []const u8,
    announced: i64,
    max_bytes: u64,
    target: payload_mod.Target,
    expected: ?cert.Certificate,
) !PayloadOutcomeState {
    const listener = gio2.SocketListener.new();
    defer listener.unref();
    var err: ?*glib.Error = null;
    if (gio2.SocketListener.addInetPort(listener, port, null, &err) == 0) {
        if (err) |e| e.free();
        return error.PortUnavailable;
    }
    if (err) |e| e.free();
    const server_cert = try transport_mod.createTlsCertificate(identity_sender);
    defer gio2.TlsCertificate.unref(server_cert);
    var outcome: PayloadOutcomeState = .{};
    const receiver = try payload_mod.receive(.{
        .host = "127.0.0.1",
        .port = port,
        .device_id = identity_sender.certificate.commonName(),
        .expected_certificate = expected orelse identity_sender.certificate,
        .identity = identity_receiver,
        .payload_size = announced,
        .max_bytes = max_bytes,
        .target = target,
        .completion = .{ .context = &outcome, .callback = payloadOutcome },
    });
    var server = PayloadServerThread{ .listener = listener, .cert = server_cert, .payload = payload };
    const thread = std.Thread.spawn(.{}, PayloadServerThread.run, .{&server}) catch |spawn_error| {
        payload_mod.cancel(receiver);
        return spawn_error;
    };
    var joined = false;
    defer if (!joined) {
        payload_mod.cancel(receiver);
        gio2.SocketListener.close(listener);
        thread.join();
    };
    if (!pumpUntil(*PayloadOutcomeState, &outcome, payloadDone)) return error.PayloadTimeout;
    thread.join();
    joined = true;
    return outcome;
}

const SenderOutcomeState = struct {
    done: bool = false,
    ok: bool = false,
    sent: u64 = 0,
    reason: [128]u8 = @splat(0),
    reason_len: usize = 0,
};

fn senderOutcome(context: ?*anyopaque, outcome: payload_mod.SenderOutcome) void {
    const state: *SenderOutcomeState = @ptrCast(@alignCast(context.?));
    state.done = true;
    switch (outcome) {
        .completed => |sent| {
            state.ok = true;
            state.sent = sent;
        },
        .failed => |reason| state.reason_len = copyInto(&state.reason, reason),
    }
}

fn senderDone(state: *SenderOutcomeState) bool {
    return state.done;
}

const SendReceivePair = struct {
    receiver: *PayloadOutcomeState,
    sender: *SenderOutcomeState,
};

fn sendReceiveDone(pair: *SendReceivePair) bool {
    return pair.receiver.done and pair.sender.done;
}

test "payload sender streams a file to a verified receiver" {
    const testing = std.testing;
    const seed_a: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(51);
    const seed_b: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(52);
    const id_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const id_b = "ffffffffffffffffffffffffffffffff";
    const identity_a = try cert.generateDeterministic(seed_a, id_a);
    const identity_b = try cert.generateDeterministic(seed_b, id_b);
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try std.fmt.allocPrint(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle});
    defer testing.allocator.free(directory);
    const source = "file source payload with multiple chunks";
    const source_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/source.txt", .{directory}, 0);
    defer testing.allocator.free(source_path);
    const source_fd = std.c.open(source_path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c_uint, 0o600));
    try testing.expect(source_fd >= 0);
    try testing.expectEqual(@as(isize, @intCast(source.len)), std.c.write(source_fd, source.ptr, source.len));
    _ = std.c.close(source_fd);

    var sender_state: SenderOutcomeState = .{};
    const sender = try payload_mod.createSender(.{
        .identity = &identity_b,
        .expected_certificate = identity_a.certificate,
        .device_id = id_a,
        .source = .{ .file = source_path },
        .completion = .{ .context = &sender_state, .callback = senderOutcome },
    });
    sender.begin();
    var receiver_state: PayloadOutcomeState = .{};
    _ = try payload_mod.receive(.{
        .host = "127.0.0.1",
        .port = sender.transferPort(),
        .device_id = id_b,
        .expected_certificate = identity_b.certificate,
        .identity = &identity_a,
        .payload_size = @intCast(sender.payloadSize()),
        .max_bytes = 1024,
        .target = .{ .memory = .{ .limit = 1024 } },
        .completion = .{ .context = &receiver_state, .callback = payloadOutcome },
    });
    var pair: SendReceivePair = .{ .receiver = &receiver_state, .sender = &sender_state };
    try testing.expect(pumpUntil(*SendReceivePair, &pair, sendReceiveDone));
    try testing.expect(sender_state.ok);
    try testing.expect(receiver_state.ok);
    try testing.expectEqual(@as(u64, source.len), sender_state.sent);
    try testing.expectEqualStrings(source, receiver_state.bytes[0..receiver_state.bytes_len]);
}

test "payload receiver rejects certificate substitution and cleans up" {
    const testing = std.testing;
    const seed_a: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(61);
    const seed_b: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(62);
    const seed_wrong: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(63);
    const id_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const id_b = "ffffffffffffffffffffffffffffffff";
    const identity_a = try cert.generateDeterministic(seed_a, id_a);
    const identity_b = try cert.generateDeterministic(seed_b, id_b);
    const wrong = try cert.generateDeterministic(seed_wrong, id_b);
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try std.fmt.allocPrintSentinel(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle}, 0);
    defer testing.allocator.free(directory);
    const outcome = try runPayloadReceive(1759, &identity_a, &identity_b, "secret", 6, 1024, .{ .file = .{ .directory = directory, .filename = "mismatch.txt" } }, wrong.certificate);
    try testing.expect(!outcome.ok);
    try testing.expectEqualStrings("certificate_mismatch", outcome.reason[0..outcome.reason_len]);
    const final_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/mismatch.txt", .{directory}, 0);
    defer testing.allocator.free(final_path);
    try testing.expect(!fileExists(final_path));
    try testing.expect(!directoryHasPartFile(directory));
}

test "payload receiver enforces announced size limits and cancellation cleanup" {
    const testing = std.testing;
    const seed_a: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(71);
    const seed_b: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(72);
    const id_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const id_b = "ffffffffffffffffffffffffffffffff";
    const identity_a = try cert.generateDeterministic(seed_a, id_a);
    const identity_b = try cert.generateDeterministic(seed_b, id_b);
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try std.fmt.allocPrintSentinel(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle}, 0);
    defer testing.allocator.free(directory);

    const truncated = try runPayloadReceive(1759, &identity_a, &identity_b, "abc", 5, 1024, .{ .file = .{ .directory = directory, .filename = "short.txt" } }, null);
    try testing.expect(!truncated.ok);
    try testing.expectEqualStrings("TruncatedPayload", truncated.reason[0..truncated.reason_len]);
    const short_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/short.txt", .{directory}, 0);
    defer testing.allocator.free(short_path);
    try testing.expect(!fileExists(short_path));
    try testing.expect(!directoryHasPartFile(directory));

    const oversized = try runPayloadReceive(1759, &identity_a, &identity_b, "abc", 2, 1024, .{ .file = .{ .directory = directory, .filename = "over.txt" } }, null);
    try testing.expect(!oversized.ok);
    try testing.expectEqualStrings("PayloadSizeMismatch", oversized.reason[0..oversized.reason_len]);
    const over_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/over.txt", .{directory}, 0);
    defer testing.allocator.free(over_path);
    try testing.expect(!fileExists(over_path));
    try testing.expect(!directoryHasPartFile(directory));

    const limited = try runPayloadReceive(1759, &identity_a, &identity_b, "abcdef", -1, 3, .{ .memory = .{ .limit = 3 } }, null);
    try testing.expect(!limited.ok);
    try testing.expectEqualStrings("PayloadTooLarge", limited.reason[0..limited.reason_len]);

    var cancelled: PayloadOutcomeState = .{};
    const receiver = try payload_mod.receive(.{
        .host = "127.0.0.1",
        .port = 1760,
        .device_id = id_b,
        .expected_certificate = identity_b.certificate,
        .identity = &identity_a,
        .payload_size = 4,
        .max_bytes = 1024,
        .target = .{ .file = .{ .directory = directory, .filename = "cancel.bin" } },
        .completion = .{ .context = &cancelled, .callback = payloadOutcome },
    });
    payload_mod.cancel(receiver);
    try testing.expect(cancelled.done);
    try testing.expect(!cancelled.ok);
    try testing.expectEqualStrings("cancelled", cancelled.reason[0..cancelled.reason_len]);
    var drain: usize = 0;
    while (drain < 20) : (drain += 1) {
        while (glib.MainContext.iteration(glib.MainContext.default(), 0) != 0) {}
        glib.usleep(1000);
    }
    try testing.expect(!directoryHasPartFile(directory));
}

test "payload receiver avoids overwriting existing filenames" {
    const testing = std.testing;
    const seed_a: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(81);
    const seed_b: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(82);
    const id_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const id_b = "ffffffffffffffffffffffffffffffff";
    const identity_a = try cert.generateDeterministic(seed_a, id_a);
    const identity_b = try cert.generateDeterministic(seed_b, id_b);
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try std.fmt.allocPrintSentinel(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle}, 0);
    defer testing.allocator.free(directory);
    const first = try runPayloadReceive(1759, &identity_a, &identity_b, "first", 5, 1024, .{ .file = .{ .directory = directory, .filename = "shared.txt" } }, null);
    try testing.expect(first.ok);
    try testing.expect(std.mem.endsWith(u8, first.path[0..first.path_len], "shared.txt"));
    const second = try runPayloadReceive(1759, &identity_a, &identity_b, "second", 6, 1024, .{ .file = .{ .directory = directory, .filename = "shared.txt" } }, null);
    try testing.expect(second.ok);
    try testing.expect(std.mem.endsWith(u8, second.path[0..second.path_len], "shared (1).txt"));
    const first_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/shared.txt", .{directory}, 0);
    defer testing.allocator.free(first_path);
    const first_fd = std.c.open(first_path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0));
    try testing.expect(first_fd >= 0);
    var first_buffer: [32]u8 = undefined;
    const first_count = std.c.read(first_fd, &first_buffer, first_buffer.len);
    _ = std.c.close(first_fd);
    try testing.expectEqualStrings("first", first_buffer[0..@intCast(first_count)]);
    const second_fd = std.c.open(@ptrCast(&second.path), .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0));
    try testing.expect(second_fd >= 0);
    var second_buffer: [32]u8 = undefined;
    const second_count = std.c.read(second_fd, &second_buffer, second_buffer.len);
    _ = std.c.close(second_fd);
    try testing.expectEqualStrings("second", second_buffer[0..@intCast(second_count)]);
}

test "payload sender rejects mismatched client certificates and invalid sources" {
    const testing = std.testing;
    const seed_a: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(91);
    const seed_b: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(92);
    const seed_wrong: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(93);
    const id_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const id_b = "ffffffffffffffffffffffffffffffff";
    const identity_a = try cert.generateDeterministic(seed_a, id_a);
    const identity_b = try cert.generateDeterministic(seed_b, id_b);
    const wrong = try cert.generateDeterministic(seed_wrong, id_a);
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try std.fmt.allocPrintSentinel(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle}, 0);
    defer testing.allocator.free(directory);
    const source_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/source.txt", .{directory}, 0);
    defer testing.allocator.free(source_path);
    const source_fd = std.c.open(source_path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c_uint, 0o600));
    try testing.expect(source_fd >= 0);
    _ = std.c.write(source_fd, "data", 4);
    _ = std.c.close(source_fd);

    var invalid_state: SenderOutcomeState = .{};
    const invalid_completion: payload_mod.SenderCompletion = .{ .context = &invalid_state, .callback = senderOutcome };
    try testing.expectError(error.SourceUnavailable, payload_mod.createSender(.{ .identity = &identity_b, .expected_certificate = identity_a.certificate, .device_id = id_a, .source = .{ .file = "/nonexistent/pearl-kdeconnect-test-file" }, .completion = invalid_completion }));
    try testing.expectError(error.InvalidPayload, payload_mod.createSender(.{ .identity = &identity_b, .expected_certificate = identity_a.certificate, .device_id = id_a, .source = .{ .memory = "" }, .completion = invalid_completion }));
    try testing.expectError(error.InvalidPayload, payload_mod.createSender(.{ .identity = &identity_b, .expected_certificate = identity_a.certificate, .device_id = id_a, .source = .{ .file = source_path }, .max_bytes = 2, .completion = invalid_completion }));

    var sender_state: SenderOutcomeState = .{};
    const sender = try payload_mod.createSender(.{
        .identity = &identity_b,
        .expected_certificate = wrong.certificate,
        .device_id = id_a,
        .source = .{ .file = source_path },
        .completion = .{ .context = &sender_state, .callback = senderOutcome },
    });
    sender.begin();
    var receiver_state: PayloadOutcomeState = .{};
    _ = try payload_mod.receive(.{
        .host = "127.0.0.1",
        .port = sender.transferPort(),
        .device_id = id_b,
        .expected_certificate = identity_b.certificate,
        .identity = &identity_a,
        .payload_size = @intCast(sender.payloadSize()),
        .max_bytes = 1024,
        .target = .{ .memory = .{ .limit = 1024 } },
        .completion = .{ .context = &receiver_state, .callback = payloadOutcome },
    });
    var pair: SendReceivePair = .{ .receiver = &receiver_state, .sender = &sender_state };
    try testing.expect(pumpUntil(*SendReceivePair, &pair, sendReceiveDone));
    try testing.expect(!sender_state.ok);
    try testing.expectEqualStrings("certificate_mismatch", sender_state.reason[0..sender_state.reason_len]);
}

test "payload receiver streams files and memory over reverse-role TLS" {
    const testing = std.testing;
    const seed_a: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(31);
    const seed_b: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(32);
    const id_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const id_b = "ffffffffffffffffffffffffffffffff";
    const identity_a = try cert.generateDeterministic(seed_a, id_a);
    const identity_b = try cert.generateDeterministic(seed_b, id_b);

    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try std.fmt.allocPrint(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle});
    defer testing.allocator.free(directory);

    const payload = "payload over tls";
    const listener = gio2.SocketListener.new();
    defer listener.unref();
    var err: ?*glib.Error = null;
    try testing.expect(gio2.SocketListener.addInetPort(listener, 1755, null, &err) != 0);
    const server_cert = try transport_mod.createTlsCertificate(&identity_b);
    defer gio2.TlsCertificate.unref(server_cert);
    var server = PayloadServerThread{ .listener = listener, .cert = server_cert, .payload = payload };
    const thread = try std.Thread.spawn(.{}, PayloadServerThread.run, .{&server});

    var outcome: PayloadOutcomeState = .{};
    const receiver = try payload_mod.receive(.{
        .host = "127.0.0.1",
        .port = 1755,
        .device_id = id_b,
        .expected_certificate = identity_b.certificate,
        .identity = &identity_a,
        .payload_size = @intCast(payload.len),
        .max_bytes = 1024,
        .target = .{ .file = .{ .directory = directory, .filename = "shared.txt" } },
        .completion = .{ .context = &outcome, .callback = payloadOutcome },
    });
    _ = receiver;
    try testing.expect(pumpUntil(*PayloadOutcomeState, &outcome, payloadDone));
    thread.join();
    try testing.expect(outcome.ok);
    try testing.expectEqual(@as(u64, payload.len), outcome.size);
    const path = outcome.path[0..outcome.path_len];
    const path_z: [*:0]const u8 = @ptrCast(&outcome.path);
    const fd = std.c.open(path_z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0));
    try testing.expect(fd >= 0);
    var file_buffer: [64]u8 = undefined;
    const count = std.c.read(fd, &file_buffer, file_buffer.len);
    _ = std.c.close(fd);
    try testing.expectEqual(@as(isize, @intCast(payload.len)), count);
    try testing.expectEqualStrings(payload, file_buffer[0..@intCast(count)]);
    try testing.expect(std.mem.endsWith(u8, path, "shared.txt"));

    const listener2 = gio2.SocketListener.new();
    defer listener2.unref();
    try testing.expect(gio2.SocketListener.addInetPort(listener2, 1756, null, &err) != 0);
    var server2 = PayloadServerThread{ .listener = listener2, .cert = server_cert, .payload = "memory payload" };
    const thread2 = try std.Thread.spawn(.{}, PayloadServerThread.run, .{&server2});
    var outcome2: PayloadOutcomeState = .{};
    _ = try payload_mod.receive(.{
        .host = "127.0.0.1",
        .port = 1756,
        .device_id = id_b,
        .expected_certificate = identity_b.certificate,
        .identity = &identity_a,
        .payload_size = -1,
        .max_bytes = 1024,
        .target = .{ .memory = .{ .limit = 1024 } },
        .completion = .{ .context = &outcome2, .callback = payloadOutcome },
    });
    try testing.expect(pumpUntil(*PayloadOutcomeState, &outcome2, payloadDone));
    thread2.join();
    try testing.expect(outcome2.ok);
    try testing.expectEqualStrings("memory payload", outcome2.bytes[0..outcome2.bytes_len]);
}

test "service root injection exposes conflict and applies typed settings" {
    const testing = std.testing;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle});
    defer testing.allocator.free(root);
    const cache = try std.fmt.allocPrint(testing.allocator, "{s}/cache", .{root});
    defer testing.allocator.free(cache);
    var service = service_mod.KdeConnect.init(testing.allocator, null, null);
    defer service.deinit();
    try service.startWithRoots(testing.io, root, cache);
    try testing.expectEqual(service_mod.State.stopped, service.state);
    const owner = try service.acquireView();
    try service.setSetting(owner, service.revision, .{ .clipboard_send = true, .indicator_mode = "per_device" });
    try testing.expect(service.store.?.settings.clipboard_send);
    try testing.expectEqual(@import("kdeconnect/store.zig").IndicatorMode.per_device, service.store.?.settings.indicator_mode);
    const json = try service.statusJson(testing.allocator);
    defer testing.allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"clipboard_send\":true") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"state\":\"stopped\"") != null);
}

test "no paired devices keeps Phone Connection asleep until a view opens" {
    const testing = std.testing;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle});
    defer testing.allocator.free(root);
    const cache = try std.fmt.allocPrint(testing.allocator, "{s}/cache", .{root});
    defer testing.allocator.free(cache);
    var service = service_mod.KdeConnect.init(testing.allocator, null, null);
    defer service.deinit();
    service.ports = .{ .discovery = 19783, .control = 1719, .broadcast = false, .test_loopback = true };
    try service.startWithRoots(testing.io, root, cache);
    try testing.expectEqual(service_mod.State.stopped, service.state);
    try testing.expect(service.transport == null);
    const owner = try service.openView();
    try testing.expectEqual(service_mod.State.running, service.state);
    try testing.expect(service.transport != null);
    const device = try service.devices.allocate(testing.allocator);
    device.id = try device_mod.Text(38).init("abcdefghijklmnopqrstuvwxyzABCDEF12");
    service.releaseView(owner);
    try testing.expectEqual(service_mod.State.stopped, service.state);
    try testing.expect(service.transport == null);
    try testing.expectEqual(@as(usize, 0), service.devices.count);
}

test "paired devices keep Phone Connection awake across view release" {
    const testing = std.testing;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle});
    defer testing.allocator.free(root);
    const cache = try std.fmt.allocPrint(testing.allocator, "{s}/cache", .{root});
    defer testing.allocator.free(cache);
    const peer_id = "abcdefghijklmnopqrstuvwxyzABCDEF12";
    {
        var seed_store = try store_mod.Store.init(testing.allocator, testing.io, root, cache);
        defer seed_store.deinit();
        const seed: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(17);
        const peer = try cert.generateDeterministic(seed, peer_id);
        try seed_store.saveDevice(peer_id, &peer.certificate, "{\"name\":\"Phone\",\"device_type\":\"phone\",\"paired\":true}");
    }
    var service = service_mod.KdeConnect.init(testing.allocator, null, null);
    defer service.deinit();
    service.ports = .{ .discovery = 19784, .control = 1720, .broadcast = false, .test_loopback = true };
    try service.startWithRoots(testing.io, root, cache);
    try testing.expectEqual(@as(usize, 1), service.devices.count);
    try testing.expect(service.devices.findConst(peer_id).?.paired);
    const owner = try service.openView();
    try testing.expectEqual(service_mod.State.running, service.state);
    service.releaseView(owner);
    try testing.expectEqual(service_mod.State.running, service.state);
    try testing.expect(service.transport != null);
    try testing.expectEqual(@as(usize, 1), service.devices.count);

    const unpair_owner = try service.openView();
    try service.action(unpair_owner, service.generation, peer_id, .unpair, null);
    try testing.expect(!service.devices.findConst(peer_id).?.paired);
    try testing.expectEqual(service_mod.State.running, service.state);
    service.releaseView(unpair_owner);
    try testing.expectEqual(service_mod.State.stopped, service.state);
    try testing.expect(service.transport == null);
    try testing.expectEqual(@as(usize, 0), service.devices.count);
}

fn pumpUntil(comptime T: type, context: T, predicate: *const fn (T) bool) bool {
    var iterations: usize = 0;
    while (iterations < 8000) : (iterations += 1) {
        while (glib.MainContext.iteration(glib.MainContext.default(), 0) != 0) {}
        if (predicate(context)) return true;
        glib.usleep(1000);
    }
    return false;
}

fn copyInto(buffer: []u8, value: []const u8) usize {
    const length = @min(buffer.len, value.len);
    @memcpy(buffer[0..length], value[0..length]);
    return length;
}

const HookState = struct {
    next_pearl_id: u32 = 0,
    notify_calls: usize = 0,
    notify_title: [256]u8 = @splat(0),
    notify_title_len: usize = 0,
    notify_body: [512]u8 = @splat(0),
    notify_body_len: usize = 0,
    clipboard_text_calls: usize = 0,
    clipboard_text: [256]u8 = @splat(0),
    clipboard_text_len: usize = 0,
    clipboard_image_calls: usize = 0,
    notice_calls: usize = 0,
    notice_pearl_id: u32 = 0,
    notice_replace_id: ?u32 = null,
    notice_title: [256]u8 = @splat(0),
    notice_title_len: usize = 0,
    notice_body: [256]u8 = @splat(0),
    notice_body_len: usize = 0,
    notice_app: [128]u8 = @splat(0),
    notice_app_len: usize = 0,
    notice_action_key: [64]u8 = @splat(0),
    notice_action_len: usize = 0,
    notice_action_label: [128]u8 = @splat(0),
    notice_action_label_len: usize = 0,
    notice_default_set: bool = false,
    notice_replyable: bool = false,
    close_calls: usize = 0,
    close_id: u32 = 0,
    pair_request_calls: usize = 0,
    pair_device_id: [38]u8 = @splat(0),
    pair_device_id_len: usize = 0,
    pair_device_name: [256]u8 = @splat(0),
    pair_device_name_len: usize = 0,
    pair_key: [cert.verification_key_len]u8 = @splat(0),
    pair_serial: u64 = 0,
    pair_close_calls: usize = 0,
    pair_close_id: [38]u8 = @splat(0),
    pair_close_id_len: usize = 0,
};

fn hookNotify(context: ?*anyopaque, title: []const u8, body: []const u8, _: bool) void {
    const state: *HookState = @ptrCast(@alignCast(context.?));
    state.notify_calls += 1;
    state.notify_title_len = copyInto(&state.notify_title, title);
    state.notify_body_len = copyInto(&state.notify_body, body);
}

fn hookClipboardText(context: ?*anyopaque, text: []const u8) void {
    const state: *HookState = @ptrCast(@alignCast(context.?));
    state.clipboard_text_calls += 1;
    state.clipboard_text_len = copyInto(&state.clipboard_text, text);
}

fn hookClipboardImage(context: ?*anyopaque, _: []const u8) void {
    const state: *HookState = @ptrCast(@alignCast(context.?));
    state.clipboard_image_calls += 1;
}

fn hookNotification(context: ?*anyopaque, note: service_mod.HookNotification) ?u32 {
    const state: *HookState = @ptrCast(@alignCast(context.?));
    state.notice_calls += 1;
    state.notice_pearl_id = state.next_pearl_id;
    state.notice_replace_id = note.replace_id;
    state.notice_title_len = copyInto(&state.notice_title, note.title);
    state.notice_body_len = copyInto(&state.notice_body, note.body);
    state.notice_app_len = copyInto(&state.notice_app, note.app_name);
    if (note.actions.len != 0) {
        state.notice_action_len = copyInto(&state.notice_action_key, note.actions[0].key);
        state.notice_action_label_len = copyInto(&state.notice_action_label, note.actions[0].label);
    }
    state.notice_default_set = note.default_action != null;
    state.notice_replyable = note.replyable and note.reply_id != null;
    return state.next_pearl_id;
}

fn hookNotificationClose(context: ?*anyopaque, id: u32) void {
    const state: *HookState = @ptrCast(@alignCast(context.?));
    state.close_calls += 1;
    state.close_id = id;
}

fn hookPairRequest(context: ?*anyopaque, device_id: []const u8, device_name: []const u8, verification_key: []const u8, serial: u64) void {
    const state: *HookState = @ptrCast(@alignCast(context.?));
    state.pair_request_calls += 1;
    state.pair_device_id_len = copyInto(&state.pair_device_id, device_id);
    state.pair_device_name_len = copyInto(&state.pair_device_name, device_name);
    @memset(&state.pair_key, 0);
    const key_len = @min(verification_key.len, state.pair_key.len);
    @memcpy(state.pair_key[0..key_len], verification_key[0..key_len]);
    state.pair_serial = serial;
}

fn hookPairRequestClose(context: ?*anyopaque, device_id: []const u8) void {
    const state: *HookState = @ptrCast(@alignCast(context.?));
    state.pair_close_calls += 1;
    state.pair_close_id_len = copyInto(&state.pair_close_id, device_id);
}

const LoopbackFixture = struct {
    a: *service_mod.KdeConnect,
    b: *service_mod.KdeConnect,
    id_a: []const u8,
    id_b: []const u8,
    state_a: *HookState,
    state_b: *HookState,
};

fn loopbackConnected(f: *LoopbackFixture) bool {
    const da = f.a.devices.findConst(f.id_b) orelse return false;
    const db = f.b.devices.findConst(f.id_a) orelse return false;
    return da.reachable and db.reachable;
}

fn pendingOnB(f: *LoopbackFixture) bool {
    const db = f.b.devices.findConst(f.id_a) orelse return false;
    return db.pairing_state.pending();
}

fn loopbackPaired(f: *LoopbackFixture) bool {
    const da = f.a.devices.findConst(f.id_b) orelse return false;
    const db = f.b.devices.findConst(f.id_a) orelse return false;
    return da.paired and db.paired and da.state == .connected and db.state == .connected;
}

fn sharedSeen(f: *LoopbackFixture) bool {
    return f.state_a.notify_calls != 0;
}

fn noticeSeen(f: *LoopbackFixture, count: usize) bool {
    return f.state_a.notice_calls >= count;
}

fn firstNoticeSeen(f: *LoopbackFixture) bool {
    return noticeSeen(f, 1);
}

fn secondNoticeSeen(f: *LoopbackFixture) bool {
    return noticeSeen(f, 2);
}

fn noticeClosed(f: *LoopbackFixture) bool {
    return f.state_a.close_calls != 0;
}

fn clipboardSeenA(f: *LoopbackFixture) bool {
    return f.state_a.clipboard_text_calls >= 1;
}

fn clipboardSeenB(f: *LoopbackFixture) bool {
    return f.state_b.clipboard_text_calls >= 1;
}

fn smsSeen(f: *LoopbackFixture) bool {
    const thread = f.a.smsThread(f.id_b) orelse return false;
    return thread.messages.items.len != 0;
}

fn smsPartialSeen(f: *LoopbackFixture) bool {
    const thread = f.a.smsThread(f.id_b) orelse return false;
    return thread.messages.items.len >= 2 and f.a.smsRejected(f.id_b) == 1;
}

fn smsUpdated(f: *LoopbackFixture) bool {
    const thread = f.a.smsThread(f.id_b) orelse return false;
    for (thread.messages.items) |message| {
        if (message.id) |id| if (std.mem.eql(u8, id, "501")) return message.read and std.mem.eql(u8, message.body, "incoming update edited");
    }
    return false;
}

fn attachmentSeen(f: *LoopbackFixture) bool {
    return f.a.attachmentsFor(f.id_b).len != 0;
}

fn contactSeen(f: *LoopbackFixture) bool {
    const cache = f.a.contactsFor(f.id_b) orelse return false;
    return cache.find("2025550100") != null;
}

fn fileReceived(f: *LoopbackFixture) bool {
    return f.state_a.notify_calls != 0 and std.mem.eql(u8, f.state_a.notify_title[0..f.state_a.notify_title_len], "File received");
}

fn payloadAttachmentSeen(f: *LoopbackFixture) bool {
    return f.a.attachmentsFor(f.id_b).len >= 2;
}

fn outgoingFileReceived(f: *LoopbackFixture) bool {
    return f.state_b.notify_calls != 0 and std.mem.eql(u8, f.state_b.notify_title[0..f.state_b.notify_title_len], "File received");
}

fn outgoingFileSent(f: *LoopbackFixture) bool {
    return f.state_a.notify_calls != 0 and std.mem.eql(u8, f.state_a.notify_title[0..f.state_a.notify_title_len], "File sent");
}

fn clipboardImageSeen(f: *LoopbackFixture) bool {
    return f.state_a.clipboard_image_calls != 0;
}

fn forwardedNoticeSeen(f: *LoopbackFixture) bool {
    return f.state_b.notice_calls != 0 and std.mem.eql(u8, f.state_b.notice_title[0..f.state_b.notice_title_len], "Forwarded");
}

test "loopback services pair and dispatch share notification clipboard sms and contacts" {
    const testing = std.testing;
    var temporary_a = testing.tmpDir(.{});
    defer temporary_a.cleanup();
    var temporary_b = testing.tmpDir(.{});
    defer temporary_b.cleanup();
    const root_a = try std.fmt.allocPrint(testing.allocator, "/proc/self/fd/{d}", .{temporary_a.dir.handle});
    defer testing.allocator.free(root_a);
    const cache_a = try std.fmt.allocPrint(testing.allocator, "{s}/cache", .{root_a});
    defer testing.allocator.free(cache_a);
    const root_b = try std.fmt.allocPrint(testing.allocator, "/proc/self/fd/{d}", .{temporary_b.dir.handle});
    defer testing.allocator.free(root_b);
    const cache_b = try std.fmt.allocPrint(testing.allocator, "{s}/cache", .{root_b});
    defer testing.allocator.free(cache_b);

    var state_a: HookState = .{ .next_pearl_id = 77 };
    var state_b: HookState = .{ .next_pearl_id = 88 };
    var service_a = service_mod.KdeConnect.init(testing.allocator, &state_a, null);
    defer service_a.deinit();
    service_a.ports = .{ .discovery = 19730, .control = 1745, .broadcast = false, .test_loopback = true };
    service_a.hooks = .{
        .context = &state_a,
        .notify = hookNotify,
        .clipboard_text = hookClipboardText,
        .clipboard_image = hookClipboardImage,
        .notification = hookNotification,
        .notification_close = hookNotificationClose,
    };
    try service_a.startWithRoots(testing.io, root_a, cache_a);
    {
        const owner = try service_a.acquireView();
        defer service_a.releaseView(owner);
        const addresses = [_][]const u8{"127.0.0.1:19731"};
        try service_a.setSetting(owner, service_a.revision, .{ .custom_addresses = &addresses, .clipboard_receive = true, .clipboard_send = true });
    }
    var service_b = service_mod.KdeConnect.init(testing.allocator, &state_b, null);
    defer service_b.deinit();
    service_b.ports = .{ .discovery = 19731, .control = 1746, .broadcast = false, .test_loopback = true };
    service_b.hooks = .{
        .context = &state_b,
        .notify = hookNotify,
        .clipboard_text = hookClipboardText,
        .clipboard_image = hookClipboardImage,
        .notification = hookNotification,
        .notification_close = hookNotificationClose,
        .pair_request = hookPairRequest,
        .pair_request_close = hookPairRequestClose,
    };
    try service_b.startWithRoots(testing.io, root_b, cache_b);
    {
        const owner = try service_b.acquireView();
        defer service_b.releaseView(owner);
        const addresses = [_][]const u8{"127.0.0.1:19730"};
        try service_b.setSetting(owner, service_b.revision, .{ .custom_addresses = &addresses, .clipboard_receive = true, .clipboard_send = true });
    }
    const id_a = try testing.allocator.dupe(u8, service_a.store.?.device_id);
    defer testing.allocator.free(id_a);
    const id_b = try testing.allocator.dupe(u8, service_b.store.?.device_id);
    defer testing.allocator.free(id_b);
    service_a.startTransport();
    if (service_a.state != .running) {
        std.debug.print("service_a conflict: {?s}\n", .{service_a.conflict_reason});
        return error.UnexpectedConflict;
    }
    service_b.startTransport();
    if (service_b.state != .running) {
        std.debug.print("service_b conflict: {?s}\n", .{service_b.conflict_reason});
        return error.UnexpectedConflict;
    }
    service_a.transport.?.refresh();
    service_b.transport.?.refresh();
    var fixture: LoopbackFixture = .{ .a = &service_a, .b = &service_b, .id_a = id_a, .id_b = id_b, .state_a = &state_a, .state_b = &state_b };
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, loopbackConnected));

    const owner_a = try service_a.acquireView();
    defer service_a.releaseView(owner_a);
    const owner_b = try service_b.acquireView();
    defer service_b.releaseView(owner_b);

    try service_a.action(owner_a, service_a.generation, id_b, .pair, null);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, pendingOnB));
    const serial = service_b.devices.findConst(id_a).?.pairing_state.serial;
    try testing.expect(serial != 0);
    try testing.expectEqual(@as(usize, 1), state_b.pair_request_calls);
    try testing.expectEqualStrings(id_a, state_b.pair_device_id[0..state_b.pair_device_id_len]);
    try testing.expect(state_b.pair_device_name_len > 0);
    try testing.expectEqual(serial, state_b.pair_serial);
    try testing.expectEqualSlices(u8, &service_b.devices.findConst(id_a).?.pairing_state.verification_key, &state_b.pair_key);
    try service_b.action(owner_b, service_b.generation, id_a, .accept_pair, serial);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, loopbackPaired));
    try testing.expect(state_b.pair_close_calls >= 1);
    try testing.expectEqualStrings(id_a, state_b.pair_close_id[0..state_b.pair_close_id_len]);

    try service_b.shareText(owner_b, service_b.generation, id_a, "hello from phone");
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, sharedSeen));
    try testing.expect(std.mem.eql(u8, state_a.notify_body[0..state_a.notify_body_len], "hello from phone"));

    const notification_1 = "{\"id\":1,\"type\":\"kdeconnect.notification\",\"body\":{\"id\":\"n1\",\"appName\":\"Chat\",\"title\":\"Alice\",\"text\":\"Hi\",\"actions\":[{\"id\":\"mark\",\"label\":\"Mark read\"}],\"defaultAction\":\"open\",\"replyable\":true,\"replyId\":\"r1\"}}\n";
    try service_b.transport.?.sendPacket(id_a, notification_1);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, firstNoticeSeen));
    try testing.expectEqual(@as(?u32, null), state_a.notice_replace_id);
    try testing.expect(std.mem.eql(u8, state_a.notice_title[0..state_a.notice_title_len], "Alice"));
    try testing.expect(std.mem.eql(u8, state_a.notice_app[0..state_a.notice_app_len], "Chat"));
    try testing.expect(std.mem.eql(u8, state_a.notice_action_key[0..state_a.notice_action_len], "a0"));
    try testing.expect(std.mem.eql(u8, state_a.notice_action_label[0..state_a.notice_action_label_len], "Mark read"));
    try testing.expect(state_a.notice_default_set);
    try testing.expect(state_a.notice_replyable);
    try testing.expect(service_a.notificationAction(77, "a0"));
    try testing.expect(service_a.notificationAction(77, "default"));
    try testing.expect(service_a.notificationReply(77, "thanks"));

    const notification_2 = "{\"id\":2,\"type\":\"kdeconnect.notification\",\"body\":{\"id\":\"n1\",\"appName\":\"Chat\",\"title\":\"Alice updated\",\"text\":\"Hi again\"}}\n";
    try service_b.transport.?.sendPacket(id_a, notification_2);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, secondNoticeSeen));
    try testing.expectEqual(@as(?u32, 77), state_a.notice_replace_id);
    try testing.expect(std.mem.eql(u8, state_a.notice_title[0..state_a.notice_title_len], "Alice updated"));

    const clipboard_cancel = "{\"id\":3,\"type\":\"kdeconnect.notification\",\"body\":{\"id\":\"n1\",\"isCancel\":true}}\n";
    try service_b.transport.?.sendPacket(id_a, clipboard_cancel);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, noticeClosed));
    try testing.expectEqual(@as(u32, 77), state_a.close_id);
    try testing.expect(!service_a.notificationAction(77, "a0"));
    try testing.expect(!service_a.notificationReply(77, "again"));

    try service_a.setSetting(owner_a, service_a.revision, .{ .notification_filters = &.{"blocked"} });
    const notices_before_filter = state_a.notice_calls;
    const filtered_notice = "{\"id\":4,\"type\":\"kdeconnect.notification\",\"body\":{\"id\":\"n2\",\"appName\":\"BlockedApp\",\"title\":\"No\",\"text\":\"Body\"}}\n";
    try service_b.transport.?.sendPacket(id_a, filtered_notice);
    var filter_drain: usize = 0;
    while (filter_drain < 40) : (filter_drain += 1) {
        while (glib.MainContext.iteration(glib.MainContext.default(), 0) != 0) {}
        glib.usleep(1000);
    }
    try testing.expectEqual(notices_before_filter, state_a.notice_calls);

    service_a.forwardNotification(42, "App", "Forwarded", "Body", false);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, forwardedNoticeSeen));
    try testing.expect(std.mem.eql(u8, state_b.notice_app[0..state_b.notice_app_len], "App"));

    const clipboard_encoded = try clipboard_plugin.encodeText(testing.allocator, 1700000000000, "copied from phone");
    defer testing.allocator.free(clipboard_encoded);
    try service_b.transport.?.sendPacket(id_a, clipboard_encoded);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, clipboardSeenA));
    try testing.expect(std.mem.eql(u8, state_a.clipboard_text[0..state_a.clipboard_text_len], "copied from phone"));
    const clipboard_image = try clipboard_plugin.encodeImage(testing.allocator, 1700000000001, "aGk=", "image/png");
    defer testing.allocator.free(clipboard_image);
    try service_b.transport.?.sendPacket(id_a, clipboard_image);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, clipboardImageSeen));
    service_a.forwardClipboard(.text, "local copy");
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, clipboardSeenB));
    try testing.expect(std.mem.eql(u8, state_b.clipboard_text[0..state_b.clipboard_text_len], "local copy"));
    service_a.forwardClipboard(.text, "local copy");
    var drain: usize = 0;
    while (drain < 50) : (drain += 1) {
        while (glib.MainContext.iteration(glib.MainContext.default(), 0) != 0) {}
        glib.usleep(1000);
    }
    try testing.expectEqual(@as(usize, 1), state_b.clipboard_text_calls);

    const sms_message = "{\"id\":10,\"type\":\"kdeconnect.sms.messages\",\"body\":{\"version\":2,\"messages\":[{\"event\":1,\"body\":\"hello sms\",\"addresses\":[{\"address\":\"+12025550100\"}],\"date\":1700000000000,\"type\":1,\"thread_id\":5,\"read\":false,\"sub_id\":2,\"attachments\":[{\"part_id\":3,\"mime_type\":\"image/png\",\"unique_identifier\":\"u1\"}]}]}}\n";
    try service_b.transport.?.sendPacket(id_a, sms_message);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, smsSeen));
    const thread = service_a.smsThread(id_b).?;
    try testing.expectEqual(@as(usize, 1), thread.messages.items.len);
    try testing.expectEqualStrings("hello sms", thread.messages.items[0].body);
    try testing.expectEqual(@as(?i64, 2), thread.messages.items[0].sub_id);

    const generation_before_push = service_a.generation;
    const sms_partial = "{\"id\":13,\"type\":\"kdeconnect.sms.messages\",\"body\":{\"version\":2,\"messages\":[{\"_id\":501,\"event\":1,\"body\":\"incoming update\",\"addresses\":[{\"address\":\"+12025550100\"}],\"date\":1700000001000,\"type\":1,\"thread_id\":5,\"read\":0,\"sub_id\":2},{\"_id\":502,\"thread_id\":5,\"date\":{},\"type\":1}]}}\n";
    try service_b.transport.?.sendPacket(id_a, sms_partial);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, smsPartialSeen));
    try testing.expect(service_a.generation > generation_before_push);
    try testing.expectEqual(@as(usize, 2), service_a.smsThread(id_b).?.messages.items.len);
    try testing.expectEqual(@as(usize, 1), service_a.smsRejected(id_b));

    const sms_update = "{\"id\":14,\"type\":\"kdeconnect.sms.messages\",\"body\":{\"version\":2,\"messages\":[{\"_id\":501,\"event\":1,\"body\":\"incoming update edited\",\"addresses\":[{\"address\":\"+12025550100\"}],\"date\":1700000001000,\"type\":1,\"thread_id\":5,\"read\":1,\"sub_id\":2}]}}\n";
    try service_b.transport.?.sendPacket(id_a, sms_update);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, smsUpdated));
    try testing.expectEqual(@as(usize, 2), service_a.smsThread(id_b).?.messages.items.len);
    try testing.expectEqual(@as(usize, 0), service_a.smsRejected(id_b));

    const attachment = "{\"id\":11,\"type\":\"kdeconnect.sms.attachment_file\",\"body\":{\"filename\":\"note.txt\",\"base64EncodedFile\":\"aGk=\"}}\n";
    try service_b.transport.?.sendPacket(id_a, attachment);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, attachmentSeen));
    const received = service_a.attachmentsFor(id_b)[0];
    try testing.expectEqualStrings("note.txt", received.file_name);
    try testing.expectEqualStrings("hi", received.bytes);

    const contact = "{\"id\":12,\"type\":\"kdeconnect.contacts.response_vcards\",\"body\":{\"uids\":[\"one\"],\"one\":\"BEGIN:VCARD\\nVERSION:2.1\\nFN:Alice\\nTEL;CELL:+1 202 555 0100\\nEND:VCARD\"}}\n";
    try service_b.transport.?.sendPacket(id_a, contact);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, contactSeen));
    const cache = service_a.contactsFor(id_b).?;
    const match = cache.find("2025550100").?;
    try testing.expectEqualStrings("Alice", match.nameSlice());

    try service_a.setSetting(owner_a, service_a.revision, .{ .download_directory = root_a });
    const shared_bytes = "shared file payload";
    const server_cert = try transport_mod.createTlsCertificate(&service_b.store.?.identity);
    defer gio2.TlsCertificate.unref(server_cert);
    const listener = gio2.SocketListener.new();
    defer listener.unref();
    var socket_error: ?*glib.Error = null;
    try testing.expect(gio2.SocketListener.addInetPort(listener, 1757, null, &socket_error) != 0);
    var server = PayloadServerThread{ .listener = listener, .cert = server_cert, .payload = shared_bytes };
    const server_thread = try std.Thread.spawn(.{}, PayloadServerThread.run, .{&server});
    const share_file = try basic_plugin.encodeShareFile(testing.allocator, 20, "received.txt", @intCast(shared_bytes.len), 1757);
    defer testing.allocator.free(share_file);
    try service_b.transport.?.sendPacket(id_a, share_file);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, fileReceived));
    server_thread.join();
    const received_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/received.txt", .{root_a}, 0);
    defer testing.allocator.free(received_path);
    const received_fd = std.c.open(received_path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0));
    try testing.expect(received_fd >= 0);
    var file_buffer: [64]u8 = undefined;
    const file_count = std.c.read(received_fd, &file_buffer, file_buffer.len);
    _ = std.c.close(received_fd);
    try testing.expectEqual(@as(isize, @intCast(shared_bytes.len)), file_count);
    try testing.expectEqualStrings(shared_bytes, file_buffer[0..@intCast(file_count)]);

    const listener2 = gio2.SocketListener.new();
    defer listener2.unref();
    try testing.expect(gio2.SocketListener.addInetPort(listener2, 1758, null, &socket_error) != 0);
    var server2 = PayloadServerThread{ .listener = listener2, .cert = server_cert, .payload = "attachment payload" };
    const server_thread2 = try std.Thread.spawn(.{}, PayloadServerThread.run, .{&server2});
    const attachment_payload = "{\"id\":21,\"type\":\"kdeconnect.sms.attachment_file\",\"body\":{\"filename\":\"payload.txt\"},\"payloadSize\":18,\"payloadTransferInfo\":{\"port\":1758}}\n";
    try service_b.transport.?.sendPacket(id_a, attachment_payload);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, payloadAttachmentSeen));
    server_thread2.join();
    const attachments = service_a.attachmentsFor(id_b);
    try testing.expectEqualStrings("payload.txt", attachments[1].file_name);
    try testing.expectEqualStrings("attachment payload", attachments[1].bytes);

    try service_b.setSetting(owner_b, service_b.revision, .{ .download_directory = root_b });
    const outgoing_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/outgoing.txt", .{root_a}, 0);
    defer testing.allocator.free(outgoing_path);
    const outgoing_fd = std.c.open(outgoing_path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c_uint, 0o600));
    try testing.expect(outgoing_fd >= 0);
    const outgoing_bytes = "outgoing pearl file";
    try testing.expectEqual(@as(isize, @intCast(outgoing_bytes.len)), std.c.write(outgoing_fd, outgoing_bytes.ptr, outgoing_bytes.len));
    _ = std.c.close(outgoing_fd);
    try service_a.shareFile(owner_a, service_a.generation, id_b, outgoing_path);
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, outgoingFileReceived));
    try testing.expect(pumpUntil(*LoopbackFixture, &fixture, outgoingFileSent));
    const received_outgoing = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/outgoing.txt", .{root_b}, 0);
    defer testing.allocator.free(received_outgoing);
    const received_outgoing_fd = std.c.open(received_outgoing, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0));
    try testing.expect(received_outgoing_fd >= 0);
    var outgoing_buffer: [64]u8 = undefined;
    const outgoing_count = std.c.read(received_outgoing_fd, &outgoing_buffer, outgoing_buffer.len);
    _ = std.c.close(received_outgoing_fd);
    try testing.expectEqual(@as(isize, @intCast(outgoing_bytes.len)), outgoing_count);
    try testing.expectEqualStrings(outgoing_bytes, outgoing_buffer[0..@intCast(outgoing_count)]);

    const send_request = sms_model.SendRequest{ .addresses = &.{"+12025550100"}, .message_body = "queued reply", .sub_id = 2 };
    try service_a.sendSms(owner_a, service_a.generation, id_b, send_request);
    service_a.setLocked(true);
    try testing.expectError(error.Locked, service_a.sendSms(owner_a, service_a.generation, id_b, send_request));
    try testing.expectError(error.Locked, service_a.shareText(owner_a, service_a.generation, id_b, "locked"));
    try testing.expectError(error.Locked, service_a.shareFile(owner_a, service_a.generation, id_b, outgoing_path));
    service_a.setLocked(false);
}

test "service settings validate revisions values and lock ownership" {
    const testing = std.testing;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle});
    defer testing.allocator.free(root);
    const cache = try std.fmt.allocPrint(testing.allocator, "{s}/cache", .{root});
    defer testing.allocator.free(cache);
    var service = service_mod.KdeConnect.init(testing.allocator, null, null);
    defer service.deinit();
    try service.startWithRoots(testing.io, root, cache);
    const owner = try service.acquireView();
    try testing.expectError(error.StaleRevision, service.setSetting(owner, 1, .{ .clipboard_send = true }));
    try service.setSetting(owner, service.revision, .{ .clipboard_send = true, .device_name = "  Bad:Name?  " });
    try testing.expect(service.store.?.settings.clipboard_send);
    try testing.expectEqualStrings("  BadName  ", service.store.?.settings.device_name);
    const revision = service.revision;
    try testing.expectError(error.StaleRevision, service.setSetting(owner, 0, .{ .clipboard_send = false }));
    try testing.expect(service.store.?.settings.clipboard_send);
    try testing.expectError(error.InvalidDownloadDirectory, service.setSetting(owner, revision, .{ .download_directory = "relative/path" }));
    try testing.expectEqual(revision, service.revision);
    var addresses: [17][]const u8 = undefined;
    for (&addresses) |*address| address.* = "127.0.0.1";
    try testing.expectError(error.InvalidSetting, service.setSetting(owner, revision, .{ .custom_addresses = &addresses }));
    try testing.expectError(error.InvalidSetting, service.setSetting(owner, revision, .{ .indicator_mode = "bogus" }));
    try testing.expectEqual(revision, service.revision);
    service.setLocked(true);
    try testing.expectError(error.Locked, service.setSetting(owner, revision, .{ .clipboard_send = false }));
    try testing.expectError(error.Locked, service.acquireView());
    try testing.expect(!service.interest.contains(owner));
    service.setLocked(false);
    const new_owner = try service.acquireView();
    try testing.expectError(error.InvalidView, service.setSetting(owner, service.revision, .{ .clipboard_send = false }));
    try testing.expectError(error.StaleGeneration, service.setPlugin(new_owner, service.generation + 1, "missing-device-id-0123456789abcdef", .sms, false));
    try testing.expectError(error.DeviceNotFound, service.setPlugin(new_owner, service.generation, "missing-device-id-0123456789abcdef", .sms, false));
}

test "service actions require running state valid views and arguments" {
    const testing = std.testing;
    var service = service_mod.KdeConnect.init(testing.allocator, null, null);
    defer service.deinit();
    const owner = try service.acquireView();
    const id = "abcdefghijklmnopqrstuvwxyzABCDEF12";
    try testing.expectError(error.Unavailable, service.action(owner, service.generation, null, .refresh, null));
    try testing.expectError(error.InvalidState, service.action(owner, service.generation, null, .retry_conflict, null));
    service.state = .conflict;
    try testing.expectError(error.InvalidRequest, service.action(owner, service.generation, id, .retry_conflict, null));
    try testing.expectError(error.InvalidRequest, service.action(owner, service.generation, null, .retry_conflict, 5));
    service.state = .running;
    try testing.expectError(error.StaleGeneration, service.action(owner, service.generation + 1, null, .refresh, null));
    try testing.expectError(error.InvalidDevice, service.action(owner, service.generation, null, .pair, null));
    try testing.expectError(error.DeviceNotFound, service.action(owner, service.generation, id, .pair, null));
    try service.action(owner, service.generation, null, .refresh, null);
    const other = try service.acquireView();
    service.operation_owner = other;
    try testing.expectError(error.Busy, service.action(owner, service.generation, null, .refresh, null));
    service.operation_owner = null;
    service.releaseView(other);
    service.setLocked(true);
    try testing.expectError(error.Locked, service.action(owner, service.generation, null, .refresh, null));
    try testing.expectError(error.Locked, service.ringPhone(owner, service.generation, id));
}

fn drainUdp(socket: *gio2.Socket) void {
    var buffer: [512]u8 = undefined;
    while (true) {
        var source: *gio2.SocketAddress = undefined;
        var err: ?*glib.Error = null;
        const count = socket.receiveFrom(&source, &buffer, buffer.len, null, &err);
        if (err) |e| e.free();
        if (count <= 0) break;
        gobject2.ext.as(gobject2.Object, source).unref();
    }
}

fn receiveUdp(socket: *gio2.Socket, buffer: []u8, timeout_iterations: usize) ?usize {
    var iterations: usize = 0;
    while (iterations < timeout_iterations) : (iterations += 1) {
        var source: *gio2.SocketAddress = undefined;
        var err: ?*glib.Error = null;
        const count = socket.receiveFrom(&source, buffer.ptr, buffer.len, null, &err);
        if (err) |e| e.free();
        if (count > 0) {
            gobject2.ext.as(gobject2.Object, source).unref();
            return @intCast(count);
        }
        while (glib.MainContext.iteration(glib.MainContext.default(), 0) != 0) {}
        glib.usleep(1000);
    }
    return null;
}

fn sendUdpDatagram(host: []const u8, port: u16, bytes: []const u8) !void {
    const testing = std.testing;
    var err: ?*glib.Error = null;
    const socket = gio2.Socket.new(.ipv4, .datagram, .udp, &err) orelse return error.SocketUnavailable;
    defer socket.unref();
    const bind_inet = gio2.InetAddress.newFromString("0.0.0.0") orelse return error.InvalidAddress;
    defer gobject2.ext.as(gobject2.Object, bind_inet).unref();
    const bind_address = gio2.InetSocketAddress.new(bind_inet, 0);
    defer gobject2.ext.as(gobject2.Object, bind_address).unref();
    try testing.expect(socket.bind(gobject2.ext.as(gio2.SocketAddress, bind_address), 0, &err) != 0);
    const host_z = try std.heap.c_allocator.dupeSentinel(u8, host, 0);
    defer std.heap.c_allocator.free(host_z);
    const inet = gio2.InetAddress.newFromString(host_z.ptr) orelse return error.InvalidAddress;
    defer gobject2.ext.as(gobject2.Object, inet).unref();
    const address = gio2.InetSocketAddress.new(inet, port);
    defer gobject2.ext.as(gobject2.Object, address).unref();
    const sent = socket.sendTo(gobject2.ext.as(gio2.SocketAddress, address), bytes.ptr, bytes.len, null, &err);
    if (err) |e| e.free();
    if (sent < 0) return error.SendFailed;
}

test "service refresh action sends discovery to configured custom addresses" {
    const testing = std.testing;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle});
    defer testing.allocator.free(root);
    const cache = try std.fmt.allocPrint(testing.allocator, "{s}/cache", .{root});
    defer testing.allocator.free(cache);
    const capture_port: u16 = 19747;
    var err: ?*glib.Error = null;
    const receiver = gio2.Socket.new(.ipv4, .datagram, .udp, &err) orelse return error.SocketUnavailable;
    defer receiver.unref();
    receiver.setBlocking(0);
    const local_inet = gio2.InetAddress.newFromString("127.0.0.1") orelse return error.InvalidAddress;
    defer gobject2.ext.as(gobject2.Object, local_inet).unref();
    const local_address = gio2.InetSocketAddress.new(local_inet, capture_port);
    defer gobject2.ext.as(gobject2.Object, local_address).unref();
    try testing.expect(receiver.bind(gobject2.ext.as(gio2.SocketAddress, local_address), 0, &err) != 0);
    var service = service_mod.KdeConnect.init(testing.allocator, null, null);
    defer service.deinit();
    try service.startWithRoots(testing.io, root, cache);
    const owner = try service.acquireView();
    defer service.releaseView(owner);
    const addresses = [_][]const u8{"127.0.0.1:19747"};
    try service.setSetting(owner, service.revision, .{ .custom_addresses = &addresses });
    service.ports = .{ .discovery = 19748, .control = 1750, .broadcast = false, .test_loopback = true };
    service.startTransport();
    try testing.expectEqual(service_mod.State.running, service.state);
    drainUdp(receiver);
    try service.action(owner, service.generation, null, .refresh, null);
    var buffer: [protocol.identity_line_bytes]u8 = undefined;
    const received = receiveUdp(receiver, &buffer, 2000) orelse return error.NoDiscoveryPacket;
    const datagram = buffer[0..received];
    try testing.expect(std.mem.indexOf(u8, datagram, "\"type\":\"kdeconnect.identity\"") != null);
    var parsed = try protocol.parseIdentity(testing.allocator, datagram, .discovery);
    defer parsed.deinit();
    try testing.expectEqualStrings(service.store.?.device_id, parsed.device_id);
    try testing.expectEqual(@as(?u16, 1750), parsed.tcp_port);
}

test "transport refresh sends a standard enveloped kdconnect discovery packet" {
    const testing = std.testing;
    const discovery_port: u16 = 19740;
    const capture_port: u16 = 19741;
    const control_port: u16 = 1754;
    var err: ?*glib.Error = null;
    const receiver = gio2.Socket.new(.ipv4, .datagram, .udp, &err) orelse return error.SocketUnavailable;
    defer receiver.unref();
    receiver.setBlocking(0);
    const local_inet = gio2.InetAddress.newFromString("127.0.0.1") orelse return error.InvalidAddress;
    defer gobject2.ext.as(gobject2.Object, local_inet).unref();
    const local_address = gio2.InetSocketAddress.new(local_inet, capture_port);
    defer gobject2.ext.as(gobject2.Object, local_address).unref();
    try testing.expect(receiver.bind(gobject2.ext.as(gio2.SocketAddress, local_address), 0, &err) != 0);
    const seed: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(31);
    const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const identity = try cert.generateDeterministic(seed, id);
    const addresses = [_][]const u8{"127.0.0.1:19741"};
    const result = try transport_mod.start(.{
        .device_id = id,
        .device_name = "Refresh Pearl",
        .ports = .{ .discovery = discovery_port, .control = control_port, .broadcast = false, .test_loopback = true },
        .custom_addresses = &addresses,
    }, &identity, .{});
    const transport = switch (result) {
        .running => |value| value,
        .conflict => return error.TransportConflict,
    };
    defer transport.stop();
    transport.refresh();
    var buffer: [protocol.identity_line_bytes]u8 = undefined;
    var received: usize = 0;
    var iterations: usize = 0;
    while (iterations < 2000 and received == 0) : (iterations += 1) {
        var source: *gio2.SocketAddress = undefined;
        var read_err: ?*glib.Error = null;
        const count = receiver.receiveFrom(&source, &buffer, buffer.len, null, &read_err);
        if (read_err) |e| e.free();
        if (count > 0) {
            defer gobject2.ext.as(gobject2.Object, source).unref();
            received = @intCast(count);
            break;
        }
        if (count < 0) glib.usleep(1000);
    }
    try testing.expect(received > 0);
    const datagram = buffer[0..received];
    try testing.expect(std.mem.indexOf(u8, datagram, "\"type\":\"kdeconnect.identity\"") != null);
    try testing.expect(std.mem.indexOf(u8, datagram, "\"body\":{") != null);
    var parsed = try protocol.parseIdentity(testing.allocator, datagram, .discovery);
    defer parsed.deinit();
    try testing.expectEqualStrings(id, parsed.device_id);
    try testing.expectEqualStrings("Refresh Pearl", parsed.device_name);
    try testing.expectEqual(@as(?u16, control_port), parsed.tcp_port);
}

const DiscoveryStage = struct {
    seen: bool = false,
    device_id: [38]u8 = @splat(0),
    device_id_len: usize = 0,
    device_name: [64]u8 = @splat(0),
    device_name_len: usize = 0,
    device_type: protocol.DeviceType = .unknown,
    tcp_port: ?u16 = null,
};

fn captureDiscovery(ptr: ?*anyopaque, device_id: []const u8, identity: *const protocol.Identity, _: []const u8) void {
    const stage: *DiscoveryStage = @ptrCast(@alignCast(ptr.?));
    stage.seen = true;
    if (device_id.len <= stage.device_id.len) {
        @memcpy(stage.device_id[0..device_id.len], device_id);
        stage.device_id_len = device_id.len;
    }
    if (identity.device_name.len <= stage.device_name.len) {
        @memcpy(stage.device_name[0..identity.device_name.len], identity.device_name);
        stage.device_name_len = identity.device_name.len;
    }
    stage.device_type = identity.device_type;
    stage.tcp_port = identity.tcp_port;
}

const PhoneConnectionCapture = struct {
    listener: *gio2.SocketListener,
    finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    accepted: bool = false,
    length: usize = 0,
    data: [2048]u8 = undefined,

    fn run(self: *PhoneConnectionCapture) void {
        defer self.finished.store(true, .release);
        var err: ?*glib.Error = null;
        const base = self.listener.accept(null, null, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        defer gio2.SocketConnection.unref(base);
        self.accepted = true;
        const stream = gio2.IOStream.getInputStream(gobject2.ext.as(gio2.IOStream, base));
        var total: usize = 0;
        while (total < self.data.len) {
            var read_error: ?*glib.Error = null;
            const count = gio2.InputStream.read(stream, self.data[total..].ptr, self.data.len - total, null, &read_error);
            if (read_error) |e| e.free();
            if (count <= 0) break;
            total += @intCast(count);
            if (std.mem.indexOfScalar(u8, self.data[0..total], '\n') != null) break;
        }
        self.length = total;
    }
};

fn phoneConnectionFinished(capture: *PhoneConnectionCapture) bool {
    return capture.finished.load(.acquire);
}

test "transport accepts an Android style discovery identity envelope" {
    const testing = std.testing;
    const discovery_port: u16 = 19742;
    const control_port: u16 = 1755;
    const seed: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(32);
    const id = "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz";
    const identity = try cert.generateDeterministic(seed, id);
    var stage: DiscoveryStage = .{};
    const result = try transport_mod.start(.{
        .device_id = id,
        .device_name = "Pearl",
        .ports = .{ .discovery = discovery_port, .control = control_port, .broadcast = false, .test_loopback = true },
    }, &identity, .{ .context = &stage, .discovery = captureDiscovery });
    const transport = switch (result) {
        .running => |value| value,
        .conflict => return error.TransportConflict,
    };
    defer transport.stop();
    const phone_id = "12345678901234567890123456789012";
    const datagram = "{\"id\":99,\"type\":\"kdeconnect.identity\",\"body\":{\"deviceId\":\"" ++ phone_id ++ "\",\"deviceName\":\"Pixel\",\"protocolVersion\":8,\"deviceType\":\"phone\",\"incomingCapabilities\":[\"kdeconnect.ping\",\"kdeconnect.sms.messages\"],\"outgoingCapabilities\":[\"kdeconnect.ping\"],\"tcpPort\":1756}}\n";
    try sendUdpDatagram("127.0.0.1", discovery_port, datagram);
    var iterations: usize = 0;
    while (iterations < 4000 and !stage.seen) : (iterations += 1) {
        while (glib.MainContext.iteration(glib.MainContext.default(), 0) != 0) {}
        glib.usleep(1000);
    }
    try testing.expect(stage.seen);
    try testing.expectEqualStrings(phone_id, stage.device_id[0..stage.device_id_len]);
    try testing.expectEqualStrings("Pixel", stage.device_name[0..stage.device_name_len]);
    try testing.expectEqual(protocol.DeviceType.phone, stage.device_type);
    try testing.expectEqual(@as(?u16, 1756), stage.tcp_port);
}

test "discovery triggers an outgoing connection identity to the advertised port" {
    const testing = std.testing;
    const discovery_port: u16 = 19743;
    const control_port: u16 = 1751;
    const phone_tcp_port: u16 = 1752;
    var err: ?*glib.Error = null;
    const listener = gio2.SocketListener.new();
    defer listener.unref();
    if (gio2.SocketListener.addInetPort(listener, phone_tcp_port, null, &err) == 0) {
        if (err) |e| e.free();
        return error.PortUnavailable;
    }
    if (err) |e| e.free();
    const seed: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(33);
    const id = "yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy";
    const identity = try cert.generateDeterministic(seed, id);
    const result = try transport_mod.start(.{
        .device_id = id,
        .device_name = "Pearl",
        .ports = .{ .discovery = discovery_port, .control = control_port, .broadcast = false, .test_loopback = true },
    }, &identity, .{});
    const transport = switch (result) {
        .running => |value| value,
        .conflict => return error.TransportConflict,
    };
    defer transport.stop();
    var capture = PhoneConnectionCapture{ .listener = listener };
    const thread = try std.Thread.spawn(.{}, PhoneConnectionCapture.run, .{&capture});
    var joined = false;
    defer if (!joined) {
        gio2.SocketListener.close(listener);
        thread.join();
    };
    const phone_id = "23456789012345678901234567890123";
    const datagram = "{\"id\":100,\"type\":\"kdeconnect.identity\",\"body\":{\"deviceId\":\"" ++ phone_id ++ "\",\"deviceName\":\"Pixel\",\"protocolVersion\":8,\"deviceType\":\"phone\",\"tcpPort\":1752}}";
    try sendUdpDatagram("127.0.0.1", discovery_port, datagram);
    try testing.expect(pumpUntil(*PhoneConnectionCapture, &capture, phoneConnectionFinished));
    thread.join();
    joined = true;
    try testing.expect(capture.accepted);
    try testing.expect(capture.length > 0);
    var parsed = try protocol.parseIdentity(testing.allocator, capture.data[0..capture.length], .connection);
    defer parsed.deinit();
    try testing.expectEqualStrings(id, parsed.device_id);
    try testing.expectEqualStrings(phone_id, parsed.target_device_id.?);
    try testing.expectEqual(@as(?u16, null), parsed.tcp_port);
}
