//! System-bus service for the Kelpie daemon (`org.devario.Kelpie1`).
//!
//! Exports the JSON-envelope method/signal interface over GDBus. All state
//! lives in the controller/store owned by the GLib main loop; this module only
//! translates D-Bus calls, holds async method invocations while network
//! responses are pending, and emits signals.

const std = @import("std");
const glib = @import("glib2");
const gio = @import("gio2");
const gobject = @import("gobject2");
const wire = @import("wire");
const controller = @import("controller");
const store = @import("store");
const identity = @import("identity");

pub const bus_name = "org.devario.Kelpie1";
pub const object_path = "/org/devario/Kelpie1";
pub const interface_name = "org.devario.Kelpie1";

pub const interface_xml =
    \\<node>
    \\  <interface name="org.devario.Kelpie1">
    \\    <method name="GetStatus"><arg type="s" direction="out"/></method>
    \\    <method name="Register"><arg type="s" direction="out"/></method>
    \\    <method name="Refresh"><arg type="s" direction="out"/></method>
    \\    <method name="ListChats"><arg type="s" direction="out"/></method>
    \\    <method name="OpenChat">
    \\      <arg type="s" direction="in"/><arg type="s" direction="in"/>
    \\      <arg type="b" direction="in"/><arg type="s" direction="out"/>
    \\    </method>
    \\    <method name="GetMessages">
    \\      <arg type="s" direction="in"/><arg type="s" direction="in"/>
    \\      <arg type="u" direction="in"/><arg type="s" direction="out"/>
    \\    </method>
    \\    <method name="SyncChat">
    \\      <arg type="s" direction="in"/><arg type="s" direction="out"/>
    \\    </method>
    \\    <method name="SendMessage">
    \\      <arg type="s" direction="in"/><arg type="s" direction="in"/>
    \\      <arg type="as" direction="in"/><arg type="s" direction="out"/>
    \\    </method>
    \\    <method name="RetryOutboxItem">
    \\      <arg type="s" direction="in"/><arg type="s" direction="in"/>
    \\      <arg type="s" direction="out"/>
    \\    </method>
    \\    <method name="DiscardOutboxItem">
    \\      <arg type="s" direction="in"/><arg type="s" direction="in"/>
    \\      <arg type="s" direction="out"/>
    \\    </method>
    \\    <method name="CloseChat">
    \\      <arg type="s" direction="in"/><arg type="s" direction="out"/>
    \\    </method>
    \\    <method name="CreateAttachment">
    \\      <arg type="s" direction="in"/><arg type="s" direction="in"/>
    \\      <arg type="t" direction="in"/><arg type="s" direction="in"/>
    \\      <arg type="s" direction="out"/>
    \\    </method>
    \\    <method name="GetAttachmentUrl">
    \\      <arg type="s" direction="in"/><arg type="s" direction="in"/>
    \\      <arg type="s" direction="out"/>
    \\    </method>
    \\    <signal name="MessageReceived"><arg type="s"/><arg type="s"/></signal>
    \\    <signal name="MessagesChanged"><arg type="s"/></signal>
    \\    <signal name="ChatListChanged"/>
    \\    <signal name="ChatClosed"><arg type="s"/></signal>
    \\    <signal name="ChatRemoved"><arg type="s"/><arg type="s"/></signal>
    \\    <signal name="ConnectionStateChanged"><arg type="s"/></signal>
    \\  </interface>
    \\</node>
;

pub const Options = struct {
    allocator: std.mem.Allocator = std.heap.c_allocator,
    io: std.Io,
    controller: *controller.Controller,
    store: *store.Store,
    identity: *identity.Identity,
    state_dir: std.Io.Dir,
    api_base: []const u8,
    ws_url: []const u8,
    app_version: []const u8,
};

