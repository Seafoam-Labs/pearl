//! SQLite persistence for the Kelpie daemon (`state.db`).
//!
//! Owns the local chat/message cache, per-chat sync cursors, outbox rows and
//! schema migrations. Access is single-owner on the daemon main thread; no
//! GLib/GIO/GTK/libcurl imports are allowed here.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const Dir = Io.Dir;

const sqlite = @import("kelpie_sqlite");
const wire = @import("wire");
const outbox = @import("outbox");
const paths = @import("paths");

pub const schema_version: u32 = 1;
pub const default_message_limit: u32 = 200;
pub const max_message_limit: u32 = 500;
pub const max_attachments_json_bytes: usize = 64 * 1024;

const schema_v1_tables =
    \\CREATE TABLE IF NOT EXISTS chats (
    \\  chat_id TEXT PRIMARY KEY,
    \\  subject TEXT NOT NULL,
    \\  status TEXT NOT NULL CHECK(status IN ('open','closed')),
    \\  short_code TEXT NOT NULL,
    \\  created_at TEXT NOT NULL,
    \\  last_activity TEXT NOT NULL,
    \\  expires_at TEXT NOT NULL,
    \\  last_seen_id TEXT,
    \\  last_synced_at INTEGER
    \\);
    \\CREATE TABLE IF NOT EXISTS messages (
    \\  id TEXT PRIMARY KEY,
    \\  id_num INTEGER NOT NULL,
    \\  chat_id TEXT NOT NULL REFERENCES chats(chat_id) ON DELETE CASCADE,
    \\  direction TEXT NOT NULL CHECK(direction IN ('user','staff')),
    \\  author TEXT NOT NULL,
    \\  body TEXT NOT NULL,
    \\  attachments TEXT NOT NULL DEFAULT '[]',
    \\  created_at TEXT NOT NULL,
    \\  client_msg_id TEXT,
    \\  UNIQUE(chat_id, client_msg_id)
    \\);
    \\CREATE INDEX IF NOT EXISTS messages_chat_order ON messages(chat_id, id_num);
    \\CREATE TABLE IF NOT EXISTS outbox (
    \\  client_msg_id TEXT PRIMARY KEY,
    \\  kind TEXT NOT NULL CHECK(kind IN ('message','close')),
    \\  chat_id TEXT NOT NULL REFERENCES chats(chat_id) ON DELETE CASCADE,
    \\  body TEXT NOT NULL DEFAULT '',
    \\  attachment_ids TEXT NOT NULL DEFAULT '[]',
    \\  state TEXT NOT NULL CHECK(state IN ('pending','failed')),
    \\  attempts INTEGER NOT NULL DEFAULT 0,
    \\  next_attempt_at INTEGER NOT NULL DEFAULT 0,
    \\  last_error_code TEXT,
    \\  last_error_message TEXT,
    \\  created_at INTEGER NOT NULL,
    \\  confirmed_message_id TEXT
    \\);
    \\CREATE INDEX IF NOT EXISTS outbox_due ON outbox(state, chat_id, next_attempt_at, created_at);
;

const Statement = struct {
    ptr: *sqlite.sqlite3_stmt,

    fn finalize(self: *Statement) void {
        _ = sqlite.sqlite3_finalize(self.ptr);
        self.* = undefined;
    }

    fn bindText(self: *Statement, index: c_int, text: []const u8) !void {
        const rc = sqlite.sqlite3_bind_text(self.ptr, index, text.ptr, @intCast(text.len), sqlite.SQLITE_TRANSIENT);
        try checkRc(rc);
    }

    fn bindOptionalText(self: *Statement, index: c_int, text: ?[]const u8) !void {
        if (text) |value| return self.bindText(index, value);
        try checkRc(sqlite.sqlite3_bind_null(self.ptr, index));
    }

    fn bindI64(self: *Statement, index: c_int, value: i64) !void {
        try checkRc(sqlite.sqlite3_bind_int64(self.ptr, index, value));
    }

    fn bindU32(self: *Statement, index: c_int, value: u32) !void {
        try checkRc(sqlite.sqlite3_bind_int64(self.ptr, index, @intCast(value)));
    }

    fn stepRow(self: *Statement) !bool {
        const rc = sqlite.sqlite3_step(self.ptr);
        if (rc == sqlite.SQLITE_ROW) return true;
        if (rc == sqlite.SQLITE_DONE) return false;
        try checkRc(rc);
        return false;
    }

    fn stepDone(self: *Statement) !void {
        const rc = sqlite.sqlite3_step(self.ptr);
        if (rc == sqlite.SQLITE_DONE) return;
        try checkRc(rc);
    }

    fn columnText(self: *const Statement, index: c_int) []const u8 {
        const ptr = sqlite.sqlite3_column_text(self.ptr, index);
        const len = sqlite.sqlite3_column_bytes(self.ptr, index);
        if (ptr == null or len <= 0) return "";
        return ptr[0..@intCast(len)];
    }

    fn columnOptionalText(self: *const Statement, index: c_int) ?[]const u8 {
        if (sqlite.sqlite3_column_type(self.ptr, index) == sqlite.SQLITE_NULL) return null;
        return self.columnText(index);
    }

    fn columnI64(self: *const Statement, index: c_int) i64 {
        return sqlite.sqlite3_column_int64(self.ptr, index);
    }

    fn columnOptionalI64(self: *const Statement, index: c_int) ?i64 {
        if (sqlite.sqlite3_column_type(self.ptr, index) == sqlite.SQLITE_NULL) return null;
        return self.columnI64(index);
    }
};

fn checkRc(rc: c_int) !void {
    if (rc == sqlite.SQLITE_OK) return;
    return switch (rc & 0xff) {
        sqlite.SQLITE_BUSY, sqlite.SQLITE_LOCKED => error.SqliteBusy,
        sqlite.SQLITE_CONSTRAINT => error.SqliteConstraint,
        sqlite.SQLITE_CORRUPT, sqlite.SQLITE_NOTADB => error.CorruptDatabase,
        else => error.SqliteError,
    };
}

