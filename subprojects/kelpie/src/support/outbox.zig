//! Pure outbox state helpers: kinds, retry schedule, failure classification,
//! per-chat FIFO scheduling and kind pauses. SQLite persistence and network
//! flushing live elsewhere so these rules stay deterministic and unit-tested.
//!
//! Pure Zig std: no GLib/GIO, GTK, libcurl or SQLite imports.

const std = @import("std");

pub const Kind = enum { message, close };
pub const State = enum { pending, failed };

pub const code_chat_closed = "CHAT_CLOSED";
pub const code_chat_expired = "CHAT_EXPIRED";
pub const code_unknown_chat = "UNKNOWN_CHAT";
pub const code_device_revoked = "DEVICE_REVOKED";
pub const code_rate_limited = "RATE_LIMITED";
pub const code_invalid_body = "INVALID_BODY";
pub const code_quota_exceeded = "QUOTA_EXCEEDED";
pub const code_unknown_attachment = "UNKNOWN_ATTACHMENT";
pub const code_attachment_too_large = "ATTACHMENT_TOO_LARGE";

pub const backoff_schedule = [_]u32{ 1, 2, 4, 8, 16, 32, 60 };
pub const default_rate_limit_seconds: u32 = 300;

pub fn parseKind(text: []const u8) ?Kind {
    return std.meta.stringToEnum(Kind, text);
}

pub fn kindText(kind: Kind) []const u8 {
    return @tagName(kind);
}

pub fn parseState(text: []const u8) ?State {
    return std.meta.stringToEnum(State, text);
}

pub fn stateText(state: State) []const u8 {
    return @tagName(state);
}

/// Contract `client_msg_id` shape: 8..64 chars of `[A-Za-z0-9-]`.
pub fn validActionId(text: []const u8) bool {
    if (text.len < 8 or text.len > 64) return false;
    for (text) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '-')) return false;
    }
    return true;
}

pub const Item = struct {
    client_msg_id: []const u8,
    kind: Kind,
    chat_id: []const u8,
    body: []const u8 = "",
    attachment_ids_json: []const u8 = "[]",
    state: State = .pending,
    attempts: u32 = 0,
    next_attempt_at: i64 = 0,
    last_error_code: ?[]const u8 = null,
    last_error_message: ?[]const u8 = null,
    created_at: i64 = 0,
    confirmed_message_id: ?[]const u8 = null,
};

pub fn newMessage(
    client_msg_id: []const u8,
    chat_id: []const u8,
    body: []const u8,
    attachment_ids_json: []const u8,
    created_at: i64,
) error{InvalidClientMsgId}!Item {
    if (!validActionId(client_msg_id)) return error.InvalidClientMsgId;
    return .{
        .client_msg_id = client_msg_id,
        .kind = .message,
        .chat_id = chat_id,
        .body = body,
        .attachment_ids_json = attachment_ids_json,
        .state = .pending,
        .created_at = created_at,
    };
}

pub fn newClose(
    client_msg_id: []const u8,
    chat_id: []const u8,
    created_at: i64,
) error{InvalidClientMsgId}!Item {
    if (!validActionId(client_msg_id)) return error.InvalidClientMsgId;
    return .{
        .client_msg_id = client_msg_id,
        .kind = .close,
        .chat_id = chat_id,
        .created_at = created_at,
    };
}

/// Base backoff in seconds for the 1-based attempt that just failed:
/// 1, 2, 4, 8, 16, 32, 60, then capped at 60.
pub fn backoffBaseSeconds(attempts: u32) u32 {
    if (attempts == 0) return backoff_schedule[0];
    const index = @min(attempts - 1, backoff_schedule.len - 1);
    return backoff_schedule[index];
}

pub const JitterBounds = struct {
    min: u32,
    max: u32,
};

/// Integer bounds inside [0.8, 1.2] × base using ceil for the lower bound and
/// floor for the upper bound.
pub fn jitterBounds(base: u32) JitterBounds {
    if (base == 0) return .{ .min = 0, .max = 0 };
    const min = (base * 4 + 4) / 5;
    const max = (base * 6) / 5;
    return .{ .min = @max(min, 1), .max = @max(max, @max(min, 1)) };
}

/// Deterministic jitter for tests and the daemon: `sample` is in 0..=1000.
pub fn jitteredBackoff(attempts: u32, sample: u32) u32 {
    const bounds = jitterBounds(backoffBaseSeconds(attempts));
    if (bounds.max <= bounds.min) return bounds.min;
    const clamped = @min(sample, 1000);
    return bounds.min + ((bounds.max - bounds.min) * clamped) / 1000;
}