pub const Service = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    controller: *controller.Controller,
    store: *store.Store,
    identity: *identity.Identity,
    state_dir: std.Io.Dir,
    api_base: []const u8,
    ws_url: []const u8,
    app_version: []const u8,
    connection: ?*gio.DBusConnection = null,
    node: ?*gio.DBusNodeInfo = null,
    registration_id: c_uint = 0,
    started: bool = false,

    pub fn init(options: Options) Service {
        return .{
            .allocator = options.allocator,
            .io = options.io,
            .controller = options.controller,
            .store = options.store,
            .identity = options.identity,
            .state_dir = options.state_dir,
            .api_base = options.api_base,
            .ws_url = options.ws_url,
            .app_version = options.app_version,
        };
    }

    /// Connect to the system bus, export the object and acquire the
    /// well-known name with `do_not_queue` (single-instance). The object must
    /// be exported before name acquisition: D-Bus activation delivers queued
    /// calls as soon as the name is owned.
    pub fn start(self: *Service) !void {
        if (self.started) return;

        var err: ?*glib.Error = null;
        const conn = gio.busGetSync(.system, null, &err) orelse {
            if (err) |e| e.free();
            return error.DBusUnavailable;
        };
        errdefer conn.unref();
        if (err) |e| e.free();
        conn.setExitOnClose(0);

        const node = gio.DBusNodeInfo.newForXml(interface_xml, null) orelse return error.InvalidXml;
        errdefer node.unref();
        const info_ptr = if (node.f_interfaces) |interfaces| interfaces[0] else null;
        const info = info_ptr orelse return error.InvalidXml;
        const reg_id = conn.registerObject(object_path, info, &vtable, self, noFree, null);
        if (reg_id == 0) return error.RegisterFailed;
        errdefer _ = conn.unregisterObject(reg_id);

        try requestNameDoNotQueue(conn);

        self.connection = conn;
        self.node = node;
        self.registration_id = reg_id;
        self.started = true;
    }

    pub fn stop(self: *Service) void {
        if (!self.started) return;
        if (self.connection) |conn| {
            if (self.registration_id != 0) _ = conn.unregisterObject(self.registration_id);
            self.registration_id = 0;
            releaseName(conn);
            conn.unref();
        }
        if (self.node) |node| node.unref();
        self.node = null;
        self.connection = null;
        self.started = false;
    }

    fn storageBytes(self: *Service) u64 {
        var total: u64 = 0;
        for ([_][]const u8{ "state.db", "state.db-wal", "state.db-shm" }) |name| {
            const stat = self.state_dir.statFile(self.io, name, .{}) catch continue;
            if (stat.kind != .file) continue;
            total +|= stat.size;
        }
        return total;
    }

    fn buildStatus(self: *Service) wire.Status {
        const counts = self.store.outboxCounts() catch store.OutboxCounts{};
        const open_chats = self.store.openChatCount() catch 0;
        const app_version = if (self.identity.appVersion().len != 0)
            self.identity.appVersion()
        else
            self.app_version;
        return .{
            .version = 1,
            .state = self.controller.connectionState(),
            .device_id = if (self.identity.isRegistered()) self.identity.deviceId() else "",
            .registered_at = self.identity.registeredAt(),
            .app_version = app_version,
            .last_error = self.controller.lastError(),
            .outbox = .{ .pending = counts.pending, .failed = counts.failed },
            .limits = wire.default_limits,
            .server_offset_seconds = self.identity.clock_offset_seconds,
            .sync = .{
                .catching_up = self.controller.isCatchingUp(),
                .last_sync_at = self.controller.lastSyncAt(),
            },
            .storage_bytes = self.storageBytes(),
            .api_base = self.api_base,
            .ws_url = self.ws_url,
            .open_chats = open_chats,
        };
    }

    // ------------------------------------------------------------- signals

    fn emitSignal(self: *Service, member: [*:0]const u8, values: []const []const u8) void {
        const conn = self.connection orelse return;
        if (values.len == 0) {
            _ = conn.emitSignal(null, object_path, interface_name, member, null, null);
            return;
        }
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const children = a.alloc(*glib.Variant, values.len) catch return;
        for (values, 0..) |value, index| {
            children[index] = makeStringVariant(a, value) catch return;
        }
        const params = glib.Variant.newTuple(children.ptr, children.len);
        _ = params.refSink();
        defer params.unref();
        _ = conn.emitSignal(null, object_path, interface_name, member, params, null);
    }

    pub fn emitMessageReceived(self: *Service, chat_id: []const u8, message: *const wire.Message) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const json = wire.serializeMessageJson(arena.allocator(), message) catch return;
        self.emitSignal("MessageReceived", &.{ chat_id, json });
    }

    pub fn emitMessagesChanged(self: *Service, chat_id: []const u8) void {
        self.emitSignal("MessagesChanged", &.{chat_id});
    }

    pub fn emitChatListChanged(self: *Service) void {
        self.emitSignal("ChatListChanged", &.{});
    }

    pub fn emitChatClosed(self: *Service, chat_id: []const u8) void {
        self.emitSignal("ChatClosed", &.{chat_id});
    }

    pub fn emitChatRemoved(self: *Service, chat_id: []const u8, reason: []const u8) void {
        self.emitSignal("ChatRemoved", &.{ chat_id, reason });
    }

    pub fn emitConnectionStateChanged(self: *Service, state: wire.ConnectionState) void {
        self.emitSignal("ConnectionStateChanged", &.{state.text()});
    }
};

