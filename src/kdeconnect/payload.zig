//! Streaming KDE Connect payload receiver over the reverse-role TLS link.
//!
//! The sender listens as TLS server and the receiver connects as TLS client.
//! Received bytes are bounded by the announced size and an explicit cap, never
//! buffered beyond memory targets or written outside the download directory.
const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const cert = @import("cert.zig");
const protocol = @import("protocol.zig");
const policy = @import("policy.zig");
const transfer = @import("transfer.zig");
const transport_mod = @import("transport.zig");

const allocator = std.heap.c_allocator;

pub const max_file_bytes: u64 = 64 * 1024 * 1024;
pub const max_memory_bytes: u64 = 128 * 1024;
const inactivity_timeout_ms: c_uint = 30_000;

pub const Outcome = union(enum) {
    file: struct { path: []const u8, size: u64 },
    memory: struct { bytes: []const u8 },
    failed: []const u8,
};

pub const Completion = struct {
    context: ?*anyopaque = null,
    callback: *const fn (?*anyopaque, Outcome) void,
};

pub const FileTarget = struct {
    directory: []const u8,
    filename: []const u8,
};

pub const Target = union(enum) {
    file: FileTarget,
    memory: struct { limit: usize },
};

pub const Request = struct {
    host: []const u8,
    port: u16,
    device_id: []const u8,
    expected_certificate: cert.Certificate,
    identity: *const cert.Identity,
    payload_size: i64,
    max_bytes: u64 = max_file_bytes,
    target: Target,
    completion: Completion,
};

