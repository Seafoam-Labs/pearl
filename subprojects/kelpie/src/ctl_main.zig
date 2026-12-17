//! kelpictl - GTK-free CLI over the daemon D-Bus interface.

const std = @import("std");
const glib = @import("glib2");
const gio = @import("gio2");
const build_options = @import("build_options");
const wire = @import("wire");
const dbus_client = @import("dbus_client");

const allocator = std.heap.c_allocator;

fn printText(text: []const u8) void {
    const z = allocator.dupeSentinel(u8, text, 0) catch return;
    defer allocator.free(z);
    glib.print("%s", z.ptr);
}

fn printErr(comptime fmt: []const u8, args: anytype) void {
    var buffer: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, fmt, args) catch return;
    const z = allocator.dupeSentinel(u8, text, 0) catch return;
    defer allocator.free(z);
    glib.printerr("%s", z.ptr);
}

fn printJson(arena_alloc: std.mem.Allocator, value: anytype) bool {
    const json = std.json.Stringify.valueAlloc(arena_alloc, value, .{
        .whitespace = .minified,
        .emit_null_optional_fields = false,
    }) catch return false;
    printText(json);
    printText("\n");
    return true;
}

fn printReplyError(code: []const u8, message: []const u8) void {
    printErr("{s}: {s}\n", .{ code, message });
}

fn printTransportError(kind: dbus_client.TransportError) void {
    switch (kind) {
        .unavailable => printErr("kelpictl: support service is not available\n", .{}),
        .timeout => printErr("kelpictl: support service request timed out\n", .{}),
        .out_of_memory => printErr("kelpictl: out of memory\n", .{}),
        .invalid_reply => printErr("kelpictl: invalid response from support service\n", .{}),
        .failed => printErr("kelpictl: support service request failed\n", .{}),
    }
}

fn usage() void {
    printText(
        \\Usage: kelpictl status [--json]
        \\       kelpictl list [--json]
        \\       kelpictl open --subject SUBJECT [--system-info] [--json] < message
        \\       kelpictl close CHAT_ID [--json]
        \\
    );
}

fn connect() ?*gio.DBusConnection {
    return dbus_client.connectSystem() orelse {
        printTransportError(.unavailable);
        return null;
    };
}

fn commandStatus(arena_alloc: std.mem.Allocator, json: bool) i32 {
    const conn = connect() orelse return 1;
    defer conn.unref();
    const outcome = dbus_client.callSync(
        wire.Status,
        arena_alloc,
        conn,
        "GetStatus",
        null,
        dbus_client.default_timeouts.cache_ms,
    );
    switch (outcome) {
        .ok => |status| {
            if (json) {
                if (!printJson(arena_alloc, status)) {
                    printErr("kelpictl: out of memory\n", .{});
                    return 1;
                }
                return 0;
            }
            var buffer: [1024]u8 = undefined;
            const text = std.fmt.bufPrint(
                &buffer,
                "connection: {s}\ndevice_id: {s}\nregistered_at: {s}\nopen chats: {d}\noutbox: {d} pending, {d} failed\nserver_offset_seconds: {d}\n",
                .{
                    status.state.text(),
                    status.device_id,
                    status.registered_at,
                    status.open_chats,
                    status.outbox.pending,
                    status.outbox.failed,
                    status.server_offset_seconds,
                },
            ) catch return 1;
            printText(text);
            if (status.last_error) |info| {
                printText("last_error: ");
                printText(info.code);
                printText(": ");
                printText(info.message);
                printText("\n");
            } else {
                printText("last_error: none\n");
            }
            return 0;
        },
        .daemon_error => |info| {
            printReplyError(info.code, info.message);
            return 1;
        },
        .transport => |kind| {
            printTransportError(kind);
            return 1;
        },
    }
}

