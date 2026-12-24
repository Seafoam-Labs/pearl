//! GIO adapter for KDE Connect LAN discovery, TCP control links and TLS.
//!
//! Pure wire/state rules live in `protocol.zig`, `cert.zig`, `pairing.zig` and
//! `link.zig`. This module owns sockets, asynchronous GIO operations and the
//! inverse TLS role convention. It never blocks the GTK main loop.
const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const protocol = @import("protocol.zig");
const cert = @import("cert.zig");
const link = @import("link.zig");

const allocator = std.heap.c_allocator;
var active_transports: [16]?*Transport = @splat(null);

fn registerTransport(transport: *Transport) void {
    for (&active_transports) |*slot| if (slot.* == null) {
        slot.* = transport;
        return;
    };
}

fn unregisterTransport(transport: *Transport) void {
    for (&active_transports) |*slot| if (slot.* == transport) {
        slot.* = null;
        return;
    };
}

fn transportForSocket(socket: *gio.Socket) ?*Transport {
    for (active_transports) |maybe| if (maybe) |transport| {
        for (transport.udp_sockets[0..transport.udp_count]) |maybe_socket| if (maybe_socket) |candidate| {
            if (candidate == socket) return transport;
        };
    };
    return null;
}

pub const max_connections = 128;
pub const max_discovered_peers = 128;

pub const IdentityDecision = enum { accept_untrusted, accept_trusted, reject };

pub const Events = struct {
    context: ?*anyopaque = null,
    discovery: ?*const fn (?*anyopaque, device_id: []const u8, identity: *const protocol.Identity, address: []const u8) void = null,
    identity: ?*const fn (?*anyopaque, identity: *const protocol.Identity, peer: *const cert.Certificate) IdentityDecision = null,
    packet: ?*const fn (?*anyopaque, device_id: []const u8, frame: []const u8, peer: *const cert.Certificate) void = null,
    disconnected: ?*const fn (?*anyopaque, device_id: []const u8) void = null,
    conflict: ?*const fn (?*anyopaque, reason: []const u8) void = null,
    tick: ?*const fn (?*anyopaque) void = null,
};

pub const Config = struct {
    device_id: []const u8,
    device_name: []const u8,
    device_type: protocol.DeviceType = .desktop,
    incoming_capabilities: []const []const u8 = &.{},
    outgoing_capabilities: []const []const u8 = &.{},
    ports: link.Ports = .{},
    custom_addresses: []const []const u8 = &.{},
    handshake_timeout_ms: u32 = @intCast(link.max_handshake_ms),
};

pub const StartResult = union(enum) {
    running: *Transport,
    conflict: []const u8,
};

const State = enum {
    pre_identity_read,
    pre_identity_write,
    tls_handshake,
    full_identity_write,
    full_identity_read,
    ready,
};

const Peer = struct {
    used: bool = false,
    device_id: [38]u8 = @splat(0),
    id_len: usize = 0,
    address: [64]u8 = @splat(0),
    address_len: usize = 0,
    tcp_port: u16 = 0,
    backoff: link.Backoff = .{},

    fn id(self: *const Peer) []const u8 {
        return self.device_id[0..self.id_len];
    }
    fn addressSlice(self: *const Peer) []const u8 {
        return self.address[0..self.address_len];
    }
};

const LocalView = struct {
    device_id: []const u8,
    device_name: []const u8,
    device_type: protocol.DeviceType,
    protocol_version: u32,
    tcp_port: ?u16 = null,
    target_device_id: ?[]const u8 = null,
    target_protocol_version: ?u32 = null,
    incoming_capabilities: []const []const u8,
    outgoing_capabilities: []const []const u8,
};

