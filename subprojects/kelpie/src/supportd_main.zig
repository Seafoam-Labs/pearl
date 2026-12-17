//! kelpied - machine-wide support daemon entry point.
//!
//! Startup order: config + logging, state dir, machine-id, identity, SQLite
//! store, HTTP/WS worker threads, then the controller state machine. Shutdown
//! is driven by SIGTERM/SIGINT (GLib unix signal source): stop timers and
//! traffic, join workers, drain queued main-loop completions, checkpoint and
//! close SQLite.

const std = @import("std");
const glib = @import("glib2");
const glibunix = @import("glibunix2");
const build_options = @import("build_options");
const curl = @import("kelpie_curl");
const sqlite = @import("kelpie_sqlite");
const wire = @import("wire");
const paths = @import("paths");
const log = @import("log");
const identity = @import("identity");
const signing = @import("signing");
const config = @import("config");
const store = @import("store");
const api = @import("api");
const ws = @import("ws");
const controller = @import("controller");
const dbus = @import("dbus");

const allocator = std.heap.c_allocator;
const timer_count = @backingInt(controller.TimerKind.purge) + 1;

fn cString(ptr: anytype) []const u8 {
    if (ptr == null) return "?";
    const z: [*:0]const u8 = @ptrCast(ptr);
    return std.mem.span(z);
}

fn token(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, ' ') orelse text.len];
}

fn printLine(comptime fmt: []const u8, args: anytype) void {
    var buffer: [512]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buffer, fmt, args, 0) catch return;
    glib.print("%s", text.ptr);
}

const TimerContext = struct {
    daemon: *Daemon,
    kind: controller.TimerKind,
};

const ApiAdapter = struct {
    completion: controller.ApiCompletion,
};

