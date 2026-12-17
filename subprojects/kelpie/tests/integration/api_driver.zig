//! Headless test driver for the offline API integration harness.
//! Exercises the real Worker/queue/GLib main-loop callback path and libcurl
//! transport against tests/integration/fake_kelpie.py. Test-only: not installed.

const std = @import("std");
const glib = @import("glib2");
const api = @import("api");
const wire = @import("wire");
const signing = @import("signing");
const build_options = @import("build_options");

const usage =
    "usage: kelpie-api-driver COMMAND --api-url URL --machine-id HEX --seed-hex HEX [options]\n";

const Args = struct {
    command: ?[]const u8 = null,
    api_url: ?[]const u8 = null,
    machine_id: ?[]const u8 = null,
    seed_hex: ?[]const u8 = null,
    app_version: []const u8 = build_options.app_version,
    attestation_secret_file: ?[]const u8 = null,
    allow_insecure_http: bool = false,
    timeout_ms: ?u32 = null,
    connect_timeout_ms: ?u32 = null,
    subject: ?[]const u8 = null,
    message: ?[]const u8 = null,
    client_msg_id: ?[]const u8 = null,
    include_system_info: bool = false,
    chat_id: ?[]const u8 = null,
    after: ?[]const u8 = null,
    limit: ?u32 = null,
    body: ?[]const u8 = null,
    filename: ?[]const u8 = null,
    size_bytes: ?u64 = null,
    content_type: ?[]const u8 = null,
    attachment_id: ?[]const u8 = null,
    attachment_ids: std.ArrayList([]const u8) = .empty,
};

fn failUsage(message: []const u8) noreturn {
    var buffer: [1024]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&buffer, "{s}\n", .{message}, 0)) |text| {
        glib.printerr("%s", text.ptr);
    } else |_| {
        const fallback: [:0]const u8 = "usage error\n";
        glib.printerr("%s", fallback.ptr);
    }
    std.process.exit(2);
}

fn requireValue(args: []const []const u8, index: *usize) []const u8 {
    if (index.* + 1 >= args.len) failUsage("missing option value");
    index.* += 1;
    return args[index.*];
}

fn parseArgs(allocator: std.mem.Allocator, raw: []const []const u8) !Args {
    var parsed: Args = .{};
    var index: usize = 0;
    while (index < raw.len) : (index += 1) {
        const arg = raw[index];
        if (std.mem.eql(u8, arg, "--api-url")) {
            parsed.api_url = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--machine-id")) {
            parsed.machine_id = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--seed-hex")) {
            parsed.seed_hex = requireValue(raw, &index);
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
        } else if (std.mem.eql(u8, arg, "--subject")) {
            parsed.subject = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--message")) {
            parsed.message = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--client-msg-id")) {
            parsed.client_msg_id = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--include-system-info")) {
            parsed.include_system_info = true;
        } else if (std.mem.eql(u8, arg, "--chat-id")) {
            parsed.chat_id = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--after")) {
            parsed.after = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--limit")) {
            parsed.limit = try std.fmt.parseInt(u32, requireValue(raw, &index), 10);
        } else if (std.mem.eql(u8, arg, "--body")) {
            parsed.body = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--filename")) {
            parsed.filename = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--size-bytes")) {
            parsed.size_bytes = try std.fmt.parseInt(u64, requireValue(raw, &index), 10);
        } else if (std.mem.eql(u8, arg, "--content-type")) {
            parsed.content_type = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--attachment-id")) {
            const value = requireValue(raw, &index);
            parsed.attachment_id = value;
            try parsed.attachment_ids.append(allocator, value);
        } else if (!std.mem.startsWith(u8, arg, "--")) {
            if (parsed.command != null) failUsage("only one command may be given");
            parsed.command = arg;
        } else {
            failUsage("unknown option");
        }
    }
    return parsed;
}

fn decodeHex32(hex: []const u8) ![32]u8 {
    if (hex.len != 64) return error.InvalidSeed;
    var out: [32]u8 = undefined;
    for (0..32) |index| {
        const pair = hex[index * 2 ..][0..2];
        out[index] = std.fmt.parseInt(u8, pair, 16) catch return error.InvalidSeed;
    }
    return out;
}

