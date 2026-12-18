//! Headless driver for the app session-notification client. Test-only:
//! never installed. Driven by JSON-lines commands on stdin and emitting
//! JSON-lines events on stdout against a fake org.freedesktop.Notifications
//! service on a private session bus.

const std = @import("std");
const glib = @import("glib2");
const notifications = @import("notifications");

const allocator = std.heap.c_allocator;

const Command = struct {
    cmd: []const u8 = "",
    chat_id: ?[]const u8 = null,
    author: ?[]const u8 = null,
    body: ?[]const u8 = null,
};

const OwnedInput = struct {
    driver: *Driver,
    line: ?[]u8,
};

const Driver = struct {
    loop: *glib.MainLoop,
    service: notifications.Notifications,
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

    fn actionCallback(context: ?*anyopaque, chat_id: []const u8) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        if (d.quitting) return;
        d.emit(struct { type: []const u8 = "action", chat_id: []const u8 }{ .chat_id = chat_id });
    }

    fn closedCallback(context: ?*anyopaque, id: u32, reason: u32) void {
        const d: *Driver = @ptrCast(@alignCast(context.?));
        if (d.quitting) return;
        d.emit(struct { type: []const u8 = "closed", id: u32, reason: u32 }{ .id = id, .reason = reason });
    }

    fn requestQuit(self: *Driver) void {
        if (self.quitting) return;
        self.quitting = true;
        glib.MainLoop.quit(self.loop);
    }

    fn handleCommandLine(d: *Driver, line: []const u8) void {
        if (line.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const parsed = std.json.parseFromSlice(Command, arena.allocator(), line, .{
            .ignore_unknown_fields = true,
            .max_value_len = 4096,
        }) catch {
            d.emit(struct { type: []const u8 = "error", message: []const u8 = "bad_json" }{});
            return;
        };
        const command = parsed.value;
        if (std.mem.eql(u8, command.cmd, "notify")) {
            const chat_id = command.chat_id orelse {
                d.emit(struct { type: []const u8 = "error", message: []const u8 = "missing_chat_id" }{});
                return;
            };
            const ok = d.service.notifyMessage(chat_id, command.author orelse "Seafoam Community", command.body orelse "");
            d.emit(struct {
                type: []const u8 = "notified",
                ok: bool,
                chat_id: []const u8,
            }{ .ok = ok, .chat_id = chat_id });
        } else if (std.mem.eql(u8, command.cmd, "dismiss")) {
            const chat_id = command.chat_id orelse {
                d.emit(struct { type: []const u8 = "error", message: []const u8 = "missing_chat_id" }{});
                return;
            };
            const ok = d.service.dismissChat(chat_id);
            d.emit(struct {
                type: []const u8 = "dismissed",
                ok: bool,
                chat_id: []const u8,
            }{ .ok = ok, .chat_id = chat_id });
        } else if (std.mem.eql(u8, command.cmd, "dismiss_all")) {
            d.service.dismissAll();
            d.emit(struct { type: []const u8 = "dismissed_all" }{});
        } else if (std.mem.eql(u8, command.cmd, "quit")) {
            d.requestQuit();
        } else {
            d.emit(struct { type: []const u8 = "error", message: []const u8 = "unknown_command" }{});
        }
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
};

pub fn main(init: std.process.Init) void {
    _ = init;
    const loop = glib.MainLoop.new(null, 0);
    defer loop.unref();
    var d: Driver = .{ .loop = loop, .service = undefined };
    d.service = notifications.Notifications.init(allocator, .{
        .context = &d,
        .action_invoked = Driver.actionCallback,
        .closed = Driver.closedCallback,
    });
    d.service.start();
    const input_thread = std.Thread.spawn(.{}, Driver.inputThread, .{&d}) catch {
        glib.printerr("notification-driver: could not start input thread\n");
        std.process.exit(1);
    };
    _ = input_thread;
    d.emit(struct { type: []const u8 = "ready" }{});
    glib.MainLoop.run(loop);
    d.quitting = true;
    d.service.deinit();
    d.emit(struct { type: []const u8 = "stopped" }{});
}
