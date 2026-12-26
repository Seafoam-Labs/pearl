//! Session-bus desktop notifications for live community replies.
//!
//! Calls `org.freedesktop.Notifications.Notify` on the session bus with one
//! replaceable notification per chat, listens for `ActionInvoked` to raise the
//! window and select the chat, and closes notifications when the chat is
//! dismissed. DND and lock-screen handling stays with the notification server:
//! this client always sends the request and never bypasses server policy.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");

pub const app_name = "Kelpie - Support";
pub const app_icon = "org.devario.Kelpie";
pub const summary = "Community reply";
pub const action_key = "default";
pub const action_label = "Open";
pub const desktop_entry = "org.devario.Kelpie";
pub const max_body_codepoints: usize = 200;
/// Both calls run on the GTK main thread, so the timeouts stay short: a local
/// notification server round-trip is sub-millisecond, and an unresponsive one
/// must not be able to stall the UI.
pub const default_timeout_ms: u32 = 500;
pub const close_timeout_ms: u32 = 250;

pub const Callbacks = struct {
    context: ?*anyopaque = null,
    /// Invoked with the chat id when the notification's default action fires.
    action_invoked: ?*const fn (?*anyopaque, []const u8) void = null,
    /// Invoked when the notification server closes a tracked notification.
    closed: ?*const fn (?*anyopaque, id: u32, reason: u32) void = null,
};

/// Owns the chat-id to server-notification-id map. Kept free of GIO/GVariant
/// so replacement and close bookkeeping stay unit-testable without a bus.
pub const Tracker = struct {
    const Entry = struct {
        chat_id: []u8,
        id: u32,
    };

    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(allocator: std.mem.Allocator) Tracker {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Tracker) void {
        self.clear();
        self.entries.deinit(self.allocator);
    }

    /// Server id to pass as `replaces_id` when a chat already has a notice.
    pub fn replacesId(self: *const Tracker, chat_id: []const u8) ?u32 {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.chat_id, chat_id)) return entry.id;
        }
        return null;
    }

    pub fn record(self: *Tracker, chat_id: []const u8, id: u32) !void {
        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.chat_id, chat_id)) {
                entry.id = id;
                return;
            }
        }
        const owned = try self.allocator.dupe(u8, chat_id);
        errdefer self.allocator.free(owned);
        try self.entries.append(self.allocator, .{ .chat_id = owned, .id = id });
    }

    /// Remove by server id and hand back the owned chat id.
    pub fn removeById(self: *Tracker, id: u32) ?[]u8 {
        for (self.entries.items, 0..) |entry, index| {
            if (entry.id == id) {
                const removed = self.entries.orderedRemove(index);
                return removed.chat_id;
            }
        }
        return null;
    }

    /// Remove by chat id, returning the server id to close.
    pub fn removeChat(self: *Tracker, chat_id: []const u8) ?u32 {
        for (self.entries.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.chat_id, chat_id)) {
                const removed = self.entries.orderedRemove(index);
                const id = removed.id;
                self.allocator.free(removed.chat_id);
                return id;
            }
        }
        return null;
    }

    pub fn clear(self: *Tracker) void {
        for (self.entries.items) |entry| self.allocator.free(entry.chat_id);
        self.entries.clearRetainingCapacity();
    }

    pub fn count(self: *const Tracker) usize {
        return self.entries.items.len;
    }
};

fn nextCodepointLen(text: []const u8, index: usize) usize {
    const len = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
    return @min(len, text.len - index);
}

/// Collapse line breaks (including Unicode separators), control whitespace and
/// no-break spaces into single spaces and trim the ends so the notification
/// body is one bounded line.
fn normalizeLine(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var pending_space = false;
    var started = false;
    var index: usize = 0;
    while (index < text.len) {
        const len = nextCodepointLen(text, index);
        const slice = text[index .. index + len];
        const cp = std.unicode.utf8Decode(slice) catch {
            index += len;
            continue;
        };
        index += len;
        if (cp == '\r' or cp == '\n' or cp == '\t' or cp == ' ' or cp < 0x20 or cp == 0x7f or
            cp == 0xa0 or cp == 0x2028 or cp == 0x2029)
        {
            if (started) pending_space = true;
            continue;
        }
        if (pending_space) {
            try out.append(allocator, ' ');
            pending_space = false;
        }
        try out.appendSlice(allocator, slice);
        started = true;
    }
    return out.toOwnedSlice(allocator);
}

