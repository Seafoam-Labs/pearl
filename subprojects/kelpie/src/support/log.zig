//! Structured single-line logging for the daemon.
//!
//! Log lines carry event names, error codes and bounded sanitized fields. They
//! never carry message bodies, authors, device keys, signatures, presigned
//! URLs or secrets. Values crossing the process boundary go through
//! `safe_text` so they cannot split or forge log entries, grow without bound,
//! or leak URL credentials.
//!
//! Pure Zig std: no GLib/GIO, GTK, libcurl or SQLite imports.

const std = @import("std");
const Io = std.Io;

pub const Level = enum {
    @"error",
    warn,
    info,
    debug,
};

pub fn parseLevel(text: []const u8) ?Level {
    if (std.mem.eql(u8, text, "error")) return .@"error";
    if (std.mem.eql(u8, text, "warn")) return .warn;
    if (std.mem.eql(u8, text, "info")) return .info;
    if (std.mem.eql(u8, text, "debug")) return .debug;
    return null;
}

pub fn levelName(level: Level) []const u8 {
    return @tagName(level);
}

/// Longest payload kept; longer input is cut at a character boundary and
/// marked, so a flood of oversized peer strings cannot fill the journal.
pub const limit = 512;

const truncated_marker = "…[truncated]";
const credential_marker = "[redacted]@";

pub const SafeText = struct {
    text: []const u8,

    pub fn format(self: SafeText, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var storage: [limit]u8 = undefined;
        var buffered = std.Io.Writer.fixed(&storage);
        var cut = false;
        sanitize(&buffered, self.text) catch {
            cut = true;
        };
        const body = if (cut) trimSplitUtf8(buffered.buffered()) else buffered.buffered();
        try writer.writeAll(body);
        if (cut) try writer.writeAll(truncated_marker);
    }
};

pub fn safe(text: []const u8) SafeText {
    return .{ .text = text };
}

pub const Fingerprint = struct {
    value: u64,

    pub fn format(self: Fingerprint, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{x:0>16}", .{self.value});
    }
};

/// Identifier for a secret that must stay correlatable across lines without
/// ever being quotable; the input space is far larger than the digest.
pub fn fingerprint(text: []const u8) Fingerprint {
    return .{ .value = std.hash.Fnv1a_64.hash(text) };
}

/// Userinfo bytes are never written, only replaced, so a cut inside a URL
/// cannot expose part of a password.
fn sanitize(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var pos: usize = 0;
    while (pos < text.len) {
        const found = credentials(text, pos);
        const literal_end = if (found) |span| span.start else text.len;
        try literal(writer, text[pos..literal_end]);
        const span = found orelse return;
        try writer.writeAll(credential_marker);
        pos = span.end;
    }
}

fn literal(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var pos: usize = 0;
    while (pos < text.len) {
        const next = control(text[pos..]) orelse text.len - pos;
        if (next > 0) try writer.writeAll(text[pos .. pos + next]);
        pos += next;
        if (pos == text.len) return;
        try writer.writeAll("?");
        pos += 1;
    }
}

fn control(text: []const u8) ?usize {
    for (text, 0..) |byte, index| if (byte < 0x20 or byte == 0x7f) return index;
    return null;
}

const Span = struct { start: usize, end: usize };

/// Locates the userinfo and its `@` in a `scheme://user:pass@host` URL. The
/// last `@` in the authority ends the userinfo, so a password holding one is
/// still covered; userinfo without a colon is a name, not a credential.
fn credentials(text: []const u8, from: usize) ?Span {
    var pos = from;
    while (std.mem.indexOfPos(u8, text, pos, "://")) |scheme| {
        const start = scheme + 3;
        var end = start;
        while (end < text.len and text[end] != '/' and text[end] != '?' and text[end] != '#') end += 1;
        const authority = text[start..end];
        const at = std.mem.lastIndexOfScalar(u8, authority, '@') orelse {
            pos = start;
            continue;
        };
        if (std.mem.indexOfScalar(u8, authority[0..at], ':') == null) {
            pos = start;
            continue;
        }
        return .{ .start = start, .end = start + at + 1 };
    }
    return null;
}