pub const ChatResult = struct {
    arena: std.heap.ArenaAllocator,
    chat: wire.Chat,
    last_seen_id: ?[]const u8 = null,
    last_synced_at: ?i64 = null,

    pub fn deinit(self: *ChatResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const ChatList = struct {
    arena: std.heap.ArenaAllocator,
    items: []wire.Chat,

    pub fn deinit(self: *ChatList) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const MessageList = struct {
    arena: std.heap.ArenaAllocator,
    items: []wire.Message,

    pub fn deinit(self: *MessageList) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const OutboxList = struct {
    arena: std.heap.ArenaAllocator,
    items: []outbox.Item,

    pub fn deinit(self: *OutboxList) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const OutboxResult = struct {
    arena: std.heap.ArenaAllocator,
    item: outbox.Item,

    pub fn deinit(self: *OutboxResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const PurgeResult = struct {
    arena: std.heap.ArenaAllocator,
    removed_chat_ids: []const []const u8,

    pub fn deinit(self: *PurgeResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const OutboxCounts = struct {
    pending: u32 = 0,
    failed: u32 = 0,
};

pub const MergeResult = struct {
    inserted: u32 = 0,
    updated: u32 = 0,
    seen: u32 = 0,
};

pub const Store = struct {
    db: ?*sqlite.sqlite3,
    allocator: std.mem.Allocator,

    pub fn open(io: Io, allocator: std.mem.Allocator, db_path: []const u8) !Store {
        if (db_path.len == 0) return error.InvalidPath;
        const cwd = Dir.cwd();

        const file = try cwd.createFile(io, db_path, .{
            .truncate = false,
            .permissions = paths.file_mode_private,
        });
        file.close(io);
        try cwd.setFilePermissions(io, db_path, paths.file_mode_private, .{});

        const path_z = try allocator.allocSentinel(u8, db_path.len, 0);
        defer allocator.free(path_z);
        @memcpy(path_z, db_path);

        var raw: ?*sqlite.sqlite3 = null;
        const rc = sqlite.sqlite3_open_v2(
            path_z.ptr,
            &raw,
            sqlite.SQLITE_OPEN_READWRITE | sqlite.SQLITE_OPEN_CREATE | sqlite.SQLITE_OPEN_FULLMUTEX,
            null,
        );
        if (rc != sqlite.SQLITE_OK) {
            if (raw != null) _ = sqlite.sqlite3_close_v2(raw);
            try checkRc(rc);
            return error.SqliteError;
        }

        var store = Store{ .db = raw, .allocator = allocator };
        errdefer store.close();
        try store.configure();
        try store.migrate();
        try chmodSidecarFiles(io, allocator, db_path);
        return store;
    }

    pub fn close(self: *Store) void {
        if (self.db) |db| {
            _ = sqlite.sqlite3_wal_checkpoint_v2(db, null, sqlite.SQLITE_CHECKPOINT_TRUNCATE, null, null);
            _ = sqlite.sqlite3_close_v2(db);
            self.db = null;
        }
    }

    pub fn deinit(self: *Store) void {
        self.close();
    }

    fn conn(self: *Store) *sqlite.sqlite3 {
        return self.db orelse unreachable;
    }

    fn exec(self: *Store, sql: [:0]const u8) !void {
        const rc = sqlite.sqlite3_exec(self.conn(), sql.ptr, null, null, null);
        try checkRc(rc);
    }

    fn prepare(self: *Store, sql: [:0]const u8) !Statement {
        var raw: ?*sqlite.sqlite3_stmt = null;
        const rc = sqlite.sqlite3_prepare_v2(self.conn(), sql.ptr, -1, &raw, null);
        try checkRc(rc);
        return .{ .ptr = raw orelse return error.SqliteError };
    }

    fn begin(self: *Store) !void {
        try self.exec("BEGIN IMMEDIATE;");
    }

    fn commit(self: *Store) !void {
        try self.exec("COMMIT;");
    }

    fn rollback(self: *Store) void {
        self.exec("ROLLBACK;") catch {};
    }

    fn configure(self: *Store) !void {
        try self.exec("PRAGMA journal_mode=WAL;");
        try self.exec("PRAGMA synchronous=NORMAL;");
        try self.exec("PRAGMA foreign_keys=ON;");
        try self.exec("PRAGMA busy_timeout=5000;");
    }

    fn migrate(self: *Store) !void {
        try self.begin();
        errdefer self.rollback();

        try self.exec("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;");
        var current: u32 = 0;
        {
            var stmt = try self.prepare("SELECT value FROM meta WHERE key='schema_version';");
            defer stmt.finalize();
            if (try stmt.stepRow()) {
                current = std.fmt.parseInt(u32, stmt.columnText(0), 10) catch return error.CorruptDatabase;
            }
        }
        if (current > schema_version) return error.UnsupportedSchemaVersion;
        if (current == 0) {
            try self.exec(schema_v1_tables);
            var stmt = try self.prepare(set_schema_version_sql);
            defer stmt.finalize();
            try stmt.stepDone();
        }
        try self.commit();
    }

    pub fn schemaVersion(self: *Store) !u32 {
        var stmt = try self.prepare("SELECT value FROM meta WHERE key='schema_version';");
        defer stmt.finalize();
        if (!try stmt.stepRow()) return 0;
        return std.fmt.parseInt(u32, stmt.columnText(0), 10) catch error.CorruptDatabase;
    }

    // ---------------------------------------------------------------- chats

    pub fn upsertChat(self: *Store, chat: *const wire.Chat) !void {
        var stmt = try self.prepare(
            \\INSERT INTO chats (chat_id, subject, status, short_code, created_at, last_activity, expires_at)
            \\VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
            \\ON CONFLICT(chat_id) DO UPDATE SET
            \\  subject = excluded.subject,
            \\  status = CASE WHEN chats.status = 'closed' THEN 'closed' ELSE excluded.status END,
            \\  short_code = excluded.short_code,
            \\  created_at = excluded.created_at,
            \\  last_activity = CASE WHEN chats.last_activity > excluded.last_activity THEN chats.last_activity ELSE excluded.last_activity END,
            \\  expires_at = CASE WHEN chats.expires_at > excluded.expires_at THEN chats.expires_at ELSE excluded.expires_at END
        );
        defer stmt.finalize();
        try stmt.bindText(1, chat.chat_id);
        try stmt.bindText(2, chat.subject);
        try stmt.bindText(3, chat.status.text());
        try stmt.bindText(4, chat.short_code);
        try stmt.bindText(5, chat.created_at);
        try stmt.bindText(6, chat.last_activity);
        try stmt.bindText(7, chat.expires_at);
        try stmt.stepDone();
    }

    pub fn setChatStatus(self: *Store, chat_id: []const u8, status: wire.ChatStatus) !void {
        var stmt = try self.prepare("UPDATE chats SET status = ?1 WHERE chat_id = ?2;");
        defer stmt.finalize();
        try stmt.bindText(1, status.text());
        try stmt.bindText(2, chat_id);
        try stmt.stepDone();
        if (sqlite.sqlite3_changes(self.conn()) == 0) return error.NotFound;
    }

    pub fn setChatLastSynced(self: *Store, chat_id: []const u8, unix_seconds: i64) !void {
        var stmt = try self.prepare("UPDATE chats SET last_synced_at = ?1 WHERE chat_id = ?2;");
        defer stmt.finalize();
        try stmt.bindI64(1, unix_seconds);
        try stmt.bindText(2, chat_id);
        try stmt.stepDone();
        if (sqlite.sqlite3_changes(self.conn()) == 0) return error.NotFound;
    }

    pub fn removeChat(self: *Store, chat_id: []const u8) !bool {
        var stmt = try self.prepare("DELETE FROM chats WHERE chat_id = ?1;");
        defer stmt.finalize();
        try stmt.bindText(1, chat_id);
        try stmt.stepDone();
        return sqlite.sqlite3_changes(self.conn()) > 0;
    }

    pub fn getChat(self: *Store, allocator: std.mem.Allocator, chat_id: []const u8) !?ChatResult {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const arena_alloc = arena.allocator();

        var stmt = try self.prepare(
            "SELECT chat_id, subject, status, short_code, created_at, last_activity, expires_at, last_seen_id, last_synced_at FROM chats WHERE chat_id = ?1;",
        );
        defer stmt.finalize();
        try stmt.bindText(1, chat_id);
        if (!try stmt.stepRow()) {
            arena.deinit();
            return null;
        }
        const chat = try readChatRow(&stmt, arena_alloc);
        const last_seen_id = if (stmt.columnOptionalText(7)) |text| try arena_alloc.dupe(u8, text) else null;
        const last_synced_at = stmt.columnOptionalI64(8);
        return .{
            .arena = arena,
            .chat = chat,
            .last_seen_id = last_seen_id,
            .last_synced_at = last_synced_at,
        };
    }

    pub fn listChats(self: *Store, allocator: std.mem.Allocator) !ChatList {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const arena_alloc = arena.allocator();

        var stmt = try self.prepare(
            "SELECT chat_id, subject, status, short_code, created_at, last_activity, expires_at, last_seen_id, last_synced_at FROM chats ORDER BY last_activity DESC, created_at DESC, chat_id ASC;",
        );
        defer stmt.finalize();
        var items: std.ArrayList(wire.Chat) = .empty;
        while (try stmt.stepRow()) {
            try items.append(arena_alloc, try readChatRow(&stmt, arena_alloc));
        }
        const owned_items = try items.toOwnedSlice(arena_alloc);
        return .{
            .arena = arena,
            .items = owned_items,
        };
    }

    pub fn openChatCount(self: *Store) !u32 {
        var stmt = try self.prepare("SELECT COUNT(*) FROM chats WHERE status = 'open';");
        defer stmt.finalize();
        if (!try stmt.stepRow()) return 0;
        return @intCast(stmt.columnI64(0));
    }

    /// Mark a chat closed locally (push/409) and fail its queued messages.
    pub fn markChatClosed(self: *Store, chat_id: []const u8) !u32 {
        try self.begin();
        errdefer self.rollback();
        {
            var stmt = try self.prepare("UPDATE chats SET status = 'closed' WHERE chat_id = ?1;");
            defer stmt.finalize();
            try stmt.bindText(1, chat_id);
            try stmt.stepDone();
            if (sqlite.sqlite3_changes(self.conn()) == 0) return error.NotFound;
        }
        const failed = try self.failPendingMessagesForChatTx(chat_id, outbox.code_chat_closed, "This chat is closed");
        try self.commit();
        return failed;
    }

    pub fn purgeExpired(self: *Store, allocator: std.mem.Allocator, now_iso: []const u8) !PurgeResult {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const arena_alloc = arena.allocator();
        var removed: std.ArrayList([]const u8) = .empty;

        try self.begin();
        errdefer self.rollback();
        {
            var select_stmt = try self.prepare("SELECT chat_id FROM chats WHERE expires_at < ?1 ORDER BY chat_id;");
            defer select_stmt.finalize();
            try select_stmt.bindText(1, now_iso);
            while (try select_stmt.stepRow()) {
                try removed.append(arena_alloc, try arena_alloc.dupe(u8, select_stmt.columnText(0)));
            }
        }
        {
            var delete_stmt = try self.prepare("DELETE FROM chats WHERE expires_at < ?1;");
            defer delete_stmt.finalize();
            try delete_stmt.bindText(1, now_iso);
            try delete_stmt.stepDone();
        }
        try self.commit();
        const removed_ids = try removed.toOwnedSlice(arena_alloc);
        return .{
            .arena = arena,
            .removed_chat_ids = removed_ids,
        };
    }

    // ------------------------------------------------------------- messages

    pub fn insertMessage(self: *Store, message: *const wire.Message) !bool {
        try self.begin();
        errdefer self.rollback();
        const result = try self.insertMessageTx(message, null);
        try self.commit();
        return result.inserted;
    }

    pub fn mergeMessages(self: *Store, messages: []const wire.Message) !MergeResult {
        try self.begin();
        errdefer self.rollback();
        var result: MergeResult = .{};
        for (messages) |*message| {
            result.seen += 1;
            const outcome = try self.insertMessageTx(message, null);
            if (outcome.inserted) {
                result.inserted += 1;
            } else if (outcome.updated) {
                result.updated += 1;
            }
        }
        try self.commit();
        return result;
    }

    const InsertOutcome = struct {
        inserted: bool = false,
        updated: bool = false,
    };

    fn insertMessageTx(self: *Store, message: *const wire.Message, fallback_client_msg_id: ?[]const u8) !InsertOutcome {
        const id_num = try parseMessageId(message.id);
        const attachments_json = try self.attachmentsMetadataJson(message.direction, message.attachments);
        defer self.allocator.free(attachments_json);
        const client_msg_id = message.client_msg_id orelse fallback_client_msg_id;

        var insert_stmt = try self.prepare(
            \\INSERT OR IGNORE INTO messages
            \\  (id, id_num, chat_id, direction, author, body, attachments, created_at, client_msg_id)
            \\VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);
        );
        defer insert_stmt.finalize();
        try insert_stmt.bindText(1, message.id);
        try insert_stmt.bindI64(2, id_num);
        try insert_stmt.bindText(3, message.chat_id);
        try insert_stmt.bindText(4, message.direction.text());
        try insert_stmt.bindText(5, message.author);
        try insert_stmt.bindText(6, message.body);
        try insert_stmt.bindText(7, attachments_json);
        try insert_stmt.bindText(8, message.created_at);
        try insert_stmt.bindOptionalText(9, client_msg_id);
        try insert_stmt.stepDone();

        const inserted = sqlite.sqlite3_changes(self.conn()) > 0;
        if (inserted) {
            var update_stmt = try self.prepare(
                \\UPDATE chats SET
                \\  last_seen_id = CASE WHEN last_seen_id IS NULL OR CAST(last_seen_id AS INTEGER) < ?1
                \\    THEN CAST(?1 AS TEXT) ELSE last_seen_id END,
                \\  last_activity = CASE WHEN last_activity < ?2 THEN ?2 ELSE last_activity END
                \\WHERE chat_id = ?3;
            );
            defer update_stmt.finalize();
            try update_stmt.bindI64(1, id_num);
            try update_stmt.bindText(2, message.created_at);
            try update_stmt.bindText(3, message.chat_id);
            try update_stmt.stepDone();
            if (sqlite.sqlite3_changes(self.conn()) == 0) return error.NotFound;
            return .{ .inserted = true };
        }
        // Existing confirmed messages can receive refreshed attachment URLs
        // (e.g. Fluxer media-proxy URLs after SyncChat); update metadata only.
        var update_attachments = try self.prepare(
            \\UPDATE messages SET attachments = ?1
            \\WHERE id = ?2 AND chat_id = ?3 AND attachments <> ?1;
        );
        defer update_attachments.finalize();
        try update_attachments.bindText(1, attachments_json);
        try update_attachments.bindText(2, message.id);
        try update_attachments.bindText(3, message.chat_id);
        try update_attachments.stepDone();
        return .{ .updated = sqlite.sqlite3_changes(self.conn()) > 0 };
    }

    /// Persist attachment metadata only: own attachment URLs are presigned S3
    /// bearer capabilities and must never reach SQLite. Community reply
    /// attachments carry Fluxer media-proxy URLs that the app fetches directly
    /// (and refreshes via SyncChat if they expire), so reply URLs are kept.
    fn attachmentsMetadataJson(
        self: *Store,
        direction: wire.Direction,
        attachments: []const wire.Attachment,
    ) ![]u8 {
        const sanitized = try self.allocator.alloc(wire.Attachment, attachments.len);
        defer self.allocator.free(sanitized);
        for (attachments, 0..) |attachment, index| {
            sanitized[index] = attachment;
            if (direction == .user) sanitized[index].url = "";
        }
        return std.json.Stringify.valueAlloc(self.allocator, sanitized, .{});
    }

    pub fn listMessages(
        self: *Store,
        allocator: std.mem.Allocator,
        chat_id: []const u8,
        after: ?[]const u8,
        limit: u32,
    ) !MessageList {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const arena_alloc = arena.allocator();

        var after_id: ?i64 = null;
        if (after) |text| {
            if (text.len != 0) after_id = try parseMessageId(text);
        }
        const effective_limit: u32 = if (limit == 0) default_message_limit else @min(limit, max_message_limit);

        var items: std.ArrayList(wire.Message) = .empty;
        {
            var stmt = if (after_id != null)
                try self.prepare(
                    "SELECT id, chat_id, direction, author, body, attachments, created_at, client_msg_id FROM messages WHERE chat_id = ?1 AND id_num > ?2 ORDER BY id_num ASC LIMIT ?3;",
                )
            else
                try self.prepare(
                    "SELECT id, chat_id, direction, author, body, attachments, created_at, client_msg_id FROM messages WHERE chat_id = ?1 ORDER BY id_num ASC LIMIT ?2;",
                );
            defer stmt.finalize();
            try stmt.bindText(1, chat_id);
            if (after_id) |after_num| {
                try stmt.bindI64(2, after_num);
                try stmt.bindU32(3, effective_limit);
            } else {
                try stmt.bindU32(2, effective_limit);
            }
            while (try stmt.stepRow()) {
                try items.append(arena_alloc, try readMessageRow(&stmt, arena_alloc));
            }
        }

        // Pending/failed outbox rows are synthesized after confirmed messages.
        {
            var stmt = try self.prepare(
                \\SELECT client_msg_id, body, state, last_error_code, last_error_message, created_at
                \\FROM outbox
                \\WHERE chat_id = ?1 AND kind = 'message' AND state IN ('pending','failed')
                \\ORDER BY created_at ASC, client_msg_id ASC;
            );
            defer stmt.finalize();
            try stmt.bindText(1, chat_id);
            while (try stmt.stepRow()) {
                const client_msg_id = try arena_alloc.dupe(u8, stmt.columnText(0));
                const body = try arena_alloc.dupe(u8, stmt.columnText(1));
                const item_state = outbox.parseState(stmt.columnText(2)) orelse return error.CorruptDatabase;
                const error_code = stmt.columnOptionalText(3);
                const error_message = stmt.columnOptionalText(4);
                const created_at = try formatUnixSeconds(stmt.columnI64(5));
                var error_info: ?wire.ErrorInfo = null;
                if (item_state == .failed and error_code != null) {
                    error_info = .{
                        .code = try arena_alloc.dupe(u8, error_code.?),
                        .message = try arena_alloc.dupe(u8, if (error_message) |m| m else ""),
                    };
                }
                try items.append(arena_alloc, .{
                    .id = "",
                    .chat_id = try arena_alloc.dupe(u8, chat_id),
                    .direction = .user,
                    .author = "You",
                    .body = body,
                    .attachments = &.{},
                    .created_at = try arena_alloc.dupe(u8, &created_at),
                    .client_msg_id = client_msg_id,
                    .state = switch (item_state) {
                        .pending => .pending,
                        .failed => .failed,
                    },
                    .@"error" = error_info,
                });
            }
        }

        const owned_items = try items.toOwnedSlice(arena_alloc);
        return .{
            .arena = arena,
            .items = owned_items,
        };
    }

    // --------------------------------------------------------------- outbox

    pub fn enqueue(self: *Store, item: *const outbox.Item) !void {
        if (!outbox.validActionId(item.client_msg_id)) return error.InvalidClientMsgId;
        var stmt = try self.prepare(
            \\INSERT INTO outbox
            \\  (client_msg_id, kind, chat_id, body, attachment_ids, state, attempts,
            \\   next_attempt_at, last_error_code, last_error_message, created_at, confirmed_message_id)
            \\VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12);
        );
        defer stmt.finalize();
        try stmt.bindText(1, item.client_msg_id);
        try stmt.bindText(2, outbox.kindText(item.kind));
        try stmt.bindText(3, item.chat_id);
        try stmt.bindText(4, item.body);
        try stmt.bindText(5, item.attachment_ids_json);
        try stmt.bindText(6, outbox.stateText(item.state));
        try stmt.bindU32(7, item.attempts);
        try stmt.bindI64(8, item.next_attempt_at);
        try stmt.bindOptionalText(9, item.last_error_code);
        try stmt.bindOptionalText(10, item.last_error_message);
        try stmt.bindI64(11, item.created_at);
        try stmt.bindOptionalText(12, item.confirmed_message_id);
        try stmt.stepDone();
    }

    pub fn enqueueMessage(
        self: *Store,
        client_msg_id: []const u8,
        chat_id: []const u8,
        body: []const u8,
        attachment_ids_json: []const u8,
        created_at: i64,
    ) !void {
        const item = try outbox.newMessage(client_msg_id, chat_id, body, attachment_ids_json, created_at);
        try self.enqueue(&item);
    }

    pub fn enqueueClose(self: *Store, client_msg_id: []const u8, chat_id: []const u8, created_at: i64) !void {
        const item = try outbox.newClose(client_msg_id, chat_id, created_at);
        try self.enqueue(&item);
    }

    pub fn getOutbox(self: *Store, allocator: std.mem.Allocator, client_msg_id: []const u8) !?OutboxResult {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const arena_alloc = arena.allocator();
        var stmt = try self.prepare(outbox_select_columns ++ " WHERE client_msg_id = ?1;");
        defer stmt.finalize();
        try stmt.bindText(1, client_msg_id);
        if (!try stmt.stepRow()) {
            arena.deinit();
            return null;
        }
        const item = try readOutboxRow(&stmt, arena_alloc);
        return .{ .arena = arena, .item = item };
    }

    pub fn listOutbox(self: *Store, allocator: std.mem.Allocator) !OutboxList {
        return self.readOutbox(allocator, null);
    }

    pub fn listOutboxForChat(self: *Store, allocator: std.mem.Allocator, chat_id: []const u8) !OutboxList {
        return self.readOutbox(allocator, chat_id);
    }

    fn readOutbox(self: *Store, allocator: std.mem.Allocator, chat_id: ?[]const u8) !OutboxList {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const arena_alloc = arena.allocator();
        var stmt = if (chat_id != null)
            try self.prepare(outbox_select_columns ++ " WHERE chat_id = ?1 ORDER BY created_at ASC, client_msg_id ASC;")
        else
            try self.prepare(outbox_select_columns ++ " ORDER BY created_at ASC, client_msg_id ASC;");
        defer stmt.finalize();
        if (chat_id) |id| try stmt.bindText(1, id);
        var items: std.ArrayList(outbox.Item) = .empty;
        while (try stmt.stepRow()) {
            try items.append(arena_alloc, try readOutboxRow(&stmt, arena_alloc));
        }
        const owned_items = try items.toOwnedSlice(arena_alloc);
        return .{
            .arena = arena,
            .items = owned_items,
        };
    }

    pub fn outboxCounts(self: *Store) !OutboxCounts {
        var counts: OutboxCounts = .{};
        var stmt = try self.prepare("SELECT state, COUNT(*) FROM outbox GROUP BY state;");
        defer stmt.finalize();
        while (try stmt.stepRow()) {
            const state = outbox.parseState(stmt.columnText(0)) orelse return error.CorruptDatabase;
            const count: u32 = @intCast(stmt.columnI64(1));
            switch (state) {
                .pending => counts.pending = count,
                .failed => counts.failed = count,
            }
        }
        return counts;
    }

    pub fn updateOutboxRetry(
        self: *Store,
        client_msg_id: []const u8,
        attempts: u32,
        next_attempt_at: i64,
        error_code: ?[]const u8,
        error_message: ?[]const u8,
    ) !void {
        var stmt = try self.prepare(
            \\UPDATE outbox SET attempts = ?1, next_attempt_at = ?2,
            \\  last_error_code = ?3, last_error_message = ?4
            \\WHERE client_msg_id = ?5 AND state = 'pending';
        );
        defer stmt.finalize();
        try stmt.bindU32(1, attempts);
        try stmt.bindI64(2, next_attempt_at);
        try stmt.bindOptionalText(3, error_code);
        try stmt.bindOptionalText(4, error_message);
        try stmt.bindText(5, client_msg_id);
        try stmt.stepDone();
        if (sqlite.sqlite3_changes(self.conn()) == 0) return error.OutboxNotFound;
    }

    pub fn failOutboxItem(self: *Store, client_msg_id: []const u8, code: []const u8, message: []const u8) !void {
        var stmt = try self.prepare(
            "UPDATE outbox SET state = 'failed', last_error_code = ?1, last_error_message = ?2 WHERE client_msg_id = ?3;",
        );
        defer stmt.finalize();
        try stmt.bindText(1, code);
        try stmt.bindText(2, message);
        try stmt.bindText(3, client_msg_id);
        try stmt.stepDone();
        if (sqlite.sqlite3_changes(self.conn()) == 0) return error.OutboxNotFound;
    }

    fn failPendingMessagesForChatTx(self: *Store, chat_id: []const u8, code: []const u8, message: []const u8) !u32 {
        var stmt = try self.prepare(
            \\UPDATE outbox SET state = 'failed', last_error_code = ?1, last_error_message = ?2
            \\WHERE chat_id = ?3 AND state = 'pending' AND kind = 'message';
        );
        defer stmt.finalize();
        try stmt.bindText(1, code);
        try stmt.bindText(2, message);
        try stmt.bindText(3, chat_id);
        try stmt.stepDone();
        return @intCast(sqlite.sqlite3_changes(self.conn()));
    }

    pub fn failPendingMessagesForChat(self: *Store, chat_id: []const u8, code: []const u8, message: []const u8) !u32 {
        return self.failPendingMessagesForChatTx(chat_id, code, message);
    }

    pub fn failAllPending(self: *Store, code: []const u8, message: []const u8) !u32 {
        var stmt = try self.prepare(
            "UPDATE outbox SET state = 'failed', last_error_code = ?1, last_error_message = ?2 WHERE state = 'pending';",
        );
        defer stmt.finalize();
        try stmt.bindText(1, code);
        try stmt.bindText(2, message);
        try stmt.stepDone();
        return @intCast(sqlite.sqlite3_changes(self.conn()));
    }

    pub fn retryOutboxItem(self: *Store, chat_id: []const u8, client_msg_id: []const u8, now: i64) !void {
        var existing_state: outbox.State = undefined;
        {
            var select_stmt = try self.prepare("SELECT state FROM outbox WHERE chat_id = ?1 AND client_msg_id = ?2;");
            defer select_stmt.finalize();
            try select_stmt.bindText(1, chat_id);
            try select_stmt.bindText(2, client_msg_id);
            if (!try select_stmt.stepRow()) return error.OutboxNotFound;
            existing_state = outbox.parseState(select_stmt.columnText(0)) orelse return error.CorruptDatabase;
        }
        if (existing_state != .failed) return error.OutboxNotFailed;
        var stmt = try self.prepare(
            \\UPDATE outbox SET state = 'pending', attempts = 0, next_attempt_at = ?1,
            \\  last_error_code = NULL, last_error_message = NULL, confirmed_message_id = NULL
            \\WHERE chat_id = ?2 AND client_msg_id = ?3 AND state = 'failed';
        );
        defer stmt.finalize();
        try stmt.bindI64(1, now);
        try stmt.bindText(2, chat_id);
        try stmt.bindText(3, client_msg_id);
        try stmt.stepDone();
        if (sqlite.sqlite3_changes(self.conn()) == 0) return error.OutboxNotFound;
    }

    pub fn discardOutboxItem(self: *Store, chat_id: []const u8, client_msg_id: []const u8) !void {
        var stmt = try self.prepare("DELETE FROM outbox WHERE chat_id = ?1 AND client_msg_id = ?2;");
        defer stmt.finalize();
        try stmt.bindText(1, chat_id);
        try stmt.bindText(2, client_msg_id);
        try stmt.stepDone();
        if (sqlite.sqlite3_changes(self.conn()) == 0) return error.OutboxNotFound;
    }

    /// Atomically insert/ignore the server message, delete the outbox row and
    /// advance the chat cursor/activity. Returns whether a new message row was
    /// inserted (false on dedupe by id or `(chat_id, client_msg_id)`).
    pub fn ackOutboxMessage(self: *Store, client_msg_id: []const u8, message: *const wire.Message) !bool {
        try self.begin();
        errdefer self.rollback();

        var row_chat_id: []u8 = undefined;
        {
            var select_stmt = try self.prepare("SELECT kind, chat_id FROM outbox WHERE client_msg_id = ?1;");
            defer select_stmt.finalize();
            try select_stmt.bindText(1, client_msg_id);
            if (!try select_stmt.stepRow()) return error.OutboxNotFound;
            const kind = outbox.parseKind(select_stmt.columnText(0)) orelse return error.CorruptDatabase;
            if (kind != .message) return error.InvalidOutboxKind;
            row_chat_id = try self.allocator.dupe(u8, select_stmt.columnText(1));
        }
        defer self.allocator.free(row_chat_id);
        if (!std.mem.eql(u8, row_chat_id, message.chat_id)) return error.ChatMismatch;

        const outcome = try self.insertMessageTx(message, client_msg_id);
        {
            var delete_stmt = try self.prepare("DELETE FROM outbox WHERE client_msg_id = ?1;");
            defer delete_stmt.finalize();
            try delete_stmt.bindText(1, client_msg_id);
            try delete_stmt.stepDone();
            if (sqlite.sqlite3_changes(self.conn()) == 0) return error.OutboxNotFound;
        }
        try self.commit();
        return outcome.inserted;
    }

    /// Atomically delete the close row, mark the chat closed and fail any
    /// remaining queued messages for that chat with CHAT_CLOSED.
    pub fn ackOutboxClose(self: *Store, client_msg_id: []const u8) !void {
        try self.begin();
        errdefer self.rollback();

        var row_chat_id: []u8 = undefined;
        {
            var select_stmt = try self.prepare("SELECT kind, chat_id FROM outbox WHERE client_msg_id = ?1;");
            defer select_stmt.finalize();
            try select_stmt.bindText(1, client_msg_id);
            if (!try select_stmt.stepRow()) return error.OutboxNotFound;
            const kind = outbox.parseKind(select_stmt.columnText(0)) orelse return error.CorruptDatabase;
            if (kind != .close) return error.InvalidOutboxKind;
            row_chat_id = try self.allocator.dupe(u8, select_stmt.columnText(1));
        }
        defer self.allocator.free(row_chat_id);

        {
            var delete_stmt = try self.prepare("DELETE FROM outbox WHERE client_msg_id = ?1;");
            defer delete_stmt.finalize();
            try delete_stmt.bindText(1, client_msg_id);
            try delete_stmt.stepDone();
            if (sqlite.sqlite3_changes(self.conn()) == 0) return error.OutboxNotFound;
        }
        _ = try self.failPendingMessagesForChatTx(row_chat_id, outbox.code_chat_closed, "This chat is closed");
        {
            var delete_close_stmt = try self.prepare("DELETE FROM outbox WHERE chat_id = ?1 AND kind = 'close';");
            defer delete_close_stmt.finalize();
            try delete_close_stmt.bindText(1, row_chat_id);
            try delete_close_stmt.stepDone();
        }
        {
            var status_stmt = try self.prepare("UPDATE chats SET status = 'closed' WHERE chat_id = ?1;");
            defer status_stmt.finalize();
            try status_stmt.bindText(1, row_chat_id);
            try status_stmt.stepDone();
            if (sqlite.sqlite3_changes(self.conn()) == 0) return error.NotFound;
        }
        try self.commit();
    }
};

const set_schema_version_sql = std.fmt.comptimePrint(
    "INSERT OR REPLACE INTO meta(key, value) VALUES('schema_version', '{d}');",
    .{schema_version},
);

const outbox_select_columns =
    \\SELECT client_msg_id, kind, chat_id, body, attachment_ids, state, attempts,
    \\  next_attempt_at, last_error_code, last_error_message, created_at, confirmed_message_id
    \\FROM outbox
;

fn chmodSidecarFiles(io: Io, allocator: std.mem.Allocator, db_path: []const u8) !void {
    const cwd = Dir.cwd();
    for ([_][]const u8{ "-wal", "-shm" }) |suffix| {
        const sidecar = try std.fmt.allocPrint(allocator, "{s}{s}", .{ db_path, suffix });
        defer allocator.free(sidecar);
        cwd.setFilePermissions(io, sidecar, paths.file_mode_private, .{}) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
}

fn readChatRow(stmt: *const Statement, arena_alloc: std.mem.Allocator) !wire.Chat {
    const status = wire.ChatStatus.parse(stmt.columnText(2)) orelse return error.CorruptDatabase;
    return .{
        .chat_id = try arena_alloc.dupe(u8, stmt.columnText(0)),
        .subject = try arena_alloc.dupe(u8, stmt.columnText(1)),
        .status = status,
        .short_code = try arena_alloc.dupe(u8, stmt.columnText(3)),
        .created_at = try arena_alloc.dupe(u8, stmt.columnText(4)),
        .last_activity = try arena_alloc.dupe(u8, stmt.columnText(5)),
        .expires_at = try arena_alloc.dupe(u8, stmt.columnText(6)),
    };
}

fn parseAttachments(arena_alloc: std.mem.Allocator, json_text: []const u8) ![]wire.Attachment {
    if (json_text.len > max_attachments_json_bytes) return error.CorruptDatabase;
    if (json_text.len == 0) return &.{};
    return std.json.parseFromSliceLeaky([]wire.Attachment, arena_alloc, json_text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.CorruptDatabase;
}

fn readMessageRow(stmt: *const Statement, arena_alloc: std.mem.Allocator) !wire.Message {
    const direction = wire.Direction.parse(stmt.columnText(2)) orelse return error.CorruptDatabase;
    const attachments_json = stmt.columnText(5);
    if (attachments_json.len > max_attachments_json_bytes) return error.CorruptDatabase;
    return .{
        .id = try arena_alloc.dupe(u8, stmt.columnText(0)),
        .chat_id = try arena_alloc.dupe(u8, stmt.columnText(1)),
        .direction = direction,
        .author = try arena_alloc.dupe(u8, stmt.columnText(3)),
        .body = try arena_alloc.dupe(u8, stmt.columnText(4)),
        .attachments = try parseAttachments(arena_alloc, attachments_json),
        .created_at = try arena_alloc.dupe(u8, stmt.columnText(6)),
        .client_msg_id = if (stmt.columnOptionalText(7)) |text| try arena_alloc.dupe(u8, text) else null,
    };
}

fn readOutboxRow(stmt: *const Statement, arena_alloc: std.mem.Allocator) !outbox.Item {
    const kind = outbox.parseKind(stmt.columnText(1)) orelse return error.CorruptDatabase;
    const state = outbox.parseState(stmt.columnText(5)) orelse return error.CorruptDatabase;
    return .{
        .client_msg_id = try arena_alloc.dupe(u8, stmt.columnText(0)),
        .kind = kind,
        .chat_id = try arena_alloc.dupe(u8, stmt.columnText(2)),
        .body = try arena_alloc.dupe(u8, stmt.columnText(3)),
        .attachment_ids_json = try arena_alloc.dupe(u8, stmt.columnText(4)),
        .state = state,
        .attempts = @intCast(stmt.columnI64(6)),
        .next_attempt_at = stmt.columnI64(7),
        .last_error_code = if (stmt.columnOptionalText(8)) |text| try arena_alloc.dupe(u8, text) else null,
        .last_error_message = if (stmt.columnOptionalText(9)) |text| try arena_alloc.dupe(u8, text) else null,
        .created_at = stmt.columnI64(10),
        .confirmed_message_id = if (stmt.columnOptionalText(11)) |text| try arena_alloc.dupe(u8, text) else null,
    };
}

pub fn parseMessageId(text: []const u8) !i64 {
    if (text.len == 0) return error.InvalidMessageId;
    for (text) |byte| if (byte < '0' or byte > '9') return error.InvalidMessageId;
    const value = std.fmt.parseInt(u64, text, 10) catch return error.InvalidMessageId;
    if (value > std.math.maxInt(i64)) return error.InvalidMessageId;
    return @intCast(value);
}

/// Format Unix seconds as the server's exact UTC ISO-8601 shape.
pub fn formatUnixSeconds(seconds: i64) ![20]u8 {
    if (seconds < 0) return error.InvalidTimestamp;
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = @intCast(seconds) };
    const epoch_day = epoch_seconds.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    var out: [20]u8 = undefined;
    const text = std.fmt.bufPrint(&out, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u32, month_day.day_index) + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    }) catch return error.InvalidTimestamp;
    if (text.len != out.len) return error.InvalidTimestamp;
    return out;
}

const test_chat_id_a = "dvr_aaaaaaaaaaaaaaaaaaaaaaaaaa";
const test_chat_id_b = "dvr_bbbbbbbbbbbbbbbbbbbbbbbbbb";
const test_now = "2026-12-17T12:00:00Z";

fn testDbPath(buffer: *[512]u8, sub_path: []const u8) ![:0]const u8 {
    return std.mem.printSentinel(buffer, ".zig-cache/tmp/{s}/state.db", .{sub_path}, 0);
}

fn testChat(chat_id: []const u8, subject: []const u8, status: wire.ChatStatus, created_at: []const u8, last_activity: []const u8, expires_at: []const u8) wire.Chat {
    return .{
        .chat_id = chat_id,
        .subject = subject,
        .status = status,
        .short_code = "AAAAAAA",
        .created_at = created_at,
        .last_activity = last_activity,
        .expires_at = expires_at,
    };
}

fn testMessage(id: []const u8, chat_id: []const u8, direction: wire.Direction, body: []const u8, created_at: []const u8, client_msg_id: ?[]const u8) wire.Message {
    return .{
        .id = id,
        .chat_id = chat_id,
        .direction = direction,
        .author = if (direction == .user) "You" else "Seafoam Community",
        .body = body,
        .created_at = created_at,
        .client_msg_id = client_msg_id,
    };
}

test "schema creation, pragmas, file modes and reopen" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [512]u8 = undefined;
    const db_path = try testDbPath(&buffer, &tmp.sub_path);

    var store = try Store.open(io, allocator, db_path);
    try std.testing.expectEqual(@as(u32, 1), try store.schemaVersion());
    {
        var stmt = try store.prepare("PRAGMA journal_mode;");
        defer stmt.finalize();
        try std.testing.expect(try stmt.stepRow());
        try std.testing.expectEqualStrings("wal", stmt.columnText(0));
    }
    {
        var stmt = try store.prepare("PRAGMA foreign_keys;");
        defer stmt.finalize();
        try std.testing.expect(try stmt.stepRow());
        try std.testing.expectEqual(@as(i64, 1), stmt.columnI64(0));
    }
    {
        var stmt = try store.prepare("PRAGMA synchronous;");
        defer stmt.finalize();
        try std.testing.expect(try stmt.stepRow());
        try std.testing.expectEqual(@as(i64, 1), stmt.columnI64(0));
    }
    {
        var stmt = try store.prepare("PRAGMA busy_timeout;");
        defer stmt.finalize();
        try std.testing.expect(try stmt.stepRow());
        try std.testing.expectEqual(@as(i64, 5000), stmt.columnI64(0));
    }

    const db_stat = try tmp.dir.statFile(io, "state.db", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), db_stat.permissions.toMode() & 0o777);
    const wal_stat = try tmp.dir.statFile(io, "state.db-wal", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), wal_stat.permissions.toMode() & 0o777);
    const shm_stat = try tmp.dir.statFile(io, "state.db-shm", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), shm_stat.permissions.toMode() & 0o777);

    const chat = testChat(test_chat_id_a, "Printer", .open, "2026-12-17T11:00:00Z", "2026-12-17T11:30:00Z", "2027-01-16T11:30:00Z");
    try store.upsertChat(&chat);
    store.close();

    var reopened = try Store.open(io, allocator, db_path);
    defer reopened.close();
    try std.testing.expectEqual(@as(u32, 1), try reopened.schemaVersion());
    var loaded = (try reopened.getChat(allocator, test_chat_id_a)).?;
    defer loaded.deinit();
    try std.testing.expectEqualStrings("Printer", loaded.chat.subject);
    try std.testing.expectEqual(wire.ChatStatus.open, loaded.chat.status);
    try std.testing.expect(loaded.last_seen_id == null);
    try std.testing.expect(loaded.last_synced_at == null);
}

test "future schema versions are rejected" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [512]u8 = undefined;
    const db_path = try testDbPath(&buffer, &tmp.sub_path);

    var store = try Store.open(io, allocator, db_path);
    try store.exec("UPDATE meta SET value = '2' WHERE key = 'schema_version';");
    store.close();
    try std.testing.expectError(error.UnsupportedSchemaVersion, Store.open(io, allocator, db_path));
}

test "chats upsert, local close preservation, ordering and removal" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [512]u8 = undefined;
    const db_path = try testDbPath(&buffer, &tmp.sub_path);
    var store = try Store.open(io, allocator, db_path);
    defer store.close();

    const older = testChat(test_chat_id_a, "Older", .open, "2026-12-17T10:00:00Z", "2026-12-17T10:10:00Z", "2027-01-16T10:10:00Z");
    const newer = testChat(test_chat_id_b, "Newer", .open, "2026-12-17T09:00:00Z", "2026-12-17T11:00:00Z", "2027-01-16T11:00:00Z");
    try store.upsertChat(&older);
    try store.upsertChat(&newer);
    try std.testing.expectEqual(@as(u32, 2), try store.openChatCount());

    var chats = try store.listChats(allocator);
    defer chats.deinit();
    try std.testing.expectEqual(@as(usize, 2), chats.items.len);
    try std.testing.expectEqualStrings(test_chat_id_b, chats.items[0].chat_id);
    try std.testing.expectEqualStrings(test_chat_id_a, chats.items[1].chat_id);

    try store.setChatStatus(test_chat_id_b, .closed);
    try std.testing.expectEqual(@as(u32, 1), try store.openChatCount());
    var updated = testChat(test_chat_id_b, "Renamed", .open, "2026-12-17T09:00:00Z", "2026-12-17T11:05:00Z", "2027-01-16T11:05:00Z");
    try store.upsertChat(&updated);
    var loaded = (try store.getChat(allocator, test_chat_id_b)).?;
    defer loaded.deinit();
    // A locally closed chat is final even if a stale server row says open.
    try std.testing.expectEqual(wire.ChatStatus.closed, loaded.chat.status);
    try std.testing.expectEqualStrings("Renamed", loaded.chat.subject);
    try std.testing.expectEqualStrings("2026-12-17T11:05:00Z", loaded.chat.last_activity);
    try std.testing.expectError(error.NotFound, store.setChatStatus("dvr_unknown", .closed));

    var listings = try store.listChats(allocator);
    defer listings.deinit();
    try std.testing.expectEqualStrings(test_chat_id_b, listings.items[0].chat_id);

    try std.testing.expect(try store.removeChat(test_chat_id_a));
    try std.testing.expect(!try store.removeChat(test_chat_id_a));
    try std.testing.expect((try store.getChat(allocator, test_chat_id_a)) == null);
}