pub const Receive = struct {
    refs: usize = 1,
    done: bool = false,
    cleaned: bool = false,
    cancellable: *gio.Cancellable,
    socket_client: *gio.SocketClient,
    local_cert: *gio.TlsCertificate,
    base: ?*gio.SocketConnection = null,
    tls: ?*gio.TlsConnection = null,
    accept_signal: c_ulong = 0,
    timeout_id: c_uint = 0,
    host: [64]u8 = @splat(0),
    host_len: usize = 0,
    port: u16,
    expected_id: [38]u8 = @splat(0),
    expected_id_len: usize = 0,
    expected_certificate: cert.Certificate,
    target: Target,
    directory: ?[:0]u8 = null,
    filename: []u8 = &.{},
    temp_path: ?[:0]u8 = null,
    temp_exists: bool = false,
    final_path: ?[:0]u8 = null,
    fd: c_int = -1,
    memory: std.ArrayList(u8) = .empty,
    account: transfer.Account,
    buffer: [64 * 1024]u8 = undefined,
    completion: Completion,

    fn ref(self: *Receive) void {
        self.refs += 1;
    }

    fn unref(self: *Receive) void {
        self.refs -= 1;
        if (self.refs == 0) self.finalize();
    }

    fn finalize(self: *Receive) void {
        self.cleanup();
        if (self.directory) |directory| allocator.free(directory);
        if (self.filename.len != 0) allocator.free(self.filename);
        if (self.temp_path) |path| allocator.free(path);
        if (self.final_path) |path| allocator.free(path);
        self.memory.deinit(allocator);
        if (self.tls) |tls| {
            if (self.accept_signal != 0) _ = gobject.signalHandlerDisconnect(gobject.ext.as(gobject.Object, tls), self.accept_signal);
            gio.TlsConnection.unref(tls);
            self.tls = null;
        }
        if (self.base) |base| {
            gio.SocketConnection.unref(base);
            self.base = null;
        }
        gio.SocketClient.unref(self.socket_client);
        gio.TlsCertificate.unref(self.local_cert);
        self.cancellable.unref();
        allocator.destroy(self);
    }

    fn cleanup(self: *Receive) void {
        if (self.cleaned) return;
        self.cleaned = true;
        if (self.timeout_id != 0) {
            _ = glib.Source.remove(self.timeout_id);
            self.timeout_id = 0;
        }
        gio.Cancellable.cancel(self.cancellable);
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        if (self.temp_exists) {
            if (self.temp_path) |path| _ = std.c.unlink(path);
            self.temp_exists = false;
        }
        if (self.tls) |tls| {
            _ = gio.IOStream.closeAsync(gobject.ext.as(gio.IOStream, tls), 0, null, closeDone, null);
        } else if (self.base) |base| {
            _ = gio.IOStream.closeAsync(gobject.ext.as(gio.IOStream, base), 0, null, closeDone, null);
        }
    }

    fn armTimeout(self: *Receive) void {
        if (self.timeout_id != 0) {
            _ = glib.Source.remove(self.timeout_id);
            self.timeout_id = 0;
        }
        self.ref();
        self.timeout_id = glib.timeoutAdd(inactivity_timeout_ms, timeoutCallback, self);
    }

    fn fail(self: *Receive, reason: []const u8) void {
        if (self.done) return;
        self.done = true;
        self.cleanup();
        const completion = self.completion;
        completion.callback(completion.context, .{ .failed = reason });
        self.unref();
    }

    fn inputStream(self: *Receive) ?*gio.InputStream {
        const tls = self.tls orelse return null;
        return gio.IOStream.getInputStream(gobject.ext.as(gio.IOStream, tls));
    }

    fn startRead(self: *Receive) void {
        if (self.done) return;
        const stream = self.inputStream() orelse {
            self.fail("not_connected");
            return;
        };
        self.armTimeout();
        self.ref();
        gio.InputStream.readAsync(stream, &self.buffer, self.buffer.len, 0, self.cancellable, readCallback, self);
    }

    fn resolveFinalPath(self: *Receive) ![:0]u8 {
        const directory = self.directory orelse return error.InvalidDownloadDirectory;
        const temp = self.temp_path orelse return error.MissingTemporaryFile;
        var serial: u32 = 0;
        while (serial < 10000) : (serial += 1) {
            const candidate_name = try policy.collisionFilename(allocator, self.filename, serial);
            defer allocator.free(candidate_name);
            const candidate = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ directory, candidate_name }, 0);
            if (std.c.link(temp, candidate) == 0) {
                _ = std.c.unlink(temp);
                self.temp_exists = false;
                return candidate;
            }
            const errno = std.c._errno().*;
            allocator.free(candidate);
            if (errno != @backingInt(std.posix.E.EXIST)) return error.LinkFailed;
        }
        return error.FilenameExhausted;
    }

    fn succeed(self: *Receive) void {
        if (self.done) return;
        self.done = true;
        if (self.fd >= 0) {
            if (std.c.fsync(self.fd) != 0) {
                self.failAfterCleanup("write_failed");
                return;
            }
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        const completion = self.completion;
        switch (self.target) {
            .memory => {
                self.cleanup();
                completion.callback(completion.context, .{ .memory = .{ .bytes = self.memory.items } });
            },
            .file => {
                const path = self.resolveFinalPath() catch {
                    self.cleanup();
                    completion.callback(completion.context, .{ .failed = "commit_failed" });
                    self.unref();
                    return;
                };
                self.final_path = path;
                self.cleanup();
                completion.callback(completion.context, .{ .file = .{ .path = path, .size = self.account.total } });
            },
        }
        self.unref();
    }

    fn failAfterCleanup(self: *Receive, reason: []const u8) void {
        self.done = true;
        self.cleanup();
        const completion = self.completion;
        completion.callback(completion.context, .{ .failed = reason });
        self.unref();
    }
};

fn closeDone(_: ?*gobject.Object, _: *gio.AsyncResult, _: ?*anyopaque) callconv(.c) void {}

fn timeoutCallback(data: ?*anyopaque) callconv(.c) c_int {
    const self: *Receive = @ptrCast(@alignCast(data.?));
    defer self.unref();
    self.timeout_id = 0;
    self.fail("timeout");
    return 0;
}

fn acceptCertificate(_: *gio.TlsConnection, _: *gio.TlsCertificate, _: gio.TlsCertificateFlags, _: *Receive) callconv(.c) c_int {
    return 1;
}