fn trimSplitUtf8(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0 and text[end - 1] & 0b1100_0000 == 0b1000_0000) end -= 1;
    if (end == 0) return text[0..0];
    const width = std.unicode.utf8ByteSequenceLength(text[end - 1]) catch return text[0 .. end - 1];
    return if (text.len - (end - 1) < @as(usize, width)) text[0 .. end - 1] else text;
}

pub const Value = union(enum) {
    text: []const u8,
    code: []const u8,
    integer: i64,
    unsigned: u64,
    boolean: bool,
};

pub const Field = struct {
    key: []const u8,
    value: Value,
};

pub const max_line_len = 4096;

/// Field names whose values are always masked, even if a caller mistakenly
/// passes message text, key material, signatures or presigned URLs.
fn sensitiveKey(key: []const u8) bool {
    const names = [_][]const u8{
        "body",
        "message",
        "messages",
        "author",
        "key",
        "seed",
        "device_key",
        "private_key",
        "secret",
        "attestation",
        "signature",
        "url",
        "upload_url",
        "download_url",
        "presigned_url",
        "nonce",
        "token",
    };
    for (names) |name| {
        if (std.ascii.eqlIgnoreCase(key, name)) return true;
    }
    return false;
}

/// Formats one complete newline-terminated log record. Callers should pass
/// only event names, error codes and non-sensitive identifiers; text values
/// are sanitized through `safe_text` and sensitive field names are masked.
pub fn formatLine(
    writer: *std.Io.Writer,
    message_level: Level,
    event_name: []const u8,
    fields: []const Field,
) std.Io.Writer.Error!void {
    try writer.print("level={s} event={f}", .{ levelName(message_level), safe(event_name) });
    for (fields) |field| {
        try writer.writeByte(' ');
        try writer.print("{f}=", .{safe(field.key)});
        if (sensitiveKey(field.key)) {
            try writer.writeAll("[redacted]");
            continue;
        }
        switch (field.value) {
            .text => |text| try writer.print("{f}", .{safe(text)}),
            .code => |code| try writer.print("{f}", .{safe(code)}),
            .integer => |value| try writer.print("{d}", .{value}),
            .unsigned => |value| try writer.print("{d}", .{value}),
            .boolean => |value| try writer.writeAll(if (value) "true" else "false"),
        }
    }
    try writer.writeByte('\n');
}

pub fn writeLine(
    io: Io,
    file: Io.File,
    message_level: Level,
    event_name: []const u8,
    fields: []const Field,
) void {
    var storage: [max_line_len]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    formatLine(&writer, message_level, event_name, fields) catch {
        var fallback: [96]u8 = undefined;
        const text = std.fmt.bufPrint(&fallback, "level={s} event=log_format_error\n", .{levelName(message_level)}) catch return;
        file.writeStreamingAll(io, text) catch {};
        return;
    };
    file.writeStreamingAll(io, storage[0..writer.end]) catch {};
}

pub const Logger = struct {
    level: Level = .info,

    pub fn init(level: Level) Logger {
        return .{ .level = level };
    }

    pub fn enabled(self: Logger, message_level: Level) bool {
        return @backingInt(message_level) <= @backingInt(self.level);
    }

    /// Write a record to an explicit file sink (used by tests and stderr).
    pub fn emit(
        self: Logger,
        io: Io,
        file: Io.File,
        message_level: Level,
        event_name: []const u8,
        fields: []const Field,
    ) void {
        if (!self.enabled(message_level)) return;
        writeLine(io, file, message_level, event_name, fields);
    }

    pub fn event(
        self: Logger,
        io: Io,
        message_level: Level,
        event_name: []const u8,
        fields: []const Field,
    ) void {
        self.emit(io, Io.File.stderr(), message_level, event_name, fields);
    }
};

