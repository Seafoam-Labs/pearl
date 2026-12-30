const std = @import("std");
const glib = @import("glib2");
const gio = @import("gio2");
const wire = @import("aqueous/transport.zig");
const codec = @import("aqueous/codec.zig");
const protocol = @import("cli/protocol.zig");
const options = @import("cli/options.zig");
const startup = @import("core/startup.zig");
const logging = @import("core/logging.zig");
const log = std.log.scoped(.cli);
const a = std.heap.c_allocator;

pub const std_options = logging.std_options;

const Client = struct {
    transport: wire.Transport = undefined,
    loop: *glib.MainLoop,
    request: protocol.Request,
    runtime: []const u8,
    display: [:0]u8,
    session: [32]u8 = undefined,
    phase: enum { aqueous, control } = .aqueous,
    deadline: c_uint = 0,
    status: u8 = 3,
    done: bool = false,
    fn stop(self: *Client, err: anyerror) void {
        if (self.done) return;
        self.done = true;
        const code = if (self.phase == .control and self.transport.sent > 0) "UnknownCompletion" else @errorName(err);
        log.err("event=pearlctl-failed code={s}", .{code});
        const json = std.json.Stringify.valueAlloc(a, .{ .pearl = 1, .ok = false, .err = .{ .code = code } }, .{}) catch unreachable;
        defer a.free(json);
        const output = a.dupeSentinel(u8, json, 0) catch unreachable;
        defer a.free(output);
        glib.print("%s\n", output.ptr);
        self.loop.quit();
    }
    fn event(context: *anyopaque, value: wire.Event) void {
        const self: *Client = @ptrCast(@alignCast(context));
        switch (value) {
            .sent => {},
            .failed => |err| self.stop(err),
            .connected => self.send() catch |err| self.stop(err),
            .frame => |bytes| self.receive(bytes) catch |err| self.stop(err),
        }
    }
    fn send(self: *Client) !void {
        if (self.phase == .aqueous) {
            try self.transport.send("{\"ipc\":1,\"id\":\"1\",\"op\":\"hello\",\"params\":{}}\n");
            return;
        }
        self.request.session = &self.session;
        self.request.display = self.display;
        const payload = try std.json.Stringify.valueAlloc(a, self.request, .{ .emit_null_optional_fields = false });
        defer a.free(payload);
        const frame = try std.fmt.allocPrint(a, "{s}\n", .{payload});
        defer a.free(frame);
        try self.transport.send(frame);
    }
    fn receive(self: *Client, bytes: []const u8) !void {
        if (self.done) return;
        if (self.phase == .aqueous) {
            var decoded = try codec.decode(a, bytes, .{}, .hello);
            defer decoded.deinit();
            if (decoded.message != .response or !std.mem.eql(u8, decoded.message.response.id, "1")) return error.InvalidHello;
            @memcpy(&self.session, decoded.message.response.result.hello.session);
            const path = try protocol.endpoint(a, self.runtime, &self.session);
            defer a.free(path);
            self.phase = .control;
            self.transport.close();
            self.transport.sent = 0;
            self.transport.framer.limit = protocol.max_frame;
            try self.transport.open(path);
            _ = glib.Source.remove(self.deadline);
            self.deadline = glib.timeoutAdd(5000, timeout, self);
        } else {
            const parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
            defer parsed.deinit();
            const e = @import("aqueous/entities.zig");
            const v = parsed.value;
            if (try e.read(u32, a, try e.field(v, "pearl")) != 1 or !std.mem.eql(u8, try e.read([]const u8, a, try e.field(v, "id")), "1")) return error.InvalidReply;
            const ok = try e.read(bool, a, try e.field(v, "ok"));
            const text = try a.dupeSentinel(u8, bytes, 0);
            defer a.free(text);
            glib.print("%s\n", text.ptr);
            self.status = if (ok) 0 else 4;
            self.done = true;
            self.loop.quit();
        }
    }
    fn timeout(context: ?*anyopaque) callconv(.c) c_int {
        const self: *Client = @ptrCast(@alignCast(context.?));
        self.deadline = 0;
        self.stop(error.Timeout);
        return 0;
    }
};
fn env(name: [*:0]const u8) []const u8 {
    return if (glib.getenv(name)) |v| std.mem.span(v) else "";
}
const notes_cli = @import("cli/notes.zig");
const notes_model = @import("notes/model.zig");
const notes_paths = @import("notes/paths.zig");
const notes_spool = @import("notes/spool.zig");

