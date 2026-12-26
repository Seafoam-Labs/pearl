//! GTK-free view-model for the Kelpie app: state projection, event/intent
//! handling and error/banner copy. Pure Zig std + the shared wire model so
//! tests run without GTK, libpearl or daemon-only dependencies.
//!
//! Every state snapshot owns its strings in one arena. Mutations clone the
//! state into a fresh arena, apply the change, project the banner and then
//! atomically swap the arena, so no stale slice survives a transition.

const std = @import("std");
const wire = @import("wire");
const attachment_rules = @import("attachment_rules.zig");
const build_options = @import("build_options");

pub const Screen = enum { main, new_chat, settings };
pub const DaemonState = enum { unavailable, connecting, ready };

pub const BannerKind = enum { pending, failure };
pub const BannerAction = enum { none, retry, refresh, retry_registration, open_new_chat };

pub const Banner = struct {
    kind: BannerKind,
    title: []const u8,
    detail: []const u8 = "",
    action: BannerAction = .none,
};

pub const PendingAttachment = struct {
    key: []const u8,
    name: []const u8,
    size_bytes: u64,
    content_type: []const u8,
    attachment_id: []const u8 = "",
    uploaded: bool = false,
    uploading: bool = false,
    failed: bool = false,
    progress: u8 = 0,
    error_message: []const u8 = "",
};

pub const Composer = struct {
    draft: []const u8 = "",
    char_count: usize = 0,
    attachments: []PendingAttachment = &.{},
    uploading: bool = false,
    notice: []const u8 = "",
};

pub const NewChat = struct {
    subject: []const u8 = "",
    body: []const u8 = "",
    include_system_info: bool = false,
    busy: bool = false,
    @"error": ?wire.ErrorInfo = null,
};

pub const Prefs = struct {
    diagnostics_default: bool = false,
};

pub const PersistedPrefs = struct {
    notice_acknowledged: bool = false,
    diagnostics_default: bool = false,
};

pub const CallKind = enum {
    unknown,
    status,
    register,
    refresh,
    list_chats,
    get_messages,
    sync_chat,
    send_message,
    retry_outbox,
    discard_outbox,
    close_chat,
    open_chat,
    create_attachment,
    get_attachment_url,
};

pub const TransientError = struct {
    call: CallKind,
    info: wire.ErrorInfo,
};

pub const Toast = struct {
    text: []const u8,
};

pub const State = struct {
    screen: Screen = .main,
    daemon: DaemonState = .connecting,
    status: ?wire.Status = null,
    /// Latest connection state from `ConnectionStateChanged` or `Status`,
    /// available even before the first `GetStatus` reply arrives.
    connection: ?wire.ConnectionState = null,
    chats: []const wire.Chat = &.{},
    selected_chat_id: ?[]const u8 = null,
    messages: []wire.Message = &.{},
    composer: Composer = .{},
    banner: ?Banner = null,
    new_chat: NewChat = .{},
    notice_required: bool = true,
    notice_forced: bool = false,
    prefs: Prefs = .{},
    toast: ?[]const u8 = null,
    chats_dirty: bool = false,
    messages_dirty: bool = false,
    messages_pending: bool = false,
    initial_load_complete: bool = false,
    transient_error: ?TransientError = null,
    rate_limit_seconds: ?u32 = null,
    rate_limit_call: ?CallKind = null,
};

pub const MessageRow = wire.Message;
pub const ChatRow = wire.Chat;

pub const max_attachments = wire.max_attachments_per_message;
pub const max_message_chars = wire.max_message_chars;
pub const max_subject_chars = wire.max_subject_chars;
pub const max_attachment_bytes = wire.default_limits.max_attachment_bytes;
pub const reload_debounce_ms: u32 = 150;

pub const AttachmentError = error{
    TooManyAttachments,
    InvalidSize,
    InvalidContentType,
    InvalidName,
    DuplicateAttachment,
    NotFound,
    OutOfMemory,
};

pub const app_version = build_options.app_version;
pub const api_url = build_options.api_url;
pub const ws_url = build_options.ws_url;

// --------------------------------------------------------------- ownership

fn dupe(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return try a.dupe(u8, text);
}

fn dupeError(a: std.mem.Allocator, info: wire.ErrorInfo) !wire.ErrorInfo {
    return .{
        .code = try dupe(a, info.code),
        .message = try dupe(a, info.message),
        .retry_after = info.retry_after,
        .server_time = info.server_time,
    };
}

fn dupeAttachment(a: std.mem.Allocator, item: wire.Attachment) !wire.Attachment {
    return .{
        .id = try dupe(a, item.id),
        .name = try dupe(a, item.name),
        .size_bytes = item.size_bytes,
        .content_type = try dupe(a, item.content_type),
        .url = try dupe(a, item.url),
    };
}

fn dupeMessage(a: std.mem.Allocator, item: wire.Message) !wire.Message {
    const attachments = try a.alloc(wire.Attachment, item.attachments.len);
    for (item.attachments, 0..) |attachment, index| {
        attachments[index] = try dupeAttachment(a, attachment);
    }
    return .{
        .id = try dupe(a, item.id),
        .chat_id = try dupe(a, item.chat_id),
        .direction = item.direction,
        .author = try dupe(a, item.author),
        .body = try dupe(a, item.body),
        .attachments = attachments,
        .created_at = try dupe(a, item.created_at),
        .client_msg_id = if (item.client_msg_id) |value| try dupe(a, value) else null,
        .state = item.state,
        .@"error" = if (item.@"error") |value| try dupeError(a, value) else null,
    };
}

fn dupeChat(a: std.mem.Allocator, item: wire.Chat) !wire.Chat {
    return .{
        .chat_id = try dupe(a, item.chat_id),
        .subject = try dupe(a, item.subject),
        .status = item.status,
        .short_code = try dupe(a, item.short_code),
        .created_at = try dupe(a, item.created_at),
        .last_activity = try dupe(a, item.last_activity),
        .expires_at = try dupe(a, item.expires_at),
    };
}

fn dupeStatus(a: std.mem.Allocator, item: wire.Status) !wire.Status {
    return .{
        .version = item.version,
        .state = item.state,
        .device_id = try dupe(a, item.device_id),
        .registered_at = try dupe(a, item.registered_at),
        .app_version = try dupe(a, item.app_version),
        .last_error = if (item.last_error) |value| try dupeError(a, value) else null,
        .outbox = item.outbox,
        .limits = item.limits,
        .server_offset_seconds = item.server_offset_seconds,
        .sync = item.sync,
        .storage_bytes = item.storage_bytes,
        .api_base = try dupe(a, item.api_base),
        .ws_url = try dupe(a, item.ws_url),
        .open_chats = item.open_chats,
    };
}

fn dupeChatSlice(a: std.mem.Allocator, items: []const wire.Chat) ![]wire.Chat {
    const out = try a.alloc(wire.Chat, items.len);
    for (items, 0..) |item, index| out[index] = try dupeChat(a, item);
    return out;
}

fn dupeMessageSlice(a: std.mem.Allocator, items: []const wire.Message) ![]wire.Message {
    const out = try a.alloc(wire.Message, items.len);
    for (items, 0..) |item, index| out[index] = try dupeMessage(a, item);
    return out;
}

fn dupeAttachments(a: std.mem.Allocator, items: []const PendingAttachment) ![]PendingAttachment {
    const out = try a.alloc(PendingAttachment, items.len);
    for (items, 0..) |item, index| out[index] = .{
        .key = try dupe(a, item.key),
        .name = try dupe(a, item.name),
        .size_bytes = item.size_bytes,
        .content_type = try dupe(a, item.content_type),
        .attachment_id = try dupe(a, item.attachment_id),
        .uploaded = item.uploaded,
        .uploading = item.uploading,
        .failed = item.failed,
        .progress = item.progress,
        .error_message = try dupe(a, item.error_message),
    };
    return out;
}

fn dupeBanner(a: std.mem.Allocator, banner: Banner) !Banner {
    return .{
        .kind = banner.kind,
        .title = try dupe(a, banner.title),
        .detail = try dupe(a, banner.detail),
        .action = banner.action,
    };
}

fn cloneState(a: std.mem.Allocator, state: *const State) !State {
    var next = state.*;
    next.status = if (state.status) |value| try dupeStatus(a, value) else null;
    next.chats = try dupeChatSlice(a, state.chats);
    next.selected_chat_id = if (state.selected_chat_id) |value| try dupe(a, value) else null;
    next.messages = try dupeMessageSlice(a, state.messages);
    next.composer = .{
        .draft = try dupe(a, state.composer.draft),
        .char_count = state.composer.char_count,
        .attachments = try dupeAttachments(a, state.composer.attachments),
        .uploading = state.composer.uploading,
        .notice = try dupe(a, state.composer.notice),
    };
    next.banner = null;
    next.new_chat = .{
        .subject = try dupe(a, state.new_chat.subject),
        .body = try dupe(a, state.new_chat.body),
        .include_system_info = state.new_chat.include_system_info,
        .busy = state.new_chat.busy,
        .@"error" = if (state.new_chat.@"error") |value| try dupeError(a, value) else null,
    };
    next.toast = if (state.toast) |value| try dupe(a, value) else null;
    next.transient_error = if (state.transient_error) |value| .{
        .call = value.call,
        .info = try dupeError(a, value.info),
    } else null;
    return next;
}

fn optionalStrEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

// ---------------------------------------------------------------- ordering

fn parseIdNum(id: []const u8) ?u64 {
    if (id.len == 0) return null;
    return std.fmt.parseInt(u64, id, 10) catch null;
}

fn compareConfirmed(_: void, a: wire.Message, b: wire.Message) bool {
    const a_num = parseIdNum(a.id);
    const b_num = parseIdNum(b.id);
    if (a_num != null and b_num != null and a_num.? != b_num.?) return a_num.? < b_num.?;
    return std.mem.lessThan(u8, a.id, b.id);
}

fn comparePending(_: void, a: wire.Message, b: wire.Message) bool {
    if (!std.mem.eql(u8, a.created_at, b.created_at))
        return std.mem.lessThan(u8, a.created_at, b.created_at);
    if (a.client_msg_id != null and b.client_msg_id != null) {
        const order = std.mem.order(u8, a.client_msg_id.?, b.client_msg_id.?);
        if (order != .eq) return order == .lt;
    }
    return std.mem.lessThan(u8, a.body, b.body);
}

fn compareChats(_: void, a: wire.Chat, b: wire.Chat) bool {
    if (!std.mem.eql(u8, a.last_activity, b.last_activity))
        return std.mem.order(u8, a.last_activity, b.last_activity) == .gt;
    if (!std.mem.eql(u8, a.created_at, b.created_at))
        return std.mem.order(u8, a.created_at, b.created_at) == .gt;
    return std.mem.order(u8, a.chat_id, b.chat_id) == .lt;
}

fn sameClientId(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return false;
    return a.?.len != 0 and b.?.len != 0 and std.mem.eql(u8, a.?, b.?);
}