fn render(storage: []u8, comptime format: []const u8, args: anytype) []const u8 {
    var writer = std.Io.Writer.fixed(storage);
    writer.print(format, args) catch unreachable;
    return writer.buffered();
}

test "ordinary text passes through unchanged" {
    var storage: [1024]u8 = undefined;
    const text = "no such file /usr/share/pearl/style.css (gtk-css-parser 42)";
    try std.testing.expectEqualStrings(text, render(&storage, "{f}", .{safe(text)}));
    try std.testing.expectEqualStrings("", render(&storage, "{f}", .{safe("")}));
}

test "control bytes cannot split or fake a log line" {
    var storage: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        "a?b?c?d?e?g",
        render(&storage, "{f}", .{safe("a\nb\rc\x1bd\x7fe\tg")}),
    );
    try std.testing.expectEqualStrings(
        "event=css-error message=?error(pearl)? event=ready",
        render(&storage, "{f}", .{safe("event=css-error message=\nerror(pearl)\n event=ready")}),
    );
}

test "oversized text is cut at the limit and marked" {
    var storage: [limit + truncated_marker.len + 16]u8 = undefined;
    var exact: [limit]u8 = undefined;
    @memset(&exact, 'y');
    const at_limit = render(&storage, "{f}", .{safe(&exact)});
    try std.testing.expectEqual(@as(usize, limit), at_limit.len);

    var over_buf: [limit + 100]u8 = undefined;
    @memset(&over_buf, 'x');
    const over = render(&storage, "{f}", .{safe(&over_buf)});
    try std.testing.expectEqual(@as(usize, limit + truncated_marker.len), over.len);
    try std.testing.expect(std.mem.endsWith(u8, over, truncated_marker));
    try std.testing.expect(std.mem.startsWith(u8, over, "xxx"));
}

test "the cut never splits a character" {
    var storage: [limit + truncated_marker.len + 16]u8 = undefined;
    var buf: [limit + 1]u8 = undefined;
    @memset(buf[0 .. limit - 1], 'a');
    @memcpy(buf[limit - 1 .. limit + 1], "é");
    const out = render(&storage, "{f}", .{safe(&buf)});
    try std.testing.expectEqual(@as(usize, limit - 1 + truncated_marker.len), out.len);
    try std.testing.expect(std.mem.endsWith(u8, out, truncated_marker));
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
}

test "url credentials are redacted and hosts kept" {
    var storage: [1024]u8 = undefined;
    const cases = [_]struct { in: []const u8, out: []const u8 }{
        .{ .in = "get https://user:hunter2@example.com/theme.css failed", .out = "get https://[redacted]@example.com/theme.css failed" },
        .{ .in = "a https://u:1@h b ftp://v:2@i c", .out = "a https://[redacted]@h b ftp://[redacted]@i c" },
        .{ .in = "ssh://git@example.com/repo", .out = "ssh://git@example.com/repo" },
        .{ .in = "https://user:p@ss@example.com", .out = "https://[redacted]@example.com" },
        .{ .in = "proxy http://u:p@127.0.0.1:8080/x", .out = "proxy http://[redacted]@127.0.0.1:8080/x" },
        .{ .in = "git@github.com:seafoam/pearl", .out = "git@github.com:seafoam/pearl" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.out, render(&storage, "{f}", .{safe(case.in)}));
}

test "a cut inside a url exposes no userinfo" {
    var storage: [limit + truncated_marker.len + 16]u8 = undefined;
    const suffix = "https://user:hunter2@example.com";
    for ([_]usize{ limit - 4, limit + 4, limit - 20 }) |prefix_len| {
        var buf: [limit + 64]u8 = undefined;
        @memset(buf[0..prefix_len], 'a');
        @memcpy(buf[prefix_len .. prefix_len + suffix.len], suffix);
        const out = render(&storage, "{f}", .{safe(buf[0 .. prefix_len + suffix.len])});
        try std.testing.expect(std.mem.indexOf(u8, out, "hunter2") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, "user") == null);
        try std.testing.expect(std.mem.endsWith(u8, out, truncated_marker));
    }
}