pub fn nextAttemptAt(now: i64, attempts: u32, sample: u32) i64 {
    return now + @as(i64, jitteredBackoff(attempts, sample));
}

pub fn isDue(item: *const Item, now: i64) bool {
    return item.state == .pending and item.next_attempt_at <= now;
}

/// Apply a retryable failure: increment attempts and schedule the next try.
pub fn applyRetry(item: *Item, now: i64, sample: u32) void {
    item.attempts +|= 1;
    item.next_attempt_at = nextAttemptAt(now, item.attempts, sample);
}

/// Apply a 429: stay pending and honor `retry_after` (minimum 1 s, default 300).
pub fn applyRateLimit(item: *Item, now: i64, retry_after: ?u32) void {
    item.attempts +|= 1;
    const delay: i64 = @max(@as(i64, retry_after orelse default_rate_limit_seconds), 1);
    item.next_attempt_at = now + delay;
}

/// Terminal item failure: no automatic retry.
pub fn applyTerminalFailure(item: *Item, code: []const u8, message: []const u8) void {
    item.state = .failed;
    item.last_error_code = code;
    item.last_error_message = message;
}

pub const ResetError = error{NotFailed};

/// Explicit user retry: reset attempts and error, due immediately.
pub fn resetForRetry(item: *Item, now: i64) ResetError!void {
    if (item.state != .failed) return error.NotFailed;
    item.state = .pending;
    item.attempts = 0;
    item.next_attempt_at = now;
    item.last_error_code = null;
    item.last_error_message = null;
    item.confirmed_message_id = null;
}

pub const Disposition = enum {
    retry,
    rate_limited,
    terminal_item,
    chat_closed,
    chat_removed,
    revoked,
};

/// Map a server/daemon error code to the outbox side effect class.
pub fn classifyCode(code: []const u8) Disposition {
    if (std.mem.eql(u8, code, code_rate_limited)) return .rate_limited;
    if (std.mem.eql(u8, code, code_chat_closed)) return .chat_closed;
    if (std.mem.eql(u8, code, code_chat_expired) or
        std.mem.eql(u8, code, code_unknown_chat)) return .chat_removed;
    if (std.mem.eql(u8, code, code_device_revoked)) return .revoked;
    if (std.mem.eql(u8, code, code_invalid_body) or
        std.mem.eql(u8, code, code_quota_exceeded) or
        std.mem.eql(u8, code, code_unknown_attachment) or
        std.mem.eql(u8, code, code_attachment_too_large)) return .terminal_item;
    return .retry;
}

pub fn isTerminalCode(code: []const u8) bool {
    return switch (classifyCode(code)) {
        .retry, .rate_limited => false,
        else => true,
    };
}

/// Per-kind pause state for 429 responses.
pub const Pauses = struct {
    message_until: i64 = 0,
    close_until: i64 = 0,

    pub fn pause(self: *Pauses, kind: Kind, until_unix: i64) void {
        const slot = switch (kind) {
            .message => &self.message_until,
            .close => &self.close_until,
        };
        slot.* = @max(slot.*, until_unix);
    }

    pub fn pausedUntil(self: *const Pauses, kind: Kind) i64 {
        return switch (kind) {
            .message => self.message_until,
            .close => self.close_until,
        };
    }

    pub fn isPaused(self: *const Pauses, kind: Kind, now: i64) bool {
        return self.pausedUntil(kind) > now;
    }

    pub fn clearExpired(self: *Pauses, now: i64) void {
        if (self.message_until <= now) self.message_until = 0;
        if (self.close_until <= now) self.close_until = 0;
    }
};

fn itemOrderBefore(lhs: *const Item, rhs: *const Item) bool {
    if (lhs.created_at != rhs.created_at) return lhs.created_at < rhs.created_at;
    const by_id = std.mem.order(u8, lhs.client_msg_id, rhs.client_msg_id);
    if (by_id != .eq) return by_id == .lt;
    return std.mem.order(u8, lhs.chat_id, rhs.chat_id) == .lt;
}

