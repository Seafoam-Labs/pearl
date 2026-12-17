//! Headless test driver for the B5 controller/HTTP/WS integration harness.
//! Exercises the real controller + SQLite store + API worker + WebSocket worker
//! against fake_kelpie.py, driven by JSON-lines commands on stdin and emitting
//! JSON-lines events/results on stdout. Test-only: never installed.

const std = @import("std");
const glib = @import("glib2");
const build_options = @import("build_options");
const wire = @import("wire");
const signing = @import("signing");
const identity = @import("identity");
const paths = @import("paths");
const store = @import("store");
const api = @import("api");
const ws = @import("ws");
const controller = @import("controller");
const log = @import("log");

const allocator = std.heap.c_allocator;
const timer_count = @backingInt(controller.TimerKind.purge) + 1;

const Args = struct {
    api_url: ?[]const u8 = null,
    ws_url: ?[]const u8 = null,
    machine_id: ?[]const u8 = null,
    seed_hex: ?[]const u8 = null,
    state_dir: ?[]const u8 = null,
    app_version: []const u8 = build_options.app_version,
    attestation_secret_file: ?[]const u8 = null,
    allow_insecure_http: bool = false,
    timeout_ms: ?u32 = null,
    connect_timeout_ms: ?u32 = null,
    ping_interval_ms: ?u32 = null,
    rollover_ms: ?u32 = null,
    pre_registered: bool = false,
};

fn usageFail(message: []const u8) noreturn {
    glib.printerr("controller-driver: %s\n", message.ptr);
    std.process.exit(2);
}

fn requireValue(args: []const []const u8, index: *usize) []const u8 {
    if (index.* + 1 >= args.len) usageFail("missing option value");
    index.* += 1;
    return args[index.*];
}

fn parseArgs(raw: []const []const u8) !Args {
    var parsed: Args = .{};
    var index: usize = 0;
    while (index < raw.len) : (index += 1) {
        const arg = raw[index];
        if (std.mem.eql(u8, arg, "--api-url")) {
            parsed.api_url = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--ws-url")) {
            parsed.ws_url = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--machine-id")) {
            parsed.machine_id = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--seed-hex")) {
            parsed.seed_hex = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--state-dir")) {
            parsed.state_dir = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--app-version")) {
            parsed.app_version = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--attestation-secret-file")) {
            parsed.attestation_secret_file = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--allow-insecure-http")) {
            parsed.allow_insecure_http = true;
        } else if (std.mem.eql(u8, arg, "--timeout-ms")) {
            parsed.timeout_ms = try std.fmt.parseInt(u32, requireValue(raw, &index), 10);
        } else if (std.mem.eql(u8, arg, "--connect-timeout-ms")) {
            parsed.connect_timeout_ms = try std.fmt.parseInt(u32, requireValue(raw, &index), 10);
        } else if (std.mem.eql(u8, arg, "--ping-interval-ms")) {
            parsed.ping_interval_ms = try std.fmt.parseInt(u32, requireValue(raw, &index), 10);
        } else if (std.mem.eql(u8, arg, "--rollover-ms")) {
            parsed.rollover_ms = try std.fmt.parseInt(u32, requireValue(raw, &index), 10);
        } else if (std.mem.eql(u8, arg, "--pre-registered")) {
            parsed.pre_registered = true;
        } else if (std.mem.eql(u8, arg, "--version")) {
            glib.print("kelpie-controller-driver {s}\n", build_options.app_version.ptr);
            std.process.exit(0);
        } else {
            usageFail("unknown option");
        }
    }
    return parsed;
}

fn decodeHex32(hex: []const u8) ![32]u8 {
    if (hex.len != 64) return error.InvalidSeed;
    var out: [32]u8 = undefined;
    for (0..32) |index| {
        out[index] = std.fmt.parseInt(u8, hex[index * 2 ..][0..2], 16) catch return error.InvalidSeed;
    }
    return out;
}

const OutError = struct {
    code: []const u8,
    message: []const u8,
    retry_after: ?u32 = null,
    server_time: ?i64 = null,
};

const OutChat = struct {
    chat_id: []const u8,
    subject: []const u8,
    status: []const u8,
    short_code: []const u8,
    created_at: []const u8,
    last_activity: []const u8,
    expires_at: []const u8,
};