const Daemon = struct {
    io: std.Io,
    logger: log.Logger,
    config: *config.Config,
    state_paths: *paths.StatePaths,
    state_dir: *std.Io.Dir,
    store: *store.Store,
    identity: *identity.Identity,
    api_worker: *api.Worker = undefined,
    ws_worker: *ws.WsWorker = undefined,
    controller: ?*controller.Controller = null,
    dbus_service: ?*dbus.Service = null,
    loop: *glib.MainLoop,
    timer_ids: [timer_count]c_uint = @splat(0),
    timer_contexts: [timer_count]TimerContext = undefined,
    shutdown_requested: bool = false,
    system_info: wire.SystemInfo = .{},
    os_version_storage: ?[]u8 = null,
    kernel_storage: ?[]u8 = null,

    fn logEvent(self: *Daemon, level: log.Level, event: []const u8, detail: ?[]const u8) void {
        if (detail) |code| {
            const fields = [_]log.Field{.{ .key = "code", .value = .{ .code = code } }};
            self.logger.event(self.io, level, event, &fields);
        } else {
            self.logger.event(self.io, level, event, &.{});
        }
    }

    fn timerCallback(data: ?*anyopaque) callconv(.c) void {
        const ctx: *TimerContext = @ptrCast(@alignCast(data.?));
        const d = ctx.daemon;
        const index = @backingInt(ctx.kind);
        d.timer_ids[index] = 0;
        if (d.shutdown_requested) return;
        if (d.controller) |ctrl| ctrl.onTimer(ctx.kind);
    }

    fn armTimer(self: *Daemon, kind: controller.TimerKind, delay_ms: u32) void {
        const index = @backingInt(kind);
        if (self.timer_ids[index] != 0) {
            _ = glib.Source.remove(self.timer_ids[index]);
            self.timer_ids[index] = 0;
        }
        self.timer_contexts[index] = .{ .daemon = self, .kind = kind };
        const interval: c_uint = @max(delay_ms, 1);
        self.timer_ids[index] = glib.timeoutAddOnce(
            interval,
            timerCallback,
            &self.timer_contexts[index],
        );
    }

    fn cancelTimer(self: *Daemon, kind: controller.TimerKind) void {
        const index = @backingInt(kind);
        if (self.timer_ids[index] != 0) {
            _ = glib.Source.remove(self.timer_ids[index]);
            self.timer_ids[index] = 0;
        }
    }

    fn signalHandler(data: ?*anyopaque) callconv(.c) c_int {
        const d: *Daemon = @ptrCast(@alignCast(data.?));
        if (!d.shutdown_requested) {
            d.shutdown_requested = true;
            glib.MainLoop.quit(d.loop);
        }
        // Keep the source alive (G_SOURCE_CONTINUE); run() removes it explicitly
        // after the loop exits. Returning G_SOURCE_REMOVE here would let GLib
        // drop the source first, making that later removal a GLib-CRITICAL.
        return 1;
    }

    fn adapterResult(context: ?*anyopaque, result: *api.Result) void {
        const adapter: *ApiAdapter = @ptrCast(@alignCast(context.?));
        const response = controller.ApiResponse{
            .outcome = result.outcome,
            .clock_offset_seconds = result.clock_offset_seconds,
            .clock_offset_updated = result.clock_offset_updated,
        };
        adapter.completion.function(adapter.completion.context, response);
        result.deinit();
        allocator.destroy(adapter);
    }

    fn submitApi(
        context: ?*anyopaque,
        job: api.Job,
        priority: api.Priority,
        completion: controller.ApiCompletion,
    ) bool {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        const adapter = allocator.create(ApiAdapter) catch return false;
        adapter.* = .{ .completion = completion };
        d.api_worker.submit(job, priority, .{ .context = adapter, .function = adapterResult }) catch |err| {
            allocator.destroy(adapter);
            d.logEvent(.warn, "api.submit_failed", @errorName(err));
            return false;
        };
        return true;
    }

    fn nowUnix(_: ?*anyopaque) i64 {
        return @divTrunc(glib.getRealTime(), 1_000_000);
    }

    fn jitterSample(_: ?*anyopaque) u32 {
        var bytes: [4]u8 = undefined;
        if (@TypeOf(std.c.getrandom) != void) {
            const rc = std.c.getrandom(&bytes, bytes.len, 0);
            if (rc == @as(isize, bytes.len)) {
                return std.mem.readInt(u32, &bytes, .little) % 1001;
            }
        }
        return @intCast(@mod(glib.getRealTime(), 1001));
    }

    fn newNonce(_: ?*anyopaque) error{NonceUnavailable}!signing.Nonce {
        return api.glib_runtime.new_nonce(null);
    }

    fn persistIdentityCallback(context: ?*anyopaque) void {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        identity.writeIdentityFile(d.io, allocator, d.state_dir.*, d.identity) catch |err| {
            d.logEvent(.warn, "identity.persist_failed", @errorName(err));
        };
    }

    fn logCallback(context: ?*anyopaque, level: log.Level, event: []const u8, detail: ?[]const u8) void {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        d.logEvent(level, event, detail);
    }

    fn systemInfoCallback(context: ?*anyopaque) wire.SystemInfo {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        return d.system_info;
    }

    fn wsConnectCallback(context: ?*anyopaque, url: []const u8) bool {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        return d.ws_worker.connect(url);
    }

    fn wsCancelCallback(context: ?*anyopaque) void {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        d.ws_worker.cancel();
    }

    fn armTimerCallback(context: ?*anyopaque, kind: controller.TimerKind, delay_ms: u32) void {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        d.armTimer(kind, delay_ms);
    }

    fn cancelTimerCallback(context: ?*anyopaque, kind: controller.TimerKind) void {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        d.cancelTimer(kind);
    }

    fn stateChangedCallback(context: ?*anyopaque, state: wire.ConnectionState) void {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        if (d.dbus_service) |service| service.emitConnectionStateChanged(state);
    }

    fn messagesChangedCallback(context: ?*anyopaque, chat_id: []const u8) void {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        if (d.dbus_service) |service| service.emitMessagesChanged(chat_id);
    }

    fn chatListChangedCallback(context: ?*anyopaque) void {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        if (d.dbus_service) |service| service.emitChatListChanged();
    }

    fn chatClosedCallback(context: ?*anyopaque, chat_id: []const u8) void {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        if (d.dbus_service) |service| service.emitChatClosed(chat_id);
    }

    fn messageReceivedCallback(context: ?*anyopaque, chat_id: []const u8, message: *const wire.Message) void {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        d.logEvent(.info, "message.received", null);
        if (d.dbus_service) |service| service.emitMessageReceived(chat_id, message);
    }

    fn chatRemovedCallback(context: ?*anyopaque, chat_id: []const u8, reason: []const u8) void {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        d.logEvent(.info, "chat.removed", reason);
        if (d.dbus_service) |service| service.emitChatRemoved(chat_id, reason);
    }

    fn wsEventCallback(context: ?*anyopaque, delivery: *ws.Delivery) void {
        const d: *Daemon = @ptrCast(@alignCast(context.?));
        if (d.shutdown_requested) return;
        const ctrl = d.controller orelse return;
        switch (delivery.event) {
            .connected => ctrl.onWsConnected(),
            .ping => ctrl.onWsPing(),
            .push => |event| ctrl.onWsPush(event),
            .skipped => |kind| ctrl.onWsSkipped(kind),
            .closed => |info| ctrl.onWsClosed(info),
        }
    }
};