test "messages dedupe by id and client_msg_id with numeric ordering and cursor" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [512]u8 = undefined;
    const db_path = try testDbPath(&buffer, &tmp.sub_path);
    var store = try Store.open(io, allocator, db_path);
    defer store.close();

    const chat = testChat(test_chat_id_a, "Printer", .open, "2026-12-17T11:00:00Z", "2026-12-17T11:00:00Z", "2027-01-16T11:00:00Z");
    try store.upsertChat(&chat);

    const msg9 = testMessage("9", test_chat_id_a, .user, "nine", "2026-12-17T11:01:00Z", "client-0009");
    const msg10 = testMessage("10", test_chat_id_a, .staff, "ten", "2026-12-17T11:02:00Z", null);
    const msg100 = testMessage("100", test_chat_id_a, .user, "hundred", "2026-12-17T11:03:00Z", "client-0100");
    try std.testing.expect(try store.insertMessage(&msg9));
    try std.testing.expect(try store.insertMessage(&msg10));
    try std.testing.expect(try store.insertMessage(&msg100));

    // Duplicate primary key.
    try std.testing.expect(!try store.insertMessage(&msg9));
    // Duplicate (chat_id, client_msg_id) with a different id.
    const duplicate_client = testMessage("200", test_chat_id_a, .user, "retry", "2026-12-17T11:04:00Z", "client-0009");
    try std.testing.expect(!try store.insertMessage(&duplicate_client));

    var listed = try store.listMessages(allocator, test_chat_id_a, null, 0);
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 3), listed.items.len);
    try std.testing.expectEqualStrings("9", listed.items[0].id);
    try std.testing.expectEqualStrings("10", listed.items[1].id);
    try std.testing.expectEqualStrings("100", listed.items[2].id);
    try std.testing.expectEqualStrings("nine", listed.items[0].body);
    try std.testing.expectEqual(wire.Direction.staff, listed.items[1].direction);
    try std.testing.expectEqualStrings("client-0009", listed.items[0].client_msg_id.?);
    try std.testing.expect(listed.items[1].client_msg_id == null);

    var after10 = try store.listMessages(allocator, test_chat_id_a, "10", 0);
    defer after10.deinit();
    try std.testing.expectEqual(@as(usize, 1), after10.items.len);
    try std.testing.expectEqualStrings("100", after10.items[0].id);

    var limited = try store.listMessages(allocator, test_chat_id_a, null, 2);
    defer limited.deinit();
    try std.testing.expectEqual(@as(usize, 2), limited.items.len);
    try std.testing.expectEqualStrings("9", limited.items[0].id);
    try std.testing.expectEqualStrings("10", limited.items[1].id);

    var details = (try store.getChat(allocator, test_chat_id_a)).?;
    defer details.deinit();
    try std.testing.expectEqualStrings("100", details.last_seen_id.?);
    try std.testing.expectEqualStrings("2026-12-17T11:03:00Z", details.chat.last_activity);

    try store.setChatLastSynced(test_chat_id_a, 1765974896);
    var synced = (try store.getChat(allocator, test_chat_id_a)).?;
    defer synced.deinit();
    try std.testing.expectEqual(@as(i64, 1765974896), synced.last_synced_at.?);

    try std.testing.expectError(error.InvalidMessageId, parseMessageId("abc"));
    try std.testing.expectError(error.InvalidMessageId, parseMessageId(""));
    try std.testing.expectError(error.InvalidMessageId, store.insertMessage(&testMessage("-1", test_chat_id_a, .user, "x", test_now, null)));
}