const OutMessage = struct {
    id: []const u8,
    chat_id: []const u8,
    direction: []const u8,
    author: []const u8,
    body: []const u8,
    attachments: []const wire.Attachment = &.{},
    created_at: []const u8,
    client_msg_id: ?[]const u8 = null,
    state: []const u8,
    @"error": ?OutError = null,
};

const OutOutbox = struct {
    client_msg_id: []const u8,
    kind: []const u8,
    chat_id: []const u8,
    body: []const u8,
    attachment_ids_json: []const u8,
    state: []const u8,
    attempts: u32,
    next_attempt_at: i64,
    last_error_code: ?[]const u8 = null,
    last_error_message: ?[]const u8 = null,
    created_at: i64,
};

fn mapError(info: ?wire.ErrorInfo) ?OutError {
    const value = info orelse return null;
    return .{
        .code = value.code,
        .message = value.message,
        .retry_after = value.retry_after,
        .server_time = value.server_time,
    };
}

fn outChat(chat: wire.Chat) OutChat {
    return .{
        .chat_id = chat.chat_id,
        .subject = chat.subject,
        .status = chat.status.text(),
        .short_code = chat.short_code,
        .created_at = chat.created_at,
        .last_activity = chat.last_activity,
        .expires_at = chat.expires_at,
    };
}

fn outMessage(message: wire.Message) OutMessage {
    return .{
        .id = message.id,
        .chat_id = message.chat_id,
        .direction = message.direction.text(),
        .author = message.author,
        .body = message.body,
        .attachments = message.attachments,
        .created_at = message.created_at,
        .client_msg_id = message.client_msg_id,
        .state = message.state.text(),
        .@"error" = mapError(message.@"error"),
    };
}

const TimerContext = struct {
    driver: *Driver,
    kind: controller.TimerKind,
};

const ApiAdapter = struct {
    completion: controller.ApiCompletion,
};

const Command = struct {
    cmd: []const u8,
    id: ?[]const u8 = null,
    subject: ?[]const u8 = null,
    body: ?[]const u8 = null,
    include_system_info: bool = false,
    chat_id: ?[]const u8 = null,
    after: ?[]const u8 = null,
    limit: ?u32 = null,
    client_msg_id: ?[]const u8 = null,
    attachment_ids: ?[]const []const u8 = null,
};

const OwnedInput = struct {
    driver: *Driver,
    line: ?[]u8,
};

const OpenRequestContext = struct {
    driver: *Driver,
    request_id: ?[]u8,
};