fn noFree(_: ?*anyopaque) callconv(.c) void {}

fn releaseName(conn: *gio.DBusConnection) void {
    const name_v = glib.Variant.newString(bus_name);
    var children = [_]*glib.Variant{name_v};
    const params = glib.Variant.newTuple(&children, 1);
    _ = params.refSink();
    defer params.unref();
    const reply_type = glib.VariantType.new("(u)");
    defer reply_type.free();
    var err: ?*glib.Error = null;
    const reply = conn.callSync(
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "ReleaseName",
        params,
        reply_type,
        .{ .no_auto_start = true },
        1_000,
        null,
        &err,
    );
    if (err) |e| e.free();
    if (reply) |reply_v| reply_v.unref();
}

fn requestNameDoNotQueue(conn: *gio.DBusConnection) !void {
    const name_v = glib.Variant.newString(bus_name);
    const flags_v = glib.Variant.newUint32(4); // DBUS_NAME_FLAG_DO_NOT_QUEUE
    var children = [_]*glib.Variant{ name_v, flags_v };
    const params = glib.Variant.newTuple(&children, 2);
    _ = params.refSink();
    defer params.unref();
    const reply_type = glib.VariantType.new("(u)");
    defer reply_type.free();
    var err: ?*glib.Error = null;
    const reply = conn.callSync(
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "RequestName",
        params,
        reply_type,
        .{ .no_auto_start = true },
        5_000,
        null,
        &err,
    );
    if (err) |e| {
        e.free();
    }
    const reply_v = reply orelse return error.NameUnavailable;
    defer reply_v.unref();
    if (reply_v.nChildren() < 1) return error.NameUnavailable;
    const child = reply_v.getChildValue(0);
    defer child.unref();
    if (!std.mem.eql(u8, std.mem.span(child.getTypeString()), "u")) return error.NameUnavailable;
    const code = child.getUint32();
    // 1 = DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER, 4 = ALREADY_OWNER.
    if (code != 1 and code != 4) return error.NameUnavailable;
}

// ------------------------------------------------------------ variant glue

fn makeStringVariant(allocator: std.mem.Allocator, text: []const u8) !*glib.Variant {
    const z = try allocator.dupeSentinel(u8, text, 0);
    defer allocator.free(z);
    return glib.Variant.newString(z.ptr);
}

fn respondJson(invocation: *gio.DBusMethodInvocation, json_text: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const v = makeStringVariant(arena.allocator(), json_text) catch {
        invocation.returnDbusError("org.devario.Kelpie1.Error", "Out of memory");
        return;
    };
    var children = [_]*glib.Variant{v};
    const tuple = glib.Variant.newTuple(&children, 1);
    invocation.returnValue(tuple);
}