fn buildJob(args: *const Args) !api.Job {
    const command = args.command orelse failUsage(usage);
    if (std.mem.eql(u8, command, "healthz")) return .healthz;
    if (std.mem.eql(u8, command, "register")) return .register;
    if (std.mem.eql(u8, command, "list-chats")) return .list_chats;
    if (std.mem.eql(u8, command, "create-chat")) {
        return .{ .create_chat = .{
            .subject = args.subject orelse failUsage("create-chat requires --subject"),
            .message = args.message orelse failUsage("create-chat requires --message"),
            .client_msg_id = args.client_msg_id orelse failUsage("create-chat requires --client-msg-id"),
            .system_info = if (args.include_system_info) .{
                .os_version = "Devario OS 1.4.2",
                .kernel = "6.12.3-test",
                .app_version = args.app_version,
            } else null,
        } };
    }
    if (std.mem.eql(u8, command, "get-messages")) {
        return .{ .get_messages = .{
            .chat_id = args.chat_id orelse failUsage("get-messages requires --chat-id"),
            .after = args.after,
            .limit = args.limit,
        } };
    }
    if (std.mem.eql(u8, command, "send-message")) {
        return .{ .send_message = .{
            .chat_id = args.chat_id orelse failUsage("send-message requires --chat-id"),
            .body = args.body orelse failUsage("send-message requires --body"),
            .client_msg_id = args.client_msg_id orelse failUsage("send-message requires --client-msg-id"),
            .attachment_ids = args.attachment_ids.items,
        } };
    }
    if (std.mem.eql(u8, command, "close-chat")) {
        return .{ .close_chat = .{ .chat_id = args.chat_id orelse failUsage("close-chat requires --chat-id") } };
    }
    if (std.mem.eql(u8, command, "create-attachment")) {
        return .{ .create_attachment = .{
            .chat_id = args.chat_id orelse failUsage("create-attachment requires --chat-id"),
            .filename = args.filename orelse failUsage("create-attachment requires --filename"),
            .size_bytes = args.size_bytes orelse failUsage("create-attachment requires --size-bytes"),
            .content_type = args.content_type orelse failUsage("create-attachment requires --content-type"),
        } };
    }
    if (std.mem.eql(u8, command, "attachment-url")) {
        return .{ .attachment_url = .{
            .chat_id = args.chat_id orelse failUsage("attachment-url requires --chat-id"),
            .attachment_id = args.attachment_id orelse failUsage("attachment-url requires --attachment-id"),
        } };
    }
    failUsage("unknown command");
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
    };
}

fn mapChats(allocator: std.mem.Allocator, chats: []const wire.Chat) ![]OutChat {
    const out = try allocator.alloc(OutChat, chats.len);
    for (chats, 0..) |chat, index| out[index] = outChat(chat);
    return out;
}

fn mapMessages(allocator: std.mem.Allocator, messages: []const wire.Message) ![]OutMessage {
    const out = try allocator.alloc(OutMessage, messages.len);
    for (messages, 0..) |message, index| out[index] = outMessage(message);
    return out;
}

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
    attachments: []const wire.Attachment,
    created_at: []const u8,
    client_msg_id: ?[]const u8,
    state: []const u8,
};

const ChatListOut = struct { chats: []OutChat };
const CreateChatOut = struct { chat: OutChat, message: OutMessage, deduplicated: bool };
const GetMessagesOut = struct { chat_id: []const u8, messages: []OutMessage, has_more: bool };
const SendMessageOut = struct { message: OutMessage, deduplicated: bool };
const CloseChatOut = struct { chat: OutChat };

const OutcomeOut = struct {
    healthz: ?wire.HealthStatus = null,
    register: ?wire.RegisterResponse = null,
    list_chats: ?ChatListOut = null,
    create_chat: ?CreateChatOut = null,
    get_messages: ?GetMessagesOut = null,
    send_message: ?SendMessageOut = null,
    close_chat: ?CloseChatOut = null,
    create_attachment: ?wire.AttachmentCreatedResponse = null,
    attachment_url: ?wire.AttachmentUrlResponse = null,
};

const FailureOut = struct {
    code: []const u8,
    message: []const u8,
    retry_after: ?u32 = null,
    server_time: ?i64 = null,
    http_status: u16,
    kind: []const u8,
    create_retry_safe: bool,
};

const Output = struct {
    ok: bool,
    result: ?OutcomeOut = null,
    @"error": ?FailureOut = null,
    clock_offset_seconds: i64,
    clock_offset_updated: bool,
};