const Driver = struct {
    io: std.Io,
    loop: *glib.MainLoop,
    state_dir_path: []u8,
    state_dir: std.Io.Dir,
    store: store.Store,
    identity: identity.Identity,
    api_worker: api.Worker,
    ws_worker: ws.WsWorker,
    controller: controller.Controller,
    api_base: []const u8,
    ws_url: []const u8,
    allow_insecure_http: bool,
    timer_ids: [timer_count]c_uint = @splat(0),
    timer_contexts: [timer_count]TimerContext = undefined,
    quitting: bool = false,

    fn emit(self: *Driver, value: anytype) void {
        _ = self;
        const json = std.json.Stringify.valueAlloc(allocator, value, .{
            .whitespace = .minified,
            .emit_null_optional_fields = false,
        }) catch return;
        defer allocator.free(json);
        const z = allocator.dupeSentinel(u8, json, 0) catch return;
        defer allocator.free(z);
        glib.print("%s\n", z.ptr);
    }

    fn nowUnix(_: ?*anyopaque) i64 {
        return @divTrunc(glib.getRealTime(), 1_000_000);
    }

    fn jitterSample(_: ?*anyopaque) u32 {
        var bytes: [4]u8 = undefined;
        if (@TypeOf(std.c.getrandom) != void) {
            const rc = std.c.getrandom(&bytes, bytes.len, 0);
            if (rc == @as(isize, bytes.len)) {
                return std.mem.readInt(u32, &bytes, .little) % 1001;
            }
        }
        return @intCast(@mod(glib.getRealTime(), 1001));
    }

    fn newNonce(_: ?*anyopaque) error{NonceUnavailable}!signing.Nonce {
        return api.glib_runtime.new_nonce(null);
    }

    fn submitApi(
        context: ?*anyopaque,
        job: api.Job,
        priority: api.Priority,
        completion: controller.ApiCompletion,
    ) bool {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        const adapter = allocator.create(ApiAdapter) catch return false;
        adapter.* = .{ .completion = completion };
        d.api_worker.submit(job, priority, .{ .context = adapter, .function = adapterResult }) catch {
            allocator.destroy(adapter);
            return false;
        };
        return true;
    }

    fn adapterResult(context: ?*anyopaque, result: *api.Result) void {
        const adapter: *ApiAdapter = @ptrCast(@alignCast(context.?));
        const response = controller.ApiResponse{
            .outcome = result.outcome,
            .clock_offset_seconds = result.clock_offset_seconds,
            .clock_offset_updated = result.clock_offset_updated,
        };
        adapter.completion.function(adapter.completion.context, response);
        result.deinit();
        allocator.destroy(adapter);
    }

    fn wsConnect(context: ?*anyopaque, url: []const u8) bool {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        return d.ws_worker.connect(url);
    }

    fn wsCancel(context: ?*anyopaque) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        d.ws_worker.cancel();
    }

    fn armTimer(context: ?*anyopaque, kind: controller.TimerKind, delay_ms: u32) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        const index = @backingInt(kind);
        if (d.timer_ids[index] != 0) {
            _ = glib.Source.remove(d.timer_ids[index]);
            d.timer_ids[index] = 0;
        }
        d.timer_contexts[index] = .{ .driver = d, .kind = kind };
        d.timer_ids[index] = glib.timeoutAddOnce(
            @max(delay_ms, 1),
            timerCallback,
            &d.timer_contexts[index],
        );
    }

    fn cancelTimer(context: ?*anyopaque, kind: controller.TimerKind) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        const index = @backingInt(kind);
        if (d.timer_ids[index] != 0) {
            _ = glib.Source.remove(d.timer_ids[index]);
            d.timer_ids[index] = 0;
        }
    }

    fn timerCallback(data: ?*anyopaque) callconv(.c) void {
        const ctx: *TimerContext = @ptrCast(@alignCast(data.?));
        const index = @backingInt(ctx.kind);
        ctx.driver.timer_ids[index] = 0;
        if (ctx.driver.quitting) return;
        ctx.driver.controller.onTimer(ctx.kind);
    }

    fn persistIdentity(context: ?*anyopaque) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        identity.writeIdentityFile(d.io, allocator, d.state_dir, &d.identity) catch {};
    }

    fn logEvent(context: ?*anyopaque, _: log.Level, event: []const u8, detail: ?[]const u8) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        d.emit(struct {
            type: []const u8 = "log",
            event: []const u8,
            detail: ?[]const u8 = null,
        }{ .event = event, .detail = detail });
    }

    fn systemInfo(_: ?*anyopaque) wire.SystemInfo {
        return .{ .os_version = "Devario OS test", .kernel = "6.12-test", .app_version = "0.1.0" };
    }

    fn stateChanged(context: ?*anyopaque, state: wire.ConnectionState) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        d.emit(struct { type: []const u8 = "state", state: []const u8 }{ .state = state.text() });
    }

    fn messageReceived(context: ?*anyopaque, chat_id: []const u8, message: *const wire.Message) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        d.emit(struct {
            type: []const u8 = "message_received",
            chat_id: []const u8,
            message: OutMessage,
        }{ .chat_id = chat_id, .message = outMessage(message.*) });
    }

    fn messagesChanged(context: ?*anyopaque, chat_id: []const u8) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        d.emit(struct { type: []const u8 = "messages_changed", chat_id: []const u8 }{ .chat_id = chat_id });
    }

    fn chatListChanged(context: ?*anyopaque) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        d.emit(struct { type: []const u8 = "chat_list_changed" }{});
    }

    fn chatClosed(context: ?*anyopaque, chat_id: []const u8) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        d.emit(struct { type: []const u8 = "chat_closed", chat_id: []const u8 }{ .chat_id = chat_id });
    }

    fn chatRemoved(context: ?*anyopaque, chat_id: []const u8, reason: []const u8) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        d.emit(struct {
            type: []const u8 = "chat_removed",
            chat_id: []const u8,
            reason: []const u8,
        }{ .chat_id = chat_id, .reason = reason });
    }

    fn wsEventCallback(context: ?*anyopaque, delivery: *ws.Delivery) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        if (d.quitting) return;
        switch (delivery.event) {
            .connected => d.controller.onWsConnected(),
            .ping => d.controller.onWsPing(),
            .push => |event| d.controller.onWsPush(event),
            .skipped => |kind| d.controller.onWsSkipped(kind),
            .closed => |info| d.controller.onWsClosed(info),
        }
    }

    fn openCompletion(context: ?*anyopaque, outcome: controller.OpenChatOutcome) void {
        const open: *OpenRequestContext = @ptrCast(@alignCast(context.?));
        const d = open.driver;
        switch (outcome) {
            .success => |value| d.emit(struct {
                type: []const u8 = "open_result",
                id: ?[]const u8 = null,
                ok: bool = true,
                chat: OutChat,
                message: OutMessage,
            }{ .id = open.request_id, .chat = outChat(value.chat), .message = outMessage(value.message) }),
            .failure => |info| d.emit(struct {
                type: []const u8 = "open_result",
                id: ?[]const u8 = null,
                ok: bool = false,
                @"error": ?OutError = null,
            }{ .id = open.request_id, .@"error" = mapError(info) }),
        }
        if (open.request_id) |id| allocator.free(id);
        allocator.destroy(open);
    }

    fn inputCallback(data: ?*anyopaque) callconv(.c) c_int {
        const input: *OwnedInput = @ptrCast(@alignCast(data.?));
        const d = input.driver;
        if (input.line) |line| {
            handleCommandLine(d, line);
            allocator.free(line);
        } else {
            d.requestQuit();
        }
        allocator.destroy(input);
        return 0;
    }

    fn inputThread(d: *Driver) void {
        var buffer: [4096]u8 = undefined;
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(allocator);
        while (true) {
            const rc = std.c.read(0, &buffer, buffer.len);
            if (rc <= 0) break;
            const chunk = buffer[0..@intCast(rc)];
            pending.appendSlice(allocator, chunk) catch break;
            var consumed: usize = 0;
            while (true) {
                const rest = pending.items[consumed..];
                const newline = std.mem.indexOfScalar(u8, rest, '\n') orelse break;
                const line = allocator.dupe(u8, std.mem.trimEnd(u8, rest[0..newline], "\r")) catch break;
                consumed += newline + 1;
                postInput(d, line);
            }
            if (consumed > 0) {
                const remaining = pending.items.len - consumed;
                if (remaining > 0) {
                    std.mem.copyForwards(u8, pending.items[0..remaining], pending.items[consumed..]);
                }
                pending.shrinkRetainingCapacity(remaining);
            }
            if (pending.items.len > 64 * 1024) break;
        }
        if (pending.items.len > 0) {
            const line = allocator.dupe(u8, std.mem.trimEnd(u8, pending.items, "\r\n")) catch null;
            if (line) |owned| postInput(d, owned);
        }
        postInput(d, null);
    }

    fn postInput(d: *Driver, line: ?[]u8) void {
        const owned = allocator.create(OwnedInput) catch return;
        owned.* = .{ .driver = d, .line = line };
        glib.MainContext.invokeFull(
            glib.MainContext.default(),
            glib.PRIORITY_DEFAULT,
            inputCallback,
            owned,
            null,
        );
    }

    fn requestQuit(self: *Driver) void {
        if (self.quitting) return;
        self.quitting = true;
        glib.MainLoop.quit(self.loop);
    }

    fn emitStatus(self: *Driver, request_id: ?[]const u8) void {
        var chats = self.store.listChats(allocator) catch return;
        defer chats.deinit();
        const counts = self.store.outboxCounts() catch store.OutboxCounts{};
        const out_chats = allocator.alloc(OutChat, chats.items.len) catch return;
        defer allocator.free(out_chats);
        for (chats.items, 0..) |chat, index| out_chats[index] = outChat(chat);
        self.emit(struct {
            type: []const u8 = "status",
            id: ?[]const u8 = null,
            state: []const u8,
            catching_up: bool,
            last_sync_at: ?i64 = null,
            last_error: ?OutError = null,
            outbox_pending: u32,
            outbox_failed: u32,
            paused_message: i64,
            paused_close: i64,
            chats: []const OutChat,
        }{
            .id = request_id,
            .state = self.controller.connectionState().text(),
            .catching_up = self.controller.isCatchingUp(),
            .last_sync_at = self.controller.lastSyncAt(),
            .last_error = mapError(self.controller.lastError()),
            .outbox_pending = counts.pending,
            .outbox_failed = counts.failed,
            .paused_message = self.controller.pausedUntil(.message),
            .paused_close = self.controller.pausedUntil(.close),
            .chats = out_chats,
        });
    }

    fn emitChats(self: *Driver, request_id: ?[]const u8) void {
        var chats = self.store.listChats(allocator) catch return;
        defer chats.deinit();
        const out_chats = allocator.alloc(OutChat, chats.items.len) catch return;
        defer allocator.free(out_chats);
        for (chats.items, 0..) |chat, index| out_chats[index] = outChat(chat);
        self.emit(struct {
            type: []const u8 = "chats",
            id: ?[]const u8 = null,
            chats: []const OutChat,
        }{ .id = request_id, .chats = out_chats });
    }

    fn emitMessages(self: *Driver, request_id: ?[]const u8, chat_id: []const u8, after: ?[]const u8, limit: u32) void {
        var messages = self.store.listMessages(allocator, chat_id, after, limit) catch return;
        defer messages.deinit();
        const out_messages = allocator.alloc(OutMessage, messages.items.len) catch return;
        defer allocator.free(out_messages);
        for (messages.items, 0..) |message, index| out_messages[index] = outMessage(message);
        self.emit(struct {
            type: []const u8 = "messages",
            id: ?[]const u8 = null,
            chat_id: []const u8,
            messages: []const OutMessage,
        }{ .id = request_id, .chat_id = chat_id, .messages = out_messages });
    }

    fn emitOutbox(self: *Driver, request_id: ?[]const u8) void {
        var list = self.store.listOutbox(allocator) catch return;
        defer list.deinit();
        const out_items = allocator.alloc(OutOutbox, list.items.len) catch return;
        defer allocator.free(out_items);
        for (list.items, 0..) |item, index| {
            out_items[index] = .{
                .client_msg_id = item.client_msg_id,
                .kind = @tagName(item.kind),
                .chat_id = item.chat_id,
                .body = item.body,
                .attachment_ids_json = item.attachment_ids_json,
                .state = @tagName(item.state),
                .attempts = item.attempts,
                .next_attempt_at = item.next_attempt_at,
                .last_error_code = item.last_error_code,
                .last_error_message = item.last_error_message,
                .created_at = item.created_at,
            };
        }
        self.emit(struct {
            type: []const u8 = "outbox",
            id: ?[]const u8 = null,
            items: []const OutOutbox,
        }{ .id = request_id, .items = out_items });
    }

    fn emitAction(self: *Driver, request_id: ?[]const u8, outcome: controller.ActionOutcome) void {
        switch (outcome) {
            .ok => self.emit(struct {
                type: []const u8 = "action_result",
                id: ?[]const u8 = null,
                ok: bool = true,
                @"error": ?OutError = null,
            }{ .id = request_id }),
            .failure => |info| self.emit(struct {
                type: []const u8 = "action_result",
                id: ?[]const u8 = null,
                ok: bool = false,
                @"error": ?OutError = null,
            }{ .id = request_id, .@"error" = mapError(info) }),
        }
    }
};