/// Truncate to at most `max_codepoints` UTF-8 code points, ending in an ellipsis
/// when anything was cut. Never splits a multi-byte sequence.
pub fn truncateCodepoints(allocator: std.mem.Allocator, text: []const u8, max_codepoints: usize) ![]u8 {
    if (max_codepoints == 0) return allocator.dupe(u8, "");
    var total: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        index += nextCodepointLen(text, index);
        total += 1;
    }
    if (total <= max_codepoints) return allocator.dupe(u8, text);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    index = 0;
    var count: usize = 0;
    while (index < text.len and count < max_codepoints - 1) {
        const len = nextCodepointLen(text, index);
        try out.appendSlice(allocator, text[index .. index + len]);
        index += len;
        count += 1;
    }
    try out.appendSlice(allocator, "…");
    return out.toOwnedSlice(allocator);
}

/// Build `author: truncated body`, with collapsed newlines and at most
/// `max_body_codepoints` code points. An empty body yields just the author.
pub fn formatBody(allocator: std.mem.Allocator, author: []const u8, body: []const u8) ![]u8 {
    const clean_author = try normalizeLine(allocator, author);
    defer allocator.free(clean_author);
    const clean_body = try normalizeLine(allocator, body);
    defer allocator.free(clean_body);

    const chosen_author = if (clean_author.len != 0) clean_author else app_name;
    var combined: std.ArrayList(u8) = .empty;
    defer combined.deinit(allocator);
    try combined.appendSlice(allocator, chosen_author);
    if (clean_body.len != 0) {
        try combined.appendSlice(allocator, ": ");
        try combined.appendSlice(allocator, clean_body);
    }
    return truncateCodepoints(allocator, combined.items, max_body_codepoints);
}