fn connectCallback(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const self: *Receive = @ptrCast(@alignCast(data.?));
    defer self.unref();
    if (self.done) return;
    var err: ?*glib.Error = null;
    const client = if (source) |obj| gobject.ext.cast(gio.SocketClient, obj) else null;
    const base = if (client) |value| gio.SocketClient.connectFinish(value, result, &err) else null;
    if (err) |e| e.free();
    if (base == null) {
        self.fail("connect_failed");
        return;
    }
    self.base = base;
    var glib_error: ?*glib.Error = null;
    const client_conn = gio.TlsClientConnection.new(gobject.ext.as(gio.IOStream, base.?), null, &glib_error) orelse {
        if (glib_error) |e| e.free();
        self.fail("tls_unavailable");
        return;
    };
    const tls = gobject.ext.as(gio.TlsConnection, client_conn);
    gio.TlsConnection.setCertificate(tls, self.local_cert);
    self.accept_signal = gio.TlsConnection.signals.accept_certificate.connect(tls, *Receive, acceptCertificate, self, .{});
    self.tls = tls;
    self.armTimeout();
    self.ref();
    gio.TlsConnection.handshakeAsync(tls, 0, self.cancellable, handshakeCallback, self);
}

fn handshakeCallback(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const self: *Receive = @ptrCast(@alignCast(data.?));
    defer self.unref();
    if (self.done) return;
    var err: ?*glib.Error = null;
    const tls = if (source) |obj| gobject.ext.cast(gio.TlsConnection, obj) else null;
    const ok = if (tls) |value| gio.TlsConnection.handshakeFinish(value, result, &err) else 0;
    if (err) |e| e.free();
    if (ok == 0 or tls == null) {
        self.fail("tls_failed");
        return;
    }
    const peer = transport_mod.peerCertificate(tls.?) catch {
        self.fail("certificate_invalid");
        return;
    };
    if (!std.mem.eql(u8, peer.commonName(), self.expected_id[0..self.expected_id_len])) {
        self.fail("certificate_identity_mismatch");
        return;
    }
    if (!self.expected_certificate.eql(&peer)) {
        self.fail("certificate_mismatch");
        return;
    }
    self.startRead();
}

fn readCallback(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const self: *Receive = @ptrCast(@alignCast(data.?));
    defer self.unref();
    if (self.done) return;
    var err: ?*glib.Error = null;
    const stream = if (source) |obj| gobject.ext.cast(gio.InputStream, obj) else null;
    const count = if (stream) |value| gio.InputStream.readFinish(value, result, &err) else -1;
    if (err) |e| e.free();
    if (self.done) return;
    if (count < 0) {
        self.fail("read_failed");
        return;
    }
    if (count == 0) {
        self.account.finish() catch |failure| {
            self.fail(@errorName(failure));
            return;
        };
        self.succeed();
        return;
    }
    const bytes = self.buffer[0..@intCast(count)];
    self.account.update(bytes) catch |failure| {
        self.fail(@errorName(failure));
        return;
    };
    switch (self.target) {
        .file => {
            if (self.fd < 0) {
                self.fail("missing_file");
                return;
            }
            writeAll(self.fd, bytes) catch {
                self.fail("write_failed");
                return;
            };
        },
        .memory => self.memory.appendSlice(allocator, bytes) catch {
            self.fail("memory_limit");
            return;
        },
    }
    self.startRead();
}

fn writeAll(fd: c_int, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
        if (count <= 0) return error.WriteFailed;
        offset += @intCast(count);
    }
}

fn ensureDirectory(path: []const u8) !void {
    if (!policy.validDownloadDirectory(path)) return error.InvalidDownloadDirectory;
    const mutable = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(mutable);
    var index: usize = 1;
    while (index <= mutable.len) : (index += 1) {
        if (index != mutable.len and mutable[index] != '/') continue;
        const saved = mutable[index];
        mutable[index] = 0;
        const result = std.c.mkdir(mutable.ptr, 0o700);
        const errno = std.c._errno().*;
        mutable[index] = saved;
        if (result != 0 and errno != @backingInt(std.posix.E.EXIST)) return error.DirectoryUnavailable;
    }
}

fn randomTempPath(directory: [:0]const u8) ![:0]u8 {
    var random: [8]u8 = undefined;
    if (std.os.linux.errno(std.os.linux.getrandom(&random, random.len, 0)) != .SUCCESS) return error.RandomUnavailable;
    const suffix = std.fmt.bytesToHex(random, .lower);
    return std.fmt.allocPrintSentinel(allocator, "{s}/.pearl-kdeconnect-{s}.part", .{ directory, suffix }, 0);
}