fn handleCommandLine(d: *Driver, line: []const u8) void {
    if (std.mem.trim(u8, line, " \t\r\n").len == 0) return;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const command = std.json.parseFromSliceLeaky(Command, a, line, .{
        .ignore_unknown_fields = true,
        .max_value_len = 64 * 1024,
    }) catch {
        d.emit(struct { type: []const u8 = "error", message: []const u8 = "invalid command" }{});
        return;
    };
    const request_id = if (command.id) |id| a.dupe(u8, id) catch null else null;

    if (std.mem.eql(u8, command.cmd, "status")) {
        d.emitStatus(request_id);
    } else if (std.mem.eql(u8, command.cmd, "chats")) {
        d.emitChats(request_id);
    } else if (std.mem.eql(u8, command.cmd, "messages")) {
        const chat_id = command.chat_id orelse return;
        d.emitMessages(request_id, chat_id, command.after, command.limit orelse 0);
    } else if (std.mem.eql(u8, command.cmd, "outbox")) {
        d.emitOutbox(request_id);
    } else if (std.mem.eql(u8, command.cmd, "open")) {
        const open = allocator.create(OpenRequestContext) catch return;
        const id_copy: ?[]u8 = if (request_id) |id| allocator.dupe(u8, id) catch null else null;
        open.* = .{ .driver = d, .request_id = id_copy };
        d.controller.openChat(
            command.subject orelse "",
            command.body orelse "",
            command.include_system_info,
            .{ .context = open, .function = Driver.openCompletion },
        );
    } else if (std.mem.eql(u8, command.cmd, "send")) {
        const chat_id = command.chat_id orelse return;
        var result = d.controller.sendMessage(
            allocator,
            chat_id,
            command.body orelse "",
            command.attachment_ids orelse &.{},
        ) catch return;
        defer result.deinit();
        switch (result.outcome) {
            .ok => |message| d.emit(struct {
                type: []const u8 = "send_result",
                id: ?[]const u8 = null,
                ok: bool = true,
                message: OutMessage,
                @"error": ?OutError = null,
            }{ .id = request_id, .message = outMessage(message) }),
            .failure => |info| d.emit(struct {
                type: []const u8 = "send_result",
                id: ?[]const u8 = null,
                ok: bool = false,
                @"error": ?OutError = null,
            }{ .id = request_id, .@"error" = mapError(info) }),
        }
    } else if (std.mem.eql(u8, command.cmd, "close")) {
        const chat_id = command.chat_id orelse return;
        var result = d.controller.closeChat(allocator, chat_id) catch return;
        defer result.deinit();
        switch (result.outcome) {
            .ok => |chat| d.emit(struct {
                type: []const u8 = "close_result",
                id: ?[]const u8 = null,
                ok: bool = true,
                chat: OutChat,
                @"error": ?OutError = null,
            }{ .id = request_id, .chat = outChat(chat) }),
            .failure => |info| d.emit(struct {
                type: []const u8 = "close_result",
                id: ?[]const u8 = null,
                ok: bool = false,
                @"error": ?OutError = null,
            }{ .id = request_id, .@"error" = mapError(info) }),
        }
    } else if (std.mem.eql(u8, command.cmd, "retry")) {
        const chat_id = command.chat_id orelse return;
        const client_msg_id = command.client_msg_id orelse return;
        d.emitAction(request_id, d.controller.retryOutboxItem(chat_id, client_msg_id));
    } else if (std.mem.eql(u8, command.cmd, "discard")) {
        const chat_id = command.chat_id orelse return;
        const client_msg_id = command.client_msg_id orelse return;
        d.emitAction(request_id, d.controller.discardOutboxItem(chat_id, client_msg_id));
    } else if (std.mem.eql(u8, command.cmd, "refresh")) {
        d.emitAction(request_id, d.controller.refresh());
    } else if (std.mem.eql(u8, command.cmd, "register")) {
        d.emitAction(request_id, d.controller.requestRegister());
    } else if (std.mem.eql(u8, command.cmd, "quit")) {
        d.requestQuit();
    } else {
        d.emit(struct { type: []const u8 = "error", message: []const u8 = "unknown command" }{});
    }
}