pub const Notifications = struct {
    allocator: std.mem.Allocator,
    callbacks: Callbacks = .{},
    tracker: Tracker,
    conn: ?*gio.DBusConnection = null,
    subscription: c_uint = 0,
    watcher: c_uint = 0,
    owner_buf: [128]u8 = undefined,
    owner_len: usize = 0,
    started: bool = false,

    pub fn init(allocator: std.mem.Allocator, callbacks: Callbacks) Notifications {
        return .{
            .allocator = allocator,
            .callbacks = callbacks,
            .tracker = Tracker.init(allocator),
        };
    }

    pub fn start(self: *Notifications) void {
        if (self.started) return;
        self.started = true;
        var err: ?*glib.Error = null;
        const conn = gio.busGetSync(.session, null, &err) orelse {
            if (err) |e| e.free();
            self.started = false;
            return;
        };
        if (err) |e| e.free();
        conn.setExitOnClose(0);
        self.conn = conn;
        self.subscription = conn.signalSubscribe(
            null,
            "org.freedesktop.Notifications",
            null,
            "/org/freedesktop/Notifications",
            null,
            gio.DBusSignalFlags.flags_none,
            signalReceived,
            self,
            null,
        );
        self.watcher = gio.busWatchNameOnConnection(
            conn,
            "org.freedesktop.Notifications",
            .{},
            nameAppeared,
            nameVanished,
            self,
            null,
        );
    }

    pub fn deinit(self: *Notifications) void {
        if (self.conn) |conn| {
            if (self.subscription != 0) {
                conn.signalUnsubscribe(self.subscription);
                self.subscription = 0;
            }
            if (self.watcher != 0) {
                gio.busUnwatchName(self.watcher);
                self.watcher = 0;
            }
            for (self.tracker.entries.items) |entry| self.closeId(entry.id);
            conn.unref();
            self.conn = null;
        }
        self.tracker.clear();
        self.tracker.deinit();
        self.owner_len = 0;
        self.started = false;
    }

    /// Send or replace the chat's notification. Returns false when the session
    /// bus or notification service is unavailable; failures are best-effort.
    pub fn notifyMessage(
        self: *Notifications,
        chat_id: []const u8,
        author: []const u8,
        body: []const u8,
    ) bool {
        const conn = self.conn orelse return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const formatted = formatBody(a, author, body) catch return false;
        const body_z = a.dupeSentinel(u8, formatted, 0) catch return false;

        const replaces: u32 = self.tracker.replacesId(chat_id) orelse 0;

        const entry_type = glib.VariantType.new("{sv}");
        defer entry_type.free();
        const hints = blk: {
            const key = glib.Variant.newString("desktop-entry");
            const value = glib.Variant.newVariant(glib.Variant.newString(desktop_entry));
            const entry = glib.Variant.newDictEntry(key, value);
            var items = [_]*glib.Variant{entry};
            break :blk glib.Variant.newArray(entry_type, &items, items.len);
        };

        var action_items = [_]?[*:0]const u8{ action_key, action_label, null };
        const actions = glib.Variant.newStrv(&action_items, 2);

        var children = [_]*glib.Variant{
            glib.Variant.newString(app_name),
            glib.Variant.newUint32(replaces),
            glib.Variant.newString(app_icon),
            glib.Variant.newString(summary),
            glib.Variant.newString(body_z.ptr),
            actions,
            hints,
            glib.Variant.newInt32(-1),
        };
        const params = glib.Variant.newTuple(&children, children.len);
        _ = params.refSink();
        defer params.unref();

        const reply_type = glib.VariantType.new("(u)");
        defer reply_type.free();
        var err: ?*glib.Error = null;
        const reply = conn.callSync(
            "org.freedesktop.Notifications",
            "/org/freedesktop/Notifications",
            "org.freedesktop.Notifications",
            "Notify",
            params,
            reply_type,
            .{ .no_auto_start = false },
            default_timeout_ms,
            null,
            &err,
        );
        if (err) |e| {
            e.free();
            return false;
        }
        const reply_v = reply orelse return false;
        defer reply_v.unref();
        if (reply_v.nChildren() < 1) return false;
        const id_child = childValue(reply_v, 0) orelse return false;
        defer id_child.unref();
        if (!std.mem.eql(u8, std.mem.span(id_child.getTypeString()), "u")) return false;
        const id = id_child.getUint32();
        self.tracker.record(chat_id, id) catch {
            self.closeId(id);
            return false;
        };
        return true;
    }

    /// Close and forget any notification belonging to the chat.
    pub fn dismissChat(self: *Notifications, chat_id: []const u8) bool {
        const id = self.tracker.removeChat(chat_id) orelse return false;
        self.closeId(id);
        return true;
    }

    pub fn dismissAll(self: *Notifications) void {
        for (self.tracker.entries.items) |entry| self.closeId(entry.id);
        self.tracker.clear();
    }

    fn closeId(self: *Notifications, id: u32) void {
        const conn = self.conn orelse return;
        const id_v = glib.Variant.newUint32(id);
        var children = [_]*glib.Variant{id_v};
        const params = glib.Variant.newTuple(&children, 1);
        _ = params.refSink();
        defer params.unref();
        var err: ?*glib.Error = null;
        const reply = conn.callSync(
            "org.freedesktop.Notifications",
            "/org/freedesktop/Notifications",
            "org.freedesktop.Notifications",
            "CloseNotification",
            params,
            null,
            .{ .no_auto_start = true },
            close_timeout_ms,
            null,
            &err,
        );
        if (err) |e| e.free();
        if (reply) |value| value.unref();
    }

    fn nameAppeared(
        _: *gio.DBusConnection,
        _: [*:0]const u8,
        owner: [*:0]const u8,
        data: ?*anyopaque,
    ) callconv(.c) void {
        const self: *Notifications = @ptrCast(@alignCast(data.?));
        const text = std.mem.span(owner);
        const changed = self.owner_len != 0 and
            (text.len != self.owner_len or !std.mem.eql(u8, text, self.owner_buf[0..self.owner_len]));
        if (changed) self.tracker.clear();
        const len = @min(text.len, self.owner_buf.len);
        @memcpy(self.owner_buf[0..len], text[0..len]);
        self.owner_len = len;
    }

    fn nameVanished(
        _: *gio.DBusConnection,
        _: [*:0]const u8,
        data: ?*anyopaque,
    ) callconv(.c) void {
        const self: *Notifications = @ptrCast(@alignCast(data.?));
        self.tracker.clear();
        self.owner_len = 0;
    }

    fn signalReceived(
        _: *gio.DBusConnection,
        _: ?[*:0]const u8,
        _: [*:0]const u8,
        _: [*:0]const u8,
        signal_name: [*:0]const u8,
        params: *glib.Variant,
        data: ?*anyopaque,
    ) callconv(.c) void {
        const self: *Notifications = @ptrCast(@alignCast(data.?));
        const name = std.mem.span(signal_name);
        if (std.mem.eql(u8, name, "ActionInvoked")) {
            if (params.nChildren() < 2) return;
            const id_child = childValue(params, 0) orelse return;
            defer id_child.unref();
            if (!std.mem.eql(u8, std.mem.span(id_child.getTypeString()), "u")) return;
            const key_child = childValue(params, 1) orelse return;
            defer key_child.unref();
            if (!std.mem.eql(u8, std.mem.span(key_child.getTypeString()), "s")) return;
            var key_len: usize = 0;
            const key_ptr = key_child.getString(&key_len);
            const key = key_ptr[0..key_len];
            if (!std.mem.eql(u8, key, action_key)) return;
            const id = id_child.getUint32();
            if (self.tracker.removeById(id)) |chat_id| {
                defer self.allocator.free(chat_id);
                self.closeId(id);
                if (self.callbacks.action_invoked) |cb| cb(self.callbacks.context, chat_id);
            }
            return;
        }
        if (std.mem.eql(u8, name, "NotificationClosed")) {
            if (params.nChildren() < 2) return;
            const id_child = childValue(params, 0) orelse return;
            defer id_child.unref();
            const reason_child = childValue(params, 1) orelse return;
            defer reason_child.unref();
            if (!std.mem.eql(u8, std.mem.span(id_child.getTypeString()), "u")) return;
            if (!std.mem.eql(u8, std.mem.span(reason_child.getTypeString()), "u")) return;
            const id = id_child.getUint32();
            const reason = reason_child.getUint32();
            if (self.tracker.removeById(id)) |chat_id| {
                self.allocator.free(chat_id);
                if (self.callbacks.closed) |cb| cb(self.callbacks.context, id, reason);
            }
        }
    }
};