const ShellEnv = struct {
    runtime: []const u8,
    aqueous: [:0]const u8,
    display: []const u8,
};

const ExchangeOk = struct { session: [32]u8, bytes: []const u8 };
const Exchange = union(enum) { no_shell, error_code: []const u8, ok: ExchangeOk };

const ShellClient = struct {
    alloc: std.mem.Allocator,
    loop: *glib.MainLoop,
    runtime: []const u8,
    display: []const u8,
    aqueous: [:0]const u8,
    transport: wire.Transport = undefined,
    request: protocol.Request = undefined,
    session: [32]u8 = undefined,
    phase: enum { hello, control } = .hello,
    request_attempted: bool = false,
    deadline: c_uint = 0,
    done: bool = false,
    outcome: ?Exchange = null,

    fn finish(self: *ShellClient, value: Exchange) void {
        if (self.done) return;
        self.done = true;
        self.outcome = value;
        self.loop.quit();
    }
    fn finishCode(self: *ShellClient, code: []const u8) void {
        self.finish(.{ .error_code = code });
    }
    fn finishFailure(self: *ShellClient, _: anyerror) void {
        if (self.phase == .hello) {
            self.finish(.no_shell);
        } else if (self.request_attempted) {
            self.finishCode("UnknownCompletion");
        } else {
            self.finish(.no_shell);
        }
    }
    fn event(context: *anyopaque, value: wire.Event) void {
        const self: *ShellClient = @ptrCast(@alignCast(context));
        switch (value) {
            .sent => {},
            .failed => |err| self.finishFailure(err),
            .connected => self.send() catch |err| self.finishFailure(err),
            .frame => |bytes| self.receive(bytes) catch {
                if (self.phase == .hello) self.finishCode("InvalidHello") else self.finishCode("InvalidReply");
            },
        }
    }
    fn send(self: *ShellClient) !void {
        if (self.phase == .hello) {
            try self.transport.send("{\"ipc\":1,\"id\":\"1\",\"op\":\"hello\",\"params\":{}}\n");
            return;
        }
        self.request.session = &self.session;
        self.request.display = self.display;
        const frame = try notes_cli.controlFrame(self.alloc, self.request);
        if (!notes_cli.fitsFrame(frame)) return error.RequestTooLarge;
        self.request_attempted = true;
        try self.transport.send(frame);
    }
    fn receive(self: *ShellClient, bytes: []const u8) !void {
        if (self.done) return;
        if (self.phase == .hello) {
            const decoded = try codec.decode(self.alloc, bytes, .{}, .hello);
            if (decoded.message != .response or !std.mem.eql(u8, decoded.message.response.id, "1")) return error.InvalidHello;
            @memcpy(&self.session, decoded.message.response.result.hello.session);
            const path = try protocol.endpoint(self.alloc, self.runtime, &self.session);
            self.phase = .control;
            self.transport.close();
            self.transport.sent = 0;
            self.transport.framer.limit = protocol.max_frame;
            self.transport.open(path) catch {
                self.finish(.no_shell);
                return;
            };
            if (self.deadline != 0) _ = glib.Source.remove(self.deadline);
            self.deadline = glib.timeoutAdd(5000, timeout, self);
            return;
        }
        const copy = try self.alloc.dupe(u8, bytes);
        self.finish(.{ .ok = .{ .session = self.session, .bytes = copy } });
    }
    fn timeout(context: ?*anyopaque) callconv(.c) c_int {
        const self: *ShellClient = @ptrCast(@alignCast(context.?));
        self.deadline = 0;
        self.finishCode("Timeout");
        return 0;
    }
    fn run(self: *ShellClient, request: protocol.Request) Exchange {
        self.request = request;
        self.transport = wire.Transport.init(self, event);
        self.deadline = glib.timeoutAdd(5000, timeout, self);
        self.transport.open(self.aqueous) catch {
            self.finish(.no_shell);
        };
        if (!self.done) self.loop.run();
        if (self.deadline != 0) _ = glib.Source.remove(self.deadline);
        self.transport.deinit();
        return self.outcome orelse .{ .error_code = "UnknownCompletion" };
    }
};