test "message attachments roundtrip as metadata without presigned urls" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [512]u8 = undefined;
    const db_path = try testDbPath(&buffer, &tmp.sub_path);
    var store = try Store.open(io, allocator, db_path);
    defer store.close();

    const chat = testChat(test_chat_id_a, "Printer", .open, "2026-12-17T11:00:00Z", "2026-12-17T11:00:00Z", "2027-01-16T11:00:00Z");
    try store.upsertChat(&chat);
    const attachments = [_]wire.Attachment{
        .{ .id = "att_00000000000000000000000000000001", .name = "printer.log", .size_bytes = 1234, .content_type = "text/plain", .url = "" },
        .{ .id = "att_00000000000000000000000000000002", .name = "shot.png", .size_bytes = 98765, .content_type = "image/png", .url = "https://example.invalid/signed" },
    };
    var message = testMessage("42", test_chat_id_a, .user, "see attached", "2026-12-17T11:05:00Z", "client-0042");
    message.attachments = &attachments;
    try std.testing.expect(try store.insertMessage(&message));

    const staff_attachments = [_]wire.Attachment{
        .{ .id = "att_00000000000000000000000000000003", .name = "staff.png", .size_bytes = 456, .content_type = "image/png", .url = "https://media.example.invalid/staff.png" },
    };
    var staff_message = testMessage("43", test_chat_id_a, .staff, "staff shot", "2026-12-17T11:06:00Z", null);
    staff_message.author = "Support · Ada";
    staff_message.attachments = &staff_attachments;
    try std.testing.expect(try store.insertMessage(&staff_message));

    var listed = try store.listMessages(allocator, test_chat_id_a, null, 0);
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 2), listed.items.len);
    const got = listed.items[0];
    try std.testing.expectEqual(@as(usize, 2), got.attachments.len);
    try std.testing.expectEqualStrings("att_00000000000000000000000000000001", got.attachments[0].id);
    try std.testing.expectEqualStrings("printer.log", got.attachments[0].name);
    try std.testing.expectEqual(@as(u64, 1234), got.attachments[0].size_bytes);
    try std.testing.expectEqualStrings("text/plain", got.attachments[0].content_type);
    try std.testing.expectEqualStrings("", got.attachments[0].url);
    // Own attachment URLs are presigned S3 capabilities and must not be persisted.
    try std.testing.expectEqualStrings("", got.attachments[1].url);
    // Staff media-proxy URLs are kept so attachments can be fetched directly.
    const got_staff = listed.items[1];
    try std.testing.expectEqual(@as(usize, 1), got_staff.attachments.len);
    try testing.expectEqualStrings("https://media.example.invalid/staff.png", got_staff.attachments[0].url);

    // Re-fetching the same staff message with a refreshed URL updates metadata
    // without counting as a new message.
    const refreshed_attachments = [_]wire.Attachment{
        .{ .id = "att_00000000000000000000000000000003", .name = "staff.png", .size_bytes = 456, .content_type = "image/png", .url = "https://media.example.invalid/staff.png?refresh=2" },
    };
    var refreshed = staff_message;
    refreshed.attachments = &refreshed_attachments;
    const merge = try store.mergeMessages(&.{refreshed});
    try std.testing.expectEqual(@as(u32, 0), merge.inserted);
    try std.testing.expectEqual(@as(u32, 1), merge.updated);
    var refreshed_list = try store.listMessages(allocator, test_chat_id_a, null, 0);
    defer refreshed_list.deinit();
    try std.testing.expectEqualStrings(
        "https://media.example.invalid/staff.png?refresh=2",
        refreshed_list.items[1].attachments[0].url,
    );
}