pub fn receive(request: Request) !*Receive {
    if (request.host.len == 0 or request.host.len > 64) return error.InvalidAddress;
    if (!protocol.validPayloadPort(request.port)) return error.InvalidPort;
    if (!protocol.validDeviceId(request.device_id)) return error.InvalidDeviceId;
    if (!std.mem.eql(u8, request.expected_certificate.commonName(), request.device_id)) return error.CertificateIdentityMismatch;
    if (request.max_bytes == 0) return error.InvalidLimit;
    const max_bytes = switch (request.target) {
        .memory => |memory| @min(request.max_bytes, @min(memory.limit, max_memory_bytes)),
        .file => @min(request.max_bytes, max_file_bytes),
    };
    const account = try transfer.Account.init(request.payload_size, max_bytes, .none);
    const local_cert = try transport_mod.createTlsCertificate(request.identity);
    errdefer gio.TlsCertificate.unref(local_cert);
    const client = gio.SocketClient.new();
    gio.SocketClient.setTimeout(client, 10);
    var directory: ?[:0]u8 = null;
    var filename: []u8 = &.{};
    var temp_path: ?[:0]u8 = null;
    var fd: c_int = -1;
    var temp_exists = false;
    var took_ownership = false;
    errdefer if (!took_ownership) {
        if (fd >= 0) _ = std.c.close(fd);
        if (temp_exists) {
            if (temp_path) |value| _ = std.c.unlink(value);
        }
        if (temp_path) |value| allocator.free(value);
        if (filename.len != 0) allocator.free(filename);
        if (directory) |value| allocator.free(value);
    };
    switch (request.target) {
        .file => |file| {
            filename = try policy.sanitizeFilename(allocator, file.filename);
            try ensureDirectory(file.directory);
            directory = try allocator.dupeSentinel(u8, file.directory, 0);
            temp_path = try randomTempPath(directory.?);
            fd = std.c.open(temp_path.?, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0o600));
            if (fd < 0) return error.TemporaryFileFailed;
            temp_exists = true;
        },
        .memory => |memory| {
            if (memory.limit == 0) return error.InvalidLimit;
        },
    }
    const self = try allocator.create(Receive);
    const cancellable = gio.Cancellable.new();
    self.* = .{
        .cancellable = cancellable,
        .socket_client = client,
        .local_cert = local_cert,
        .port = request.port,
        .expected_certificate = request.expected_certificate,
        .target = request.target,
        .directory = directory,
        .filename = filename,
        .temp_path = temp_path,
        .temp_exists = temp_exists,
        .fd = fd,
        .account = account,
        .completion = request.completion,
    };
    took_ownership = true;
    @memcpy(self.host[0..request.host.len], request.host);
    self.host_len = request.host.len;
    @memcpy(self.expected_id[0..request.device_id.len], request.device_id);
    self.expected_id_len = request.device_id.len;
    switch (self.target) {
        .memory => self.memory.ensureTotalCapacity(allocator, @intCast(max_bytes)) catch {},
        .file => {},
    }
    const host_z = allocator.dupeSentinel(u8, self.host[0..self.host_len], 0) catch {
        self.refs = 0;
        self.finalize();
        return error.OutOfMemory;
    };
    defer allocator.free(host_z);
    const inet = gio.InetAddress.newFromString(host_z.ptr) orelse {
        self.refs = 0;
        self.finalize();
        return error.InvalidAddress;
    };
    defer gobject.ext.as(gobject.Object, inet).unref();
    const address = gio.InetSocketAddress.new(inet, self.port);
    defer gobject.ext.as(gobject.Object, address).unref();
    self.armTimeout();
    self.ref();
    gio.SocketClient.connectAsync(self.socket_client, gobject.ext.as(gio.SocketConnectable, address), self.cancellable, connectCallback, self);
    return self;
}

pub fn cancel(receiver: *Receive) void {
    receiver.fail("cancelled");
}

pub const SenderOutcome = union(enum) {
    completed: u64,
    failed: []const u8,
};

pub const SenderCompletion = struct {
    context: ?*anyopaque = null,
    callback: *const fn (?*anyopaque, SenderOutcome) void,
};

pub const SenderSource = union(enum) {
    file: []const u8,
    memory: []const u8,
};