fn runShellRequest(alloc: std.mem.Allocator, shell_env: ShellEnv, request: protocol.Request) Exchange {
    const loop = glib.MainLoop.new(null, 0);
    defer loop.unref();
    var client: ShellClient = .{
        .alloc = alloc,
        .loop = loop,
        .runtime = shell_env.runtime,
        .display = shell_env.display,
        .aqueous = shell_env.aqueous,
    };
    return client.run(request);
}

fn notesWrite(io: std.Io, bytes: []const u8) void {
    if (bytes.len == 0) return;
    std.Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

fn notesError(io: std.Io, bytes: []const u8) void {
    if (bytes.len == 0) return;
    std.Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}

fn notesExitEnvelope(alloc: std.mem.Allocator, io: std.Io, code: []const u8) noreturn {
    const text = notes_cli.errorEnvelope(alloc, code) catch "{\"pearl\":1,\"id\":\"1\",\"ok\":false,\"err\":{\"code\":\"OutOfMemory\"}}\n";
    notesWrite(io, text);
    std.process.exit(4);
}

fn notesToolError(alloc: std.mem.Allocator, io: std.Io, err: anyerror) noreturn {
    const text = notes_cli.errorEnvelope(alloc, notes_cli.errorCode(err)) catch "{\"pearl\":1,\"id\":\"1\",\"ok\":false,\"err\":{\"code\":\"OutOfMemory\"}}\n";
    notesWrite(io, text);
    std.process.exit(4);
}

fn notesFindHelper(alloc: std.mem.Allocator, io: std.Io) []const u8 {
    const exe = std.process.executablePathAlloc(io, alloc) catch return "pearl-notes";
    const dir = std.fs.path.dirname(exe) orelse return "pearl-notes";
    for ([_][]const u8{ "pearl-notes", "pearl-notes-git" }) |name| {
        const sibling = std.fs.path.join(alloc, &.{ dir, name }) catch continue;
        const stat = std.Io.Dir.cwd().statFile(io, sibling, .{}) catch continue;
        if (stat.kind == .file) return sibling;
    }
    return "pearl-notes";
}

fn notesStandalone(alloc: std.mem.Allocator, io: std.Io, command: notes_cli.Command, store_path: []const u8, now_sec: i64) noreturn {
    const id: ?[]const u8 = switch (command) {
        .open => |cmd| cmd.id,
        else => null,
    };
    if (id) |target| notes_cli.openCheckAt(alloc, io, target, store_path, now_sec) catch |err| notesToolError(alloc, io, err);
    const helper = notesFindHelper(alloc, io);
    const argv = notes_cli.boardHelperArgv(alloc, helper, id, store_path) catch |err| notesToolError(alloc, io, err);
    const replace_error = std.process.replace(io, .{ .argv = argv });
    const code = if (replace_error == error.FileNotFound or replace_error == error.AccessDenied) "Unavailable" else notes_cli.errorCode(replace_error);
    notesExitEnvelope(alloc, io, code);
}

/// A running standalone board owns `<store>/.lock`; detect its GApplication
/// name so `new`/`import` can run against the live service instead of failing
/// with NotesBusy in the offline store path.
fn standaloneAppRunning(alloc: std.mem.Allocator) bool {
    var err: ?*glib.Error = null;
    const conn = gio.busGetSync(.session, null, &err) orelse {
        if (err) |e| e.free();
        return false;
    };
    defer conn.unref();
    if (err) |e| {
        e.free();
        err = null;
    }
    const name_z = alloc.dupeSentinel(u8, "org.aqueous.Pearl.StickyNotes", 0) catch return false;
    var children = [_]*glib.Variant{glib.Variant.newString(name_z.ptr)};
    const params = glib.Variant.newTuple(&children, children.len);
    _ = params.refSink();
    defer params.unref();
    const reply_type = glib.VariantType.new("(b)");
    defer reply_type.free();
    const reply = conn.callSync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner", params, reply_type, .{ .no_auto_start = true }, 500, null, &err) orelse {
        if (err) |e| e.free();
        return false;
    };
    defer reply.unref();
    if (err) |e| e.free();
    const owned = reply.getChildValue(0);
    defer owned.unref();
    return owned.getBoolean() != 0;
}