/// Deduplicate and order confirmed messages before pending/failed outbox rows.
/// A confirmed message with the same `client_msg_id` replaces a pending row.
fn normalizeMessages(a: std.mem.Allocator, items: []const wire.Message) ![]wire.Message {
    var confirmed: std.ArrayList(wire.Message) = .empty;
    defer confirmed.deinit(a);
    var pending: std.ArrayList(wire.Message) = .empty;
    defer pending.deinit(a);

    for (items) |item| {
        if (item.id.len == 0) {
            try pending.append(a, try dupeMessage(a, item));
        } else {
            try confirmed.append(a, try dupeMessage(a, item));
        }
    }

    // Dedupe confirmed by id (later occurrence wins).
    var confirmed_out: std.ArrayList(wire.Message) = .empty;
    defer confirmed_out.deinit(a);
    for (confirmed.items) |item| {
        var replaced = false;
        for (confirmed_out.items) |*existing| {
            if (std.mem.eql(u8, existing.id, item.id)) {
                existing.* = item;
                replaced = true;
                break;
            }
        }
        if (!replaced) try confirmed_out.append(a, item);
    }

    // Dedupe pending by client_msg_id, dropping rows whose confirmed
    // counterpart already arrived.
    var pending_out: std.ArrayList(wire.Message) = .empty;
    defer pending_out.deinit(a);
    for (pending.items) |item| {
        var confirmed_match = false;
        if (item.client_msg_id) |id| {
            for (confirmed_out.items) |confirmed_item| {
                if (sameClientId(confirmed_item.client_msg_id, id)) {
                    confirmed_match = true;
                    break;
                }
            }
        }
        if (confirmed_match) continue;
        var replaced = false;
        for (pending_out.items) |*existing| {
            if (item.client_msg_id != null and item.client_msg_id.?.len != 0 and
                sameClientId(existing.client_msg_id, item.client_msg_id))
            {
                existing.* = item;
                replaced = true;
                break;
            }
        }
        if (!replaced) try pending_out.append(a, item);
    }

    std.mem.sort(wire.Message, confirmed_out.items, {}, compareConfirmed);
    std.mem.sort(wire.Message, pending_out.items, {}, comparePending);

    const out = try a.alloc(wire.Message, confirmed_out.items.len + pending_out.items.len);
    @memcpy(out[0..confirmed_out.items.len], confirmed_out.items);
    @memcpy(out[confirmed_out.items.len..], pending_out.items);
    return out;
}

fn mergeMessages(
    a: std.mem.Allocator,
    existing: []const wire.Message,
    incoming: []const wire.Message,
) ![]wire.Message {
    const combined = try a.alloc(wire.Message, existing.len + incoming.len);
    @memcpy(combined[0..existing.len], existing);
    @memcpy(combined[existing.len..], incoming);
    return normalizeMessages(a, combined);
}

fn findChat(chats: []const wire.Chat, chat_id: []const u8) ?usize {
    for (chats, 0..) |chat, index| {
        if (std.mem.eql(u8, chat.chat_id, chat_id)) return index;
    }
    return null;
}

fn upsertChat(a: std.mem.Allocator, chats: *std.ArrayList(wire.Chat), chat: wire.Chat) !void {
    for (chats.items) |*item| {
        if (std.mem.eql(u8, item.chat_id, chat.chat_id)) {
            item.* = try dupeChat(a, chat);
            return;
        }
    }
    try chats.append(a, try dupeChat(a, chat));
}

fn upsertChatClosed(chats: *std.ArrayList(wire.Chat), chat_id: []const u8) void {
    for (chats.items) |*item| {
        if (std.mem.eql(u8, item.chat_id, chat_id)) {
            item.status = .closed;
            return;
        }
    }
}

fn resetComposer(state: *State) void {
    state.composer = .{};
}

fn failPendingMessages(
    a: std.mem.Allocator,
    next: *State,
    chat_id: []const u8,
    code: []const u8,
    message: []const u8,
) !void {
    const messages = @constCast(next.messages);
    for (messages) |*item| {
        if (item.state != .pending) continue;
        if (!std.mem.eql(u8, item.chat_id, chat_id)) continue;
        item.state = .failed;
        item.@"error" = .{
            .code = try dupe(a, code),
            .message = try dupe(a, message),
        };
    }
}

// ------------------------------------------------------------------ banner

fn effectiveConnection(state: *const State) ?wire.ConnectionState {
    if (state.status) |status| return status.state;
    return state.connection;
}

pub const Copy = struct {
    title: []const u8,
    detail: []const u8 = "",
    action: BannerAction = .none,
};

pub fn callTitle(call: CallKind) []const u8 {
    return switch (call) {
        .unknown => "Support request failed",
        .status => "Could not read Kelpie status",
        .register => "Support registration failed",
        .refresh => "Could not refresh chats",
        .list_chats => "Could not load chats",
        .get_messages, .sync_chat => "Could not load messages",
        .send_message => "Message could not be sent",
        .retry_outbox, .discard_outbox => "Could not update the message",
        .close_chat => "Could not close the chat",
        .open_chat => "Could not open the chat",
        .create_attachment => "Attachment could not be added",
        .get_attachment_url => "Attachment could not be opened",
    };
}

/// Fixed copy/action mapping for a daemon or API error code (contract §7.3).
pub fn errorCopy(call: CallKind, info: wire.ErrorInfo) Copy {
    if (std.mem.eql(u8, info.code, "RATE_LIMITED")) return .{
        .title = "Rate limit reached",
        .detail = "Too many requests. Try again after the countdown.",
    };
    if (std.mem.eql(u8, info.code, "QUOTA_EXCEEDED")) return .{
        .title = "Open chat limit reached",
        .detail = "You can have up to 3 open chats. Close one before opening another.",
    };
    if (std.mem.eql(u8, info.code, "AMBIGUOUS_CREATE")) return .{
        .title = "Could not confirm that the chat was created.",
        .detail = "Refresh the chat list before trying again.",
        .action = .refresh,
    };
    if (std.mem.eql(u8, info.code, "CHAT_CLOSED")) return .{
        .title = "This chat is closed.",
        .detail = "Open a new chat to continue.",
        .action = .open_new_chat,
    };
    if (std.mem.eql(u8, info.code, "CHAT_EXPIRED")) return .{
        .title = "This chat is older than 30 days and is no longer available.",
        .detail = "Open a new chat to start another conversation.",
        .action = .open_new_chat,
    };
    if (std.mem.eql(u8, info.code, "UNKNOWN_CHAT")) return .{
        .title = "This chat is no longer available.",
        .detail = "Open a new chat to start another conversation.",
        .action = .open_new_chat,
    };
    if (std.mem.eql(u8, info.code, "UNKNOWN_ATTACHMENT") or
        std.mem.eql(u8, info.code, "ATTACHMENT_TOO_LARGE")) return attachmentErrorCopy(info.code);
    if (call == .create_attachment and std.mem.eql(u8, info.code, "INVALID_BODY")) {
        return .{
            .title = "Attachment could not be added",
            .detail = if (info.message.len != 0)
                info.message
            else
                "Choose another file and try again.",
        };
    }
    if (std.mem.eql(u8, info.code, "INVALID_BODY")) return .{
        .title = if (call == .open_chat) "Could not open the chat" else "Message could not be sent",
        .detail = if (info.message.len != 0) info.message else "Check the message and try again.",
    };
    if (std.mem.eql(u8, info.code, "OFFLINE")) {
        if (call == .open_chat) return .{
            .title = "Offline - could not open the chat.",
            .detail = "New chats require a connection. Try again when Kelpie is connected.",
        };
        return .{
            .title = "Offline - messages will send when the connection returns.",
            .detail = "Kelpie will reconnect automatically.",
        };
    }
    if (std.mem.eql(u8, info.code, "DEVICE_REVOKED")) return .{
        .title = "Support access for this device has been revoked.",
        .detail = "Contact the Seafoam Labs community through another channel.",
    };
    if (std.mem.eql(u8, info.code, "DEVICE_KEY_CONFLICT")) return .{
        .title = "Support identity conflict",
        .detail = "This machine already has a support identity. Previous chats are only available from the original installation.",
    };
    return .{
        .title = callTitle(call),
        .detail = if (info.message.len != 0) info.message else "Try again.",
    };
}

pub fn attachmentErrorCopy(code: []const u8) Copy {
    if (std.mem.eql(u8, code, "ATTACHMENT_TOO_LARGE")) return .{
        .title = "Attachment could not be added",
        .detail = "Attachments must be 10 MB or smaller and one of: text, log, CSV, JSON, zip/gzip/tar. Images, videos, and PDF are not supported.",
    };
    if (std.mem.eql(u8, code, "UNKNOWN_ATTACHMENT")) return .{
        .title = "Attachment no longer available",
        .detail = "The file is no longer available.",
    };
    return .{
        .title = "Attachment could not be added",
        .detail = "Choose another file and try again.",
    };
}

pub fn uploadDownloadCopy(failed: bool, expired: bool) Copy {
    if (expired) return .{
        .title = "Attachment expired",
        .detail = "The file is no longer available. Ask the community to upload it again.",
    };
    if (failed) return .{
        .title = "Attachment transfer failed",
        .detail = "Retry the transfer or choose the file again.",
    };
    return .{ .title = "" };
}

/// User-facing copy for a daemon error on the attachment download path.
pub fn downloadDaemonErrorCopy(code: []const u8) Copy {
    if (std.mem.eql(u8, code, "CHAT_EXPIRED") or std.mem.eql(u8, code, "UNKNOWN_CHAT"))
        return uploadDownloadCopy(false, true);
    if (std.mem.eql(u8, code, "UNKNOWN_ATTACHMENT"))
        return attachmentErrorCopy("UNKNOWN_ATTACHMENT");
    return uploadDownloadCopy(true, false);
}

pub fn rateLimitMinutes(seconds: u32) u32 {
    return @max(@as(u32, 1), (seconds + 59) / 60);
}

pub fn formatRateLimitDetail(buffer: []u8, seconds: u32) []const u8 {
    if (seconds == 0) return "You can try again now.";
    return std.fmt.bufPrint(buffer, "Try again in {d} min.", .{rateLimitMinutes(seconds)}) catch
        "Try again after the countdown.";
}

fn rateLimitTitle(a: std.mem.Allocator, seconds: u32) ![]const u8 {
    const minutes = rateLimitMinutes(seconds);
    return std.fmt.allocPrint(a, "Rate limit reached - messages will resume in {d} min.", .{minutes});
}

/// Countdown for the rate-limit banner timer: at least 1 s, at most 1 h.
/// Computed in u64 so an oversized daemon `Retry-After` cannot overflow.
pub fn rateLimitTimerMs(seconds: u32) u32 {
    const ms = @min(@as(u64, seconds) * 1000, 3600_000);
    return @intCast(@max(ms, 1000));
}