fn respondOk(invocation: *gio.DBusMethodInvocation, result: anytype) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const json = wire.serializeDbusOk(arena.allocator(), result) catch {
        invocation.returnDbusError("org.devario.Kelpie1.Error", "Out of memory");
        return;
    };
    respondJson(invocation, json);
}

fn respondError(invocation: *gio.DBusMethodInvocation, info: wire.ErrorInfo) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const json = wire.serializeDbusError(arena.allocator(), info) catch {
        invocation.returnDbusError("org.devario.Kelpie1.Error", "Out of memory");
        return;
    };
    respondJson(invocation, json);
}

fn respondInvalidArgs(invocation: *gio.DBusMethodInvocation) void {
    respondError(invocation, .{ .code = "INVALID_BODY", .message = "Invalid arguments" });
}

const PendingInvocation = struct {
    service: *Service,
    invocation: *gio.DBusMethodInvocation,
};

fn holdInvocation(service: *Service, invocation: *gio.DBusMethodInvocation) ?*PendingInvocation {
    // GDBus hands the method-call callback ownership of the invocation; keep
    // that reference until the async completion answers it.
    const pending = std.heap.c_allocator.create(PendingInvocation) catch return null;
    pending.* = .{ .service = service, .invocation = invocation };
    return pending;
}

// ------------------------------------------------------------ method calls

const vtable: gio.DBusInterfaceVTable = .{
    .f_method_call = methodCall,
    .f_get_property = null,
    .f_set_property = null,
    .f_padding = @splat(undefined),
};

fn hasSignature(params: *glib.Variant, comptime signature: [:0]const u8) bool {
    return std.mem.eql(u8, std.mem.span(params.getTypeString()), signature);
}

fn childValue(params: *glib.Variant, index: usize) ?*glib.Variant {
    if (params.nChildren() <= index) return null;
    return params.getChildValue(index);
}

fn childText(allocator: std.mem.Allocator, params: *glib.Variant, index: usize, max_bytes: usize) ?[]const u8 {
    const child = childValue(params, index) orelse return null;
    defer child.unref();
    if (!std.mem.eql(u8, std.mem.span(child.getTypeString()), "s")) return null;
    var len: usize = 0;
    const ptr = child.getString(&len);
    if (len > max_bytes) return null;
    return allocator.dupe(u8, ptr[0..len]) catch null;
}

fn childBool(params: *glib.Variant, index: usize) ?bool {
    const child = childValue(params, index) orelse return null;
    defer child.unref();
    if (!std.mem.eql(u8, std.mem.span(child.getTypeString()), "b")) return null;
    return child.getBoolean() != 0;
}

fn childU32(params: *glib.Variant, index: usize) ?u32 {
    const child = childValue(params, index) orelse return null;
    defer child.unref();
    if (!std.mem.eql(u8, std.mem.span(child.getTypeString()), "u")) return null;
    return child.getUint32();
}

fn childU64(params: *glib.Variant, index: usize) ?u64 {
    const child = childValue(params, index) orelse return null;
    defer child.unref();
    if (!std.mem.eql(u8, std.mem.span(child.getTypeString()), "t")) return null;
    return child.getUint64();
}

fn childStringArray(
    allocator: std.mem.Allocator,
    params: *glib.Variant,
    index: usize,
    max_count: usize,
    max_each: usize,
) ?[]const []const u8 {
    const child = childValue(params, index) orelse return null;
    defer child.unref();
    if (!std.mem.eql(u8, std.mem.span(child.getTypeString()), "as")) return null;
    const count = child.nChildren();
    if (count > max_count) return null;
    const items = allocator.alloc([]const u8, count) catch return null;
    for (0..count) |i| {
        const item = child.getChildValue(i);
        defer item.unref();
        if (!std.mem.eql(u8, std.mem.span(item.getTypeString()), "s")) return null;
        var len: usize = 0;
        const ptr = item.getString(&len);
        if (len > max_each) return null;
        items[i] = allocator.dupe(u8, ptr[0..len]) catch return null;
    }
    return items;
}