const Conn = struct {
    transport: *Transport,
    refs: usize = 1,
    closed: bool = false,
    role: link.Role,
    state: State = .pre_identity_read,
    cancellable: *gio.Cancellable,
    base: ?*gio.SocketConnection = null,
    tls: ?*gio.TlsConnection = null,
    accept_signal: c_ulong = 0,
    pre_identity: ?protocol.Identity = null,
    device_id: [38]u8 = @splat(0),
    device_id_len: usize = 0,
    expected_id: [38]u8 = @splat(0),
    expected_id_len: usize = 0,
    expected_version: u32 = protocol.protocol_version,
    peer_certificate: ?cert.Certificate = null,
    trusted: bool = false,
    ready: bool = false,
    unpaired_slot: bool = false,
    framer: protocol.Framer,
    read_buffer: [8192]u8 = undefined,
    reading: bool = false,
    writing: bool = false,
    tx: std.ArrayList([]u8) = .empty,
    tx_head: usize = 0,
    timeout_id: c_uint = 0,

    fn inputStream(self: *Conn) ?*gio.InputStream {
        const stream: *gio.IOStream = if (self.tls) |tls_conn|
            gobject.ext.as(gio.IOStream, tls_conn)
        else if (self.base) |base_conn|
            gobject.ext.as(gio.IOStream, base_conn)
        else
            return null;
        return gio.IOStream.getInputStream(stream);
    }

    fn outputStream(self: *Conn) ?*gio.OutputStream {
        const stream: *gio.IOStream = if (self.tls) |tls_conn|
            gobject.ext.as(gio.IOStream, tls_conn)
        else if (self.base) |base_conn|
            gobject.ext.as(gio.IOStream, base_conn)
        else
            return null;
        return gio.IOStream.getOutputStream(stream);
    }

    fn ref(self: *Conn) void {
        self.refs += 1;
    }

    fn unref(self: *Conn) void {
        self.refs -= 1;
        if (self.refs == 0) self.finalize();
    }

    fn finalize(self: *Conn) void {
        if (self.timeout_id != 0) {
            _ = glib.Source.remove(self.timeout_id);
            self.timeout_id = 0;
        }
        if (self.tls) |tls_conn| {
            if (self.accept_signal != 0) _ = gobject.signalHandlerDisconnect(gobject.ext.as(gobject.Object, tls_conn), self.accept_signal);
            gio.TlsConnection.unref(tls_conn);
            self.tls = null;
        }
        if (self.base) |base_conn| {
            gio.SocketConnection.unref(base_conn);
            self.base = null;
        }
        if (self.pre_identity) |*identity| identity.deinit();
        self.framer.deinit();
        for (self.tx.items[self.tx_head..]) |bytes| allocator.free(bytes);
        self.tx.deinit(allocator);
        self.cancellable.unref();
        self.transport.unref();
        allocator.destroy(self);
    }

    fn deviceId(self: *const Conn) []const u8 {
        return self.device_id[0..self.device_id_len];
    }

    fn setDeviceId(self: *Conn, id: []const u8) void {
        if (id.len == 0 or id.len > self.device_id.len) return;
        @memcpy(self.device_id[0..id.len], id);
        self.device_id_len = id.len;
    }

    fn setExpectedId(self: *Conn, id: []const u8) void {
        if (id.len == 0 or id.len > self.expected_id.len) return;
        @memcpy(self.expected_id[0..id.len], id);
        self.expected_id_len = id.len;
    }

    fn send(self: *Conn, bytes: []const u8) !void {
        if (self.closed or bytes.len == 0) return error.NotConnected;
        const copy = try allocator.dupe(u8, bytes);
        errdefer allocator.free(copy);
        try self.tx.append(allocator, copy);
        if (!self.writing) self.startWrite();
    }

    fn startTimeout(self: *Conn) void {
        if (self.timeout_id != 0) return;
        self.ref();
        self.timeout_id = glib.timeoutAdd(@intCast(self.transport.handshake_timeout_ms), connTimeout, self);
    }

    fn cancelTimeout(self: *Conn) void {
        if (self.timeout_id == 0) return;
        _ = glib.Source.remove(self.timeout_id);
        self.timeout_id = 0;
        self.unref();
    }

    fn startWrite(self: *Conn) void {
        if (self.closed or self.writing) return;
        if (self.tx_head >= self.tx.items.len) return;
        const stream = self.outputStream() orelse {
            self.close();
            return;
        };
        const bytes = self.tx.items[self.tx_head];
        self.writing = true;
        self.ref();
        gio.OutputStream.writeAllAsync(stream, bytes.ptr, bytes.len, 0, self.cancellable, writeCallback, self);
    }

    fn afterWriteDrain(self: *Conn) void {
        if (self.closed) return;
        if (self.state == .pre_identity_write) {
            self.startTls();
        } else if (self.state == .full_identity_write) {
            self.state = .full_identity_read;
            self.framer.limit = protocol.identity_line_bytes;
            self.framer.reset();
            self.startRead();
        }
    }

    fn canRead(self: *const Conn) bool {
        return self.state == .pre_identity_read or self.state == .full_identity_read or self.state == .ready;
    }

    fn startRead(self: *Conn) void {
        if (self.closed or self.reading or !self.canRead()) return;
        const stream = self.inputStream() orelse {
            self.close();
            return;
        };
        self.reading = true;
        self.ref();
        gio.InputStream.readAsync(stream, &self.read_buffer, self.read_buffer.len, 0, self.cancellable, readCallback, self);
    }

    fn startTls(self: *Conn) void {
        if (self.closed) return;
        const base = self.base orelse {
            self.close();
            return;
        };
        var glib_error: ?*glib.Error = null;
        var tls: *gio.TlsConnection = undefined;
        if (self.role.tlsServer()) {
            const server = gio.TlsServerConnection.new(gobject.ext.as(gio.IOStream, base), self.transport.tls_certificate, &glib_error) orelse {
                if (glib_error) |e| e.free();
                self.close();
                return;
            };
            var value = std.mem.zeroes(gobject.Value);
            _ = value.init(gio.TlsAuthenticationMode.getGObjectType());
            defer value.unset();
            value.setEnum(@backingInt(gio.TlsAuthenticationMode.required));
            gobject.ext.as(gobject.Object, server).setProperty("authentication-mode", &value);
            tls = gobject.ext.as(gio.TlsConnection, server);
        } else {
            const client = gio.TlsClientConnection.new(gobject.ext.as(gio.IOStream, base), null, &glib_error) orelse {
                if (glib_error) |e| e.free();
                self.close();
                return;
            };
            tls = gobject.ext.as(gio.TlsConnection, client);
            if (self.transport.tls_certificate) |local_cert| gio.TlsConnection.setCertificate(tls, local_cert);
        }
        if (self.tls) |previous| gio.TlsConnection.unref(previous);
        self.tls = tls;
        self.accept_signal = gio.TlsConnection.signals.accept_certificate.connect(tls, *Conn, acceptCertificate, self, .{});
        self.state = .tls_handshake;
        self.ref();
        gio.TlsConnection.handshakeAsync(tls, 0, self.cancellable, handshakeCallback, self);
    }

    fn enqueueIdentity(self: *Conn) !void {
        const view: LocalView = .{
            .device_id = self.transport.device_id,
            .device_name = self.transport.device_name,
            .device_type = self.transport.device_type,
            .protocol_version = protocol.protocol_version,
            .tcp_port = self.transport.ports.control,
            .target_device_id = self.deviceId(),
            .target_protocol_version = protocol.protocol_version,
            .incoming_capabilities = self.transport.incoming_caps,
            .outgoing_capabilities = self.transport.outgoing_caps,
        };
        const encoded = switch (self.state) {
            .pre_identity_write => try protocol.encodeIdentity(allocator, .connection, nowEpochMs(), view),
            .full_identity_write => try protocol.encodeIdentity(allocator, .full, nowEpochMs(), view),
            else => return,
        };
        defer allocator.free(encoded);
        try self.send(encoded);
    }

    fn close(self: *Conn) void {
        self.closeWith(true);
    }

    fn discard(self: *Conn) void {
        self.closeWith(false);
    }

    fn closeWith(self: *Conn, report: bool) void {
        if (self.closed) return;
        self.closed = true;
        self.cancelTimeout();
        gio.Cancellable.cancel(self.cancellable);
        const transport = self.transport;
        if (self.unpaired_slot) {
            transport.unpaired.release();
            self.unpaired_slot = false;
        }
        if (report and !self.ready and self.role == .control_connector and self.deviceId().len != 0 and !transport.stopped) {
            transport.noteConnectFailure(self.deviceId());
        }
        if (self.base) |base| {
            _ = gio.IOStream.closeAsync(gobject.ext.as(gio.IOStream, base), 0, null, closeCallback, null);
        } else if (self.tls) |tls_conn| {
            _ = gio.IOStream.closeAsync(gobject.ext.as(gio.IOStream, tls_conn), 0, null, closeCallback, null);
        }
        transport.removeConn(self);
        if (report and self.ready and !transport.stopped) {
            if (transport.events.disconnected) |callback| callback(transport.events.context, self.deviceId());
        }
        self.ready = false;
        self.unref();
    }

    fn consume(self: *Conn, input: []const u8) !void {
        var offset: usize = 0;
        while (offset < input.len and !self.closed) {
            const result = try self.framer.push(input[offset..]);
            offset += result.consumed;
            if (result.frame) |frame| {
                const previous_state = self.state;
                try self.handleFrame(frame);
                if (self.state != previous_state and self.state != .ready) {
                    if (offset < input.len) return error.UnexpectedData;
                    return;
                }
            } else break;
            if (result.consumed == 0) break;
        }
    }

    fn handleFrame(self: *Conn, frame: []const u8) !void {
        const transport = self.transport;
        switch (self.state) {
            .pre_identity_read => {
                var identity = try protocol.parseIdentity(allocator, frame, .connection);
                errdefer identity.deinit();
                if (identity.target_device_id == null or !std.mem.eql(u8, identity.target_device_id.?, transport.device_id)) {
                    identity.deinit();
                    return error.WrongTargetDevice;
                }
                if (self.expected_id_len != 0 and !std.mem.eql(u8, identity.device_id, self.expected_id[0..self.expected_id_len])) {
                    identity.deinit();
                    return error.UnexpectedDevice;
                }
                self.setDeviceId(identity.device_id);
                self.setExpectedId(identity.device_id);
                self.expected_version = identity.protocol_version;
                self.pre_identity = identity;
                self.framer.reset();
                self.startTls();
            },
            .full_identity_read => {
                var identity = try protocol.parseIdentity(allocator, frame, .full);
                errdefer identity.deinit();
                const expected = self.expected_id[0..self.expected_id_len];
                if (!std.mem.eql(u8, identity.device_id, expected)) {
                    identity.deinit();
                    return error.IdentityMismatch;
                }
                if (identity.protocol_version != self.expected_version) {
                    identity.deinit();
                    return error.ProtocolMismatch;
                }
                if (std.mem.eql(u8, identity.device_id, transport.device_id)) {
                    identity.deinit();
                    self.discard();
                    return;
                }
                const peer = self.peer_certificate orelse {
                    identity.deinit();
                    return error.MissingCertificate;
                };
                if (!std.mem.eql(u8, peer.commonName(), identity.device_id)) {
                    identity.deinit();
                    return error.CertificateIdentityMismatch;
                }
                // Simultaneous connects are possible when both peers react to
                // each other's discovery packets. Both endpoints prefer the
                // connection initiated by the lower device ID, so they settle
                // on the same physical link. A sole ready link is always kept.
                if (transport.findReady(identity.device_id)) |existing| {
                    if (existing != self) {
                        if (!transport.connectionPreferred(self, identity.device_id)) {
                            identity.deinit();
                            self.discard();
                            return;
                        }
                        existing.discard();
                    }
                }
                const decision: IdentityDecision = if (transport.events.identity) |callback|
                    callback(transport.events.context, &identity, &peer)
                else
                    .reject;
                if (decision == .reject) {
                    identity.deinit();
                    return error.IdentityRejected;
                }
                self.trusted = decision == .accept_trusted;
                self.setDeviceId(identity.device_id);
                self.ready = true;
                self.state = .ready;
                self.cancelTimeout();
                self.framer.limit = protocol.max_packet_bytes;
                self.framer.reset();
                if (self.unpaired_slot and self.trusted) {
                    transport.unpaired.release();
                    self.unpaired_slot = false;
                }
                transport.noteReady(identity.device_id);
                identity.deinit();
                self.startRead();
            },
            .ready => {
                var packet = protocol.decodePacket(allocator, frame, .{}) catch {
                    self.close();
                    return error.InvalidPacket;
                };
                defer packet.deinit();
                if (!self.trusted and !std.mem.eql(u8, packet.packet_type, protocol.packet_pair)) {
                    self.close();
                    return error.UntrustedPacket;
                }
                const peer = self.peer_certificate orelse {
                    self.close();
                    return error.MissingCertificate;
                };
                if (transport.events.packet) |callback| callback(transport.events.context, self.deviceId(), frame, &peer);
            },
            else => return error.UnexpectedPacket,
        }
    }
};