/// Forward `new`/`import` to a running standalone board when it owns the same
/// canonical store. A StoreMismatch answer means the selected store belongs to
/// the offline path, so callers fall back to the locked store mutation.
fn notesStandaloneMutation(alloc: std.mem.Allocator, io: std.Io, store_path: []const u8, command: notes_cli.Command) ?notes_cli.Outcome {
    switch (command) {
        .new, .import_ => {},
        else => return null,
    }
    if (!standaloneAppRunning(alloc)) return null;
    var import_path: ?[]const u8 = null;
    switch (command) {
        .import_ => |cmd| import_path = std.Io.Dir.cwd().realPathFileAlloc(io, cmd.path, alloc) catch |err| {
            const text = notes_cli.errorEnvelope(alloc, notes_cli.errorCode(err)) catch return null;
            return .{ .code = 4, .out = text };
        },
        else => {},
    }
    const helper = notesFindHelper(alloc, io);
    const argv = notes_cli.standaloneMutationArgv(alloc, helper, store_path, command, import_path) catch return null;
    const result = std.process.run(alloc, io, .{
        .argv = argv,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(65536),
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromSeconds(60), .clock = .awake } },
    }) catch return null;
    const code: u8 = switch (result.term) {
        .exited => |value| value,
        else => 4,
    };
    const reply = notes_cli.parseControlReply(alloc, result.stdout) catch return null;
    if (!reply.ok and reply.code != null and std.mem.eql(u8, reply.code.?, "StoreMismatch")) return null;
    return .{ .code = code, .out = result.stdout, .err = result.stderr };
}

fn notesShellEnv(alloc: std.mem.Allocator, env_map: *const std.process.Environ.Map) ?ShellEnv {
    const desktop = env_map.get("XDG_CURRENT_DESKTOP") orelse "";
    const runtime = env_map.get("XDG_RUNTIME_DIR") orelse "";
    const display_name = env_map.get("WAYLAND_DISPLAY") orelse "";
    const aqueous_name = env_map.get("AQUEOUS_SOCKET") orelse "";
    startup.validate(.session, .{ .desktop = desktop, .runtime = runtime, .display = display_name, .endpoint = aqueous_name }) catch return null;
    const display_path = protocol.displayPath(alloc, runtime, display_name) catch return null;
    const aqueous = alloc.dupeSentinel(u8, aqueous_name, 0) catch return null;
    return .{ .runtime = runtime, .aqueous = aqueous, .display = display_path };
}

const ShellStatus = struct {
    probe: notes_cli.StatusProbe,
    session: ?[32]u8 = null,
};