test "fingerprint renders padded hex and hides the input" {
    var padded: [64]u8 = undefined;
    try std.testing.expectEqualStrings("000000000000001f", render(&padded, "{f}", .{Fingerprint{ .value = 0x1f }}));
    const token = "0123456789abcdef0123456789abcdef";
    var first_storage: [64]u8 = undefined;
    var repeat_storage: [64]u8 = undefined;
    var other_storage: [64]u8 = undefined;
    const first = render(&first_storage, "{f}", .{fingerprint(token)});
    try std.testing.expectEqual(@as(usize, 16), first.len);
    try std.testing.expectEqualStrings(first, render(&repeat_storage, "{f}", .{fingerprint(token)}));
    try std.testing.expect(!std.mem.eql(u8, first, render(&other_storage, "{f}", .{fingerprint(token ++ "0")})));
    try std.testing.expect(std.mem.indexOfNone(u8, first, "0123456789abcdef") == null);
}

test "sensitive field names are masked regardless of value" {
    var storage: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try formatLine(&writer, .info, "send.failed", &.{
        .{ .key = "body", .value = .{ .text = "private message text" } },
        .{ .key = "signature", .value = .{ .code = "c2lnbmF0dXJl" } },
        .{ .key = "device_key", .value = .{ .text = "0123456789abcdef" } },
        .{ .key = "upload_url", .value = .{ .text = "https://s3.example/presigned?token=x" } },
        .{ .key = "code", .value = .{ .code = "INVALID_BODY" } },
    });
    try std.testing.expectEqualStrings(
        "level=info event=send.failed body=[redacted] signature=[redacted] device_key=[redacted] upload_url=[redacted] code=INVALID_BODY\n",
        writer.buffered(),
    );
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "private message text") == null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "c2lnbmF0dXJl") == null);
}

test "formatted line is single-line and bounded" {
    var storage: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try formatLine(&writer, .info, "device.registered", &.{
        .{ .key = "device_id", .value = .{ .text = "abc123" } },
        .{ .key = "created", .value = .{ .boolean = true } },
        .{ .key = "attempts", .value = .{ .unsigned = 2 } },
        .{ .key = "injected", .value = .{ .code = "X\nY" } },
    });
    try std.testing.expectEqualStrings(
        "level=info event=device.registered device_id=abc123 created=true attempts=2 injected=X?Y\n",
        writer.buffered(),
    );
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, writer.buffered(), "\n"));
}

test "level filtering and file emission" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const file = try tmp.dir.createFile(io, "log", .{});
    const logger = Logger.init(.info);
    logger.emit(io, file, .debug, "hidden", &.{});
    logger.emit(io, file, .info, "shown", &.{.{ .key = "state", .value = .{ .text = "online" } }});
    logger.emit(io, file, .@"error", "failed", &.{.{ .key = "code", .value = .{ .code = "NETWORK" } }});
    file.close(io);

    const bytes = try tmp.dir.readFileAlloc(io, "log", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(
        "level=info event=shown state=online\nlevel=error event=failed code=NETWORK\n",
        bytes,
    );
    try std.testing.expect(logger.enabled(.@"error"));
    try std.testing.expect(!logger.enabled(.debug));
}

test "oversized log record falls back to a safe single line" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const file = try tmp.dir.createFile(io, "log", .{});
    var big: [limit]u8 = undefined;
    @memset(&big, 'z');
    var fields: [16]Field = undefined;
    for (&fields) |*field| field.* = .{ .key = "detail", .value = .{ .text = &big } };
    writeLine(io, file, .warn, "too_big", &fields);
    file.close(io);

    const bytes = try tmp.dir.readFileAlloc(io, "log", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("level=warn event=log_format_error\n", bytes);
}