fn run(init: std.process.Init, raw_args: []const []const u8) !void {
    const args = parseArgs(raw_args) catch usageFail("invalid arguments");
    const api_url = args.api_url orelse usageFail("--api-url is required");
    const ws_url = args.ws_url orelse usageFail("--ws-url is required");
    const machine_text = args.machine_id orelse usageFail("--machine-id is required");
    const seed_hex = args.seed_hex orelse usageFail("--seed-hex is required");
    const state_dir_path = args.state_dir orelse usageFail("--state-dir is required");

    const machine_id = signing.normalizeMachineId(machine_text) catch usageFail("invalid machine id");
    const seed = decodeHex32(seed_hex) catch usageFail("invalid seed hex");
    const secret: ?[]const u8 = if (args.attestation_secret_file) |path|
        api.loadAttestationSecret(init.io, allocator, path) catch usageFail("invalid attestation secret file")
    else
        null;

    try paths.ensureStateDir(init.io, state_dir_path);
    const state_dir = if (std.fs.path.isAbsolute(state_dir_path))
        try std.Io.Dir.openDirAbsolute(init.io, state_dir_path, .{})
    else
        try std.Io.Dir.cwd().openDir(init.io, state_dir_path, .{});
    defer state_dir.close(init.io);

    const db_path = try std.fs.path.join(allocator, &.{ state_dir_path, paths.state_db_file });
    defer allocator.free(db_path);
    var db = try store.Store.open(init.io, allocator, db_path);
    errdefer db.deinit();

    var id = try identity.initialIdentity(machine_id, seed, args.app_version);
    if (args.pre_registered) try id.setRegisteredAt("2026-12-17T12:00:00Z");

    const credentials = try api.credentialsFromSeed(machine_id, seed, args.app_version, secret);
    const key_pair = try signing.keyPairFromSeed(seed);

    var timeouts: api.Timeouts = .{};
    if (args.timeout_ms) |value| timeouts.total_ms = value;
    if (args.connect_timeout_ms) |value| timeouts.connect_ms = value;

    const loop = glib.MainLoop.new(null, 0);
    errdefer loop.unref();

    var d: Driver = undefined;
    d.io = init.io;
    d.loop = loop;
    d.state_dir_path = try allocator.dupe(u8, state_dir_path);
    errdefer allocator.free(d.state_dir_path);
    d.state_dir = state_dir;
    d.store = db;
    d.identity = id;
    d.api_base = api_url;
    d.ws_url = ws_url;
    d.allow_insecure_http = args.allow_insecure_http;
    d.timer_ids = @splat(0);
    d.quitting = false;
    d.api_worker = try api.Worker.init(.{
        .api_base = api_url,
        .allow_insecure_http = args.allow_insecure_http,
        .credentials = credentials,
        .timeouts = timeouts,
    });
    errdefer d.api_worker.deinit();
    d.ws_worker = try ws.WsWorker.init(.{
        .allow_insecure_http = args.allow_insecure_http,
        .ping_interval_ms = args.ping_interval_ms orelse ws.default_ping_interval_ms,
        .completion = .{ .context = &d, .function = Driver.wsEventCallback },
    });
    errdefer d.ws_worker.deinit();

    const host = controller.Host{
        .context = &d,
        .now_unix = Driver.nowUnix,
        .jitter_sample = Driver.jitterSample,
        .new_nonce = Driver.newNonce,
        .submit_api = Driver.submitApi,
        .ws_connect = Driver.wsConnect,
        .ws_cancel = Driver.wsCancel,
        .arm_timer = Driver.armTimer,
        .cancel_timer = Driver.cancelTimer,
        .persist_identity = Driver.persistIdentity,
        .log_event = Driver.logEvent,
        .system_info = Driver.systemInfo,
        .listener = .{
            .state_changed = Driver.stateChanged,
            .message_received = Driver.messageReceived,
            .messages_changed = Driver.messagesChanged,
            .chat_list_changed = Driver.chatListChanged,
            .chat_closed = Driver.chatClosed,
            .chat_removed = Driver.chatRemoved,
        },
    };
    const rollover_min = args.rollover_ms orelse controller.default_rollover_min_ms;
    const rollover_max = args.rollover_ms orelse controller.default_rollover_max_ms;
    d.controller = try controller.Controller.init(allocator, &d.store, &d.identity, .{
        .ws_url = ws_url,
        .allow_insecure_http = args.allow_insecure_http,
        .key_pair = key_pair,
        .rollover_min_ms = rollover_min,
        .rollover_max_ms = rollover_max,
        .host = host,
    });
    errdefer d.controller.deinit();

    try d.api_worker.start();
    try d.ws_worker.start();

    const input_thread = try std.Thread.spawn(.{}, Driver.inputThread, .{&d});
    _ = input_thread;

    d.controller.start() catch {};
    d.emit(struct { type: []const u8 = "ready" }{});
    glib.MainLoop.run(loop);

    d.quitting = true;
    d.controller.stop();
    d.ws_worker.stop();
    d.api_worker.stop();
    while (glib.MainContext.pending(null) != 0) {
        _ = glib.MainContext.iteration(null, 0);
    }
    d.controller.deinit();
    d.ws_worker.deinit();
    d.api_worker.deinit();
    d.store.deinit();
    allocator.free(d.state_dir_path);
    loop.unref();
}

pub fn main(init: std.process.Init) void {
    const raw_args = init.minimal.args.toSlice(init.arena.allocator()) catch std.process.exit(2);
    run(init, raw_args[1..]) catch |err| {
        glib.printerr("controller-driver: %s\n", @errorName(err).ptr);
        std.process.exit(1);
    };
}