fn computeBanner(a: std.mem.Allocator, state: *const State) !?Banner {
    if (state.daemon == .unavailable) return .{
        .kind = .failure,
        .title = "Kelpie is not running",
        .detail = "Kelpie could not be started. Retry to start the support service.",
        .action = .retry,
    };
    if (state.daemon == .connecting and state.status == null and state.connection == null) return .{
        .kind = .pending,
        .title = "Connecting…",
        .detail = "Waiting for Kelpie to start.",
    };

    const connection = effectiveConnection(state);
    if (connection) |value| {
        if (value == .revoked) return .{
            .kind = .failure,
            .title = "Support access for this device has been revoked.",
            .detail = "Contact the Seafoam Labs community through another channel.",
        };
        if (value == .conflict) return .{
            .kind = .failure,
            .title = "Support identity conflict",
            .detail = "This machine already has a support identity. Previous chats are only available from the original installation.",
        };
        if (value == .unregistered) {
            if (state.status) |status| {
                if (status.last_error) |info| {
                    if (std.mem.eql(u8, info.code, "INVALID_BODY")) return .{
                        .kind = .failure,
                        .title = "Support registration was rejected",
                        .detail = "Kelpie did not accept this machine's registration details.",
                        .action = .retry_registration,
                    };
                    return .{
                        .kind = .pending,
                        .title = "Setting up support…",
                        .detail = if (info.message.len != 0) info.message else info.code,
                        .action = .retry_registration,
                    };
                }
            }
            return .{
                .kind = .pending,
                .title = "Setting up support…",
                .detail = "Registering this machine with Kelpie.",
            };
        }
        if (value == .offline) return .{
            .kind = .failure,
            .title = "Offline - messages will send when the connection returns.",
            .detail = if (state.status) |status|
                if (status.last_error) |info|
                    if (info.message.len != 0) info.message else ""
                else
                    ""
            else
                "",
        };
    }

    if (state.status) |status| {
        if (status.sync.catching_up) return .{
            .kind = .pending,
            .title = "Catching up…",
            .detail = "Fetching messages missed while offline.",
        };
    }
    if (connection) |value| {
        if (value == .connecting or value == .registered) return .{
            .kind = .pending,
            .title = "Connecting…",
            .detail = "Waiting for Kelpie to connect.",
        };
    }

    if (state.rate_limit_seconds) |seconds| {
        return .{
            .kind = .pending,
            .title = try rateLimitTitle(a, seconds),
            .detail = "Messages queued locally will send after the limit resets.",
        };
    }

    if (state.transient_error) |transient| {
        const copy = errorCopy(transient.call, transient.info);
        return .{
            .kind = .failure,
            .title = copy.title,
            .detail = copy.detail,
            .action = copy.action,
        };
    }

    return null;
}

fn clearCallError(next: *State, call: CallKind) void {
    if (next.transient_error) |transient| {
        if (transient.call == call) next.transient_error = null;
    }
    if (next.rate_limit_call) |rate_call| {
        if (rate_call == call) {
            next.rate_limit_seconds = null;
            next.rate_limit_call = null;
        }
    }
}

// ---------------------------------------------------------------- viewmodel

const Next = struct {
    arena: std.heap.ArenaAllocator,
    state: State,
};