fn methodCall(
    _: *gio.DBusConnection,
    _: ?[*:0]const u8,
    _: [*:0]const u8,
    _: ?[*:0]const u8,
    method_name: [*:0]const u8,
    parameters: *glib.Variant,
    invocation: *gio.DBusMethodInvocation,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const self: *Service = @ptrCast(@alignCast(user_data orelse return));
    const method = std.mem.span(method_name);

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    if (std.mem.eql(u8, method, "GetStatus")) {
        if (!hasSignature(parameters, "()")) return respondInvalidArgs(invocation);
        respondOk(invocation, self.buildStatus());
        return;
    }
    if (std.mem.eql(u8, method, "Register")) {
        if (!hasSignature(parameters, "()")) return respondInvalidArgs(invocation);
        const pending = holdInvocation(self, invocation) orelse {
            respondError(invocation, .{ .code = "DB_ERROR", .message = "Out of memory" });
            return;
        };
        self.controller.register(.{ .context = pending, .function = registerDone });
        return;
    }
    if (std.mem.eql(u8, method, "Refresh")) {
        if (!hasSignature(parameters, "()")) return respondInvalidArgs(invocation);
        respondAction(invocation, self.controller.refresh());
        return;
    }
    if (std.mem.eql(u8, method, "ListChats")) {
        if (!hasSignature(parameters, "()")) return respondInvalidArgs(invocation);
        var chats = self.store.listChats(self.allocator) catch {
            respondError(invocation, .{ .code = "DB_ERROR", .message = "Could not read chats" });
            return;
        };
        defer chats.deinit();
        respondOk(invocation, wire.ChatListResponse{ .chats = chats.items });
        return;
    }
    if (std.mem.eql(u8, method, "OpenChat")) {
        if (!hasSignature(parameters, "(ssb)")) return respondInvalidArgs(invocation);
        const subject = childText(a, parameters, 0, wire.max_subject_chars * 4) orelse return respondInvalidArgs(invocation);
        const body = childText(a, parameters, 1, wire.max_message_chars * 4) orelse return respondInvalidArgs(invocation);
        const include_system_info = childBool(parameters, 2) orelse return respondInvalidArgs(invocation);
        const pending = holdInvocation(self, invocation) orelse {
            respondError(invocation, .{ .code = "DB_ERROR", .message = "Out of memory" });
            return;
        };
        self.controller.openChat(subject, body, include_system_info, .{ .context = pending, .function = openChatDone });
        return;
    }
    if (std.mem.eql(u8, method, "GetMessages")) {
        if (!hasSignature(parameters, "(ssu)")) return respondInvalidArgs(invocation);
        const chat_id = childText(a, parameters, 0, 30) orelse return respondInvalidArgs(invocation);
        const after = childText(a, parameters, 1, 20) orelse return respondInvalidArgs(invocation);
        const limit = childU32(parameters, 2) orelse return respondInvalidArgs(invocation);
        if (!wire.validChatId(chat_id)) return respondInvalidArgs(invocation);
        if (after.len != 0 and !wire.validMessageId(after)) return respondInvalidArgs(invocation);
        const chat_info = self.store.getChat(self.allocator, chat_id) catch {
            respondError(invocation, .{ .code = "DB_ERROR", .message = "Could not read chat" });
            return;
        };
        if (chat_info == null) {
            respondError(invocation, .{ .code = "UNKNOWN_CHAT", .message = "Chat not found" });
            return;
        }
        var owned = chat_info.?;
        defer owned.deinit();
        var messages = self.store.listMessages(
            self.allocator,
            chat_id,
            if (after.len == 0) null else after,
            limit,
        ) catch {
            respondError(invocation, .{ .code = "DB_ERROR", .message = "Could not read messages" });
            return;
        };
        defer messages.deinit();
        respondOk(invocation, wire.MessagesResult{ .messages = messages.items });
        return;
    }
    if (std.mem.eql(u8, method, "SyncChat")) {
        if (!hasSignature(parameters, "(s)")) return respondInvalidArgs(invocation);
        const chat_id = childText(a, parameters, 0, 30) orelse return respondInvalidArgs(invocation);
        const pending = holdInvocation(self, invocation) orelse {
            respondError(invocation, .{ .code = "DB_ERROR", .message = "Out of memory" });
            return;
        };
        self.controller.syncChat(chat_id, .{ .context = pending, .function = syncChatDone });
        return;
    }
    if (std.mem.eql(u8, method, "SendMessage")) {
        if (!hasSignature(parameters, "(ssas)")) return respondInvalidArgs(invocation);
        const chat_id = childText(a, parameters, 0, 30) orelse return respondInvalidArgs(invocation);
        const body = childText(a, parameters, 1, wire.max_message_chars * 4) orelse return respondInvalidArgs(invocation);
        const attachment_ids = childStringArray(a, parameters, 2, wire.max_attachments_per_message, 36) orelse
            return respondInvalidArgs(invocation);
        var result = self.controller.sendMessage(self.allocator, chat_id, body, attachment_ids) catch {
            respondError(invocation, .{ .code = "DB_ERROR", .message = "Could not queue message" });
            return;
        };
        defer result.deinit();
        switch (result.outcome) {
            .ok => |message| respondOk(invocation, wire.SendMessageResult{ .message = message }),
            .failure => |info| respondError(invocation, info),
        }
        return;
    }
    if (std.mem.eql(u8, method, "RetryOutboxItem")) {
        if (!hasSignature(parameters, "(ss)")) return respondInvalidArgs(invocation);
        const chat_id = childText(a, parameters, 0, 30) orelse return respondInvalidArgs(invocation);
        const client_msg_id = childText(a, parameters, 1, wire.max_client_msg_id_len) orelse
            return respondInvalidArgs(invocation);
        respondAction(invocation, self.controller.retryOutboxItem(chat_id, client_msg_id));
        return;
    }
    if (std.mem.eql(u8, method, "DiscardOutboxItem")) {
        if (!hasSignature(parameters, "(ss)")) return respondInvalidArgs(invocation);
        const chat_id = childText(a, parameters, 0, 30) orelse return respondInvalidArgs(invocation);
        const client_msg_id = childText(a, parameters, 1, wire.max_client_msg_id_len) orelse
            return respondInvalidArgs(invocation);
        respondAction(invocation, self.controller.discardOutboxItem(chat_id, client_msg_id));
        return;
    }
    if (std.mem.eql(u8, method, "CloseChat")) {
        if (!hasSignature(parameters, "(s)")) return respondInvalidArgs(invocation);
        const chat_id = childText(a, parameters, 0, 30) orelse return respondInvalidArgs(invocation);
        var result = self.controller.closeChat(self.allocator, chat_id) catch {
            respondError(invocation, .{ .code = "DB_ERROR", .message = "Could not close chat" });
            return;
        };
        defer result.deinit();
        switch (result.outcome) {
            .ok => |chat| respondOk(invocation, wire.CloseChatResult{ .chat = chat }),
            .failure => |info| respondError(invocation, info),
        }
        return;
    }
    if (std.mem.eql(u8, method, "CreateAttachment")) {
        if (!hasSignature(parameters, "(ssts)")) return respondInvalidArgs(invocation);
        const chat_id = childText(a, parameters, 0, 30) orelse return respondInvalidArgs(invocation);
        const filename = childText(a, parameters, 1, 255) orelse return respondInvalidArgs(invocation);
        const size_bytes = childU64(parameters, 2) orelse return respondInvalidArgs(invocation);
        const content_type = childText(a, parameters, 3, wire.max_content_type_len) orelse
            return respondInvalidArgs(invocation);
        const pending = holdInvocation(self, invocation) orelse {
            respondError(invocation, .{ .code = "DB_ERROR", .message = "Out of memory" });
            return;
        };
        self.controller.createAttachment(chat_id, filename, size_bytes, content_type, .{
            .context = pending,
            .function = attachmentCreatedDone,
        });
        return;
    }
    if (std.mem.eql(u8, method, "GetAttachmentUrl")) {
        if (!hasSignature(parameters, "(ss)")) return respondInvalidArgs(invocation);
        const chat_id = childText(a, parameters, 0, 30) orelse return respondInvalidArgs(invocation);
        const attachment_id = childText(a, parameters, 1, 36) orelse return respondInvalidArgs(invocation);
        const pending = holdInvocation(self, invocation) orelse {
            respondError(invocation, .{ .code = "DB_ERROR", .message = "Out of memory" });
            return;
        };
        self.controller.attachmentUrl(chat_id, attachment_id, .{
            .context = pending,
            .function = attachmentUrlDone,
        });
        return;
    }

    invocation.returnDbusError("org.freedesktop.DBus.Error.UnknownMethod", "Unknown method");
}