fn notesShellStatus(alloc: std.mem.Allocator, shell_env: ShellEnv, resolved_store: []const u8, io: std.Io) ShellStatus {
    const exchange = runShellRequest(alloc, shell_env, notes_cli.statusRequest("", ""));
    const ok = switch (exchange) {
        .no_shell => return .{ .probe = .no_shell },
        .error_code => |code| return .{ .probe = .{ .error_code = code } },
        .ok => |value| value,
    };
    const reply = notes_cli.parseControlReply(alloc, ok.bytes) catch return .{ .probe = .{ .error_code = "InvalidReply" } };
    if (!reply.ok) return .{ .probe = .{ .error_code = reply.code orelse "InvalidReply" } };
    const result = reply.result orelse return .{ .probe = .{ .error_code = "InvalidReply" } };
    const status = notes_cli.parseStatus(result) catch return .{ .probe = .{ .error_code = "InvalidReply" } };
    const ours = notes_paths.canonical(alloc, io, resolved_store) catch resolved_store;
    var matches = false;
    if (status.store) |theirs_raw| {
        const theirs = notes_paths.canonical(alloc, io, theirs_raw) catch theirs_raw;
        matches = std.mem.eql(u8, ours, theirs);
    }
    return .{
        .probe = .{ .ok = .{ .available = status.available, .locked = status.locked, .store_match = matches } },
        .session = ok.session,
    };
}

const ShellOp = union(enum) { offline, error_code: []const u8, result: std.json.Value };

fn notesShellOp(alloc: std.mem.Allocator, shell_env: ShellEnv, request: protocol.Request) ShellOp {
    const exchange = runShellRequest(alloc, shell_env, request);
    const ok = switch (exchange) {
        .no_shell => return .offline,
        .error_code => |code| return .{ .error_code = code },
        .ok => |value| value,
    };
    const reply = notes_cli.parseControlReply(alloc, ok.bytes) catch return .{ .error_code = "InvalidReply" };
    if (!reply.ok) return .{ .error_code = reply.code orelse "InvalidReply" };
    const result = reply.result orelse return .{ .error_code = "InvalidReply" };
    return .{ .result = result };
}