/// Select currently schedulable outbox items as indices into `items`.
///
/// Only the earliest pending item per chat is considered (per-chat FIFO);
/// later pending items wait until the earlier one is acked or fails
/// terminally. A retry-delayed earlier item blocks later rows for that chat
/// while other chats continue. A paused kind is skipped. Returned indices are
/// ordered by `created_at`, then `client_msg_id`, for deterministic flushing.
pub fn selectDue(
    allocator: std.mem.Allocator,
    items: []const Item,
    pauses: ?*const Pauses,
    now: i64,
) ![]usize {
    var earliest = std.StringHashMap(usize).init(allocator);
    defer earliest.deinit();

    for (items, 0..) |*item, index| {
        if (item.state != .pending) continue;
        const existing = earliest.get(item.chat_id);
        if (existing) |current| {
            if (itemOrderBefore(item, &items[current])) try earliest.put(item.chat_id, index);
        } else {
            try earliest.put(item.chat_id, index);
        }
    }

    var selected: std.ArrayList(usize) = .empty;
    errdefer selected.deinit(allocator);
    var iterator = earliest.valueIterator();
    while (iterator.next()) |index_ptr| {
        const index = index_ptr.*;
        const item = &items[index];
        if (!isDue(item, now)) continue;
        if (pauses) |p| if (p.isPaused(item.kind, now)) continue;
        try selected.append(allocator, index);
    }

    const context = SortContext{ .items = items };
    std.mem.sort(usize, selected.items, context, indexBefore);
    return selected.toOwnedSlice(allocator);
}

const SortContext = struct { items: []const Item };

fn indexBefore(context: SortContext, lhs: usize, rhs: usize) bool {
    return itemOrderBefore(&context.items[lhs], &context.items[rhs]);
}

test "kind, state and action-id validation" {
    try std.testing.expectEqual(Kind.message, parseKind("message").?);
    try std.testing.expectEqual(Kind.close, parseKind("close").?);
    try std.testing.expect(parseKind("other") == null);
    try std.testing.expectEqualStrings("message", kindText(.message));
    try std.testing.expectEqual(State.pending, parseState("pending").?);
    try std.testing.expectEqual(State.failed, parseState("failed").?);
    try std.testing.expect(parseState("done") == null);
    try std.testing.expectEqualStrings("failed", stateText(.failed));

    try std.testing.expect(validActionId("client-0001"));
    try std.testing.expect(validActionId("AbCd1234"));
    try std.testing.expect(!validActionId("short"));
    try std.testing.expect(!validActionId("invalid_id_1"));
    var too_long: [65]u8 = @splat('a');
    try std.testing.expect(!validActionId(&too_long));
    try std.testing.expectError(error.InvalidClientMsgId, newMessage("short", "dvr_x", "hi", "[]", 1));
    try std.testing.expectError(error.InvalidClientMsgId, newClose("short", "dvr_x", 1));

    const message = try newMessage("client-0001", "dvr_a", "hello", "[\"att_1\"]", 42);
    try std.testing.expectEqual(Kind.message, message.kind);
    try std.testing.expectEqual(State.pending, message.state);
    try std.testing.expectEqual(@as(i64, 42), message.created_at);
    const close = try newClose("close-0001", "dvr_a", 43);
    try std.testing.expectEqual(Kind.close, close.kind);
    try std.testing.expectEqualStrings("", close.body);
    try std.testing.expectEqualStrings("[]", close.attachment_ids_json);
}

test "backoff schedule grows and jitter stays within contract bounds" {
    const expected = [_]u32{ 1, 2, 4, 8, 16, 32, 60, 60, 60 };
    for (expected, 1..) |want, attempts| {
        try std.testing.expectEqual(want, backoffBaseSeconds(@intCast(attempts)));
    }
    try std.testing.expectEqual(@as(u32, 1), backoffBaseSeconds(0));

    for ([_]u32{ 1, 2, 3, 4, 5, 6, 7, 8, 20 }) |attempts| {
        const base = backoffBaseSeconds(attempts);
        const bounds = jitterBounds(base);
        try std.testing.expect(@as(f64, @floatFromInt(bounds.min)) >= @as(f64, @floatFromInt(base)) * 0.8);
        try std.testing.expect(@as(f64, @floatFromInt(bounds.max)) <= @as(f64, @floatFromInt(base)) * 1.2);
        try std.testing.expectEqual(bounds.min, jitteredBackoff(attempts, 0));
        try std.testing.expectEqual(bounds.max, jitteredBackoff(attempts, 1000));
        try std.testing.expectEqual(bounds.max, jitteredBackoff(attempts, 5000));
        for ([_]u32{ 0, 1, 250, 500, 750, 999, 1000 }) |sample| {
            const value = jitteredBackoff(attempts, sample);
            try std.testing.expect(value >= bounds.min and value <= bounds.max);
            try std.testing.expect(@as(f64, @floatFromInt(value)) >= @as(f64, @floatFromInt(base)) * 0.8);
            try std.testing.expect(@as(f64, @floatFromInt(value)) <= @as(f64, @floatFromInt(base)) * 1.2);
        }
    }

    try std.testing.expectEqual(@as(i64, 101), nextAttemptAt(100, 1, 0));
    try std.testing.expectEqual(@as(i64, 109), nextAttemptAt(100, 4, 1000));
    try std.testing.expectEqual(@as(i64, 172), nextAttemptAt(100, 7, 1000));

    var item = try newMessage("client-0001", "dvr_a", "hello", "[]", 1);
    applyRetry(&item, 1000, 500);
    try std.testing.expectEqual(State.pending, item.state);
    try std.testing.expectEqual(@as(u32, 1), item.attempts);
    try std.testing.expectEqual(nextAttemptAt(1000, 1, 500), item.next_attempt_at);
    applyRetry(&item, 2000, 500);
    try std.testing.expectEqual(@as(u32, 2), item.attempts);
    try std.testing.expectEqual(nextAttemptAt(2000, 2, 500), item.next_attempt_at);
}