pub const ViewModel = struct {
    base_allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    state: State = .{},
    chats_generation: u64 = 0,
    messages_generation: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) ViewModel {
        return .{
            .base_allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *ViewModel) void {
        self.arena.deinit();
    }

    fn begin(self: *ViewModel) !Next {
        var arena = std.heap.ArenaAllocator.init(self.base_allocator);
        errdefer arena.deinit();
        const next = try cloneState(arena.allocator(), &self.state);
        return .{ .arena = arena, .state = next };
    }

    fn finish(self: *ViewModel, next: *Next) !void {
        next.state.banner = try computeBanner(next.arena.allocator(), &next.state);
        const old_selected = self.state.selected_chat_id;
        const changed = !optionalStrEqual(old_selected, next.state.selected_chat_id);
        self.arena.deinit();
        self.arena = next.arena;
        self.state = next.state;
        if (changed) self.messages_generation +%= 1;
    }

    // ---------------------------------------------------- daemon lifecycle

    /// Mark the daemon as starting while a bus activation request is pending.
    pub fn daemonConnecting(self: *ViewModel) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.daemon = .connecting;
        next.state.transient_error = null;
        next.state.rate_limit_seconds = null;
        next.state.rate_limit_call = null;
        try self.finish(&next);
    }

    pub fn daemonUnavailable(self: *ViewModel) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.daemon = .unavailable;
        next.state.status = null;
        next.state.connection = null;
        next.state.chats = &.{};
        next.state.selected_chat_id = null;
        next.state.messages = &.{};
        next.state.chats_dirty = false;
        next.state.messages_dirty = false;
        next.state.initial_load_complete = false;
        next.state.transient_error = null;
        next.state.rate_limit_seconds = null;
        next.state.rate_limit_call = null;
        next.state.new_chat.busy = false;
        resetComposer(&next.state);
        self.chats_generation +%= 1;
        self.messages_generation +%= 1;
        try self.finish(&next);
    }

    pub fn daemonReady(self: *ViewModel) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.daemon = .ready;
        try self.finish(&next);
    }

    pub fn statusLoaded(self: *ViewModel, status: wire.Status) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        next.state.daemon = .ready;
        next.state.status = try dupeStatus(a, status);
        next.state.connection = status.state;
        next.state.initial_load_complete = status.state == .online and !status.sync.catching_up;
        clearCallError(&next.state, .status);
        try self.finish(&next);
    }

    pub fn connectionChanged(self: *ViewModel, connection: wire.ConnectionState) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.connection = connection;
        if (next.state.status) |*status| status.state = connection;
        if (connection == .revoked or connection == .conflict) {
            next.state.rate_limit_seconds = null;
            next.state.rate_limit_call = null;
        }
        try self.finish(&next);
    }

    // ----------------------------------------------------------- chat list

    pub fn beginChatsLoad(self: *ViewModel) u64 {
        self.chats_generation +%= 1;
        self.state.chats_dirty = false;
        return self.chats_generation;
    }

    pub fn chatsLoaded(self: *ViewModel, token: u64, chats: []const wire.Chat) !bool {
        if (token != self.chats_generation) return false;
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        const owned = try dupeChatSlice(a, chats);
        std.mem.sort(wire.Chat, owned, {}, compareChats);
        next.state.chats = owned;
        next.state.chats_dirty = false;

        const old_selected = next.state.selected_chat_id;
        if (next.state.selected_chat_id) |selected| {
            if (findChat(owned, selected) == null) {
                next.state.messages = &.{};
                if (owned.len != 0) {
                    next.state.selected_chat_id = try dupe(a, owned[0].chat_id);
                } else {
                    next.state.selected_chat_id = null;
                }
            }
        } else if (owned.len != 0) {
            next.state.selected_chat_id = try dupe(a, owned[0].chat_id);
        }
        if (!optionalStrEqual(old_selected, next.state.selected_chat_id)) resetComposer(&next.state);
        clearCallError(&next.state, .list_chats);
        try self.finish(&next);
        return true;
    }

    pub fn chatListChanged(self: *ViewModel) void {
        self.state.chats_dirty = true;
    }

    pub fn selectChat(self: *ViewModel, chat_id: []const u8) !u64 {
        if (findChat(self.state.chats, chat_id) == null) return error.UnknownChat;
        const same = if (self.state.selected_chat_id) |current|
            std.mem.eql(u8, current, chat_id)
        else
            false;
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        next.state.selected_chat_id = try dupe(a, chat_id);
        next.state.messages = &.{};
        next.state.messages_dirty = false;
        next.state.messages_pending = true;
        if (!same) resetComposer(&next.state);
        // finish bumps messages_generation when the selection changes,
        // invalidating any in-flight load for the previous chat.
        try self.finish(&next);
        return self.messages_generation;
    }

    pub fn chatRemoved(self: *ViewModel, chat_id: []const u8, reason: []const u8) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        var kept: std.ArrayList(wire.Chat) = .empty;
        defer kept.deinit(a);
        for (next.state.chats) |chat| {
            if (!std.mem.eql(u8, chat.chat_id, chat_id)) try kept.append(a, chat);
        }
        next.state.chats = try a.dupe(wire.Chat, kept.items);
        next.state.chats_dirty = true;
        if (std.mem.eql(u8, reason, "expired")) {
            next.state.toast = try dupe(a, "This chat is older than 30 days and is no longer available.");
        } else if (std.mem.eql(u8, reason, "unknown")) {
            next.state.toast = try dupe(a, "This chat is no longer available.");
        }
        var selection_removed = false;
        if (next.state.selected_chat_id) |selected| {
            if (std.mem.eql(u8, selected, chat_id)) {
                selection_removed = true;
                next.state.messages = &.{};
                next.state.messages_dirty = false;
                next.state.selected_chat_id = if (next.state.chats.len != 0)
                    try dupe(a, next.state.chats[0].chat_id)
                else
                    null;
            }
        }
        if (selection_removed) resetComposer(&next.state);
        try self.finish(&next);
    }

    // -------------------------------------------------------------- messages

    pub fn beginMessagesLoad(self: *ViewModel) ?u64 {
        if (self.state.selected_chat_id == null) return null;
        self.messages_generation +%= 1;
        self.state.messages_dirty = false;
        self.state.messages_pending = self.state.messages.len == 0;
        return self.messages_generation;
    }

    pub fn messagesFailed(self: *ViewModel, token: u64) !bool {
        if (token != self.messages_generation) return false;
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.messages_pending = false;
        try self.finish(&next);
        return true;
    }

    pub fn messagesLoaded(
        self: *ViewModel,
        chat_id: []const u8,
        token: u64,
        messages: []const wire.Message,
    ) !bool {
        if (token != self.messages_generation) return false;
        const selected = self.state.selected_chat_id orelse return false;
        if (!std.mem.eql(u8, selected, chat_id)) return false;
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        next.state.messages = try normalizeMessages(a, messages);
        next.state.messages_dirty = false;
        clearCallError(&next.state, .get_messages);
        next.state.messages_pending = false;
        try self.finish(&next);
        return true;
    }

    pub fn messagesChanged(self: *ViewModel, chat_id: []const u8) void {
        if (self.state.selected_chat_id) |selected| {
            if (std.mem.eql(u8, selected, chat_id)) self.state.messages_dirty = true;
        }
    }

    pub fn messageReceived(self: *ViewModel, message: wire.Message) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();

        // Update the chat's activity timestamp so the list reorders live.
        var chats: std.ArrayList(wire.Chat) = .empty;
        defer chats.deinit(a);
        try chats.appendSlice(a, next.state.chats);
        if (findChat(chats.items, message.chat_id)) |index| {
            if (std.mem.order(u8, message.created_at, chats.items[index].last_activity) == .gt) {
                chats.items[index].last_activity = try dupe(a, message.created_at);
            }
            std.mem.sort(wire.Chat, chats.items, {}, compareChats);
            next.state.chats = try a.dupe(wire.Chat, chats.items);
        } else {
            next.state.chats_dirty = true;
        }

        if (next.state.selected_chat_id) |selected| {
            if (std.mem.eql(u8, selected, message.chat_id)) {
                const incoming = [_]wire.Message{message};
                next.state.messages = try mergeMessages(a, next.state.messages, &incoming);
                next.state.messages_dirty = false;
            }
        }
        try self.finish(&next);
    }

    pub fn sendAccepted(self: *ViewModel, message: wire.Message) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        const outgoing = if (message.attachments.len == 0 and next.state.composer.attachments.len != 0) blk: {
            const items = try a.alloc(wire.Attachment, next.state.composer.attachments.len);
            for (next.state.composer.attachments, 0..) |attachment, index| {
                items[index] = .{
                    .id = attachment.attachment_id,
                    .name = attachment.name,
                    .size_bytes = attachment.size_bytes,
                    .content_type = attachment.content_type,
                    .url = "",
                };
            }
            break :blk items;
        } else message.attachments;
        if (next.state.selected_chat_id) |selected| {
            if (std.mem.eql(u8, selected, message.chat_id)) {
                var enriched = message;
                enriched.attachments = outgoing;
                const incoming = [_]wire.Message{enriched};
                next.state.messages = try mergeMessages(a, next.state.messages, &incoming);
                next.state.messages_dirty = false;
            }
        }
        next.state.composer.draft = "";
        next.state.composer.char_count = 0;
        next.state.composer.attachments = &.{};
        next.state.composer.uploading = false;
        next.state.composer.notice = "";
        clearCallError(&next.state, .send_message);
        try self.finish(&next);
    }

    pub fn chatClosed(self: *ViewModel, chat_id: []const u8) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        var chats: std.ArrayList(wire.Chat) = .empty;
        defer chats.deinit(a);
        try chats.appendSlice(a, next.state.chats);
        upsertChatClosed(&chats, chat_id);
        next.state.chats = try a.dupe(wire.Chat, chats.items);
        try failPendingMessages(a, &next.state, chat_id, "CHAT_CLOSED", "This chat is closed");
        if (next.state.selected_chat_id) |selected| {
            if (std.mem.eql(u8, selected, chat_id)) resetComposer(&next.state);
        }
        try self.finish(&next);
    }

    pub fn closeSucceeded(self: *ViewModel, chat: wire.Chat) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        var chats: std.ArrayList(wire.Chat) = .empty;
        defer chats.deinit(a);
        try chats.appendSlice(a, next.state.chats);
        var closed = chat;
        closed.status = .closed;
        try upsertChat(a, &chats, closed);
        std.mem.sort(wire.Chat, chats.items, {}, compareChats);
        next.state.chats = try a.dupe(wire.Chat, chats.items);
        try failPendingMessages(a, &next.state, closed.chat_id, "CHAT_CLOSED", "This chat is closed");
        if (next.state.selected_chat_id) |selected| {
            if (std.mem.eql(u8, selected, closed.chat_id)) resetComposer(&next.state);
        }
        clearCallError(&next.state, .close_chat);
        try self.finish(&next);
    }

    // ------------------------------------------------------------- calls

    pub fn callSucceeded(self: *ViewModel, call: CallKind) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        clearCallError(&next.state, call);
        if (call == .open_chat) {
            next.state.new_chat.busy = false;
            next.state.new_chat.@"error" = null;
        }
        try self.finish(&next);
    }

    pub fn callFailed(self: *ViewModel, call: CallKind, info: wire.ErrorInfo) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        const copied = try dupeError(a, info);

        if (call == .open_chat) {
            next.state.new_chat.busy = false;
            next.state.new_chat.@"error" = copied;
            if (std.mem.eql(u8, info.code, "DEVICE_REVOKED")) {
                next.state.connection = .revoked;
                if (next.state.status) |*status| status.state = .revoked;
            } else if (std.mem.eql(u8, info.code, "DEVICE_KEY_CONFLICT")) {
                next.state.connection = .conflict;
                if (next.state.status) |*status| status.state = .conflict;
            } else if (std.mem.eql(u8, info.code, "OFFLINE")) {
                next.state.connection = .offline;
                if (next.state.status) |*status| status.state = .offline;
            }
            try self.finish(&next);
            return;
        }

        if (std.mem.eql(u8, info.code, "DEVICE_REVOKED")) {
            next.state.connection = .revoked;
            if (next.state.status) |*status| status.state = .revoked;
            next.state.rate_limit_seconds = null;
            next.state.rate_limit_call = null;
            if (next.state.selected_chat_id) |selected| {
                try failPendingMessages(a, &next.state, selected, "DEVICE_REVOKED", "Support access for this device has been revoked.");
            }
        } else if (std.mem.eql(u8, info.code, "DEVICE_KEY_CONFLICT")) {
            next.state.connection = .conflict;
            if (next.state.status) |*status| status.state = .conflict;
        } else if (std.mem.eql(u8, info.code, "RATE_LIMITED")) {
            next.state.rate_limit_seconds = info.retry_after orelse 300;
            next.state.rate_limit_call = call;
        } else if (std.mem.eql(u8, info.code, "OFFLINE")) {
            next.state.connection = .offline;
            if (next.state.status) |*status| status.state = .offline;
        } else if (std.mem.eql(u8, info.code, "CHAT_EXPIRED") or std.mem.eql(u8, info.code, "UNKNOWN_CHAT")) {
            const expired = std.mem.eql(u8, info.code, "CHAT_EXPIRED");
            if (next.state.selected_chat_id) |selected| {
                var kept: std.ArrayList(wire.Chat) = .empty;
                defer kept.deinit(a);
                for (next.state.chats) |chat| {
                    if (!std.mem.eql(u8, chat.chat_id, selected)) try kept.append(a, chat);
                }
                next.state.chats = try a.dupe(wire.Chat, kept.items);
                next.state.chats_dirty = true;
                next.state.messages = &.{};
                next.state.selected_chat_id = if (next.state.chats.len != 0)
                    try dupe(a, next.state.chats[0].chat_id)
                else
                    null;
                resetComposer(&next.state);
                next.state.toast = try dupe(a, if (expired)
                    "This chat is older than 30 days and is no longer available."
                else
                    "This chat is no longer available.");
            }
        } else if (std.mem.eql(u8, info.code, "CHAT_CLOSED")) {
            if (next.state.selected_chat_id) |selected| {
                var chats: std.ArrayList(wire.Chat) = .empty;
                defer chats.deinit(a);
                try chats.appendSlice(a, next.state.chats);
                upsertChatClosed(&chats, selected);
                next.state.chats = try a.dupe(wire.Chat, chats.items);
                try failPendingMessages(a, &next.state, selected, "CHAT_CLOSED", "This chat is closed");
                resetComposer(&next.state);
            }
        } else {
            next.state.transient_error = .{ .call = call, .info = copied };
        }
        try self.finish(&next);
    }

    pub fn clearTransient(self: *ViewModel) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.transient_error = null;
        try self.finish(&next);
    }

    pub fn clearRateLimit(self: *ViewModel) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.rate_limit_seconds = null;
        next.state.rate_limit_call = null;
        try self.finish(&next);
    }

    pub fn clearToast(self: *ViewModel) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.toast = null;
        try self.finish(&next);
    }

    // ----------------------------------------------------------- new chat

    pub fn goNewChat(self: *ViewModel) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.screen = .new_chat;
        next.state.new_chat.@"error" = null;
        next.state.new_chat.include_system_info = next.state.prefs.diagnostics_default;
        next.state.notice_forced = false;
        try self.finish(&next);
    }

    pub fn goSettings(self: *ViewModel) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.screen = .settings;
        next.state.notice_forced = false;
        try self.finish(&next);
    }

    pub fn goMain(self: *ViewModel) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.screen = .main;
        next.state.notice_forced = false;
        try self.finish(&next);
    }

    /// Navigate to the new-chat page with the retention notice shown again
    /// even when first-run acknowledgement was already persisted.
    pub fn showRetentionNotice(self: *ViewModel) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.screen = .new_chat;
        next.state.notice_forced = true;
        next.state.new_chat.@"error" = null;
        next.state.new_chat.include_system_info = next.state.prefs.diagnostics_default;
        try self.finish(&next);
    }

    pub fn updateNewChatSubject(self: *ViewModel, text: []const u8) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        next.state.new_chat.subject = try dupe(a, text);
        next.state.new_chat.@"error" = null;
        try self.finish(&next);
    }

    pub fn updateNewChatBody(self: *ViewModel, text: []const u8) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        next.state.new_chat.body = try dupe(a, text);
        next.state.new_chat.@"error" = null;
        try self.finish(&next);
    }

    pub fn setIncludeSystemInfo(self: *ViewModel, enabled: bool) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.new_chat.include_system_info = enabled;
        try self.finish(&next);
    }

    pub fn startOpenChat(self: *ViewModel) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.new_chat.busy = true;
        next.state.new_chat.@"error" = null;
        try self.finish(&next);
    }

    pub fn openChatSucceeded(self: *ViewModel, chat: wire.Chat, message: wire.Message) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        var chats: std.ArrayList(wire.Chat) = .empty;
        defer chats.deinit(a);
        try chats.appendSlice(a, next.state.chats);
        try upsertChat(a, &chats, chat);
        std.mem.sort(wire.Chat, chats.items, {}, compareChats);
        next.state.chats = try a.dupe(wire.Chat, chats.items);
        next.state.selected_chat_id = try dupe(a, chat.chat_id);
        resetComposer(&next.state);
        const incoming = [_]wire.Message{message};
        next.state.messages = try mergeMessages(a, &.{}, &incoming);
        next.state.messages_dirty = false;
        next.state.screen = .main;
        next.state.new_chat = .{
            .subject = "",
            .body = "",
            .include_system_info = next.state.prefs.diagnostics_default,
            .busy = false,
            .@"error" = null,
        };
        next.state.notice_required = false;
        next.state.notice_forced = false;
        next.state.toast = try std.fmt.allocPrint(a, "Share this code with the community: {s}", .{chat.short_code});
        clearCallError(&next.state, .open_chat);
        try self.finish(&next);
    }

    pub fn newChatErrorBanner(state: *const State) ?Banner {
        const info = state.new_chat.@"error" orelse return null;
        const copy = errorCopy(.open_chat, info);
        return .{ .kind = .failure, .title = copy.title, .detail = copy.detail, .action = copy.action };
    }

    pub fn subjectValid(text: []const u8) bool {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const count = wire.codepointCount(trimmed) orelse return false;
        return count >= 1 and count <= max_subject_chars;
    }

    pub fn newChatBodyValid(text: []const u8) bool {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const count = wire.codepointCount(trimmed) orelse return false;
        return count >= 1 and count <= max_message_chars;
    }

    pub fn canOpenNewChat(state: *const State) bool {
        if (state.daemon != .ready) return false;
        if (state.screen != .new_chat) return false;
        if (state.new_chat.busy) return false;
        if (state.new_chat.@"error") |info| {
            if (std.mem.eql(u8, info.code, "RATE_LIMITED") and (info.retry_after orelse 0) > 0) return false;
        }
        const connection = effectiveConnection(state) orelse return false;
        if (connection != .online) return false;
        return subjectValid(state.new_chat.subject) and newChatBodyValid(state.new_chat.body);
    }

    /// Header action availability: opening a new chat requires an online
    /// connection; terminal and unregistered states keep it disabled.
    pub fn canStartNewChat(state: *const State) bool {
        if (state.daemon != .ready) return false;
        const connection = effectiveConnection(state) orelse return false;
        return connection == .online;
    }

    pub fn ackNotice(self: *ViewModel) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.notice_required = false;
        next.state.notice_forced = false;
        try self.finish(&next);
    }

    pub fn prefsLoaded(self: *ViewModel, persisted: PersistedPrefs) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.notice_required = !persisted.notice_acknowledged;
        if (persisted.notice_acknowledged) next.state.notice_forced = false;
        next.state.prefs.diagnostics_default = persisted.diagnostics_default;
        next.state.new_chat.include_system_info = persisted.diagnostics_default;
        try self.finish(&next);
    }

    pub fn setDiagnosticsDefault(self: *ViewModel, enabled: bool) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.prefs.diagnostics_default = enabled;
        try self.finish(&next);
    }

    /// Decrement the inline new-chat rate-limit countdown; returns whether a
    /// timer should stay armed for the next second.
    pub fn tickNewChatRateLimit(self: *ViewModel) !bool {
        const info = self.state.new_chat.@"error" orelse return false;
        if (!std.mem.eql(u8, info.code, "RATE_LIMITED")) return false;
        const remaining = info.retry_after orelse 0;
        if (remaining == 0) return false;
        var next = try self.begin();
        errdefer next.arena.deinit();
        if (next.state.new_chat.@"error") |*error_info| {
            error_info.retry_after = if (remaining > 1) remaining - 1 else 0;
        }
        try self.finish(&next);
        return remaining > 1;
    }

    // ----------------------------------------------------------- composer

    pub fn updateDraft(self: *ViewModel, text: []const u8) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        next.state.composer.draft = try dupe(a, text);
        next.state.composer.char_count = wire.codepointCount(text) orelse 0;
        try self.finish(&next);
    }

    pub fn setToast(self: *ViewModel, text: []const u8) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.toast = try dupe(next.arena.allocator(), text);
        try self.finish(&next);
    }

    pub fn setComposerNotice(self: *ViewModel, text: []const u8) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.composer.notice = try dupe(next.arena.allocator(), text);
        try self.finish(&next);
    }

    pub fn clearComposerNotice(self: *ViewModel) !void {
        if (self.state.composer.notice.len == 0) return;
        var next = try self.begin();
        errdefer next.arena.deinit();
        next.state.composer.notice = "";
        try self.finish(&next);
    }

    pub fn pendingAttachment(state: *const State, key: []const u8) ?PendingAttachment {
        for (state.composer.attachments) |item| {
            if (std.mem.eql(u8, item.key, key)) return item;
        }
        return null;
    }

    /// Build the ordered attachment-id list for SendMessage; only fully
    /// uploaded attachments with a daemon-issued id are eligible.
    pub fn uploadedAttachmentIds(self: *const ViewModel, allocator: std.mem.Allocator) ![][]const u8 {
        var count: usize = 0;
        for (self.state.composer.attachments) |item| {
            if (item.uploaded and !item.uploading and !item.failed and wire.validAttachmentId(item.attachment_id)) count += 1;
        }
        const ids = try allocator.alloc([]const u8, count);
        var index: usize = 0;
        for (self.state.composer.attachments) |item| {
            if (item.uploaded and !item.uploading and !item.failed and wire.validAttachmentId(item.attachment_id)) {
                ids[index] = item.attachment_id;
                index += 1;
            }
        }
        return ids;
    }

    pub fn canSend(self: *const ViewModel) bool {
        return canSendState(&self.state);
    }

    pub fn addAttachment(
        self: *ViewModel,
        key: []const u8,
        name: []const u8,
        size_bytes: u64,
        content_type: []const u8,
    ) AttachmentError!void {
        if (key.len == 0 or name.len == 0 or !std.unicode.utf8ValidateSlice(name))
            return error.InvalidName;
        if (size_bytes == 0 or size_bytes > max_attachment_bytes) return error.InvalidSize;
        if (attachment_rules.hasExcludedExtension(name) or attachment_rules.isExcludedContentType(content_type))
            return error.InvalidContentType;
        if (!wire.validContentType(content_type)) return error.InvalidContentType;
        if (self.state.composer.attachments.len >= max_attachments) return error.TooManyAttachments;
        for (self.state.composer.attachments) |existing| {
            if (std.mem.eql(u8, existing.key, key)) return error.DuplicateAttachment;
        }
        var next = self.begin() catch return error.OutOfMemory;
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        const old = next.state.composer.attachments;
        const items = a.alloc(PendingAttachment, old.len + 1) catch return error.OutOfMemory;
        @memcpy(items[0..old.len], old);
        items[old.len] = .{
            .key = a.dupe(u8, key) catch return error.OutOfMemory,
            .name = a.dupe(u8, name) catch return error.OutOfMemory,
            .size_bytes = size_bytes,
            .content_type = a.dupe(u8, content_type) catch return error.OutOfMemory,
        };
        next.state.composer.attachments = items;
        next.state.composer.notice = "";
        self.finish(&next) catch return error.OutOfMemory;
    }

    pub fn setAttachmentCreated(self: *ViewModel, key: []const u8, attachment_id: []const u8) !void {
        if (!wire.validAttachmentId(attachment_id)) return error.InvalidAttachmentId;
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        const item = attachmentSlot(&next.state, key) orelse return error.NotFound;
        item.attachment_id = try dupe(a, attachment_id);
        try self.finish(&next);
    }

    /// Keys are unique (addAttachment rejects duplicates), so the first match
    /// is the only match. The state is a fresh arena clone, safe to mutate.
    fn attachmentSlot(state: *State, key: []const u8) ?*PendingAttachment {
        for (@constCast(state.composer.attachments)) |*item| {
            if (std.mem.eql(u8, item.key, key)) return item;
        }
        return null;
    }

    pub fn setAttachmentUploading(self: *ViewModel, key: []const u8) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const item = attachmentSlot(&next.state, key) orelse return error.NotFound;
        item.uploading = true;
        item.uploaded = false;
        item.failed = false;
        item.progress = 0;
        item.error_message = "";
        next.state.composer.uploading = anyUploading(next.state.composer.attachments);
        try self.finish(&next);
    }

    pub fn setAttachmentUploaded(self: *ViewModel, key: []const u8) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const item = attachmentSlot(&next.state, key) orelse return error.NotFound;
        item.uploading = false;
        item.uploaded = true;
        item.failed = false;
        item.progress = 100;
        item.error_message = "";
        next.state.composer.uploading = anyUploading(next.state.composer.attachments);
        try self.finish(&next);
    }

    pub fn setAttachmentUploadFailed(self: *ViewModel, key: []const u8, message: []const u8) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const item = attachmentSlot(&next.state, key) orelse return error.NotFound;
        item.uploading = false;
        item.uploaded = false;
        item.failed = true;
        item.progress = 0;
        item.error_message = try dupe(next.arena.allocator(), message);
        next.state.composer.uploading = anyUploading(next.state.composer.attachments);
        try self.finish(&next);
    }

    pub fn setAttachmentProgress(self: *ViewModel, key: []const u8, done: u64, total: u64) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const item = attachmentSlot(&next.state, key) orelse return error.NotFound;
        item.progress = if (total == 0) 0 else @intCast(@min(@as(u64, 100), (done * 100) / total));
        try self.finish(&next);
    }

    pub fn removeAttachment(self: *ViewModel, key: []const u8) !void {
        var next = try self.begin();
        errdefer next.arena.deinit();
        const a = next.arena.allocator();
        var kept: std.ArrayList(PendingAttachment) = .empty;
        defer kept.deinit(a);
        var removed = false;
        for (next.state.composer.attachments) |item| {
            if (std.mem.eql(u8, item.key, key)) {
                removed = true;
            } else {
                try kept.append(a, item);
            }
        }
        if (!removed) return error.NotFound;
        next.state.composer.attachments = try a.dupe(PendingAttachment, kept.items);
        next.state.composer.uploading = anyUploading(next.state.composer.attachments);
        next.state.composer.notice = "";
        try self.finish(&next);
    }

    // ------------------------------------------------------- notifications

    pub fn shouldNotify(state: *const State, message: *const wire.Message) bool {
        if (message.direction != .staff) return false;
        if (state.daemon != .ready) return false;
        const status = state.status orelse return false;
        if (status.state != .online or status.sync.catching_up) return false;
        if (!state.initial_load_complete) return false;
        return true;
    }

    pub fn shouldNotifyMessage(self: *const ViewModel, message: *const wire.Message) bool {
        return shouldNotify(&self.state, message);
    }
};