pub const Transport = struct {
    allocator: std.mem.Allocator = allocator,
    refs: usize = 1,
    arena: std.heap.ArenaAllocator,
    events: Events,
    device_id: []const u8,
    device_name: []const u8,
    device_type: protocol.DeviceType,
    incoming_caps: []const []const u8,
    outgoing_caps: []const []const u8,
    ports: link.Ports,
    custom_addresses: []const []const u8,
    handshake_timeout_ms: u32 = @intCast(link.max_handshake_ms),
    tls_certificate: ?*gio.TlsCertificate = null,
    listener: ?*gio.SocketListener = null,
    listener_closed: bool = false,
    listener_cancel: ?*gio.Cancellable = null,
    udp_sockets: [4]?*gio.Socket = @splat(null),
    udp_sources: [4]?*glib.Source = @splat(null),
    udp_count: usize = 0,
    socket_client: ?*gio.SocketClient = null,
    conns: [max_connections]?*Conn = @splat(null),
    peers: [max_discovered_peers]Peer = @splat(.{}),
    peer_count: usize = 0,
    discovery_limiter: link.RateLimiter = .{},
    device_limiter: link.RateLimiter = .{},
    unpaired: link.UnpairedBudget = .{},
    timer_id: c_uint = 0,
    timer_ticks: u64 = 0,
    last_broadcast_ms: i64 = 0,
    conflict_mask: u32 = 0,
    watchers: [link.conflict_bus_names.len]c_uint = @splat(0),
    network_monitor: ?*gio.NetworkMonitor = null,
    network_signal: c_ulong = 0,
    stopped: bool = false,

    fn ref(self: *Transport) void {
        self.refs += 1;
    }

    fn unref(self: *Transport) void {
        self.refs -= 1;
        if (self.refs == 0) self.finalize();
    }

    fn finalize(self: *Transport) void {
        unregisterTransport(self);
        if (self.timer_id != 0) {
            _ = glib.Source.remove(self.timer_id);
            self.timer_id = 0;
        }
        for (&self.udp_sources) |*source| if (source.*) |value| {
            glib.Source.destroy(value);
            glib.Source.unref(value);
            source.* = null;
        };
        for (&self.udp_sockets) |*socket| if (socket.*) |value| {
            _ = gio.Socket.close(value, null);
            gio.Socket.unref(value);
            socket.* = null;
        };
        if (self.listener) |listener| {
            if (!self.listener_closed) gio.SocketListener.close(listener);
            gio.SocketListener.unref(listener);
            self.listener = null;
        }
        if (self.listener_cancel) |cancel| {
            cancel.unref();
            self.listener_cancel = null;
        }
        if (self.socket_client) |client| {
            gio.SocketClient.unref(client);
            self.socket_client = null;
        }
        if (self.tls_certificate) |value| {
            gio.TlsCertificate.unref(value);
            self.tls_certificate = null;
        }
        for (self.watchers) |watcher| if (watcher != 0) gio.busUnwatchName(watcher);
        self.watchers = @splat(0);
        self.unwatchNetwork();
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn removeConn(self: *Transport, conn: *Conn) void {
        for (&self.conns) |*slot| {
            if (slot.* == conn) {
                slot.* = null;
                return;
            }
        }
    }

    fn connectionPreferred(self: *Transport, conn: *const Conn, peer_id: []const u8) bool {
        const initiator = switch (conn.role) {
            .control_connector => self.device_id,
            .control_acceptor => peer_id,
            else => self.device_id,
        };
        const acceptor = if (conn.role == .control_connector) peer_id else self.device_id;
        return std.mem.order(u8, initiator, acceptor) == .lt;
    }

    fn findReady(self: *Transport, id: []const u8) ?*Conn {
        for (self.conns) |slot| if (slot) |conn| {
            if (!conn.closed and conn.ready and std.mem.eql(u8, conn.deviceId(), id)) return conn;
        };
        return null;
    }

    fn hasAnyConnection(self: *Transport, id: []const u8) bool {
        for (self.conns) |slot| if (slot) |conn| {
            if (!conn.closed and std.mem.eql(u8, conn.deviceId(), id)) return true;
        };
        return false;
    }

    fn hasReadyConnection(self: *Transport) bool {
        for (self.conns) |slot| if (slot) |conn| {
            if (!conn.closed and conn.ready) return true;
        };
        return false;
    }

    fn allocationSlot(self: *Transport) ?usize {
        for (&self.conns, 0..) |slot, index| if (slot == null) return index;
        return null;
    }

    fn makeConn(self: *Transport, role: link.Role, expected_id: ?[]const u8) !*Conn {
        const slot_index = self.allocationSlot() orelse return error.TooManyConnections;
        const framer = try protocol.Framer.init(allocator, protocol.max_packet_bytes);
        const conn = try allocator.create(Conn);
        errdefer allocator.destroy(conn);
        const cancel = gio.Cancellable.new();
        conn.* = .{
            .transport = self,
            .role = role,
            .cancellable = cancel,
            .framer = framer,
        };
        if (role == .control_acceptor) conn.framer.limit = protocol.identity_line_bytes;
        if (expected_id) |id| {
            conn.setDeviceId(id);
            conn.setExpectedId(id);
        }
        self.conns[slot_index] = conn;
        self.ref();
        return conn;
    }

    fn upsertPeer(self: *Transport, identity: *const protocol.Identity, address: []const u8) ?*Peer {
        for (self.peers[0..self.peer_count]) |*peer| {
            if (peer.used and std.mem.eql(u8, peer.id(), identity.device_id)) {
                if (address.len > 0 and address.len <= peer.address.len) {
                    @memcpy(peer.address[0..address.len], address);
                    peer.address_len = address.len;
                }
                if (identity.tcp_port) |port| peer.tcp_port = port;
                return peer;
            }
        }
        if (self.peer_count >= self.peers.len) return null;
        const peer = &self.peers[self.peer_count];
        peer.* = .{};
        @memcpy(peer.device_id[0..identity.device_id.len], identity.device_id);
        peer.id_len = identity.device_id.len;
        if (address.len > 0 and address.len <= peer.address.len) {
            @memcpy(peer.address[0..address.len], address);
            peer.address_len = address.len;
        }
        peer.tcp_port = identity.tcp_port orelse 0;
        peer.used = true;
        self.peer_count += 1;
        return peer;
    }

    fn findPeer(self: *Transport, device_id: []const u8) ?*Peer {
        for (self.peers[0..self.peer_count]) |*peer| {
            if (peer.used and std.mem.eql(u8, peer.id(), device_id)) return peer;
        }
        return null;
    }

    fn noteConnectFailure(self: *Transport, device_id: []const u8) void {
        if (self.findPeer(device_id)) |peer| peer.backoff.failed(nowMs());
    }

    fn noteReady(self: *Transport, device_id: []const u8) void {
        if (self.findPeer(device_id)) |peer| peer.backoff.succeeded();
    }

    fn launchConnect(self: *Transport, peer: *Peer) !void {
        if (peer.tcp_port == 0 or peer.address_len == 0) return error.NotDiscovered;
        try connectToTransport(self, peer.id(), peer.addressSlice(), peer.tcp_port);
    }

    fn connectDiscovered(self: *Transport) void {
        if (self.stopped) return;
        const now = nowMs();
        for (self.peers[0..self.peer_count]) |*peer| {
            if (!peer.used) continue;
            if (!peer.backoff.canAttempt(now)) continue;
            if (self.hasAnyConnection(peer.id())) continue;
            if (self.launchConnect(peer)) |_| {} else |_| {
                peer.backoff.failed(now);
            }
        }
    }

    fn handleDiscoveryDatagram(self: *Transport, datagram: []const u8, source: ?*gio.SocketAddress) !void {
        if (self.stopped) return;
        var identity = try protocol.parseIdentity(allocator, datagram, .discovery);
        defer identity.deinit();
        if (std.mem.eql(u8, identity.device_id, self.device_id)) return;
        if (isLoopback(source) and !self.ports.test_loopback) return;
        var ip_buffer: [64]u8 = undefined;
        const ip = addressText(source, &ip_buffer) orelse return;
        const now = nowMs();
        if (!self.discovery_limiter.allow(ip, now)) return;
        if (!self.device_limiter.allow(identity.device_id, now)) return;
        const peer = self.upsertPeer(&identity, ip);
        if (self.events.discovery) |callback| callback(self.events.context, identity.device_id, &identity, ip);
        if (peer) |value| {
            // A fresh discovery proves the peer is alive now; clear any stale
            // connect backoff so manual/periodic refresh can reconnect promptly.
            value.backoff.succeeded();
            if (!self.hasAnyConnection(identity.device_id)) {
                self.launchConnect(value) catch value.backoff.failed(now);
            }
        }
    }

    fn broadcastDiscovery(self: *Transport) void {
        if (self.stopped) return;
        self.last_broadcast_ms = nowMs();
        const view: LocalView = .{
            .device_id = self.device_id,
            .device_name = self.device_name,
            .device_type = self.device_type,
            .protocol_version = protocol.protocol_version,
            .tcp_port = self.ports.control,
            .target_device_id = null,
            .target_protocol_version = null,
            .incoming_capabilities = self.incoming_caps,
            .outgoing_capabilities = self.outgoing_caps,
        };
        const encoded = protocol.encodeIdentity(allocator, .discovery, nowEpochMs(), view) catch return;
        defer allocator.free(encoded);
        for (self.udp_sockets[0..self.udp_count]) |maybe_socket| {
            const socket = maybe_socket orelse continue;
            if (gio.Socket.getFamily(socket) == .ipv4) {
                if (self.ports.broadcast and !self.ports.test_loopback) {
                    sendText(socket, "255.255.255.255", self.ports.discovery, encoded);
                    sendDirectedBroadcasts(socket, self.ports.discovery, encoded);
                }
                if (self.ports.test_loopback) sendText(socket, "127.0.0.1", self.ports.discovery, encoded);
            }
            for (self.custom_addresses) |custom| self.sendCustom(socket, custom, encoded);
        }
    }

    fn sendCustom(self: *Transport, socket: *gio.Socket, custom: []const u8, encoded: []const u8) void {
        const trimmed = std.mem.trim(u8, custom, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > 256) return;
        var host = trimmed;
        var port = self.ports.discovery;
        if (trimmed[0] == '[') {
            const close = std.mem.indexOfScalar(u8, trimmed, ']') orelse return;
            host = trimmed[1..close];
            if (close + 1 < trimmed.len) {
                if (trimmed[close + 1] != ':') return;
                port = std.fmt.parseInt(u16, trimmed[close + 2 ..], 10) catch return;
            }
        } else {
            const first_colon = std.mem.indexOfScalar(u8, trimmed, ':');
            if (first_colon) |index| {
                if (std.mem.lastIndexOfScalar(u8, trimmed, ':') == index) {
                    host = trimmed[0..index];
                    port = std.fmt.parseInt(u16, trimmed[index + 1 ..], 10) catch return;
                }
            }
        }
        if (host.len == 0) return;
        const host_z = allocator.dupeSentinel(u8, host, 0) catch return;
        defer allocator.free(host_z);
        const inet = gio.InetAddress.newFromString(host_z.ptr) orelse return;
        defer gobject.ext.as(gobject.Object, inet).unref();
        if (gio.InetAddress.getFamily(inet) != gio.Socket.getFamily(socket)) return;
        const socket_address = gio.InetSocketAddress.new(inet, port);
        defer gobject.ext.as(gobject.Object, socket_address).unref();
        sendAddress(socket, gobject.ext.as(gio.SocketAddress, socket_address), encoded);
    }

    fn acceptConnection(self: *Transport, base: *gio.SocketConnection) void {
        if (!self.unpaired.acquire()) {
            gio.SocketConnection.unref(base);
            return;
        }
        const conn = self.makeConn(.control_acceptor, null) catch {
            self.unpaired.release();
            gio.SocketConnection.unref(base);
            return;
        };
        conn.base = base;
        conn.unpaired_slot = true;
        conn.state = .pre_identity_read;
        conn.framer.limit = protocol.identity_line_bytes;
        conn.startTimeout();
        conn.startRead();
    }

    fn startAccept(self: *Transport) void {
        const listener = self.listener orelse return;
        const cancel = self.listener_cancel orelse return;
        self.ref();
        gio.SocketListener.acceptAsync(listener, cancel, acceptCallback, self);
    }

    fn startTimer(self: *Transport) void {
        self.timer_id = glib.timeoutAddSeconds(1, timerCallback, self);
    }

    fn watchNetwork(self: *Transport) void {
        const monitor = gio.NetworkMonitor.getDefault();
        _ = gobject.ext.as(gobject.Object, monitor).ref();
        self.network_monitor = monitor;
        self.network_signal = gio.NetworkMonitor.signals.network_changed.connect(monitor, *Transport, networkChanged, self, .{});
    }

    fn unwatchNetwork(self: *Transport) void {
        if (self.network_monitor) |monitor| {
            if (self.network_signal != 0) {
                gobject.signalHandlerDisconnect(gobject.ext.as(gobject.Object, monitor), self.network_signal);
                self.network_signal = 0;
            }
            gobject.ext.as(gobject.Object, monitor).unref();
            self.network_monitor = null;
        }
    }

    fn watchConflictNames(self: *Transport) !void {
        for (link.conflict_bus_names, 0..) |name, index| {
            self.watchers[index] = gio.busWatchName(.session, name.ptr, .flags_none, busAppeared, busVanished, self, null);
        }
    }

    fn setConflictName(self: *Transport, name: [*:0]const u8, present: bool) void {
        const text = std.mem.span(name);
        var index: ?usize = null;
        for (link.conflict_bus_names, 0..) |candidate, i| {
            if (std.mem.eql(u8, text, candidate)) {
                index = i;
                break;
            }
        }
        const bit = @as(u32, 1) << @intCast(index orelse return);
        const before = self.conflict_mask;
        if (present) self.conflict_mask |= bit else self.conflict_mask &= ~bit;
        if (self.conflict_mask != 0 and before == 0 and !self.stopped) {
            if (self.events.conflict) |callback| callback(self.events.context, "bus_name_occupied");
        }
    }

    pub fn stop(self: *Transport) void {
        if (self.stopped) return;
        self.stopped = true;
        if (self.timer_id != 0) {
            _ = glib.Source.remove(self.timer_id);
            self.timer_id = 0;
        }
        if (self.listener_cancel) |cancel| gio.Cancellable.cancel(cancel);
        for (self.conns) |slot| if (slot) |conn| conn.close();
        self.conns = @splat(null);
        for (&self.watchers) |*watcher| {
            if (watcher.* != 0) {
                gio.busUnwatchName(watcher.*);
                watcher.* = 0;
            }
        }
        self.unwatchNetwork();
        for (&self.udp_sources) |*source| if (source.*) |value| {
            glib.Source.destroy(value);
            glib.Source.unref(value);
            source.* = null;
        };
        for (&self.udp_sockets) |*socket| if (socket.*) |value| {
            _ = gio.Socket.close(value, null);
            gio.Socket.unref(value);
            socket.* = null;
        };
        if (self.listener) |listener| {
            if (!self.listener_closed) {
                gio.SocketListener.close(listener);
                self.listener_closed = true;
            }
        }
        self.unref();
    }

    pub fn markTrusted(self: *Transport, device_id: []const u8) void {
        const conn = self.findReady(device_id) orelse return;
        conn.trusted = true;
        if (conn.unpaired_slot) {
            self.unpaired.release();
            conn.unpaired_slot = false;
        }
    }

    pub fn dropDevice(self: *Transport, device_id: []const u8) void {
        for (self.conns) |slot| if (slot) |conn| {
            if (!conn.closed and std.mem.eql(u8, conn.deviceId(), device_id)) conn.close();
        };
    }

    pub fn sendPacket(self: *Transport, device_id: []const u8, bytes: []const u8) !void {
        if (self.stopped) return error.Unavailable;
        const conn = self.findReady(device_id) orelse return error.NotConnected;
        return conn.send(bytes);
    }

    pub fn refresh(self: *Transport) void {
        if (self.stopped) return;
        for (self.peers[0..self.peer_count]) |*peer| if (peer.used) peer.backoff.succeeded();
        self.broadcastDiscovery();
        self.connectDiscovered();
    }

    /// Return the last octet address of the ready control link for a device.
    /// The buffer is owned by the caller; the returned slice is only valid
    /// until the next call with the same buffer.
    pub fn peerAddress(self: *Transport, device_id: []const u8, buffer: *[64]u8) ?[]const u8 {
        const conn = self.findReady(device_id) orelse return null;
        const base = conn.base orelse return null;
        const address = gio.SocketConnection.getRemoteAddress(base, null) orelse return null;
        defer gobject.ext.as(gobject.Object, address).unref();
        return addressText(address, buffer);
    }
};

fn nowMs() i64 {
    return @divTrunc(glib.getMonotonicTime(), 1000);
}

fn nowEpochMs() i64 {
    return @divTrunc(glib.getRealTime(), 1000);
}

fn networkChanged(_: *gio.NetworkMonitor, _: c_int, data: *Transport) callconv(.c) void {
    const transport: *Transport = data;
    transport.ref();
    defer transport.unref();
    if (transport.stopped) return;
    transport.refresh();
}

fn closeCallback(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    var err: ?*glib.Error = null;
    if (source) |obj| {
        if (gobject.ext.cast(gio.IOStream, obj)) |stream| {
            _ = gio.IOStream.closeFinish(stream, result, &err);
        }
    }
    if (err) |e| e.free();
}

fn connTimeout(data: ?*anyopaque) callconv(.c) c_int {
    const conn: *Conn = @ptrCast(@alignCast(data.?));
    defer conn.unref();
    conn.timeout_id = 0;
    conn.close();
    return 0;
}

fn writeCallback(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const conn: *Conn = @ptrCast(@alignCast(data.?));
    defer conn.unref();
    var err: ?*glib.Error = null;
    var written: usize = 0;
    const stream = if (source) |obj| gobject.ext.cast(gio.OutputStream, obj) else null;
    const ok = if (stream) |s| gio.OutputStream.writeAllFinish(s, result, &written, &err) else 0;
    if (err) |e| e.free();
    if (conn.closed or ok == 0) {
        conn.writing = false;
        conn.close();
        return;
    }
    if (conn.tx_head < conn.tx.items.len) {
        allocator.free(conn.tx.items[conn.tx_head]);
        conn.tx_head += 1;
    }
    if (conn.tx_head == conn.tx.items.len) {
        conn.tx.clearRetainingCapacity();
        conn.tx_head = 0;
        conn.writing = false;
        conn.afterWriteDrain();
    } else {
        conn.writing = false;
        conn.startWrite();
    }
}

fn readCallback(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const conn: *Conn = @ptrCast(@alignCast(data.?));
    defer conn.unref();
    conn.reading = false;
    if (conn.closed) return;
    var err: ?*glib.Error = null;
    const stream = if (source) |obj| gobject.ext.cast(gio.InputStream, obj) else null;
    const count = if (stream) |s| gio.InputStream.readFinish(s, result, &err) else -1;
    if (err) |e| e.free();
    if (conn.closed) return;
    if (count <= 0) {
        conn.close();
        return;
    }
    conn.consume(conn.read_buffer[0..@intCast(count)]) catch {
        conn.close();
        return;
    };
    if (!conn.closed and conn.canRead() and !conn.reading) conn.startRead();
}

fn acceptCertificate(_: *gio.TlsConnection, _: *gio.TlsCertificate, _: gio.TlsCertificateFlags, _: *Conn) callconv(.c) c_int {
    return 1;
}

fn handshakeCallback(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const conn: *Conn = @ptrCast(@alignCast(data.?));
    defer conn.unref();
    if (conn.closed) return;
    var err: ?*glib.Error = null;
    const tls = if (source) |obj| gobject.ext.cast(gio.TlsConnection, obj) else null;
    const ok = if (tls) |t| gio.TlsConnection.handshakeFinish(t, result, &err) else 0;
    if (err) |e| e.free();
    if (conn.closed or ok == 0 or tls == null) {
        conn.close();
        return;
    }
    conn.peer_certificate = peerCertificate(tls.?) catch {
        conn.close();
        return;
    };
    conn.state = .full_identity_write;
    conn.enqueueIdentity() catch {
        conn.close();
        return;
    };
}

pub fn peerCertificate(tls: *gio.TlsConnection) !cert.Certificate {
    const peer = gio.TlsConnection.getPeerCertificate(tls) orelse return error.NoPeerCertificate;
    var value = std.mem.zeroes(gobject.Value);
    _ = value.init(glib.ByteArray.getGObjectType());
    defer value.unset();
    peer.as(gobject.Object).getProperty("certificate", &value);
    const boxed = value.getBoxed() orelse return error.NoCertificateData;
    const bytes: *glib.ByteArray = @ptrCast(@alignCast(boxed));
    const size: usize = bytes.f_len;
    const data: [*]u8 = @ptrCast(bytes.f_data orelse return error.NoCertificateData);
    if (size == 0 or size > cert.max_certificate_der_len) return error.InvalidCertificate;
    return cert.parseDer(data[0..size]);
}

fn connectCallback(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const conn: *Conn = @ptrCast(@alignCast(data.?));
    defer conn.unref();
    if (conn.closed) return;
    const transport = conn.transport;
    var err: ?*glib.Error = null;
    const client = if (source) |obj| gobject.ext.cast(gio.SocketClient, obj) else null;
    const base = if (client) |c| gio.SocketClient.connectFinish(c, result, &err) else null;
    if (err) |e| e.free();
    if (base == null) {
        if (conn.deviceId().len != 0) transport.noteConnectFailure(conn.deviceId());
        conn.close();
        return;
    }
    conn.base = base;
    conn.state = .pre_identity_write;
    conn.startTimeout();
    conn.enqueueIdentity() catch {
        conn.close();
        return;
    };
}

fn acceptCallback(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const transport: *Transport = @ptrCast(@alignCast(data.?));
    defer transport.unref();
    var err: ?*glib.Error = null;
    const listener = if (source) |obj| gobject.ext.cast(gio.SocketListener, obj) else null;
    const base = if (listener) |l| gio.SocketListener.acceptFinish(l, result, null, &err) else null;
    if (err) |e| e.free();
    if (base) |socket_connection| {
        if (!transport.stopped) transport.acceptConnection(socket_connection) else gio.SocketConnection.unref(socket_connection);
    }
    if (!transport.stopped) transport.startAccept();
}

fn busAppeared(_: *gio.DBusConnection, name: [*:0]const u8, _: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
    const transport: *Transport = @ptrCast(@alignCast(data.?));
    transport.ref();
    defer transport.unref();
    transport.setConflictName(name, true);
}

fn busVanished(_: *gio.DBusConnection, name: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
    const transport: *Transport = @ptrCast(@alignCast(data.?));
    transport.ref();
    defer transport.unref();
    transport.setConflictName(name, false);
}

fn timerCallback(data: ?*anyopaque) callconv(.c) c_int {
    const transport: *Transport = @ptrCast(@alignCast(data.?));
    transport.ref();
    defer transport.unref();
    if (transport.stopped) return 0;
    transport.timer_ticks += 1;
    if (transport.events.tick) |callback| callback(transport.events.context);
    const now = nowMs();
    if (!transport.hasReadyConnection() and (transport.last_broadcast_ms == 0 or now - transport.last_broadcast_ms >= link.discovery_interval_ms)) transport.broadcastDiscovery();
    transport.connectDiscovered();
    return 1;
}

fn sendText(socket: *gio.Socket, host: []const u8, port: u16, bytes: []const u8) void {
    const host_z = allocator.dupeSentinel(u8, host, 0) catch return;
    defer allocator.free(host_z);
    const inet = gio.InetAddress.newFromString(host_z.ptr) orelse return;
    defer gobject.ext.as(gobject.Object, inet).unref();
    const address = gio.InetSocketAddress.new(inet, port);
    defer gobject.ext.as(gobject.Object, address).unref();
    sendAddress(socket, gobject.ext.as(gio.SocketAddress, address), bytes);
}

fn sendAddress(socket: *gio.Socket, address: *gio.SocketAddress, bytes: []const u8) void {
    var err: ?*glib.Error = null;
    _ = socket.sendTo(address, bytes.ptr, bytes.len, null, &err);
    if (err) |e| e.free();
}

fn sendOctets(socket: *gio.Socket, octets: [4]u8, port: u16, bytes: []const u8) void {
    const inet = gio.InetAddress.newFromBytes(&octets, .ipv4);
    defer gobject.ext.as(gobject.Object, inet).unref();
    const address = gio.InetSocketAddress.new(inet, port);
    defer gobject.ext.as(gobject.Object, address).unref();
    sendAddress(socket, gobject.ext.as(gio.SocketAddress, address), bytes);
}

const IfAddrs = extern struct {
    next: ?*IfAddrs,
    name: ?[*:0]u8,
    flags: c_uint,
    addr: ?*const SockAddr,
    netmask: ?*const SockAddr,
    ifu: extern union {
        broadaddr: ?*const SockAddr,
        dstaddr: ?*const SockAddr,
    },
    data: ?*anyopaque,
};

const SockAddr = extern struct {
    family: u16,
    data: [14]u8,
};

const SockAddrIn = extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8,
};