test "rate limit pauses, terminal failures and explicit retry" {
    var item = try newMessage("client-0001", "dvr_a", "hello", "[]", 1);
    try std.testing.expectError(error.NotFailed, resetForRetry(&item, 900));
    applyRateLimit(&item, 1000, 42);
    try std.testing.expectEqual(State.pending, item.state);
    try std.testing.expectEqual(@as(u32, 1), item.attempts);
    try std.testing.expectEqual(@as(i64, 1042), item.next_attempt_at);
    applyRateLimit(&item, 2000, 0);
    try std.testing.expectEqual(@as(i64, 2001), item.next_attempt_at);
    applyRateLimit(&item, 3000, null);
    try std.testing.expectEqual(@as(i64, 3300), item.next_attempt_at);

    try std.testing.expectEqual(Disposition.rate_limited, classifyCode("RATE_LIMITED"));
    try std.testing.expectEqual(Disposition.terminal_item, classifyCode("INVALID_BODY"));
    try std.testing.expectEqual(Disposition.terminal_item, classifyCode("QUOTA_EXCEEDED"));
    try std.testing.expectEqual(Disposition.terminal_item, classifyCode("UNKNOWN_ATTACHMENT"));
    try std.testing.expectEqual(Disposition.terminal_item, classifyCode("ATTACHMENT_TOO_LARGE"));
    try std.testing.expectEqual(Disposition.chat_closed, classifyCode("CHAT_CLOSED"));
    try std.testing.expectEqual(Disposition.chat_removed, classifyCode("CHAT_EXPIRED"));
    try std.testing.expectEqual(Disposition.chat_removed, classifyCode("UNKNOWN_CHAT"));
    try std.testing.expectEqual(Disposition.revoked, classifyCode("DEVICE_REVOKED"));
    try std.testing.expectEqual(Disposition.retry, classifyCode("FLUXER_ERROR"));
    try std.testing.expectEqual(Disposition.retry, classifyCode("SOMETHING_NEW"));
    try std.testing.expect(!isTerminalCode("RATE_LIMITED"));
    try std.testing.expect(!isTerminalCode("FLUXER_ERROR"));
    try std.testing.expect(isTerminalCode("CHAT_CLOSED"));
    try std.testing.expect(isTerminalCode("DEVICE_REVOKED"));

    applyTerminalFailure(&item, "INVALID_BODY", "body too long");
    try std.testing.expectEqual(State.failed, item.state);
    try std.testing.expectEqualStrings("INVALID_BODY", item.last_error_code.?);
    try std.testing.expectEqualStrings("body too long", item.last_error_message.?);
    try std.testing.expect(!isDue(&item, 10000));

    try resetForRetry(&item, 5000);
    try std.testing.expectEqual(State.pending, item.state);
    try std.testing.expectEqual(@as(u32, 0), item.attempts);
    try std.testing.expectEqual(@as(i64, 5000), item.next_attempt_at);
    try std.testing.expect(item.last_error_code == null);
    try std.testing.expect(item.last_error_message == null);
    try std.testing.expectError(error.NotFailed, resetForRetry(&item, 6000));
}