fn makeOutput(allocator: std.mem.Allocator, result: *const api.Result) !Output {
    if (result.outcome == .failure) {
        const failure = result.outcome.failure;
        return .{
            .ok = false,
            .@"error" = .{
                .code = failure.error_info.code,
                .message = failure.error_info.message,
                .retry_after = failure.error_info.retry_after,
                .server_time = failure.error_info.server_time,
                .http_status = failure.http_status,
                .kind = @tagName(failure.kind),
                .create_retry_safe = failure.create_retry_safe,
            },
            .clock_offset_seconds = result.clock_offset_seconds,
            .clock_offset_updated = result.clock_offset_updated,
        };
    }
    var outcome_out: OutcomeOut = .{};
    switch (result.outcome) {
        .failure => unreachable,
        .healthz => |value| outcome_out.healthz = value,
        .register => |value| outcome_out.register = value,
        .list_chats => |value| outcome_out.list_chats = .{ .chats = try mapChats(allocator, value.chats) },
        .create_chat => |value| outcome_out.create_chat = .{
            .chat = outChat(value.chat),
            .message = outMessage(value.message),
            .deduplicated = value.deduplicated,
        },
        .get_messages => |value| outcome_out.get_messages = .{
            .chat_id = value.chat_id,
            .messages = try mapMessages(allocator, value.messages),
            .has_more = value.has_more,
        },
        .send_message => |value| outcome_out.send_message = .{
            .message = outMessage(value.message),
            .deduplicated = value.deduplicated,
        },
        .close_chat => |value| outcome_out.close_chat = .{ .chat = outChat(value.chat) },
        .create_attachment => |value| outcome_out.create_attachment = value,
        .attachment_url => |value| outcome_out.attachment_url = value,
    }
    return .{
        .ok = true,
        .result = outcome_out,
        .clock_offset_seconds = result.clock_offset_seconds,
        .clock_offset_updated = result.clock_offset_updated,
    };
}

const RunState = struct {
    loop: *glib.MainLoop,
    result: ?*api.Result = null,
};

fn onResult(context: ?*anyopaque, result: *api.Result) void {
    const state: *RunState = @ptrCast(@alignCast(context.?));
    state.result = result;
    state.loop.quit();
}

pub fn main(init: std.process.Init) void {
    const allocator = init.arena.allocator();
    const raw_args = init.minimal.args.toSlice(allocator) catch std.process.exit(2);
    var args = parseArgs(allocator, raw_args[1..]) catch failUsage("invalid numeric option");
    const api_url = args.api_url orelse failUsage("--api-url is required");
    const machine_text = args.machine_id orelse failUsage("--machine-id is required");
    const seed_hex = args.seed_hex orelse failUsage("--seed-hex is required");

    const machine_id = signing.normalizeMachineId(machine_text) catch failUsage("invalid machine id");
    const seed = decodeHex32(seed_hex) catch failUsage("invalid seed hex");
    const secret: ?[]const u8 = if (args.attestation_secret_file) |path|
        api.loadAttestationSecret(init.io, allocator, path) catch failUsage("invalid attestation secret file")
    else
        null;

    const credentials = api.credentialsFromSeed(machine_id, seed, args.app_version, secret) catch
        failUsage("invalid credentials");
    const job = buildJob(&args) catch failUsage("invalid command arguments");

    var timeouts: api.Timeouts = .{};
    if (args.timeout_ms) |value| timeouts.total_ms = value;
    if (args.connect_timeout_ms) |value| timeouts.connect_ms = value;

    var worker = api.Worker.init(.{
        .api_base = api_url,
        .allow_insecure_http = args.allow_insecure_http,
        .credentials = credentials,
        .timeouts = timeouts,
    }) catch failUsage("invalid worker configuration");
    worker.start() catch failUsage("could not start HTTP worker");

    const loop = glib.MainLoop.new(null, 0);
    var state = RunState{ .loop = loop };
    worker.submit(job, .interactive, .{ .context = &state, .function = onResult }) catch
        failUsage("could not queue request");
    loop.run();

    worker.stop();
    const result = state.result orelse failUsage("no result delivered");
    const output = makeOutput(allocator, result) catch failUsage("could not format result");
    const json = std.json.Stringify.valueAlloc(allocator, output, .{ .whitespace = .minified }) catch
        failUsage("could not format result JSON");
    const z = allocator.dupeSentinel(u8, json, 0) catch failUsage("out of memory");
    glib.print("%s\n", z.ptr);
    const failed = result.outcome == .failure;
    result.deinit();
    worker.deinit();
    std.process.exit(if (failed) 1 else 0);
}