extern fn getifaddrs(ifap: *?*IfAddrs) c_int;
extern fn freeifaddrs(ifa: ?*IfAddrs) void;

const af_inet: u16 = 2;
const iff_up: c_uint = 0x1;
const iff_broadcast: c_uint = 0x2;

fn sendDirectedBroadcasts(socket: *gio.Socket, port: u16, bytes: []const u8) void {
    var list: ?*IfAddrs = null;
    if (getifaddrs(&list) != 0) return;
    defer freeifaddrs(list);
    var sent: [16][4]u8 = undefined;
    var sent_count: usize = 0;
    var current = list;
    while (current) |ifa| : (current = ifa.next) {
        if ((ifa.flags & iff_up) == 0 or (ifa.flags & iff_broadcast) == 0) continue;
        const address = ifa.addr orelse continue;
        const netmask = ifa.netmask orelse continue;
        if (address.family != af_inet or netmask.family != af_inet) continue;
        const in_address: *const SockAddrIn = @ptrCast(@alignCast(address));
        const in_mask: *const SockAddrIn = @ptrCast(@alignCast(netmask));
        const address_bytes: *const [4]u8 = @ptrCast(&in_address.addr);
        const mask_bytes: *const [4]u8 = @ptrCast(&in_mask.addr);
        const broadcast = link.ipv4DirectedBroadcast(address_bytes.*, mask_bytes.*) orelse continue;
        var duplicate = false;
        for (sent[0..sent_count]) |previous| {
            if (std.mem.eql(u8, &previous, &broadcast)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;
        if (sent_count < sent.len) {
            sent[sent_count] = broadcast;
            sent_count += 1;
        }
        sendOctets(socket, broadcast, port, bytes);
    }
}

fn addressText(address: ?*gio.SocketAddress, buffer: *[64]u8) ?[]const u8 {
    const socket_address = address orelse return null;
    const inet_socket = gobject.ext.cast(gio.InetSocketAddress, socket_address) orelse return null;
    const inet = gio.InetSocketAddress.getAddress(inet_socket);
    const raw = gio.InetAddress.toString(inet);
    defer glib.free(raw);
    const text = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
    if (text.len == 0 or text.len > buffer.len) return null;
    @memcpy(buffer[0..text.len], text);
    return buffer[0..text.len];
}

fn isLoopback(address: ?*gio.SocketAddress) bool {
    const socket_address = address orelse return false;
    const inet_socket = gobject.ext.cast(gio.InetSocketAddress, socket_address) orelse return false;
    return gio.InetAddress.getIsLoopback(gio.InetSocketAddress.getAddress(inet_socket)) != 0;
}

fn udpReadable(data: ?*anyopaque) callconv(.c) c_int {
    // GSocketSource passes the socket as the callback argument. Resolve the
    // owning transport through the small registry instead of relying on the
    // g_source_set_callback user data argument.
    const socket: *gio.Socket = @ptrCast(@alignCast(data.?));
    const transport = transportForSocket(socket) orelse return 0;
    transport.ref();
    defer transport.unref();
    if (transport.stopped) return 0;
    var buffer: [protocol.identity_line_bytes + 1]u8 = undefined;
    while (true) {
        var address: *gio.SocketAddress = undefined;
        var err: ?*glib.Error = null;
        const count = socket.receiveFrom(&address, &buffer, buffer.len, null, &err);
        if (err) |e| e.free();
        if (count <= 0) break;
        defer gobject.ext.as(gobject.Object, address).unref();
        const length: usize = @intCast(count);
        if (length >= buffer.len) continue;
        const datagram = std.mem.trim(u8, buffer[0..length], " \t\r\n");
        if (datagram.len == 0) continue;
        transport.handleDiscoveryDatagram(datagram, address) catch {};
    }
    return 1;
}

fn connectToTransport(transport: *Transport, device_id: []const u8, host: []const u8, port: u16) !void {
    if (transport.stopped) return error.Unavailable;
    if (!protocol.validTcpPort(port)) return error.InvalidPort;
    if (transport.hasAnyConnection(device_id)) return error.AlreadyConnected;
    const conn = try transport.makeConn(.control_connector, device_id);
    errdefer conn.close();
    const host_z = try allocator.dupeSentinel(u8, host, 0);
    defer allocator.free(host_z);
    const inet = gio.InetAddress.newFromString(host_z.ptr) orelse return error.InvalidAddress;
    defer gobject.ext.as(gobject.Object, inet).unref();
    const address = gio.InetSocketAddress.new(inet, port);
    defer gobject.ext.as(gobject.Object, address).unref();
    conn.expected_version = protocol.protocol_version;
    conn.startTimeout();
    conn.ref();
    gio.SocketClient.connectAsync(transport.socket_client.?, gobject.ext.as(gio.SocketConnectable, address), conn.cancellable, connectCallback, conn);
}

fn checkConflictBusNames() bool {
    var err: ?*glib.Error = null;
    const connection = gio.busGetSync(.session, null, &err) orelse {
        if (err) |e| e.free();
        return false;
    };
    defer gobject.ext.as(gobject.Object, connection).unref();
    const reply_type = glib.VariantType.new("(b)");
    defer reply_type.free();
    for (link.conflict_bus_names) |name| {
        const args = [_]*glib.Variant{glib.Variant.newString(name)};
        const params = glib.Variant.newTuple(&args, 1);
        _ = params.refSink();
        defer params.unref();
        var call_error: ?*glib.Error = null;
        const reply = gio.DBusConnection.callSync(connection, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner", params, reply_type, .{}, 500, null, &call_error) orelse {
            if (call_error) |e| e.free();
            continue;
        };
        defer reply.unref();
        const has_owner = reply.getChildValue(0).getBoolean() != 0;
        if (has_owner) return true;
    }
    return false;
}

fn bindUdp(transport: *Transport, family: gio.SocketFamily, address_text: []const u8) !void {
    if (transport.udp_count >= transport.udp_sockets.len) return error.TooManySockets;
    var err: ?*glib.Error = null;
    const socket = gio.Socket.new(family, .datagram, .udp, &err) orelse {
        if (err) |e| e.free();
        return error.SocketUnavailable;
    };
    errdefer gio.Socket.unref(socket);
    socket.setBlocking(0);
    socket.setBroadcast(1);
    if (family == .ipv6) _ = socket.setOption(41, 26, 1, &err);
    if (err) |e| {
        e.free();
        err = null;
    }
    const address_text_z = try allocator.dupeSentinel(u8, address_text, 0);
    defer allocator.free(address_text_z);
    const inet = gio.InetAddress.newFromString(address_text_z.ptr) orelse return error.InvalidAddress;
    defer gobject.ext.as(gobject.Object, inet).unref();
    const address = gio.InetSocketAddress.new(inet, transport.ports.discovery);
    defer gobject.ext.as(gobject.Object, address).unref();
    if (socket.bind(gobject.ext.as(gio.SocketAddress, address), 0, &err) == 0) {
        if (err) |e| e.free();
        return error.PortOccupied;
    }
    if (err) |e| e.free();
    const source = socket.createSource(.{ .in = true }, null);
    glib.Source.setCallback(source, udpReadable, transport, null);
    _ = glib.Source.attach(source, null);
    const slot = transport.udp_count;
    transport.udp_sockets[slot] = socket;
    transport.udp_sources[slot] = source;
    transport.udp_count += 1;
}

fn dupeCapabilities(a: std.mem.Allocator, values: []const []const u8) ![]const []const u8 {
    const result = try a.alloc([]const u8, values.len);
    for (values, 0..) |value, index| result[index] = try a.dupe(u8, value);
    return result;
}

pub fn createTlsCertificate(identity: *const cert.Identity) !*gio.TlsCertificate {
    const combined = try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ identity.certificatePem(), identity.privateKeyPem() }, 0);
    defer allocator.free(combined);
    var err: ?*glib.Error = null;
    const result = gio.TlsCertificate.newFromPem(combined.ptr, @intCast(combined.len), &err);
    if (err) |e| e.free();
    return result orelse error.CertificateRejected;
}