fn runNotes(init: std.process.Init, normalized: []const []const u8) void {
    const alloc = init.arena.allocator();
    const io = init.io;
    if (normalized.len == 0 or !std.mem.eql(u8, normalized[0], "notes")) return;
    const rest = normalized[1..];
    const command = notes_cli.parse(alloc, rest) catch |err| {
        const text = std.fmt.allocPrint(alloc, "pearlctl notes: {s}\n\n{s}", .{ notes_cli.parseErrorText(err), notes_cli.usage_text }) catch notes_cli.usage_text;
        notesError(io, text);
        std.process.exit(2);
    };
    if (command == .help) {
        notesWrite(io, notes_cli.usage_text);
        std.process.exit(0);
    }
    const env_map = init.environ_map;
    const resolved = notes_cli.resolvePath(alloc, env_map, command.explicitStore()) catch |err| notesToolError(alloc, io, err);
    const now_sec = notes_cli.nowSeconds();
    switch (command) {
        .help => unreachable,
        .list, .export_ => {
            const outcome = notes_cli.runAt(alloc, io, command, resolved, now_sec);
            notesWrite(io, outcome.out);
            notesError(io, outcome.err);
            std.process.exit(outcome.code);
        },
        else => {},
    }
    const explicit = command.explicitStore() != null;
    const shell_env: ?ShellEnv = if (explicit) null else notesShellEnv(alloc, env_map);
    shell_path: {
        const shell = shell_env orelse break :shell_path;
        const checked = notesShellStatus(alloc, shell, resolved, io);
        const decision = notes_cli.route(explicit, true, checked.probe);
        switch (decision) {
            .offline => break :shell_path,
            .error_code => |code| notesExitEnvelope(alloc, io, code),
            .shell => {
                const session = checked.session orelse notesExitEnvelope(alloc, io, "InvalidReply");
                switch (command) {
                    .new => |cmd| {
                        const can_inline = notes_cli.newFitsInline(alloc, &session, shell.display, cmd);
                        var staged_path: ?[]const u8 = null;
                        defer if (staged_path) |path| notes_spool.discard(io, path);
                        var request: protocol.Request = undefined;
                        if (can_inline) {
                            request = notes_cli.newRequest("", "", cmd, cmd.text, null);
                        } else {
                            const token = notes_spool.generateToken(alloc) catch |err| notesToolError(alloc, io, err);
                            staged_path = notes_spool.stage(alloc, io, shell.runtime, &session, token, cmd.text orelse "") catch |err| notesToolError(alloc, io, err);
                            request = notes_cli.newRequest("", "", cmd, null, token);
                        }
                        switch (notesShellOp(alloc, shell, request)) {
                            .offline => break :shell_path,
                            .error_code => |code| notesExitEnvelope(alloc, io, code),
                            .result => |result| {
                                const out = notes_cli.resultEnvelope(alloc, result) catch |err| notesToolError(alloc, io, err);
                                notesWrite(io, out);
                                std.process.exit(0);
                            },
                        }
                    },
                    .import_ => |cmd| {
                        const bytes = std.Io.Dir.cwd().readFileAlloc(io, cmd.path, alloc, .limited(notes_model.max_export_bytes)) catch |err| switch (err) {
                            error.FileTooBig => notesToolError(alloc, io, error.ExportTooLarge),
                            else => notesToolError(alloc, io, err),
                        };
                        const token = notes_spool.generateToken(alloc) catch |err| notesToolError(alloc, io, err);
                        const staged_path = notes_spool.stage(alloc, io, shell.runtime, &session, token, bytes) catch |err| notesToolError(alloc, io, err);
                        defer notes_spool.discard(io, staged_path);
                        switch (notesShellOp(alloc, shell, notes_cli.importRequest("", "", token))) {
                            .offline => break :shell_path,
                            .error_code => |code| notesExitEnvelope(alloc, io, code),
                            .result => |result| {
                                const out = notes_cli.resultEnvelope(alloc, result) catch |err| notesToolError(alloc, io, err);
                                notesWrite(io, out);
                                std.process.exit(0);
                            },
                        }
                    },
                    .open => |cmd| {
                        switch (notesShellOp(alloc, shell, notes_cli.openRequest("", "", cmd.id))) {
                            .offline => break :shell_path,
                            .error_code => |code| notesExitEnvelope(alloc, io, code),
                            .result => {
                                const result_json = notes_cli.openResultJson(alloc, cmd.id) catch |err| notesToolError(alloc, io, err);
                                const out = notes_cli.okEnvelope(alloc, result_json) catch |err| notesToolError(alloc, io, err);
                                notesWrite(io, out);
                                std.process.exit(0);
                            },
                        }
                    },
                    .board => {
                        switch (notesShellOp(alloc, shell, notes_cli.boardRequest("", ""))) {
                            .offline => break :shell_path,
                            .error_code => |code| notesExitEnvelope(alloc, io, code),
                            .result => {
                                const out = notes_cli.okEnvelope(alloc, notes_cli.boardResultJson()) catch |err| notesToolError(alloc, io, err);
                                notesWrite(io, out);
                                std.process.exit(0);
                            },
                        }
                    },
                    .help, .list, .export_ => unreachable,
                }
            },
        }
    }
    switch (command) {
        .new, .import_ => {
            if (notesStandaloneMutation(alloc, io, resolved, command)) |forwarded| {
                notesWrite(io, forwarded.out);
                notesError(io, forwarded.err);
                std.process.exit(forwarded.code);
            }
            const outcome = notes_cli.runAt(alloc, io, command, resolved, now_sec);
            notesWrite(io, outcome.out);
            notesError(io, outcome.err);
            std.process.exit(outcome.code);
        },
        .list, .export_ => {
            const outcome = notes_cli.runAt(alloc, io, command, resolved, now_sec);
            notesWrite(io, outcome.out);
            notesError(io, outcome.err);
            std.process.exit(outcome.code);
        },
        .open, .board => notesStandalone(alloc, io, command, resolved, now_sec),
        .help => unreachable,
    }
}