pub const SenderRequest = struct {
    identity: *const cert.Identity,
    expected_certificate: cert.Certificate,
    device_id: []const u8,
    source: SenderSource,
    max_bytes: u64 = max_file_bytes,
    port_first: u16 = protocol.min_payload_port,
    port_last: u16 = protocol.max_payload_port,
    completion: SenderCompletion,
};

const SenderSourceOwned = union(enum) {
    file: struct { fd: c_int, size: u64 },
    memory: struct { bytes: []u8, size: u64 },
};

pub const Sender = struct {
    refs: usize = 1,
    done: bool = false,
    cleaned: bool = false,
    listener: *gio.SocketListener,
    listener_cancel: *gio.Cancellable,
    listener_closed: bool = false,
    local_cert: *gio.TlsCertificate,
    cancellable: *gio.Cancellable,
    base: ?*gio.SocketConnection = null,
    tls: ?*gio.TlsConnection = null,
    accept_signal: c_ulong = 0,
    timeout_id: c_uint = 0,
    port: u16,
    expected_id: [38]u8 = @splat(0),
    expected_id_len: usize = 0,
    expected_certificate: cert.Certificate,
    source: SenderSourceOwned,
    size: u64,
    sent: u64 = 0,
    chunk_len: usize = 0,
    buffer: [64 * 1024]u8 = undefined,
    completion: SenderCompletion,

    pub fn transferPort(self: *const Sender) u16 {
        return self.port;
    }

    pub fn payloadSize(self: *const Sender) u64 {
        return self.size;
    }

    fn ref(self: *Sender) void {
        self.refs += 1;
    }

    fn unref(self: *Sender) void {
        self.refs -= 1;
        if (self.refs == 0) self.finalize();
    }

    fn finalize(self: *Sender) void {
        self.cleanup();
        if (!self.listener_closed) {
            gio.SocketListener.close(self.listener);
            self.listener_closed = true;
        }
        gio.SocketListener.unref(self.listener);
        gio.Cancellable.unref(self.listener_cancel);
        gio.TlsCertificate.unref(self.local_cert);
        switch (self.source) {
            .file => {},
            .memory => |memory| allocator.free(memory.bytes),
        }
        if (self.tls) |tls| {
            if (self.accept_signal != 0) _ = gobject.signalHandlerDisconnect(gobject.ext.as(gobject.Object, tls), self.accept_signal);
            gio.TlsConnection.unref(tls);
            self.tls = null;
        }
        if (self.base) |base| {
            gio.SocketConnection.unref(base);
            self.base = null;
        }
        self.cancellable.unref();
        allocator.destroy(self);
    }

    fn cleanup(self: *Sender) void {
        if (self.cleaned) return;
        self.cleaned = true;
        if (self.timeout_id != 0) {
            _ = glib.Source.remove(self.timeout_id);
            self.timeout_id = 0;
        }
        gio.Cancellable.cancel(self.listener_cancel);
        gio.Cancellable.cancel(self.cancellable);
        if (!self.listener_closed) {
            gio.SocketListener.close(self.listener);
            self.listener_closed = true;
        }
        switch (self.source) {
            .file => |file| {
                if (file.fd >= 0) _ = std.c.close(file.fd);
            },
            .memory => {},
        }
        if (self.tls) |tls| {
            _ = gio.IOStream.closeAsync(gobject.ext.as(gio.IOStream, tls), 0, null, closeDone, null);
        } else if (self.base) |base| {
            _ = gio.IOStream.closeAsync(gobject.ext.as(gio.IOStream, base), 0, null, closeDone, null);
        }
    }

    fn armTimeout(self: *Sender) void {
        if (self.timeout_id != 0) {
            _ = glib.Source.remove(self.timeout_id);
            self.timeout_id = 0;
        }
        self.ref();
        self.timeout_id = glib.timeoutAdd(inactivity_timeout_ms, senderTimeout, self);
    }

    fn fail(self: *Sender, reason: []const u8) void {
        if (self.done) return;
        self.done = true;
        self.cleanup();
        const completion = self.completion;
        completion.callback(completion.context, .{ .failed = reason });
        self.unref();
    }

    fn succeed(self: *Sender) void {
        if (self.done) return;
        self.done = true;
        self.cleanup();
        const completion = self.completion;
        completion.callback(completion.context, .{ .completed = self.sent });
        self.unref();
    }

    pub fn begin(self: *Sender) void {
        if (self.done) return;
        self.armTimeout();
        self.ref();
        gio.SocketListener.acceptAsync(self.listener, self.listener_cancel, senderAcceptCallback, self);
    }

    fn startChunk(self: *Sender) void {
        if (self.done) return;
        if (self.sent >= self.size) {
            self.succeed();
            return;
        }
        const remaining: usize = @intCast(@min(self.size - self.sent, self.buffer.len));
        var count: usize = 0;
        switch (self.source) {
            .memory => |memory| {
                @memcpy(self.buffer[0..remaining], memory.bytes[@intCast(self.sent)..][0..remaining]);
                count = remaining;
            },
            .file => |file| {
                while (count < remaining) {
                    const n = std.c.read(file.fd, self.buffer[count..].ptr, remaining - count);
                    if (n < 0) {
                        self.fail("read_failed");
                        return;
                    }
                    if (n == 0) break;
                    count += @intCast(n);
                }
                if (count == 0) {
                    self.fail("truncated_source");
                    return;
                }
            },
        }
        self.chunk_len = count;
        const tls = self.tls orelse {
            self.fail("not_connected");
            return;
        };
        const out = gio.IOStream.getOutputStream(gobject.ext.as(gio.IOStream, tls));
        self.armTimeout();
        self.ref();
        gio.OutputStream.writeAllAsync(out, self.buffer[0..].ptr, self.chunk_len, 0, self.cancellable, senderWriteCallback, self);
    }
};