fn boundCodepoints(text: []const u8, max_chars: usize) []const u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return text[0..0];
    var count: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (count >= max_chars) break;
        const width = std.unicode.utf8ByteSequenceLength(text[index]) catch break;
        if (index + width > text.len) break;
        index += width;
        count += 1;
    }
    return text[0..index];
}

fn gatherOsVersion(d: *Daemon) void {
    const bytes = std.Io.Dir.cwd().readFileAlloc(d.io, "/etc/os-release", allocator, .limited(8192)) catch return;
    defer allocator.free(bytes);
    var value: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "PRETTY_NAME=")) continue;
        var text = line["PRETTY_NAME=".len..];
        if (text.len >= 2 and ((text[0] == '"' and text[text.len - 1] == '"') or
            (text[0] == '\'' and text[text.len - 1] == '\''))) text = text[1 .. text.len - 1];
        value = text;
        break;
    }
    const chosen = value orelse return;
    const bounded = boundCodepoints(chosen, wire.max_system_info_chars);
    if (bounded.len == 0) return;
    const copy = allocator.dupe(u8, bounded) catch return;
    d.os_version_storage = copy;
    d.system_info.os_version = copy;
}

fn gatherKernel(d: *Daemon) void {
    const uts = std.posix.uname();
    const release = std.mem.sliceTo(&uts.release, 0);
    const bounded = boundCodepoints(release, wire.max_system_info_chars);
    if (bounded.len == 0) return;
    const copy = allocator.dupe(u8, bounded) catch return;
    d.kernel_storage = copy;
    d.system_info.kernel = copy;
}