fn respondAction(invocation: *gio.DBusMethodInvocation, outcome: controller.ActionOutcome) void {
    switch (outcome) {
        .ok => respondOk(invocation, wire.EmptyResult{}),
        .failure => |info| respondError(invocation, info),
    }
}

// ------------------------------------------------------ async completions

fn registerDone(context: ?*anyopaque, outcome: controller.ActionOutcome) void {
    const pending: *PendingInvocation = @ptrCast(@alignCast(context.?));
    defer std.heap.c_allocator.destroy(pending);
    switch (outcome) {
        .ok => respondOk(pending.invocation, pending.service.buildStatus()),
        .failure => |info| respondError(pending.invocation, info),
    }
}

fn openChatDone(context: ?*anyopaque, outcome: controller.OpenChatOutcome) void {
    const pending: *PendingInvocation = @ptrCast(@alignCast(context.?));
    defer std.heap.c_allocator.destroy(pending);
    switch (outcome) {
        .success => |value| respondOk(pending.invocation, wire.OpenChatResult{
            .chat = value.chat,
            .message = value.message,
        }),
        .failure => |info| respondError(pending.invocation, info),
    }
}

fn syncChatDone(context: ?*anyopaque, outcome: controller.SyncChatOutcome) void {
    const pending: *PendingInvocation = @ptrCast(@alignCast(context.?));
    defer std.heap.c_allocator.destroy(pending);
    switch (outcome) {
        .ok => |value| respondOk(pending.invocation, wire.SyncChatResult{
            .chat = value.chat,
            .new_messages = value.new_messages,
        }),
        .failure => |info| respondError(pending.invocation, info),
    }
}