fn senderTimeout(data: ?*anyopaque) callconv(.c) c_int {
    const self: *Sender = @ptrCast(@alignCast(data.?));
    defer self.unref();
    self.timeout_id = 0;
    self.fail("timeout");
    return 0;
}

fn senderAcceptCertificate(_: *gio.TlsConnection, _: *gio.TlsCertificate, _: gio.TlsCertificateFlags, _: *Sender) callconv(.c) c_int {
    return 1;
}

fn senderAcceptCallback(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const self: *Sender = @ptrCast(@alignCast(data.?));
    defer self.unref();
    if (self.done) return;
    var err: ?*glib.Error = null;
    const listener = if (source) |obj| gobject.ext.cast(gio.SocketListener, obj) else null;
    const base = if (listener) |value| gio.SocketListener.acceptFinish(value, result, null, &err) else null;
    if (err) |e| e.free();
    if (base == null) {
        self.fail("accept_failed");
        return;
    }
    if (!self.listener_closed) {
        gio.SocketListener.close(self.listener);
        self.listener_closed = true;
    }
    self.base = base;
    var glib_error: ?*glib.Error = null;
    const server = gio.TlsServerConnection.new(gobject.ext.as(gio.IOStream, base.?), self.local_cert, &glib_error) orelse {
        if (glib_error) |e| e.free();
        self.fail("tls_unavailable");
        return;
    };
    const tls = gobject.ext.as(gio.TlsConnection, server);
    var value = std.mem.zeroes(gobject.Value);
    _ = value.init(gio.TlsAuthenticationMode.getGObjectType());
    defer value.unset();
    value.setEnum(@backingInt(gio.TlsAuthenticationMode.required));
    gobject.ext.as(gobject.Object, server).setProperty("authentication-mode", &value);
    self.accept_signal = gio.TlsConnection.signals.accept_certificate.connect(tls, *Sender, senderAcceptCertificate, self, .{});
    self.tls = tls;
    self.armTimeout();
    self.ref();
    gio.TlsConnection.handshakeAsync(tls, 0, self.cancellable, senderHandshakeCallback, self);
}

fn senderHandshakeCallback(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const self: *Sender = @ptrCast(@alignCast(data.?));
    defer self.unref();
    if (self.done) return;
    var err: ?*glib.Error = null;
    const tls = if (source) |obj| gobject.ext.cast(gio.TlsConnection, obj) else null;
    const ok = if (tls) |value| gio.TlsConnection.handshakeFinish(value, result, &err) else 0;
    if (err) |e| e.free();
    if (ok == 0 or tls == null) {
        self.fail("tls_failed");
        return;
    }
    const peer = transport_mod.peerCertificate(tls.?) catch {
        self.fail("certificate_invalid");
        return;
    };
    if (!std.mem.eql(u8, peer.commonName(), self.expected_id[0..self.expected_id_len])) {
        self.fail("certificate_identity_mismatch");
        return;
    }
    if (!self.expected_certificate.eql(&peer)) {
        self.fail("certificate_mismatch");
        return;
    }
    self.startChunk();
}