pub fn selectedChat(state: *const State) ?wire.Chat {
    const selected_id = state.selected_chat_id orelse return null;
    const index = findChat(state.chats, selected_id) orelse return null;
    return state.chats[index];
}

pub fn composerEnabled(state: *const State) bool {
    if (state.daemon != .ready) return false;
    const chat = selectedChat(state) orelse return false;
    if (chat.status != .open) return false;
    const connection = effectiveConnection(state) orelse return false;
    return connection != .unregistered and connection != .revoked and connection != .conflict;
}

pub fn canAttach(state: *const State) bool {
    if (!composerEnabled(state)) return false;
    const connection = effectiveConnection(state) orelse return false;
    if (connection != .online) return false;
    if (state.composer.attachments.len >= max_attachments) return false;
    return true;
}

pub fn canSendState(state: *const State) bool {
    if (!composerEnabled(state)) return false;
    if (state.composer.uploading) return false;
    const count = state.composer.char_count;
    if (count > max_message_chars) return false;
    const trimmed = std.mem.trim(u8, state.composer.draft, " \t\r\n");
    if (trimmed.len == 0 and state.composer.attachments.len == 0) return false;
    if (state.composer.attachments.len > max_attachments) return false;
    for (state.composer.attachments) |attachment| {
        if (attachment.uploading or attachment.failed or !attachment.uploaded) return false;
        if (!wire.validAttachmentId(attachment.attachment_id)) return false;
    }
    return true;
}

pub fn effectiveConnectionState(state: *const State) ?wire.ConnectionState {
    return effectiveConnection(state);
}

fn anyUploading(items: []const PendingAttachment) bool {
    for (items) |item| if (item.uploading) return true;
    return false;
}

// -------------------------------------------------------------------- tests

const testing = std.testing;

fn testChat(id: []const u8, subject: []const u8, activity: []const u8, created: []const u8) wire.Chat {
    return .{
        .chat_id = id,
        .subject = subject,
        .status = .open,
        .short_code = "ABCD1234",
        .created_at = created,
        .last_activity = activity,
        .expires_at = "2026-12-31T00:00:00Z",
    };
}

fn testMessage(id: []const u8, chat_id: []const u8, body: []const u8) wire.Message {
    return .{
        .id = id,
        .chat_id = chat_id,
        .direction = .staff,
        .author = "Seafoam Community · Ada",
        .body = body,
        .attachments = &.{},
        .created_at = "2026-11-19T15:06:05Z",
    };
}

const test_device_id: [64]u8 = @splat('a');