test "outbox pending and failed rows persist across reopen, retry and discard" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [512]u8 = undefined;
    const db_path = try testDbPath(&buffer, &tmp.sub_path);

    {
        var store = try Store.open(io, allocator, db_path);
        defer store.close();
        const chat = testChat(test_chat_id_a, "Printer", .open, "2026-12-17T11:00:00Z", "2026-12-17T11:00:00Z", "2027-01-16T11:00:00Z");
        try store.upsertChat(&chat);
        try store.enqueueMessage("client-0001", test_chat_id_a, "first", "[\"att_1\"]", 1000);
        try store.enqueueMessage("client-0002", test_chat_id_a, "second", "[]", 1001);
        try store.enqueueClose("close-0001", test_chat_id_a, 1002);

        try store.updateOutboxRetry("client-0001", 3, 1060, "NETWORK", "offline");
        try store.failOutboxItem("client-0002", "INVALID_BODY", "rejected");

        const counts = try store.outboxCounts();
        try std.testing.expectEqual(@as(u32, 2), counts.pending);
        try std.testing.expectEqual(@as(u32, 1), counts.failed);
    }

    var reopened = try Store.open(io, allocator, db_path);
    defer reopened.close();
    var all = try reopened.listOutbox(allocator);
    defer all.deinit();
    try std.testing.expectEqual(@as(usize, 3), all.items.len);
    try std.testing.expectEqualStrings("client-0001", all.items[0].client_msg_id);
    try std.testing.expectEqual(outbox.Kind.message, all.items[0].kind);
    try std.testing.expectEqual(outbox.State.pending, all.items[0].state);
    try std.testing.expectEqual(@as(u32, 3), all.items[0].attempts);
    try std.testing.expectEqual(@as(i64, 1060), all.items[0].next_attempt_at);
    try std.testing.expectEqualStrings("NETWORK", all.items[0].last_error_code.?);
    try std.testing.expectEqualStrings("offline", all.items[0].last_error_message.?);
    try std.testing.expectEqualStrings("[\"att_1\"]", all.items[0].attachment_ids_json);

    try std.testing.expectEqual(outbox.State.failed, all.items[1].state);
    try std.testing.expectEqualStrings("INVALID_BODY", all.items[1].last_error_code.?);
    try std.testing.expectEqualStrings("rejected", all.items[1].last_error_message.?);
    try std.testing.expectEqual(outbox.Kind.close, all.items[2].kind);

    var by_chat = try reopened.listOutboxForChat(allocator, test_chat_id_a);
    defer by_chat.deinit();
    try std.testing.expectEqual(@as(usize, 3), by_chat.items.len);

    var single = (try reopened.getOutbox(allocator, "client-0001")).?;
    defer single.deinit();
    try std.testing.expectEqualStrings("first", single.item.body);

    try std.testing.expectError(error.OutboxNotFailed, reopened.retryOutboxItem(test_chat_id_a, "client-0001", 2000));
    try reopened.retryOutboxItem(test_chat_id_a, "client-0002", 2000);
    var retried = (try reopened.getOutbox(allocator, "client-0002")).?;
    defer retried.deinit();
    try std.testing.expectEqual(outbox.State.pending, retried.item.state);
    try std.testing.expectEqual(@as(u32, 0), retried.item.attempts);
    try std.testing.expectEqual(@as(i64, 2000), retried.item.next_attempt_at);
    try std.testing.expect(retried.item.last_error_code == null);
    try std.testing.expect(retried.item.last_error_message == null);

    try std.testing.expectError(error.OutboxNotFound, reopened.retryOutboxItem(test_chat_id_a, "missing-0001", 2000));
    try std.testing.expectError(error.OutboxNotFound, reopened.discardOutboxItem(test_chat_id_a, "missing-0001"));
    try reopened.discardOutboxItem(test_chat_id_a, "close-0001");
    try std.testing.expect((try reopened.getOutbox(allocator, "close-0001")) == null);

    const counts = try reopened.outboxCounts();
    try std.testing.expectEqual(@as(u32, 2), counts.pending);
    try std.testing.expectEqual(@as(u32, 0), counts.failed);
}