fn attachmentCreatedDone(context: ?*anyopaque, outcome: controller.AttachmentCreatedOutcome) void {
    const pending: *PendingInvocation = @ptrCast(@alignCast(context.?));
    defer std.heap.c_allocator.destroy(pending);
    switch (outcome) {
        .ok => |value| respondOk(pending.invocation, value),
        .failure => |info| respondError(pending.invocation, info),
    }
}

fn attachmentUrlDone(context: ?*anyopaque, outcome: controller.AttachmentUrlOutcome) void {
    const pending: *PendingInvocation = @ptrCast(@alignCast(context.?));
    defer std.heap.c_allocator.destroy(pending);
    switch (outcome) {
        .ok => |value| respondOk(pending.invocation, value),
        .failure => |info| respondError(pending.invocation, info),
    }
}

test "interface XML matches the contract method and signal names" {
    try std.testing.expect(std.mem.indexOf(u8, interface_xml, "org.devario.Kelpie1") != null);
    for ([_][]const u8{
        "GetStatus",        "Register",          "Refresh",                "ListChats",
        "OpenChat",         "GetMessages",       "SyncChat",               "SendMessage",
        "RetryOutboxItem",  "DiscardOutboxItem", "CloseChat",              "CreateAttachment",
        "GetAttachmentUrl", "MessageReceived",   "MessagesChanged",        "ChatListChanged",
        "ChatClosed",       "ChatRemoved",       "ConnectionStateChanged",
    }) |name| {
        try std.testing.expect(std.mem.indexOf(u8, interface_xml, name) != null);
    }
}