fn testStatus(state: wire.ConnectionState) wire.Status {
    return .{
        .version = 1,
        .state = state,
        .device_id = &test_device_id,
        .registered_at = "2026-11-19T15:04:05Z",
        .app_version = "0.1.0",
        .outbox = .{ .pending = 0, .failed = 0 },
        .limits = .{},
        .server_offset_seconds = 0,
        .sync = .{ .catching_up = false, .last_sync_at = null },
        .storage_bytes = 0,
        .api_base = "https://example.test",
        .ws_url = "wss://example.test/prod",
        .open_chats = 0,
    };
}

const chat_a = "dvr_aaaaaaaaaaaaaaaaaaaaaaaaaa";
const chat_b = "dvr_bbbbbbbbbbbbbbbbbbbbbbbbbb";

test "view-model starts on main while connecting and supports daemon lifecycle" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();

    try testing.expectEqual(Screen.main, vm.state.screen);
    try testing.expectEqual(DaemonState.connecting, vm.state.daemon);
    try testing.expect(vm.state.notice_required);
    try testing.expect(app_version.len != 0);

    try vm.statusLoaded(testStatus(.online));
    try testing.expectEqual(DaemonState.ready, vm.state.daemon);
    try testing.expectEqual(wire.ConnectionState.online, vm.state.connection.?);
    try testing.expect(vm.state.banner == null);

    _ = try vm.chatsLoaded(vm.beginChatsLoad(), &.{testChat(chat_a, "One", "2026-11-19T15:05:05Z", "2026-11-19T15:04:05Z")});
    _ = try vm.selectChat(chat_a);
    try vm.daemonUnavailable();
    try testing.expectEqual(DaemonState.unavailable, vm.state.daemon);
    try testing.expect(vm.state.status == null);
    try testing.expect(vm.state.selected_chat_id == null);
    try testing.expect(vm.state.chats.len == 0);
    try testing.expect(vm.state.banner != null);
    try testing.expectEqualStrings("Kelpie is not running", vm.state.banner.?.title);
    try testing.expectEqual(BannerAction.retry, vm.state.banner.?.action);
}

test "view-model returns to connecting while activation is pending and unavailable on failure" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();

    try vm.daemonUnavailable();
    try testing.expectEqual(DaemonState.unavailable, vm.state.daemon);
    try testing.expectEqual(BannerAction.retry, vm.state.banner.?.action);

    try vm.daemonConnecting();
    try testing.expectEqual(DaemonState.connecting, vm.state.daemon);
    try testing.expect(vm.state.banner != null);
    try testing.expectEqual(BannerKind.pending, vm.state.banner.?.kind);
    try testing.expectEqualStrings("Connecting…", vm.state.banner.?.title);
    try testing.expectEqual(BannerAction.none, vm.state.banner.?.action);

    try vm.daemonReady();
    try testing.expectEqual(DaemonState.ready, vm.state.daemon);
    try vm.daemonUnavailable();
    try testing.expectEqual(DaemonState.unavailable, vm.state.daemon);
    try testing.expectEqualStrings(
        "Kelpie could not be started. Retry to start the support service.",
        vm.state.banner.?.detail,
    );
    try testing.expectEqual(BannerAction.retry, vm.state.banner.?.action);
}

test "banner precedence: unavailable > revoked/conflict > offline/catch-up > rate limit > transient" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();

    var status = testStatus(.revoked);
    status.last_error = .{ .code = "DEVICE_REVOKED", .message = "revoked" };
    try vm.statusLoaded(status);
    try testing.expectEqualStrings("Support access for this device has been revoked.", vm.state.banner.?.title);

    try vm.connectionChanged(.conflict);
    try testing.expectEqualStrings("Support identity conflict", vm.state.banner.?.title);
    try testing.expectEqualStrings(
        "This machine already has a support identity. Previous chats are only available from the original installation.",
        vm.state.banner.?.detail,
    );

    try vm.statusLoaded(testStatus(.offline));
    try testing.expectEqualStrings("Offline - messages will send when the connection returns.", vm.state.banner.?.title);

    status = testStatus(.connecting);
    status.sync.catching_up = true;
    try vm.statusLoaded(status);
    try testing.expectEqualStrings("Catching up…", vm.state.banner.?.title);
    try testing.expectEqualStrings("Fetching messages missed while offline.", vm.state.banner.?.detail);

    try vm.statusLoaded(testStatus(.online));
    try vm.callFailed(.send_message, .{ .code = "RATE_LIMITED", .message = "slow", .retry_after = 300 });
    try testing.expectEqualStrings("Rate limit reached - messages will resume in 5 min.", vm.state.banner.?.title);
    try vm.clearRateLimit();
    try testing.expect(vm.state.banner == null);

    try vm.callFailed(.send_message, .{ .code = "INTERNAL", .message = "boom" });
    try testing.expectEqualStrings("Message could not be sent", vm.state.banner.?.title);
    try testing.expectEqualStrings("boom", vm.state.banner.?.detail);
    try vm.clearTransient();
    try testing.expect(vm.state.banner == null);

    try vm.daemonUnavailable();
    try testing.expectEqualStrings("Kelpie is not running", vm.state.banner.?.title);
}

test "unregistered and registration rejection banners map to the contract copy" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();

    try vm.statusLoaded(testStatus(.unregistered));
    try testing.expectEqualStrings("Setting up support…", vm.state.banner.?.title);

    var rejected = testStatus(.unregistered);
    rejected.last_error = .{ .code = "INVALID_BODY", .message = "bad request" };
    try vm.statusLoaded(rejected);
    try testing.expectEqualStrings("Support registration was rejected", vm.state.banner.?.title);
    try testing.expectEqualStrings("Kelpie did not accept this machine's registration details.", vm.state.banner.?.detail);
    try testing.expectEqual(BannerAction.retry_registration, vm.state.banner.?.action);

    var limited = testStatus(.unregistered);
    limited.last_error = .{ .code = "RATE_LIMITED", .message = "slow", .retry_after = 42 };
    try vm.statusLoaded(limited);
    try testing.expectEqualStrings("Setting up support…", vm.state.banner.?.title);
    try testing.expectEqual(BannerAction.retry_registration, vm.state.banner.?.action);

    try vm.connectionChanged(.conflict);
    try testing.expectEqualStrings("Support identity conflict", vm.state.banner.?.title);
}

test "chat list sorts by activity then creation and keeps selection fallback" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();
    try vm.statusLoaded(testStatus(.online));

    const chats = [_]wire.Chat{
        testChat(chat_b, "Older", "2026-11-19T15:04:05Z", "2026-11-19T15:04:05Z"),
        testChat(chat_a, "Newer", "2026-11-19T15:06:05Z", "2026-11-19T15:04:05Z"),
    };
    const token = vm.beginChatsLoad();
    try testing.expect(try vm.chatsLoaded(token, &chats));
    try testing.expectEqualStrings(chat_a, vm.state.chats[0].chat_id);
    try testing.expectEqualStrings(chat_a, vm.state.selected_chat_id.?);

    // Stale chat response is ignored.
    try testing.expect(!(try vm.chatsLoaded(token - 1, &chats)));

    // Selecting another chat clears messages and invalidates old tokens.
    const msg_token = try vm.selectChat(chat_b);
    try testing.expectEqualStrings(chat_b, vm.state.selected_chat_id.?);
    _ = try vm.messagesLoaded(chat_b, msg_token, &.{testMessage("10", chat_b, "hello")});
    try testing.expectEqual(@as(usize, 1), vm.state.messages.len);

    // Removing the selected chat selects the newest remaining chat.
    try vm.chatRemoved(chat_b, "expired");
    try testing.expectEqual(@as(usize, 1), vm.state.chats.len);
    try testing.expectEqualStrings(chat_a, vm.state.selected_chat_id.?);
    try testing.expectEqual(@as(usize, 0), vm.state.messages.len);
    try testing.expect(vm.state.toast != null);
    try testing.expect(std.mem.indexOf(u8, vm.state.toast.?, "30 days") != null);

    // Removing the last chat clears selection.
    try vm.chatRemoved(chat_a, "unknown");
    try testing.expectEqual(@as(usize, 0), vm.state.chats.len);
    try testing.expect(vm.state.selected_chat_id == null);
}

test "message merge dedupes by id and replaces pending rows by client_msg_id" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();
    try vm.statusLoaded(testStatus(.online));
    _ = try vm.chatsLoaded(vm.beginChatsLoad(), &.{testChat(chat_a, "Help", "2026-11-19T15:05:05Z", "2026-11-19T15:04:05Z")});
    _ = try vm.selectChat(chat_a);

    const pending = wire.Message{
        .id = "",
        .chat_id = chat_a,
        .direction = .user,
        .author = "You",
        .body = "draft body",
        .attachments = &.{},
        .created_at = "2026-11-19T15:06:00Z",
        .client_msg_id = "client-1234",
        .state = .pending,
    };
    const confirmed = testMessage("10", chat_a, "first");
    const token = vm.beginMessagesLoad().?;
    try testing.expect(try vm.messagesLoaded(chat_a, token, &.{ confirmed, pending }));
    try testing.expectEqual(@as(usize, 2), vm.state.messages.len);
    try testing.expectEqual(wire.MessageState.pending, vm.state.messages[1].state);

    // Confirmed echo with matching client_msg_id replaces the pending row and
    // sorts before pending rows.
    var echo = testMessage("20", chat_a, "draft body");
    echo.direction = .user;
    echo.author = "You";
    echo.client_msg_id = "client-1234";
    try vm.messageReceived(echo);
    try testing.expectEqual(@as(usize, 2), vm.state.messages.len);
    try testing.expectEqualStrings("10", vm.state.messages[0].id);
    try testing.expectEqualStrings("20", vm.state.messages[1].id);
    try testing.expectEqual(wire.MessageState.sent, vm.state.messages[1].state);

    // Duplicate confirmed id does not duplicate.
    try vm.messageReceived(testMessage("20", chat_a, "draft body edited"));
    try testing.expectEqual(@as(usize, 2), vm.state.messages.len);
    try testing.expectEqualStrings("draft body edited", vm.state.messages[1].body);

    // Pending rows order after confirmed messages.
    const pending2 = wire.Message{
        .id = "",
        .chat_id = chat_a,
        .direction = .user,
        .author = "You",
        .body = "queued",
        .attachments = &.{},
        .created_at = "2026-11-19T15:07:00Z",
        .client_msg_id = "client-5678",
        .state = .pending,
    };
    try vm.messageReceived(pending2);
    try testing.expectEqual(@as(usize, 3), vm.state.messages.len);
    try testing.expectEqualStrings("20", vm.state.messages[1].id);
    try testing.expectEqual(wire.MessageState.pending, vm.state.messages[2].state);

    // Stale messages response is ignored.
    const reload_token = vm.beginMessagesLoad().?;
    try testing.expect(!(try vm.messagesLoaded(chat_a, token, &.{})));
    try testing.expect(try vm.messagesLoaded(chat_a, reload_token, &.{testMessage("30", chat_a, "fresh")}));
    try testing.expectEqual(@as(usize, 1), vm.state.messages.len);
}