test "cached message reads synthesize pending and failed outbox rows" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [512]u8 = undefined;
    const db_path = try testDbPath(&buffer, &tmp.sub_path);
    var store = try Store.open(io, allocator, db_path);
    defer store.close();

    const chat = testChat(test_chat_id_a, "Printer", .open, "2026-12-17T11:00:00Z", "2026-12-17T11:00:00Z", "2027-01-16T11:00:00Z");
    try store.upsertChat(&chat);
    const confirmed = testMessage("10", test_chat_id_a, .staff, "confirmed", "2026-12-17T11:01:00Z", null);
    try std.testing.expect(try store.insertMessage(&confirmed));

    try store.enqueueMessage("client-pend", test_chat_id_a, "pending body", "[]", 1000);
    try store.enqueueMessage("client-fail", test_chat_id_a, "failed body", "[]", 1001);
    try store.enqueueClose("close-late", test_chat_id_a, 1002);
    try store.failOutboxItem("client-fail", "INVALID_BODY", "bad body");

    var listed = try store.listMessages(allocator, test_chat_id_a, null, 0);
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 3), listed.items.len);
    try std.testing.expectEqualStrings("10", listed.items[0].id);
    try std.testing.expectEqual(wire.MessageState.sent, listed.items[0].state);

    try std.testing.expectEqualStrings("", listed.items[1].id);
    try std.testing.expectEqualStrings("client-pend", listed.items[1].client_msg_id.?);
    try std.testing.expectEqual(wire.MessageState.pending, listed.items[1].state);
    try std.testing.expectEqualStrings("pending body", listed.items[1].body);
    try std.testing.expectError(error.InvalidTimestamp, formatUnixSeconds(-1));
    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", &try formatUnixSeconds(0));
    try std.testing.expectEqualStrings("2025-12-17T12:34:56Z", &try formatUnixSeconds(1765974896));
    try std.testing.expectEqualStrings("1970-01-01T00:16:40Z", listed.items[1].created_at);

    try std.testing.expectEqual(wire.MessageState.failed, listed.items[2].state);
    try std.testing.expectEqualStrings("client-fail", listed.items[2].client_msg_id.?);
    try std.testing.expectEqualStrings("INVALID_BODY", listed.items[2].@"error".?.code);
    try std.testing.expectEqualStrings("bad body", listed.items[2].@"error".?.message);

    // The close row is not surfaced as a message.
    try std.testing.expectEqual(@as(usize, 3), listed.items.len);
    // after=10 still appends outbox rows after confirmed pages.
    var after = try store.listMessages(allocator, test_chat_id_a, "10", 0);
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 2), after.items.len);
    try std.testing.expectEqualStrings("client-pend", after.items[0].client_msg_id.?);
    try std.testing.expectEqualStrings("client-fail", after.items[1].client_msg_id.?);
}