test "kind pauses expire independently" {
    var pauses: Pauses = .{};
    try std.testing.expect(!pauses.isPaused(.message, 100));
    try std.testing.expect(!pauses.isPaused(.close, 100));

    pauses.pause(.message, 200);
    try std.testing.expect(pauses.isPaused(.message, 199));
    try std.testing.expect(!pauses.isPaused(.message, 200));
    try std.testing.expect(!pauses.isPaused(.close, 199));

    pauses.pause(.message, 150);
    try std.testing.expectEqual(@as(i64, 200), pauses.pausedUntil(.message));
    pauses.pause(.close, 300);
    try std.testing.expectEqual(@as(i64, 300), pauses.pausedUntil(.close));

    pauses.clearExpired(200);
    try std.testing.expectEqual(@as(i64, 0), pauses.pausedUntil(.message));
    try std.testing.expectEqual(@as(i64, 300), pauses.pausedUntil(.close));
}

test "due scheduling orders globally and blocks per-chat FIFO" {
    const allocator = std.testing.allocator;

    var earlier_blocked = try newMessage("chat-a-0001", "dvr_a", "a1", "[]", 10);
    applyRetry(&earlier_blocked, 1000, 0);
    earlier_blocked.next_attempt_at = 2000;

    const later_same_chat = try newMessage("chat-a-0002", "dvr_a", "a2", "[]", 20);
    const other_chat_due = try newMessage("chat-b-0001", "dvr_b", "b1", "[]", 30);
    var other_chat_delayed = try newMessage("chat-b-0002", "dvr_b", "b2", "[]", 40);
    applyTerminalFailure(&other_chat_delayed, "INVALID_BODY", "bad");
    const failed_not_blocking = try newMessage("chat-b-0003", "dvr_b", "b3", "[]", 50);

    const items = [_]Item{
        earlier_blocked,
        later_same_chat,
        other_chat_due,
        other_chat_delayed,
        failed_not_blocking,
    };
    const due = try selectDue(allocator, &items, null, 1500);
    defer allocator.free(due);
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(@as(usize, 2), due[0]);

    const due_later = try selectDue(allocator, &items, null, 2000);
    defer allocator.free(due_later);
    // At 2000 the earlier chat-a row becomes eligible; later chat-a row stays
    // blocked behind it; chat-b's earliest pending row (index 2) is selected.
    try std.testing.expectEqual(@as(usize, 2), due_later.len);
    try std.testing.expectEqual(@as(usize, 0), due_later[0]);
    try std.testing.expectEqual(@as(usize, 2), due_later[1]);

    // Once the earlier row leaves pending, the next chat-a row is schedulable.
    var cleared = items;
    applyTerminalFailure(&cleared[0], "INVALID_BODY", "bad");
    const after_clear = try selectDue(allocator, &cleared, null, 2000);
    defer allocator.free(after_clear);
    try std.testing.expectEqual(@as(usize, 2), after_clear.len);
    try std.testing.expectEqual(@as(usize, 1), after_clear[0]);
    try std.testing.expectEqual(@as(usize, 2), after_clear[1]);

    var pauses: Pauses = .{};
    pauses.pause(.message, 1600);
    const paused_due = try selectDue(allocator, &items, &pauses, 1500);
    defer allocator.free(paused_due);
    try std.testing.expectEqual(@as(usize, 0), paused_due.len);
}

test "close ordering waits behind earlier pending rows and later rows follow" {
    const allocator = std.testing.allocator;
    const message = try newMessage("order-0001", "dvr_a", "hello", "[]", 10);
    const close = try newClose("order-0002", "dvr_a", 20);
    const later = try newMessage("order-0003", "dvr_a", "too late", "[]", 30);
    const items = [_]Item{ message, close, later };

    const due = try selectDue(allocator, &items, null, 100);
    defer allocator.free(due);
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(@as(usize, 0), due[0]);

    var with_message_failed = items;
    applyTerminalFailure(&with_message_failed[0], "INVALID_BODY", "bad");
    const close_due = try selectDue(allocator, &with_message_failed, null, 100);
    defer allocator.free(close_due);
    try std.testing.expectEqual(@as(usize, 1), close_due.len);
    try std.testing.expectEqual(@as(usize, 1), close_due[0]);

    var with_close_failed = with_message_failed;
    applyTerminalFailure(&with_close_failed[1], "CHAT_CLOSED", "closed");
    const later_due = try selectDue(allocator, &with_close_failed, null, 100);
    defer allocator.free(later_due);
    // The later message remains queued and is selected once earlier rows are
    // no longer pending; store side effects normally fail it on ack/close.
    try std.testing.expectEqual(@as(usize, 1), later_due.len);
    try std.testing.expectEqual(@as(usize, 2), later_due[0]);
}