test "messages changed and chat list changed set debounced dirty flags" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();
    try vm.statusLoaded(testStatus(.online));
    _ = try vm.chatsLoaded(vm.beginChatsLoad(), &.{testChat(chat_a, "Help", "2026-11-19T15:05:05Z", "2026-11-19T15:04:05Z")});
    _ = try vm.selectChat(chat_a);

    vm.chatListChanged();
    try testing.expect(vm.state.chats_dirty);
    const chats_token = vm.beginChatsLoad();
    try testing.expect(!vm.state.chats_dirty);

    vm.messagesChanged(chat_a);
    try testing.expect(vm.state.messages_dirty);
    const msg_token = vm.beginMessagesLoad().?;
    try testing.expect(!vm.state.messages_dirty);
    try testing.expect(msg_token != 0);
    _ = chats_token;
}

test "composer counts code points and enforces send validation" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();
    try vm.statusLoaded(testStatus(.online));
    _ = try vm.chatsLoaded(vm.beginChatsLoad(), &.{testChat(chat_a, "Help", "2026-11-19T15:05:05Z", "2026-11-19T15:04:05Z")});
    _ = try vm.selectChat(chat_a);

    try testing.expect(!vm.canSend());
    try vm.updateDraft("caf\xc3\xa9");
    try testing.expectEqual(@as(usize, 4), vm.state.composer.char_count);
    try testing.expect(vm.canSend());

    try vm.updateDraft("\xf0\x9f\x91\x8b");
    try testing.expectEqual(@as(usize, 1), vm.state.composer.char_count);

    try vm.updateDraft("   \n\t ");
    try testing.expect(!vm.canSend());

    const long: [4000]u8 = @splat('x');
    const too_long: [4001]u8 = @splat('x');
    try vm.updateDraft(&long);
    try testing.expectEqual(@as(usize, 4000), vm.state.composer.char_count);
    try testing.expect(vm.canSend());
    try vm.updateDraft(&too_long);
    try testing.expect(!vm.canSend());

    // Offline still queues sends.
    try vm.updateDraft("hello");
    try vm.statusLoaded(testStatus(.offline));
    try testing.expect(vm.canSend());
    try vm.statusLoaded(testStatus(.revoked));
    try testing.expect(!vm.canSend());
    try vm.statusLoaded(testStatus(.conflict));
    try testing.expect(!vm.canSend());

    // Closed chats disable the composer.
    try vm.statusLoaded(testStatus(.online));
    try vm.chatClosed(chat_a);
    try testing.expect(!vm.canSend());
    try testing.expectEqual(wire.ChatStatus.closed, vm.state.chats[0].status);
}

test "attachments validate limits, lifecycle and allow empty bodies" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();
    try vm.statusLoaded(testStatus(.online));
    _ = try vm.chatsLoaded(vm.beginChatsLoad(), &.{testChat(chat_a, "Help", "2026-11-19T15:05:05Z", "2026-11-19T15:04:05Z")});
    _ = try vm.selectChat(chat_a);

    try testing.expectError(error.InvalidSize, vm.addAttachment("a", "empty.txt", 0, "text/plain"));
    try testing.expectError(error.InvalidSize, vm.addAttachment("a", "huge.txt", max_attachment_bytes + 1, "text/plain"));
    try testing.expectError(error.InvalidContentType, vm.addAttachment("a", "x.gif", 1, "image/gif"));
    try testing.expectError(error.InvalidContentType, vm.addAttachment("image", "pic.png", 20, "image/png"));
    try testing.expectError(error.InvalidContentType, vm.addAttachment("image-mime", "pic.txt", 20, "image/png"));
    try testing.expectError(error.InvalidContentType, vm.addAttachment("video", "movie.mp4", 20, "text/plain"));
    try testing.expectError(error.InvalidContentType, vm.addAttachment("video-mime", "movie.txt", 20, "video/mp4"));
    try testing.expectError(error.InvalidContentType, vm.addAttachment("pdf", "doc.pdf", 40, "application/pdf"));
    try testing.expectError(error.InvalidContentType, vm.addAttachment("pdf-mime", "report.txt", 40, "application/pdf"));
    try testing.expectError(error.InvalidContentType, vm.addAttachment("pdf-extension", "report.pdf", 40, "text/plain"));
    try testing.expectError(error.InvalidName, vm.addAttachment("a", "", 1, "text/plain"));

    try vm.addAttachment("a", "log.txt", 10, "text/plain");
    try testing.expectError(error.DuplicateAttachment, vm.addAttachment("a", "log.txt", 10, "text/plain"));
    try vm.addAttachment("b", "notes.txt", 20, "text/plain");
    try vm.addAttachment("c", "data.json", 30, "application/json");
    try vm.addAttachment("d", "archive.zip", 40, "application/zip");
    try testing.expectError(error.TooManyAttachments, vm.addAttachment("e", "x.csv", 50, "text/csv"));

    const att_ids = [_][]const u8{
        "att_0000000000000000000000000000000a",
        "att_0000000000000000000000000000000b",
        "att_0000000000000000000000000000000c",
        "att_0000000000000000000000000000000d",
    };
    try vm.setAttachmentCreated("a", att_ids[0]);
    try vm.setAttachmentCreated("b", att_ids[1]);
    try vm.setAttachmentCreated("c", att_ids[2]);
    try vm.setAttachmentCreated("d", att_ids[3]);
    try testing.expectError(error.InvalidAttachmentId, vm.setAttachmentCreated("a", "att_bad"));
    try testing.expect(canAttach(&vm.state) == false); // 4 already selected

    try vm.updateDraft("   ");
    try testing.expect(!vm.canSend()); // no uploaded attachment yet
    try vm.setAttachmentUploading("a");
    try testing.expect(!vm.canSend());
    try testing.expectEqual(@as(u8, 0), vm.state.composer.attachments[0].progress);
    try vm.setAttachmentProgress("a", 5, 10);
    try testing.expectEqual(@as(u8, 50), vm.state.composer.attachments[0].progress);
    try vm.setAttachmentUploaded("a");
    try vm.setAttachmentUploaded("b");
    try vm.setAttachmentUploaded("c");
    try vm.setAttachmentUploaded("d");
    try testing.expect(vm.canSend()); // whitespace body allowed with attachments
    const ids = try vm.uploadedAttachmentIds(testing.allocator);
    defer testing.allocator.free(ids);
    try testing.expectEqual(@as(usize, 4), ids.len);
    try testing.expectEqualStrings(att_ids[3], ids[3]);
    try vm.setAttachmentUploadFailed("d", "network");
    try testing.expect(!vm.canSend());
    try testing.expectEqualStrings("network", vm.state.composer.attachments[3].error_message);
    try vm.setAttachmentUploading("d");
    try testing.expect(vm.state.composer.uploading);
    try vm.setAttachmentUploaded("d");
    try testing.expect(vm.canSend());

    try vm.removeAttachment("d");
    try testing.expectEqual(@as(usize, 3), vm.state.composer.attachments.len);
    try testing.expectError(error.NotFound, vm.removeAttachment("nope"));
    try testing.expect(canAttach(&vm.state));

    // Offline disables picking new attachments but still allows queued sends.
    try vm.statusLoaded(testStatus(.offline));
    try testing.expect(!canAttach(&vm.state));
    try testing.expect(vm.canSend());
    try vm.statusLoaded(testStatus(.online));

    try vm.updateDraft("");
    try testing.expect(vm.canSend());
    try vm.updateDraft("hi");
    const sent = wire.Message{
        .id = "",
        .chat_id = chat_a,
        .direction = .user,
        .author = "You",
        .body = "hi",
        .attachments = &.{},
        .created_at = "2026-11-19T15:06:00Z",
        .client_msg_id = "client-sent",
        .state = .pending,
    };
    try vm.sendAccepted(sent);
    try testing.expectEqualStrings("", vm.state.composer.draft);
    try testing.expectEqual(@as(usize, 0), vm.state.composer.attachments.len);
    try testing.expectEqual(@as(usize, 1), vm.state.messages.len);
    try testing.expectEqualStrings("client-sent", vm.state.messages[0].client_msg_id.?);
    try testing.expectEqual(@as(usize, 3), vm.state.messages[0].attachments.len);
    try testing.expectEqualStrings(att_ids[0], vm.state.messages[0].attachments[0].id);
    try testing.expectEqualStrings(att_ids[2], vm.state.messages[0].attachments[2].id);
}

test "composer notice, attachment errors and download copy mapping" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();
    try vm.setComposerNotice("Attachments must be 10 MB or smaller");
    try testing.expectEqualStrings("Attachments must be 10 MB or smaller", vm.state.composer.notice);
    try vm.clearComposerNotice();
    try testing.expectEqualStrings("", vm.state.composer.notice);

    try vm.statusLoaded(testStatus(.online));
    _ = try vm.chatsLoaded(vm.beginChatsLoad(), &.{testChat(chat_a, "Help", "2026-11-19T15:05:05Z", "2026-11-19T15:04:05Z")});
    _ = try vm.selectChat(chat_a);
    try vm.updateDraft("hi");
    try vm.callFailed(.create_attachment, .{ .code = "ATTACHMENT_TOO_LARGE", .message = "too big" });
    try testing.expectEqualStrings(
        "Attachments must be 10 MB or smaller and one of: text, log, CSV, JSON, zip/gzip/tar. Images, videos, and PDF are not supported.",
        vm.state.banner.?.detail,
    );
    try vm.callFailed(.create_attachment, .{ .code = "INVALID_BODY", .message = "content_type not allowed" });
    try testing.expectEqualStrings("Attachment could not be added", vm.state.banner.?.title);
    try testing.expectEqualStrings("content_type not allowed", vm.state.banner.?.detail);

    const expired = uploadDownloadCopy(false, true);
    try testing.expectEqualStrings("Attachment expired", expired.title);
    const failed = uploadDownloadCopy(true, false);
    try testing.expectEqualStrings("Attachment transfer failed", failed.title);
}

test "call failures map copy, side effects and inline new-chat errors" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();
    try vm.statusLoaded(testStatus(.online));
    _ = try vm.chatsLoaded(vm.beginChatsLoad(), &.{testChat(chat_a, "Help", "2026-11-19T15:05:05Z", "2026-11-19T15:04:05Z")});
    _ = try vm.selectChat(chat_a);

    try vm.goNewChat();
    try vm.updateNewChatSubject("Issue");
    try vm.updateNewChatBody("Details");
    try vm.startOpenChat();
    try testing.expect(vm.state.new_chat.busy);
    try vm.callFailed(.open_chat, .{ .code = "QUOTA_EXCEEDED", .message = "too many" });
    try testing.expect(!vm.state.new_chat.busy);
    try testing.expect(vm.state.new_chat.@"error" != null);
    try testing.expect(vm.state.banner == null); // inline on the new-chat page
    const new_banner = ViewModel.newChatErrorBanner(&vm.state).?;
    try testing.expectEqualStrings("You can have up to 3 open chats. Close one before opening another.", new_banner.detail);

    try vm.callFailed(.open_chat, .{ .code = "RATE_LIMITED", .message = "slow", .retry_after = 7 });
    try testing.expectEqual(@as(?u32, 7), vm.state.new_chat.@"error".?.retry_after);
    try testing.expect(vm.state.rate_limit_seconds == null);

    try vm.callFailed(.open_chat, .{ .code = "AMBIGUOUS_CREATE", .message = "timeout" });
    const ambiguous = ViewModel.newChatErrorBanner(&vm.state).?;
    try testing.expectEqualStrings("Could not confirm that the chat was created.", ambiguous.title);
    try testing.expectEqualStrings("Refresh the chat list before trying again.", ambiguous.detail);
    try testing.expectEqual(BannerAction.refresh, ambiguous.action);

    // Chat removal through a call error removes the selected chat and sets toast.
    try vm.goMain();
    try vm.callFailed(.sync_chat, .{ .code = "CHAT_EXPIRED", .message = "gone" });
    try testing.expect(vm.state.selected_chat_id == null);
    try testing.expect(vm.state.toast != null);

    // Revoked errors flip the connection state terminally.
    try vm.callFailed(.send_message, .{ .code = "DEVICE_REVOKED", .message = "revoked" });
    try testing.expectEqual(wire.ConnectionState.revoked, vm.state.connection.?);
    try testing.expectEqualStrings("Support access for this device has been revoked.", vm.state.banner.?.title);
}