pub fn main(init: std.process.Init) void {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch std.process.exit(2);
    const alloc = init.arena.allocator();
    var normalized = alloc.dupe([]const u8, args[1..]) catch std.process.exit(2);
    const verbosity = options.takeVerbosity(normalized) catch {
        glib.printerr("%s", @import("i18n").tr(options.usage).ptr);
        std.process.exit(2);
    };
    normalized = verbosity.remaining;
    logging.apply(verbosity.level, verbosity.scopes);
    if (normalized.len > 0 and std.mem.eql(u8, normalized[0], "notes")) {
        runNotes(init, normalized);
        return;
    }
    if (normalized.len > 0 and std.mem.eql(u8, normalized[0], "migrate")) {
        @import("config/migration_cli.zig").run(alloc, normalized[1..]) catch |err| {
            glib.printerr("Migration failed: %s\n", @errorName(err).ptr);
            std.process.exit(2);
        };
        return;
    }
    // Read explicit preference files locally; never send filesystem paths to the server.
    if (normalized.len >= 2 and std.mem.eql(u8, normalized[0], "preferences") and std.mem.eql(u8, normalized[1], "apply")) {
        var i: usize = 2;
        while (i + 1 < normalized.len) : (i += 2) if (std.mem.eql(u8, normalized[i], "--file")) {
            const bytes = @import("config/migration_cli.zig").file(alloc, normalized[i + 1]) catch |err| {
                glib.printerr("Preference file: %s\n", @errorName(err).ptr);
                std.process.exit(2);
            };
            _ = @import("config/preferences.zig").parse(alloc, bytes) catch |err| {
                glib.printerr("Invalid preferences: %s\n", @errorName(err).ptr);
                std.process.exit(2);
            };
            normalized[i] = "--text";
            normalized[i + 1] = bytes;
        };
    }
    const parsed = options.parse(normalized) catch {
        glib.printerr("%s", @import("i18n").tr(options.usage).ptr);
        std.process.exit(2);
    };
    switch (parsed) {
        .help => {
            glib.print("%s", @import("i18n").tr(options.usage).ptr);
            return;
        },
        .version => {
            glib.print("pearlctl " ++ @import("version.zig").string ++ " (control v1, Zig 0.17.1)\n");
            return;
        },
        .request => {},
    }
    startup.validate(.session, .{ .desktop = env("XDG_CURRENT_DESKTOP"), .runtime = env("XDG_RUNTIME_DIR"), .display = env("WAYLAND_DISPLAY"), .endpoint = env("AQUEOUS_SOCKET") }) catch {
        glib.printerr("pearlctl requires a current Aqueous session environment.\n");
        std.process.exit(3);
    };
    const display = protocol.displayPath(a, env("XDG_RUNTIME_DIR"), env("WAYLAND_DISPLAY")) catch std.process.exit(3);
    var client: Client = .{ .loop = glib.MainLoop.new(null, 0), .request = parsed.request, .runtime = env("XDG_RUNTIME_DIR"), .display = display };
    if (client.request.op == .settings_show or client.request.op == .aqueous_show) {
        const token = if (env("XDG_ACTIVATION_TOKEN").len > 0) env("XDG_ACTIVATION_TOKEN") else env("DESKTOP_STARTUP_ID");
        if (token.len > 0 and token.len <= 4096) client.request.activation = token;
    }
    client.transport = wire.Transport.init(&client, Client.event);
    client.deadline = glib.timeoutAdd(5000, Client.timeout, &client);
    client.transport.open(std.mem.span(glib.getenv("AQUEOUS_SOCKET").?)) catch |err| client.stop(err);
    if (!client.done) client.loop.run();
    if (client.deadline != 0) _ = glib.Source.remove(client.deadline);
    client.transport.deinit();
    client.loop.unref();
    a.free(display);
    std.process.exit(client.status);
}