test "outbox message ack is atomic, dedupes and advances the cursor" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [512]u8 = undefined;
    const db_path = try testDbPath(&buffer, &tmp.sub_path);
    var store = try Store.open(io, allocator, db_path);
    defer store.close();

    const chat = testChat(test_chat_id_a, "Printer", .open, "2026-12-17T11:00:00Z", "2026-12-17T11:00:00Z", "2027-01-16T11:00:00Z");
    try store.upsertChat(&chat);
    try store.enqueueMessage("client-0001", test_chat_id_a, "hello", "[]", 1000);

    // Invalid server id fails before deleting the outbox row.
    const bad = testMessage("not-numeric", test_chat_id_a, .user, "hello", "2026-12-17T11:01:00Z", "client-0001");
    try std.testing.expectError(error.InvalidMessageId, store.ackOutboxMessage("client-0001", &bad));
    {
        var still_pending = (try store.getOutbox(allocator, "client-0001")).?;
        defer still_pending.deinit();
        try std.testing.expectEqualStrings("hello", still_pending.item.body);
    }

    const server = testMessage("55", test_chat_id_a, .user, "hello", "2026-12-17T11:01:00Z", null);
    try std.testing.expect(try store.ackOutboxMessage("client-0001", &server));
    try std.testing.expect((try store.getOutbox(allocator, "client-0001")) == null);

    var listed = try store.listMessages(allocator, test_chat_id_a, null, 0);
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 1), listed.items.len);
    try std.testing.expectEqualStrings("55", listed.items[0].id);
    // Missing server client_msg_id falls back to the outbox id for dedupe.
    try std.testing.expectEqualStrings("client-0001", listed.items[0].client_msg_id.?);

    var details = (try store.getChat(allocator, test_chat_id_a)).?;
    defer details.deinit();
    try std.testing.expectEqualStrings("55", details.last_seen_id.?);
    try std.testing.expectEqualStrings("2026-12-17T11:01:00Z", details.chat.last_activity);

    // A second ack for the same client_msg_id (server dedupe 200 replay)
    // deletes its outbox row without inserting a duplicate message.
    try store.enqueueMessage("client-0001", test_chat_id_a, "hello", "[]", 1000);
    const replay = testMessage("55", test_chat_id_a, .user, "hello", "2026-12-17T11:01:00Z", "client-0001");
    try std.testing.expect(!try store.ackOutboxMessage("client-0001", &replay));
    try std.testing.expect((try store.getOutbox(allocator, "client-0001")) == null);

    // Dedupe by id only, with a new client_msg_id, also leaves one message.
    try store.enqueueMessage("client-0002", test_chat_id_a, "hello again", "[]", 1001);
    const replay_id = testMessage("55", test_chat_id_a, .user, "hello", "2026-12-17T11:01:00Z", "client-0002");
    try std.testing.expect(!try store.ackOutboxMessage("client-0002", &replay_id));

    var all = try store.listMessages(allocator, test_chat_id_a, null, 0);
    defer all.deinit();
    try std.testing.expectEqual(@as(usize, 1), all.items.len);
    try std.testing.expectEqualStrings("client-0001", all.items[0].client_msg_id.?);

    // Acking a close row through the message path is rejected.
    try store.enqueueClose("close-0001", test_chat_id_a, 1002);
    const wrong_kind = testMessage("56", test_chat_id_a, .user, "x", "2026-12-17T11:02:00Z", null);
    try std.testing.expectError(error.InvalidOutboxKind, store.ackOutboxMessage("close-0001", &wrong_kind));
    try std.testing.expectError(error.ChatMismatch, blk: {
        try store.enqueueMessage("client-0003", test_chat_id_a, "x", "[]", 1003);
        const other_chat_server = testMessage("57", test_chat_id_b, .user, "x", "2026-12-17T11:02:00Z", null);
        break :blk store.ackOutboxMessage("client-0003", &other_chat_server);
    });
}