test "rate-limit timer clamps to 1 s..1 h without overflowing on huge Retry-After" {
    try testing.expectEqual(@as(u32, 1000), rateLimitTimerMs(0));
    try testing.expectEqual(@as(u32, 7000), rateLimitTimerMs(7));
    try testing.expectEqual(@as(u32, 300_000), rateLimitTimerMs(300));
    try testing.expectEqual(@as(u32, 3600_000), rateLimitTimerMs(3600));
    try testing.expectEqual(@as(u32, 3600_000), rateLimitTimerMs(std.math.maxInt(u32)));
}

test "notice acknowledgement, preferences, new-chat validation and notifications" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();
    try testing.expect(vm.state.notice_required);
    try vm.ackNotice();
    try testing.expect(!vm.state.notice_required);
    try vm.setDiagnosticsDefault(true);
    try testing.expect(vm.state.prefs.diagnostics_default);

    try vm.statusLoaded(testStatus(.online));
    try vm.goNewChat();
    try testing.expect(!ViewModel.canOpenNewChat(&vm.state));
    try vm.updateNewChatSubject("   ");
    try vm.updateNewChatBody("body");
    try testing.expect(!ViewModel.canOpenNewChat(&vm.state));
    try vm.updateNewChatSubject("Subject");
    try testing.expect(ViewModel.canOpenNewChat(&vm.state));
    try vm.startOpenChat();
    try testing.expect(!ViewModel.canOpenNewChat(&vm.state));
    try vm.callFailed(.open_chat, .{ .code = "INVALID_BODY", .message = "bad" });
    try vm.openChatSucceeded(
        testChat(chat_a, "Subject", "2026-11-19T15:05:05Z", "2026-11-19T15:04:05Z"),
        testMessage("10", chat_a, "body"),
    );
    try testing.expectEqual(Screen.main, vm.state.screen);
    try testing.expectEqualStrings(chat_a, vm.state.selected_chat_id.?);
    try testing.expect(!vm.state.notice_required);

    const staff = testMessage("11", chat_a, "reply");
    try testing.expect(ViewModel.shouldNotify(&vm.state, &staff));
    var pending = staff;
    pending.direction = .user;
    try testing.expect(!ViewModel.shouldNotify(&vm.state, &pending));

    var catching = testStatus(.online);
    catching.sync.catching_up = true;
    try vm.statusLoaded(catching);
    try testing.expect(!ViewModel.shouldNotify(&vm.state, &staff));
    try vm.statusLoaded(testStatus(.offline));
    try testing.expect(!ViewModel.shouldNotify(&vm.state, &staff));
    try vm.daemonUnavailable();
    try testing.expect(!ViewModel.shouldNotify(&vm.state, &staff));
}

test "persisted prefs drive notice, diagnostics default and re-show notice" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();
    try vm.prefsLoaded(.{ .notice_acknowledged = true, .diagnostics_default = true });
    try testing.expect(!vm.state.notice_required);
    try testing.expect(vm.state.prefs.diagnostics_default);
    try testing.expect(vm.state.new_chat.include_system_info);

    try vm.statusLoaded(testStatus(.online));
    try vm.goNewChat();
    try testing.expect(vm.state.new_chat.include_system_info);
    try vm.setIncludeSystemInfo(false);
    try testing.expect(!vm.state.new_chat.include_system_info);

    try vm.goMain();
    try vm.goSettings();
    try vm.showRetentionNotice();
    try testing.expectEqual(Screen.new_chat, vm.state.screen);
    try testing.expect(vm.state.notice_forced);
    try testing.expect(!vm.state.notice_required);
    try vm.ackNotice();
    try testing.expect(!vm.state.notice_forced);

    // Unacknowledged prefs show the notice and leave the default off.
    var fresh = ViewModel.init(testing.allocator);
    defer fresh.deinit();
    try fresh.prefsLoaded(.{ .notice_acknowledged = false, .diagnostics_default = false });
    try testing.expect(fresh.state.notice_required);
    try testing.expect(!fresh.state.new_chat.include_system_info);
}

test "new chat success shows short code hint and rate limit countdown gates retry" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();
    try vm.statusLoaded(testStatus(.online));
    try testing.expect(ViewModel.canStartNewChat(&vm.state));
    try vm.goNewChat();
    try vm.updateNewChatSubject("Subject");
    try vm.updateNewChatBody("Body");
    try vm.startOpenChat();
    try vm.callFailed(.open_chat, .{ .code = "RATE_LIMITED", .message = "slow", .retry_after = 3 });
    try testing.expect(!ViewModel.canOpenNewChat(&vm.state));
    const rate_banner = ViewModel.newChatErrorBanner(&vm.state).?;
    try testing.expectEqualStrings("Rate limit reached", rate_banner.title);
    var detail_buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Try again in 1 min.", formatRateLimitDetail(&detail_buf, 3));
    try testing.expectEqualStrings("You can try again now.", formatRateLimitDetail(&detail_buf, 0));
    try testing.expect(try vm.tickNewChatRateLimit());
    try testing.expectEqual(@as(?u32, 2), vm.state.new_chat.@"error".?.retry_after);
    try testing.expect(try vm.tickNewChatRateLimit());
    try testing.expect(!(try vm.tickNewChatRateLimit()));
    try testing.expectEqual(@as(?u32, 0), vm.state.new_chat.@"error".?.retry_after);
    try testing.expect(!(try vm.tickNewChatRateLimit()));
    try testing.expect(ViewModel.canOpenNewChat(&vm.state));

    try vm.callFailed(.open_chat, .{ .code = "OFFLINE", .message = "offline" });
    try testing.expectEqual(wire.ConnectionState.offline, vm.state.connection.?);
    try testing.expectEqualStrings("Offline - could not open the chat.", ViewModel.newChatErrorBanner(&vm.state).?.title);
    try testing.expect(!ViewModel.canStartNewChat(&vm.state));

    try vm.statusLoaded(testStatus(.online));
    try vm.goNewChat();
    try vm.updateNewChatSubject("Subject");
    try vm.updateNewChatBody("Body");
    try vm.openChatSucceeded(
        testChat(chat_a, "Subject", "2026-11-19T15:05:05Z", "2026-11-19T15:04:05Z"),
        testMessage("10", chat_a, "Body"),
    );
    try testing.expectEqual(Screen.main, vm.state.screen);
    try testing.expect(std.mem.indexOf(u8, vm.state.toast.?, "ABCD1234") != null);
    try testing.expect(std.mem.indexOf(u8, vm.state.toast.?, "Share this code with the community") != null);
    try testing.expect(vm.state.toast != null);
}

test "conflict and revoked copy remain terminal on new chat and settings state" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();
    try vm.statusLoaded(testStatus(.online));
    try vm.goNewChat();
    try vm.updateNewChatSubject("Subject");
    try vm.updateNewChatBody("Body");
    try vm.callFailed(.open_chat, .{ .code = "DEVICE_KEY_CONFLICT", .message = "conflict" });
    try testing.expectEqual(wire.ConnectionState.conflict, vm.state.connection.?);
    try testing.expectEqualStrings(
        "This machine already has a support identity. Previous chats are only available from the original installation.",
        ViewModel.newChatErrorBanner(&vm.state).?.detail,
    );
    try testing.expect(!ViewModel.canStartNewChat(&vm.state));
    try vm.callFailed(.open_chat, .{ .code = "DEVICE_REVOKED", .message = "revoked" });
    try testing.expectEqual(wire.ConnectionState.revoked, vm.state.connection.?);
    try testing.expectEqualStrings(
        "Support access for this device has been revoked.",
        ViewModel.newChatErrorBanner(&vm.state).?.title,
    );
}

test "download daemon errors map to expired, missing and failed copy" {
    try testing.expectEqualStrings("Attachment expired", downloadDaemonErrorCopy("CHAT_EXPIRED").title);
    try testing.expectEqualStrings("Attachment expired", downloadDaemonErrorCopy("UNKNOWN_CHAT").title);
    try testing.expectEqualStrings("Attachment no longer available", downloadDaemonErrorCopy("UNKNOWN_ATTACHMENT").title);
    try testing.expectEqualStrings("Attachment transfer failed", downloadDaemonErrorCopy("INTERNAL").title);
}

test "selection changes and removal reset composer and fall back to the newest chat" {
    var vm = ViewModel.init(testing.allocator);
    defer vm.deinit();
    try vm.statusLoaded(testStatus(.online));
    const chat_c = "dvr_cccccccccccccccccccccccccc";
    const chats = [_]wire.Chat{
        testChat(chat_b, "Older", "2026-11-19T15:04:05Z", "2026-11-19T15:04:05Z"),
        testChat(chat_c, "Middle", "2026-11-19T15:05:05Z", "2026-11-19T15:04:05Z"),
        testChat(chat_a, "Newest", "2026-11-19T15:06:05Z", "2026-11-19T15:04:05Z"),
    };
    _ = try vm.chatsLoaded(vm.beginChatsLoad(), &chats);
    try testing.expectEqualStrings(chat_a, vm.state.selected_chat_id.?);

    try vm.updateDraft("draft for newest");
    try vm.addAttachment("/tmp/a.txt", "a.txt", 10, "text/plain");
    _ = try vm.selectChat(chat_b);
    try testing.expectEqualStrings("", vm.state.composer.draft);
    try testing.expectEqual(@as(usize, 0), vm.state.composer.attachments.len);

    try vm.updateDraft("draft for older");
    try vm.chatRemoved(chat_b, "expired");
    try testing.expectEqualStrings(chat_a, vm.state.selected_chat_id.?);
    try testing.expectEqualStrings("", vm.state.composer.draft);
    try testing.expectEqual(@as(usize, 0), vm.state.composer.attachments.len);

    try vm.updateDraft("draft before close");
    try vm.chatClosed(chat_a);
    try testing.expectEqualStrings("", vm.state.composer.draft);
    try testing.expectEqual(wire.ChatStatus.closed, vm.state.chats[0].status);
}