pub fn start(config: Config, identity: *const cert.Identity, events: Events) !StartResult {
    if (!protocol.validDeviceId(config.device_id)) return error.InvalidDeviceId;
    if (config.device_name.len == 0 or config.device_name.len > 256) return error.InvalidDeviceName;
    if (config.ports.control < protocol.min_tcp_port or config.ports.control > protocol.max_tcp_port) return error.InvalidPort;

    if (checkConflictBusNames()) return .{ .conflict = "bus_name_occupied" };

    var arena = std.heap.ArenaAllocator.init(allocator);
    var arena_owned = true;
    errdefer if (arena_owned) arena.deinit();
    const a = arena.allocator();

    const device_id = try a.dupe(u8, config.device_id);
    const device_name = try a.dupe(u8, config.device_name);
    const incoming = try dupeCapabilities(a, config.incoming_capabilities);
    const outgoing = try dupeCapabilities(a, config.outgoing_capabilities);
    const custom = try dupeCapabilities(a, config.custom_addresses);

    const transport = try allocator.create(Transport);
    transport.* = .{
        .arena = arena,
        .events = events,
        .device_id = device_id,
        .device_name = device_name,
        .device_type = config.device_type,
        .incoming_caps = incoming,
        .outgoing_caps = outgoing,
        .ports = config.ports,
        .custom_addresses = custom,
        .handshake_timeout_ms = config.handshake_timeout_ms,
    };
    arena_owned = false;
    errdefer transport.finalize();

    transport.tls_certificate = createTlsCertificate(identity) catch return error.CertificateRejected;
    transport.socket_client = gio.SocketClient.new();
    gio.SocketClient.setTimeout(transport.socket_client.?, 10);

    var bound_udp = false;
    if (bindUdp(transport, .ipv4, "0.0.0.0")) |_| {
        bound_udp = true;
    } else |err| {
        if (err == error.PortOccupied) {
            transport.finalize();
            return .{ .conflict = "udp_port_occupied" };
        }
    }
    _ = bindUdp(transport, .ipv6, "::") catch {};
    if (!bound_udp and transport.udp_count == 0) {
        transport.finalize();
        return .{ .conflict = "udp_port_occupied" };
    }

    const listener = gio.SocketListener.new();
    var glib_error: ?*glib.Error = null;
    const added = gio.SocketListener.addInetPort(listener, config.ports.control, null, &glib_error);
    if (glib_error) |e| e.free();
    if (added == 0) {
        gio.SocketListener.unref(listener);
        transport.finalize();
        return .{ .conflict = "tcp_port_occupied" };
    }
    transport.listener = listener;
    transport.listener_cancel = gio.Cancellable.new();

    registerTransport(transport);
    transport.watchNetwork();
    transport.watchConflictNames() catch {};
    transport.startAccept();
    transport.startTimer();
    transport.broadcastDiscovery();
    return .{ .running = transport };
}