fn run(init: std.process.Init, args: []const []const u8) !void {
    var cfg = try config.load(allocator, init.io, args[1..], .{
        .allow_test_hooks = build_options.test_hooks,
        .check_default_config_owner = true,
    });
    defer cfg.deinit();

    const logger = log.Logger.init(cfg.log_level);
    cfg.logUnknownKeys(init.io, logger);

    try paths.ensureStateDir(init.io, cfg.state_dir);
    var state_dir = if (std.fs.path.isAbsolute(cfg.state_dir))
        try std.Io.Dir.openDirAbsolute(init.io, cfg.state_dir, .{})
    else
        try std.Io.Dir.cwd().openDir(init.io, cfg.state_dir, .{});
    defer state_dir.close(init.io);

    const machine_id = if (cfg.machine_id_file) |path|
        try identity.readMachineIdFile(init.io, allocator, path)
    else
        try identity.readMachineIdFromDir(init.io, allocator, std.Io.Dir.cwd(), paths.machine_id_path_default);

    var loaded = try identity.loadOrCreate(init.io, allocator, state_dir, .{
        .machine_id = machine_id,
        .app_version = cfg.app_version,
    });
    if (loaded.reset_reason) |reason| {
        const fields = [_]log.Field{.{ .key = "code", .value = .{ .code = @tagName(reason) } }};
        logger.event(init.io, log.Level.info, "identity.reset", &fields);
    }

    var state_paths = try paths.StatePaths.init(allocator, cfg.state_dir);
    defer state_paths.deinit();

    const secret: ?[]u8 = if (cfg.attestation_secret_file) |path|
        try api.loadAttestationSecret(init.io, allocator, path)
    else
        null;
    defer if (secret) |value| allocator.free(value);

    var db = try store.Store.open(init.io, allocator, state_paths.state_db);
    errdefer db.deinit();

    const credentials = try api.credentialsFromSeed(machine_id, loaded.seed, cfg.app_version, secret);
    const key_pair = try loaded.keyPair();

    const loop = glib.MainLoop.new(null, 0);
    errdefer loop.unref();

    const d = try allocator.create(Daemon);
    errdefer allocator.destroy(d);
    d.* = .{
        .io = init.io,
        .logger = logger,
        .config = &cfg,
        .state_paths = &state_paths,
        .state_dir = &state_dir,
        .store = &db,
        .identity = &loaded.identity,
        .loop = loop,
    };
    gatherOsVersion(d);
    errdefer if (d.os_version_storage) |value| allocator.free(value);
    gatherKernel(d);
    errdefer if (d.kernel_storage) |value| allocator.free(value);
    d.system_info.app_version = cfg.app_version;

    var api_worker = try api.Worker.init(.{
        .api_base = cfg.api_base,
        .allow_insecure_http = cfg.allow_insecure_http,
        .credentials = credentials,
        .clock_offset_seconds = loaded.identity.clock_offset_seconds,
    });
    errdefer api_worker.deinit();
    d.api_worker = &api_worker;

    var ws_worker = try ws.WsWorker.init(.{
        .allow_insecure_http = cfg.allow_insecure_http,
        .completion = .{ .context = d, .function = Daemon.wsEventCallback },
    });
    errdefer ws_worker.deinit();
    d.ws_worker = &ws_worker;

    const host = controller.Host{
        .context = d,
        .now_unix = Daemon.nowUnix,
        .jitter_sample = Daemon.jitterSample,
        .new_nonce = Daemon.newNonce,
        .submit_api = Daemon.submitApi,
        .ws_connect = Daemon.wsConnectCallback,
        .ws_cancel = Daemon.wsCancelCallback,
        .arm_timer = Daemon.armTimerCallback,
        .cancel_timer = Daemon.cancelTimerCallback,
        .persist_identity = Daemon.persistIdentityCallback,
        .log_event = Daemon.logCallback,
        .system_info = Daemon.systemInfoCallback,
        .listener = .{
            .state_changed = Daemon.stateChangedCallback,
            .message_received = Daemon.messageReceivedCallback,
            .messages_changed = Daemon.messagesChangedCallback,
            .chat_list_changed = Daemon.chatListChangedCallback,
            .chat_closed = Daemon.chatClosedCallback,
            .chat_removed = Daemon.chatRemovedCallback,
        },
    };
    const ctrl = try allocator.create(controller.Controller);
    errdefer allocator.destroy(ctrl);
    ctrl.* = try controller.Controller.init(allocator, &db, &loaded.identity, .{
        .ws_url = cfg.ws_url,
        .allow_insecure_http = cfg.allow_insecure_http,
        .key_pair = key_pair,
        .host = host,
    });
    errdefer ctrl.deinit();
    d.controller = ctrl;

    // Own the bus name and export the object before any network work so
    // clients see cached state immediately and a second instance exits fast.
    const service = try allocator.create(dbus.Service);
    errdefer allocator.destroy(service);
    service.* = dbus.Service.init(.{
        .io = init.io,
        .controller = ctrl,
        .store = &db,
        .identity = &loaded.identity,
        .state_dir = state_dir,
        .api_base = cfg.api_base,
        .ws_url = cfg.ws_url,
        .app_version = cfg.app_version,
    });
    errdefer service.stop();
    service.start() catch |err| {
        d.logEvent(.@"error", "dbus.start_failed", @errorName(err));
        return err;
    };
    d.dbus_service = service;

    try api_worker.start();
    try ws_worker.start();

    const term_source = glibunix.signalAdd(15, Daemon.signalHandler, d);
    const int_source = glibunix.signalAdd(2, Daemon.signalHandler, d);

    d.logEvent(.info, "daemon.ready", null);
    try ctrl.start();
    glib.MainLoop.run(loop);

    if (term_source != 0) _ = glib.Source.remove(term_source);
    if (int_source != 0) _ = glib.Source.remove(int_source);

    // Orderly shutdown: stop traffic/timers, join threads, then drain any
    // queued main-loop completions while the controller/daemon are alive.
    ctrl.stop();
    ws_worker.stop();
    api_worker.stop();
    while (glib.MainContext.pending(null) != 0) {
        _ = glib.MainContext.iteration(null, 0);
    }
    if (d.dbus_service) |svc| {
        svc.stop();
        allocator.destroy(svc);
        d.dbus_service = null;
    }
    d.controller = null;
    ctrl.deinit();
    allocator.destroy(ctrl);
    ws_worker.deinit();
    api_worker.deinit();
    if (d.os_version_storage) |value| allocator.free(value);
    if (d.kernel_storage) |value| allocator.free(value);
    loop.unref();
    db.deinit();
    d.logEvent(.info, "daemon.stopped", null);
    allocator.destroy(d);
}

pub fn main(init: std.process.Init) void {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch std.process.exit(2);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        printLine("kelpied {s} (contract v{d}, curl {s}, sqlite {s})\n", .{
            build_options.app_version,
            wire.contract_version,
            token(cString(curl.curl_version())),
            cString(sqlite.sqlite3_libversion()),
        });
        return;
    }
    run(init, args) catch |err| {
        glib.printerr("kelpied: %s\n", @errorName(err).ptr);
        std.process.exit(1);
    };
}