fn commandList(arena_alloc: std.mem.Allocator, json: bool) i32 {
    const conn = connect() orelse return 1;
    defer conn.unref();
    const outcome = dbus_client.callSync(
        wire.ChatListResponse,
        arena_alloc,
        conn,
        "ListChats",
        null,
        dbus_client.default_timeouts.cache_ms,
    );
    switch (outcome) {
        .ok => |list| {
            if (json) {
                if (!printJson(arena_alloc, list)) {
                    printErr("kelpictl: out of memory\n", .{});
                    return 1;
                }
                return 0;
            }
            for (list.chats) |chat| {
                var buffer: [2048]u8 = undefined;
                const line = std.fmt.bufPrint(
                    &buffer,
                    "{s}\t{s}\t{s}\t{s}\t{s}\n",
                    .{
                        chat.chat_id,
                        chat.short_code,
                        chat.status.text(),
                        chat.subject,
                        chat.last_activity,
                    },
                ) catch continue;
                printText(line);
            }
            return 0;
        },
        .daemon_error => |info| {
            printReplyError(info.code, info.message);
            return 1;
        },
        .transport => |kind| {
            printTransportError(kind);
            return 1;
        },
    }
}

const StdinError = error{ TooLong, Empty, InvalidUtf8, ReadFailed, OutOfMemory };

fn readStdinBody(arena_alloc: std.mem.Allocator) StdinError![]const u8 {
    const max_bytes = wire.max_message_chars * 4;
    var data: std.ArrayList(u8) = .empty;
    var buffer: [4096]u8 = undefined;
    while (true) {
        const rc = std.c.read(0, &buffer, buffer.len);
        if (rc < 0) return error.ReadFailed;
        if (rc == 0) break;
        const chunk = buffer[0..@intCast(rc)];
        if (data.items.len + chunk.len > max_bytes) return error.TooLong;
        data.appendSlice(arena_alloc, chunk) catch return error.OutOfMemory;
    }
    const body = data.toOwnedSlice(arena_alloc) catch return error.OutOfMemory;
    if (!std.unicode.utf8ValidateSlice(body)) return error.InvalidUtf8;
    const count = wire.codepointCount(body) orelse return error.InvalidUtf8;
    if (count == 0) return error.Empty;
    if (count > wire.max_message_chars) return error.TooLong;
    return body;
}

fn commandOpen(arena_alloc: std.mem.Allocator, subject: []const u8, system_info: bool, json: bool) i32 {
    const body = readStdinBody(arena_alloc) catch |err| {
        switch (err) {
            error.TooLong => printErr("kelpictl: message exceeds 4000 characters\n", .{}),
            error.Empty => printErr("kelpictl: message from stdin is empty\n", .{}),
            error.InvalidUtf8 => printErr("kelpictl: message from stdin is not valid UTF-8\n", .{}),
            error.OutOfMemory => printErr("kelpictl: out of memory\n", .{}),
            error.ReadFailed => printErr("kelpictl: could not read message from stdin\n", .{}),
        }
        return 2;
    };
    const conn = connect() orelse return 1;
    defer conn.unref();

    const subject_v = dbus_client.stringVariant(arena_alloc, subject) catch return 1;
    const body_v = dbus_client.stringVariant(arena_alloc, body) catch return 1;
    const info_v = glib.Variant.newBoolean(@intFromBool(system_info));
    var children = [_]*glib.Variant{ subject_v, body_v, info_v };
    const params = dbus_client.tuple(&children);
    const outcome = dbus_client.callSync(
        wire.OpenChatResult,
        arena_alloc,
        conn,
        "OpenChat",
        params,
        dbus_client.default_timeouts.network_ms,
    );
    switch (outcome) {
        .ok => |result| {
            if (json) {
                if (!printJson(arena_alloc, result)) {
                    printErr("kelpictl: out of memory\n", .{});
                    return 1;
                }
                return 0;
            }
            var buffer: [512]u8 = undefined;
            const text = std.fmt.bufPrint(
                &buffer,
                "chat_id: {s}\nshort_code: {s}\n",
                .{ result.chat.chat_id, result.chat.short_code },
            ) catch return 1;
            printText(text);
            return 0;
        },
        .daemon_error => |info| {
            printReplyError(info.code, info.message);
            return 1;
        },
        .transport => |kind| {
            printTransportError(kind);
            return 1;
        },
    }
}