fn childValue(params: *glib.Variant, index: usize) ?*glib.Variant {
    if (params.nChildren() <= index) return null;
    return params.getChildValue(index);
}

// -------------------------------------------------------------------- tests

const testing = std.testing;

test "notification body collapses newlines, trims and keeps author prefix" {
    const allocator = testing.allocator;
    const formatted = try formatBody(allocator, "Seafoam Community · Ada", "  Hello\n\n  world\r\nagain\tnow  ");
    defer allocator.free(formatted);
    try testing.expectEqualStrings("Seafoam Community · Ada: Hello world again now", formatted);

    const empty_body = try formatBody(allocator, "Seafoam Community · Ada", "\n\n");
    defer allocator.free(empty_body);
    try testing.expectEqualStrings("Seafoam Community · Ada", empty_body);

    const no_author = try formatBody(allocator, "  ", "Hi there");
    defer allocator.free(no_author);
    try testing.expectEqualStrings("Kelpie - Support: Hi there", no_author);

    const unicode_breaks = try formatBody(allocator, "Ada", "one\u{2028}two\u{2029}three\u{a0}four");
    defer allocator.free(unicode_breaks);
    try testing.expectEqualStrings("Ada: one two three four", unicode_breaks);
}

test "notification body truncates at 200 code points without splitting UTF-8" {
    const allocator = testing.allocator;
    // Multi-byte code points across the limit must stay valid and bounded.
    var source_buf: [4 * (max_body_codepoints + 30)]u8 = undefined;
    var source_len: usize = 0;
    for (0..max_body_codepoints + 30) |_| {
        @memcpy(source_buf[source_len..][0..4], "👋");
        source_len += 4;
    }
    const formatted = try formatBody(allocator, "Seafoam Community", source_buf[0..source_len]);
    defer allocator.free(formatted);
    try testing.expect(std.unicode.utf8ValidateSlice(formatted));
    try testing.expectEqual(max_body_codepoints, std.unicode.utf8CountCodepoints(formatted) catch 0);
    try testing.expect(std.mem.endsWith(u8, formatted, "…"));

    const short = try truncateCodepoints(allocator, "abc", 5);
    defer allocator.free(short);
    try testing.expectEqualStrings("abc", short);
    const one = try truncateCodepoints(allocator, "abcdef", 1);
    defer allocator.free(one);
    try testing.expectEqualStrings("…", one);
}

test "notification tracker replaces per chat and removes by id or chat" {
    var tracker = Tracker.init(testing.allocator);
    defer tracker.deinit();

    try testing.expect(tracker.replacesId("chat-a") == null);
    try tracker.record("chat-a", 7);
    try testing.expectEqual(@as(?u32, 7), tracker.replacesId("chat-a"));
    try tracker.record("chat-a", 9);
    try testing.expectEqual(@as(?u32, 9), tracker.replacesId("chat-a"));
    try testing.expectEqual(@as(usize, 1), tracker.count());

    try tracker.record("chat-b", 11);
    try testing.expectEqual(@as(usize, 2), tracker.count());
    const taken = tracker.removeById(9) orelse return error.TestExpectedEqual;
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("chat-a", taken);
    try testing.expect(tracker.replacesId("chat-a") == null);
    try testing.expectEqual(@as(?u32, 11), tracker.removeChat("chat-b"));
    try testing.expectEqual(@as(?u32, null), tracker.removeChat("chat-b"));
    try testing.expectEqual(@as(usize, 0), tracker.count());
}