fn senderWriteCallback(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const self: *Sender = @ptrCast(@alignCast(data.?));
    defer self.unref();
    if (self.done) return;
    var err: ?*glib.Error = null;
    const stream = if (source) |obj| gobject.ext.cast(gio.OutputStream, obj) else null;
    var written: usize = 0;
    const ok = if (stream) |value| gio.OutputStream.writeAllFinish(value, result, &written, &err) else 0;
    if (err) |e| e.free();
    if (ok == 0) {
        self.fail("write_failed");
        return;
    }
    self.sent += self.chunk_len;
    self.chunk_len = 0;
    self.startChunk();
}

pub fn createSender(request: SenderRequest) !*Sender {
    if (!protocol.validDeviceId(request.device_id)) return error.InvalidDeviceId;
    if (!std.mem.eql(u8, request.expected_certificate.commonName(), request.device_id)) return error.CertificateIdentityMismatch;
    if (request.max_bytes == 0 or request.port_first > request.port_last) return error.InvalidLimit;
    var fd: c_int = -1;
    var payload_memory: []u8 = &.{};
    var size: u64 = 0;
    var owned: SenderSourceOwned = undefined;
    switch (request.source) {
        .memory => |bytes| {
            if (bytes.len == 0 or bytes.len > request.max_bytes or bytes.len > max_file_bytes) return error.InvalidPayload;
            payload_memory = try allocator.dupe(u8, bytes);
            errdefer allocator.free(payload_memory);
            size = bytes.len;
            owned = .{ .memory = .{ .bytes = payload_memory, .size = size } };
        },
        .file => |path| {
            if (path.len == 0 or path.len > 4096) return error.InvalidPath;
            const path_z = try allocator.dupeSentinel(u8, path, 0);
            defer allocator.free(path_z);
            fd = std.c.open(path_z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
            if (fd < 0) return error.SourceUnavailable;
            errdefer _ = std.c.close(fd);
            const end = std.c.lseek(fd, 0, std.c.SEEK.END);
            if (end <= 0 or @as(u64, @intCast(end)) > request.max_bytes or @as(u64, @intCast(end)) > max_file_bytes) return error.InvalidPayload;
            if (std.c.lseek(fd, 0, std.c.SEEK.SET) != 0) return error.SourceUnavailable;
            size = @intCast(end);
            owned = .{ .file = .{ .fd = fd, .size = size } };
        },
    }
    const listener = gio.SocketListener.new();
    errdefer listener.unref();
    var bound_port: u16 = 0;
    var port = request.port_first;
    while (port <= request.port_last) : (port += 1) {
        if (!protocol.validPayloadPort(port)) continue;
        var err: ?*glib.Error = null;
        const added = gio.SocketListener.addInetPort(listener, port, null, &err);
        if (err) |e| e.free();
        if (added != 0) {
            bound_port = port;
            break;
        }
    }
    if (bound_port == 0) return error.NoPayloadPort;
    const local_cert = try transport_mod.createTlsCertificate(request.identity);
    errdefer gio.TlsCertificate.unref(local_cert);
    const cancellable = gio.Cancellable.new();
    errdefer cancellable.unref();
    const listener_cancel = gio.Cancellable.new();
    errdefer listener_cancel.unref();
    const self = try allocator.create(Sender);
    self.* = .{
        .listener = listener,
        .listener_cancel = listener_cancel,
        .local_cert = local_cert,
        .cancellable = cancellable,
        .port = bound_port,
        .expected_certificate = request.expected_certificate,
        .source = owned,
        .size = size,
        .completion = request.completion,
    };
    @memcpy(self.expected_id[0..request.device_id.len], request.device_id);
    self.expected_id_len = request.device_id.len;
    return self;
}

pub fn cancelSender(sender: *Sender) void {
    sender.fail("cancelled");
}