fn commandClose(arena_alloc: std.mem.Allocator, chat_id: []const u8, json: bool) i32 {
    const conn = connect() orelse return 1;
    defer conn.unref();
    const chat_v = dbus_client.stringVariant(arena_alloc, chat_id) catch return 1;
    var children = [_]*glib.Variant{chat_v};
    const params = dbus_client.tuple(&children);
    const outcome = dbus_client.callSync(
        wire.CloseChatResult,
        arena_alloc,
        conn,
        "CloseChat",
        params,
        dbus_client.default_timeouts.cache_ms,
    );
    switch (outcome) {
        .ok => |result| {
            if (json) {
                if (!printJson(arena_alloc, result)) {
                    printErr("kelpictl: out of memory\n", .{});
                    return 1;
                }
                return 0;
            }
            var buffer: [512]u8 = undefined;
            const text = std.fmt.bufPrint(
                &buffer,
                "chat_id: {s}\nstatus: {s}\n",
                .{ result.chat.chat_id, result.chat.status.text() },
            ) catch return 1;
            printText(text);
            return 0;
        },
        .daemon_error => |info| {
            printReplyError(info.code, info.message);
            return 1;
        },
        .transport => |kind| {
            printTransportError(kind);
            return 1;
        },
    }
}

fn run(args: []const []const u8) i32 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        var buffer: [128]u8 = undefined;
        const text = std.fmt.bufPrint(
            &buffer,
            "kelpictl {s} (contract v{d})\n",
            .{ build_options.app_version, wire.contract_version },
        ) catch return 1;
        printText(text);
        return 0;
    }
    if (args.len == 2 and (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h"))) {
        usage();
        return 0;
    }
    if (args.len < 2) {
        usage();
        return 2;
    }
    const command = args[1];
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    if (std.mem.eql(u8, command, "status") or std.mem.eql(u8, command, "list")) {
        var json = false;
        for (args[2..]) |arg| {
            if (std.mem.eql(u8, arg, "--json")) {
                json = true;
            } else {
                printErr("kelpictl: unknown option: {s}\n", .{arg});
                return 2;
            }
        }
        if (std.mem.eql(u8, command, "status")) return commandStatus(a, json);
        return commandList(a, json);
    }

    if (std.mem.eql(u8, command, "open")) {
        var subject: ?[]const u8 = null;
        var system_info = false;
        var json = false;
        var index: usize = 2;
        while (index < args.len) : (index += 1) {
            const arg = args[index];
            if (std.mem.eql(u8, arg, "--system-info")) {
                system_info = true;
            } else if (std.mem.eql(u8, arg, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, arg, "--subject")) {
                if (index + 1 >= args.len) {
                    printErr("kelpictl: --subject requires a value\n", .{});
                    return 2;
                }
                index += 1;
                subject = args[index];
            } else if (std.mem.startsWith(u8, arg, "--subject=")) {
                subject = arg["--subject=".len..];
            } else {
                printErr("kelpictl: unexpected argument: {s}\n", .{arg});
                return 2;
            }
        }
        const subject_value = subject orelse {
            printErr("kelpictl: --subject is required\n", .{});
            return 2;
        };
        if (subject_value.len == 0) {
            printErr("kelpictl: --subject must not be empty\n", .{});
            return 2;
        }
        return commandOpen(a, subject_value, system_info, json);
    }

    if (std.mem.eql(u8, command, "close")) {
        var chat_id: ?[]const u8 = null;
        var json = false;
        for (args[2..]) |arg| {
            if (std.mem.eql(u8, arg, "--json")) {
                json = true;
            } else if (chat_id == null) {
                chat_id = arg;
            } else {
                printErr("kelpictl: unexpected argument: {s}\n", .{arg});
                return 2;
            }
        }
        const chat_value = chat_id orelse {
            printErr("kelpictl: CHAT_ID is required\n", .{});
            return 2;
        };
        return commandClose(a, chat_value, json);
    }

    printErr("kelpictl: unknown command: {s}\n", .{command});
    usage();
    return 2;
}

pub fn main(init: std.process.Init) void {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch std.process.exit(2);
    const code = run(args);
    if (code != 0) std.process.exit(@intCast(code));
}
