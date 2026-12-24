//! Bounded, streaming payload accounting and copy primitives.
//!
//! No function in this module allocates a payload-sized buffer. Socket and file
//! adapters supply fixed-size reader/writer callbacks and own partial-file
//! cleanup on error.
const std = @import("std");
const policy = @import("policy.zig");

pub const HashAlgorithm = enum { none, md5, sha256 };
pub const max_copy_buffer = 64 * 1024;

pub const Account = struct {
    expected: ?u64,
    max_bytes: u64,
    total: u64 = 0,
    algorithm: HashAlgorithm = .none,
    md5: std.crypto.hash.Md5 = std.crypto.hash.Md5.init(.{}),
    sha256: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),
    expected_md5: ?[std.crypto.hash.Md5.digest_length]u8 = null,
    expected_sha256: ?[std.crypto.hash.sha2.Sha256.digest_length]u8 = null,

    pub fn init(size: i64, max_bytes: u64, algorithm: HashAlgorithm) !Account {
        if (max_bytes == 0) return error.InvalidLimit;
        return .{ .expected = try policy.payloadSize(size, max_bytes), .max_bytes = max_bytes, .algorithm = algorithm };
    }

    pub fn update(self: *Account, bytes: []const u8) !void {
        const amount: u64 = @intCast(bytes.len);
        if (amount > self.max_bytes -| self.total) return error.PayloadTooLarge;
        if (self.expected) |expected| {
            if (amount > expected -| self.total) return error.PayloadSizeMismatch;
        }
        self.total += amount;
        switch (self.algorithm) {
            .none => {},
            .md5 => self.md5.update(bytes),
            .sha256 => self.sha256.update(bytes),
        }
    }

    pub fn expectMd5(self: *Account, digest: [std.crypto.hash.Md5.digest_length]u8) void {
        self.algorithm = .md5;
        self.expected_md5 = digest;
    }

    pub fn expectSha256(self: *Account, digest: [std.crypto.hash.sha2.Sha256.digest_length]u8) void {
        self.algorithm = .sha256;
        self.expected_sha256 = digest;
    }

    pub fn finish(self: *Account) !void {
        if (self.expected) |expected| if (expected != self.total) return error.TruncatedPayload;
        switch (self.algorithm) {
            .none => {},
            .md5 => {
                const actual = self.md5.finalResult();
                if (self.expected_md5) |expected| if (std.crypto.timing_safe.compare(u8, actual[0..], expected[0..], .big) != .eq) return error.HashMismatch;
            },
            .sha256 => {
                const actual = self.sha256.finalResult();
                if (self.expected_sha256) |expected| if (std.crypto.timing_safe.compare(u8, actual[0..], expected[0..], .big) != .eq) return error.HashMismatch;
            },
        }
    }

    pub fn md5Digest(self: *Account) [std.crypto.hash.Md5.digest_length]u8 {
        return self.md5.finalResult();
    }

    pub fn sha256Digest(self: *Account) [std.crypto.hash.sha2.Sha256.digest_length]u8 {
        return self.sha256.finalResult();
    }
};

pub const Reader = struct {
    context: *anyopaque,
    read_fn: *const fn (*anyopaque, []u8) anyerror!usize,

    pub fn read(self: Reader, buffer: []u8) !usize {
        return self.read_fn(self.context, buffer);
    }
};

pub const Writer = struct {
    context: *anyopaque,
    write_fn: *const fn (*anyopaque, []const u8) anyerror!void,

    pub fn writeAll(self: Writer, bytes: []const u8) !void {
        return self.write_fn(self.context, bytes);
    }
};

pub const CancelCheck = struct {
    context: ?*anyopaque = null,
    function: ?*const fn (?*anyopaque) bool = null,

    pub fn cancelled(self: CancelCheck) bool {
        const function = self.function orelse return false;
        return function(self.context);
    }
};

/// Copy until EOF using only `buffer`. The caller owns the destination and must
/// remove a partial file when this returns an error. Cancellation is checked
/// between chunks and before the final size/hash verification.
pub fn copy(reader: Reader, writer: Writer, account: *Account, buffer: []u8, cancel: CancelCheck) !void {
    if (buffer.len == 0 or buffer.len > max_copy_buffer) return error.InvalidBuffer;
    while (true) {
        if (cancel.cancelled()) return error.Cancelled;
        const count = try reader.read(buffer);
        if (count == 0) break;
        if (count > buffer.len) return error.InvalidReadCount;
        try account.update(buffer[0..count]);
        try writer.writeAll(buffer[0..count]);
    }
    if (cancel.cancelled()) return error.Cancelled;
    try account.finish();
}

test "streaming account verifies sizes hashes and cancellation" {
    const testing = std.testing;
    var account = try Account.init(6, 100, .sha256);
    try account.update("abc");
    try account.update("def");
    try account.finish();
    var truncated = try Account.init(7, 100, .none);
    try truncated.update("abc");
    try testing.expectError(error.TruncatedPayload, truncated.finish());
    var oversized = try Account.init(-1, 3, .none);
    try oversized.update("abc");
    try testing.expectError(error.PayloadTooLarge, oversized.update("d"));
    var md5_account = try Account.init(3, 3, .md5);
    const digest = std.crypto.hash.Md5.hashResult("abc");
    md5_account.expectMd5(digest);
    try md5_account.update("abc");
    try md5_account.finish();
    var wrong_md5 = try Account.init(3, 3, .md5);
    wrong_md5.expectMd5(std.crypto.hash.Md5.hashResult("abd"));
    try wrong_md5.update("abc");
    try testing.expectError(error.HashMismatch, wrong_md5.finish());
}

const TestReader = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn read(context: *anyopaque, buffer: []u8) anyerror!usize {
        const self: *TestReader = @ptrCast(@alignCast(context));
        const count = @min(buffer.len, self.bytes.len - self.offset);
        @memcpy(buffer[0..count], self.bytes[self.offset .. self.offset + count]);
        self.offset += count;
        return count;
    }
};

const TestWriter = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn write(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *TestWriter = @ptrCast(@alignCast(context));
        try self.bytes.appendSlice(std.testing.allocator, bytes);
    }
};

fn testCancelled(context: ?*anyopaque) bool {
    const value: *bool = @ptrCast(@alignCast(context.?));
    return value.*;
}

test "copy uses fixed buffers and cleans up through caller error contract" {
    const testing = std.testing;
    var source = TestReader{ .bytes = "payload" };
    var destination = TestWriter{};
    defer destination.bytes.deinit(testing.allocator);
    var account = try Account.init(7, 7, .none);
    var buffer: [3]u8 = undefined;
    try copy(.{ .context = &source, .read_fn = TestReader.read }, .{ .context = &destination, .write_fn = TestWriter.write }, &account, &buffer, .{});
    try testing.expectEqualStrings("payload", destination.bytes.items);
    var cancelled = false;
    var second_source = TestReader{ .bytes = "payload" };
    var second_destination = TestWriter{};
    defer second_destination.bytes.deinit(testing.allocator);
    var second_account = try Account.init(7, 7, .none);
    cancelled = true;
    try testing.expectError(error.Cancelled, copy(.{ .context = &second_source, .read_fn = TestReader.read }, .{ .context = &second_destination, .write_fn = TestWriter.write }, &second_account, &buffer, .{ .context = &cancelled, .function = testCancelled }));
}