test "close ack marks chat closed and fails queued later messages" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [512]u8 = undefined;
    const db_path = try testDbPath(&buffer, &tmp.sub_path);
    var store = try Store.open(io, allocator, db_path);
    defer store.close();

    const chat = testChat(test_chat_id_a, "Printer", .open, "2026-12-17T11:00:00Z", "2026-12-17T11:00:00Z", "2027-01-16T11:00:00Z");
    try store.upsertChat(&chat);
    try store.enqueueClose("close-0001", test_chat_id_a, 1000);
    try store.enqueueMessage("client-late", test_chat_id_a, "too late", "[]", 1001);
    try store.enqueueClose("close-0002", test_chat_id_a, 1002);

    try store.ackOutboxClose("close-0001");

    var details = (try store.getChat(allocator, test_chat_id_a)).?;
    defer details.deinit();
    try std.testing.expectEqual(wire.ChatStatus.closed, details.chat.status);

    var out = try store.listOutbox(allocator);
    defer out.deinit();
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("client-late", out.items[0].client_msg_id);
    try std.testing.expectEqual(outbox.State.failed, out.items[0].state);
    try std.testing.expectEqualStrings("CHAT_CLOSED", out.items[0].last_error_code.?);

    try std.testing.expectError(error.OutboxNotFound, store.ackOutboxClose("close-0001"));
    try store.enqueueMessage("client-0002", test_chat_id_a, "x", "[]", 1003);
    try std.testing.expectError(error.InvalidOutboxKind, store.ackOutboxClose("client-0002"));
}

test "mark closed and revoked side effects fail pending outbox rows" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [512]u8 = undefined;
    const db_path = try testDbPath(&buffer, &tmp.sub_path);
    var store = try Store.open(io, allocator, db_path);
    defer store.close();

    const chat_a = testChat(test_chat_id_a, "A", .open, "2026-12-17T11:00:00Z", "2026-12-17T11:00:00Z", "2027-01-16T11:00:00Z");
    const chat_b = testChat(test_chat_id_b, "B", .open, "2026-12-17T11:00:00Z", "2026-12-17T11:00:00Z", "2027-01-16T11:00:00Z");
    try store.upsertChat(&chat_a);
    try store.upsertChat(&chat_b);
    try store.enqueueMessage("client-a0001", test_chat_id_a, "a", "[]", 1000);
    try store.enqueueClose("close-a001", test_chat_id_a, 1001);
    try store.enqueueMessage("client-b0001", test_chat_id_b, "b", "[]", 1002);
    try store.failOutboxItem("client-b0001", "INVALID_BODY", "kept");

    const failed = try store.markChatClosed(test_chat_id_a);
    try std.testing.expectEqual(@as(u32, 1), failed);
    var details = (try store.getChat(allocator, test_chat_id_a)).?;
    defer details.deinit();
    try std.testing.expectEqual(wire.ChatStatus.closed, details.chat.status);
    var item_a = (try store.getOutbox(allocator, "client-a0001")).?;
    defer item_a.deinit();
    try std.testing.expectEqualStrings("CHAT_CLOSED", item_a.item.last_error_code.?);
    var close_a = (try store.getOutbox(allocator, "close-a001")).?;
    defer close_a.deinit();
    try std.testing.expectEqual(outbox.State.pending, close_a.item.state);

    try std.testing.expectError(error.NotFound, store.markChatClosed("dvr_missing"));

    try store.enqueueMessage("client-c0001", test_chat_id_a, "c", "[]", 1003);
    const revoked_count = try store.failAllPending("DEVICE_REVOKED", "revoked");
    try std.testing.expectEqual(@as(u32, 2), revoked_count);
    var all = try store.listOutbox(allocator);
    defer all.deinit();
    for (all.items) |item| {
        try std.testing.expectEqual(outbox.State.failed, item.state);
        try std.testing.expect(item.last_error_code != null);
    }
    var item_b = (try store.getOutbox(allocator, "client-b0001")).?;
    defer item_b.deinit();
    // Existing failed rows keep their original error.
    try std.testing.expectEqualStrings("INVALID_BODY", item_b.item.last_error_code.?);
}

test "local expiry purge cascades to messages and outbox" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [512]u8 = undefined;
    const db_path = try testDbPath(&buffer, &tmp.sub_path);
    var store = try Store.open(io, allocator, db_path);
    defer store.close();

    const expired = testChat(test_chat_id_a, "Expired", .open, "2026-11-01T00:00:00Z", "2026-11-10T00:00:00Z", "2026-12-10T00:00:00Z");
    const boundary = testChat(test_chat_id_b, "Boundary", .open, "2026-11-01T00:00:00Z", "2026-11-17T00:00:00Z", "2026-12-17T12:00:00Z");
    try store.upsertChat(&expired);
    try store.upsertChat(&boundary);
    try std.testing.expect(try store.insertMessage(&testMessage("10", test_chat_id_a, .user, "old", "2026-11-10T00:00:00Z", null)));
    try store.enqueueMessage("client-old1", test_chat_id_a, "queued", "[]", 1000);
    try std.testing.expect(try store.insertMessage(&testMessage("20", test_chat_id_b, .user, "kept", "2026-11-17T00:00:00Z", null)));
    try store.enqueueMessage("client-keep", test_chat_id_b, "queued", "[]", 1001);

    var purged = try store.purgeExpired(allocator, test_now);
    defer purged.deinit();
    try std.testing.expectEqual(@as(usize, 1), purged.removed_chat_ids.len);
    try std.testing.expectEqualStrings(test_chat_id_a, purged.removed_chat_ids[0]);

    try std.testing.expect((try store.getChat(allocator, test_chat_id_a)) == null);
    var expired_messages = try store.listMessages(allocator, test_chat_id_a, null, 0);
    defer expired_messages.deinit();
    try std.testing.expectEqual(@as(usize, 0), expired_messages.items.len);
    var expired_outbox = try store.listOutboxForChat(allocator, test_chat_id_a);
    defer expired_outbox.deinit();
    try std.testing.expectEqual(@as(usize, 0), expired_outbox.items.len);

    var kept_messages = try store.listMessages(allocator, test_chat_id_b, null, 0);
    defer kept_messages.deinit();
    try std.testing.expectEqual(@as(usize, 2), kept_messages.items.len);
    try std.testing.expectEqualStrings("20", kept_messages.items[0].id);
    try std.testing.expectEqualStrings("client-keep", kept_messages.items[1].client_msg_id.?);
    var kept_outbox = try store.listOutboxForChat(allocator, test_chat_id_b);
    defer kept_outbox.deinit();
    try std.testing.expectEqual(@as(usize, 1), kept_outbox.items.len);

    var empty = try store.purgeExpired(allocator, test_now);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.removed_chat_ids.len);
}

test "removing a chat cascades its messages and outbox" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [512]u8 = undefined;
    const db_path = try testDbPath(&buffer, &tmp.sub_path);
    var store = try Store.open(io, allocator, db_path);
    defer store.close();

    const chat = testChat(test_chat_id_a, "Unknown", .open, "2026-12-17T11:00:00Z", "2026-12-17T11:00:00Z", "2027-01-16T11:00:00Z");
    try store.upsertChat(&chat);
    try std.testing.expect(try store.insertMessage(&testMessage("10", test_chat_id_a, .user, "hi", "2026-12-17T11:01:00Z", null)));
    try store.enqueueMessage("client-0001", test_chat_id_a, "queued", "[]", 1000);
    try std.testing.expect(try store.removeChat(test_chat_id_a));
    try std.testing.expectEqual(@as(u32, 0), (try store.outboxCounts()).pending);
    var listed = try store.listMessages(allocator, test_chat_id_a, null, 0);
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 0), listed.items.len);
}
