//! Bounded Speech Dispatcher defaults adapter.
//!
//! The pure `config/speech_dispatcher.zig` module owns the grammar and exact
//! source revisions. This file owns only the runtime boundary: descriptor-based
//! file access, serialized GIO worker jobs, and bounded child processes. Refresh
//! never starts a service and never runs `spd-say`; module/language queries and
//! the fixed-phrase test are explicit actions. All child processes run on GIO
//! worker threads, never on the GTK main context.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const unix = @import("giounix2");
const shared_io = @import("pearl-themes").io;

pub const policy = @import("../config/speech_dispatcher.zig");
pub const Directive = policy.Directive;
pub const Value = policy.Value;
pub const Update = policy.Update;
pub const Revision = policy.Revision;

const Allocator = std.mem.Allocator;

pub const fixed_test_phrase = "Pearl speech test.";
pub const install_hint_text = "Install speech-dispatcher and spd-say to enable speech settings.";
pub const max_command_output = 64 * 1024;
pub const default_query_timeout_ms = 3000;
pub const default_test_timeout_ms = 10000;
pub const max_command_timeout_ms = 15000;
pub const max_path_env_bytes = 16 * 1024;
pub const max_queued_actions = 4;

pub const SourceKind = enum {
    user,
    system_read_only,
    missing,
};

pub const FailureCode = enum {
    unavailable,
    invalid_path,
    symlink_rejected,
    unsafe_permissions,
    invalid_config,
    source_too_large,
    config_conflict,
    reload_required,
    busy,
    stopped,
    cancelled,
    read_failed,
    write_failed,
    read_only,
    command_failed,
    command_timeout,
    output_limit,
    spawn_failed,
    reload_failed,
    user_session_unavailable,
};

/// An owned diagnostic. `detail` is normally captured stderr/stdout and is
/// bounded by the command runner's output limit.
pub const Failure = struct {
    allocator: Allocator,
    code: FailureCode,
    message: []u8,
    detail: []u8,
    exit_code: ?u8 = null,
    term_signal: ?u8 = null,

    pub fn init(allocator: Allocator, code: FailureCode, message: []const u8, detail: []const u8) !Failure {
        const owned_message = try allocator.dupe(u8, message);
        errdefer allocator.free(owned_message);
        const owned_detail = try allocator.dupe(u8, detail);
        return .{
            .allocator = allocator,
            .code = code,
            .message = owned_message,
            .detail = owned_detail,
        };
    }

    pub fn fromError(allocator: Allocator, err: anyerror) !Failure {
        return failureFromError(allocator, err);
    }

    pub fn deinit(self: *Failure) void {
        self.allocator.free(self.message);
        self.allocator.free(self.detail);
        self.message = &.{};
        self.detail = &.{};
    }
};

pub const CommandOperation = enum {
    modules,
    languages,
    @"test",
    service_active,
    service_reload,
    service_hup,
};

pub const CommandOutcome = enum {
    exited,
    signaled,
    timeout,
    cancelled,
    output_limit,
    spawn_failed,
    internal_error,
};

/// A fixed argv, not a shell command. The default runner clamps both output
/// limits and the deadline to the public maxima.
pub const Command = struct {
    operation: CommandOperation,
    argv: []const [:0]const u8,
    timeout_ms: u32 = default_query_timeout_ms,
    stdout_limit: usize = max_command_output,
    stderr_limit: usize = max_command_output,
    /// Null inherits the current user environment. Service-management commands
    /// always supply a whitelist and a user-bus address.
    environment: ?[]const [:0]const u8 = null,
};

/// The runner must allocate returned output with the supplied allocator, or set
/// `owned = false` for static fixture output.
pub const CommandResult = struct {
    stdout: []u8,
    stderr: []u8,
    outcome: CommandOutcome = .exited,
    exit_code: ?u8 = null,
    term_signal: ?u8 = null,
    owned: bool = true,

    pub fn success(self: *const CommandResult) bool {
        return self.outcome == .exited and self.exit_code != null and self.exit_code.? == 0;
    }

    pub fn deinit(self: *CommandResult, allocator: Allocator) void {
        if (self.owned) {
            allocator.free(self.stdout);
            allocator.free(self.stderr);
        }
        self.stdout = &.{};
        self.stderr = &.{};
        self.owned = false;
    }
};

/// Injectable process boundary. A null `run_fn` selects the built-in bounded
/// runner. Tests should always provide a fake runner and private executable
/// paths, so no host Speech Dispatcher, systemd user manager, or audio device is
/// contacted.
pub const Runner = struct {
    context: ?*anyopaque = null,
    run_fn: ?*const fn (?*anyopaque, Allocator, Command, *gio.Cancellable) anyerror!CommandResult = null,

    pub fn run(self: Runner, allocator: Allocator, command: Command, cancel: *gio.Cancellable) !CommandResult {
        if (self.run_fn) |run_fn| return run_fn(self.context, allocator, command, cancel);
        return runDefault(allocator, command, cancel);
    }
};

pub const QueryKind = enum { modules, languages };

pub const QueryResult = struct {
    kind: QueryKind,
    result: CommandResult,

    pub fn deinit(self: *QueryResult, allocator: Allocator) void {
        self.result.deinit(allocator);
    }
};

pub const ExecutablePaths = struct {
    /// Empty disables that probe. Nonempty values must be absolute and are
    /// inspected without following a final symlink.
    speech_dispatcher: ?[]const u8 = null,
    spd_say: ?[]const u8 = null,
};

pub const Options = struct {
    app: ?*gio.Application = null,
    context: ?*anyopaque = null,
    changed: ?*const fn (?*anyopaque) void = null,
    on_failure: ?*const fn (?*anyopaque, *const Failure) void = null,
    /// Null captures XDG_CONFIG_HOME and HOME from the process. Explicit values
    /// are preferred by private fixtures and do not read the environment.
    environment: ?policy.Environment = null,
    /// Empty disables the read-only fallback (useful for isolated fixtures).
    system_config_path: []const u8 = policy.system_config_path,
    /// Null captures PATH. Empty disables PATH probing.
    path_env: ?[]const u8 = null,
    systemctl_path: []const u8 = "/usr/bin/systemctl",
    executables: ExecutablePaths = .{},
    runner: ?Runner = null,
    query_timeout_ms: u32 = default_query_timeout_ms,
    test_timeout_ms: u32 = default_test_timeout_ms,
};

pub const Snapshot = struct {
    allocator: Allocator,
    document: policy.Document,
    user_path: []u8,
    source_path: []u8,
    source_kind: SourceKind,
    exists: bool,
    available: bool,
    speech_dispatcher_found: bool,
    spd_say_found: bool,
    install_hint: ?[]const u8,
    revision: Revision,
    digest: [64]u8,
    user_exists: bool,
    user_revision: Revision,

    pub fn deinit(self: *Snapshot) void {
        self.document.deinit();
        self.allocator.free(self.user_path);
        self.allocator.free(self.source_path);
        self.user_path = &.{};
        self.source_path = &.{};
    }

    pub fn source(self: *const Snapshot) []const u8 {
        return self.document.source;
    }

    pub fn get(self: *const Snapshot, directive: Directive) ?Value {
        return self.document.get(directive);
    }

    pub fn rawValue(self: *const Snapshot, directive: Directive) ?[]const u8 {
        return self.document.rawValue(directive);
    }

    pub fn isReadOnly(self: *const Snapshot) bool {
        return self.source_kind == .system_read_only;
    }

    pub fn location(self: *const Snapshot) policy.Location {
        return .{
            .path = self.source_path,
            .kind = if (self.source_kind == .system_read_only) .system_read_only else .user,
            .owned = false,
        };
    }
};

pub const Refresh = struct {};
pub const Set = struct { updates: []const Update };
pub const Reload = struct {};
pub const Test = struct {
    pub const phrase = fixed_test_phrase;
};

/// Public action contract for a later Settings backend. Query and service-reload
/// actions are additive to the four card actions.
pub const Action = union(enum) {
    refresh: Refresh,
    set: Set,
    reload: Reload,
    @"test": Test,
    query_modules,
    query_languages,
    reload_service,
};

const Config = struct {
    user_path: []const u8,
    system_path: []const u8,
    path_env: ?[]const u8,
    systemctl_path: []const u8,
    speech_dispatcher_path: ?[]const u8,
    spd_say_path: ?[]const u8,
    runner: ?Runner,
    query_timeout_ms: u32,
    test_timeout_ms: u32,
};

const SetContext = struct {
    base_source: []const u8,
    base_kind: SourceKind,
    base_revision: Revision,
    expected_user_exists: bool,
    expected_user_revision: Revision,
};

const Outcome = struct {
    snapshot: ?Snapshot = null,
    command: ?CommandResult = null,
    failure: ?Failure = null,
    conflict: bool = false,
    clear_conflict: bool = false,
    write_committed: bool = false,
    reload_skipped_inactive: bool = false,

    fn deinit(self: *Outcome, allocator: Allocator) void {
        if (self.snapshot) |*snapshot| snapshot.deinit();
        if (self.command) |*command| command.deinit(allocator);
        if (self.failure) |*failure| failure.deinit();
        self.snapshot = null;
        self.command = null;
        self.failure = null;
    }
};

const Job = struct {
    allocator: Allocator,
    shared: *Shared,
    app: ?*gio.Application,
    app_held: bool = false,
    arena: std.heap.ArenaAllocator,
    cancel: *gio.Cancellable,
    epoch: u64,
    action: Action,
    set_context: ?SetContext = null,
    config: Config,
    outcome: Outcome = .{},

    fn destroy(self: *Job) void {
        const shared = self.shared;
        self.outcome.deinit(self.allocator);
        self.cancel.unref();
        self.arena.deinit();
        if (self.app_held) if (self.app) |app| app.release();
        self.allocator.destroy(self);
        shared.release();
    }
};

/// Jobs retain this object. The owner pointer is cleared by deinit, so a late
/// worker completion can release itself without dereferencing a freed Service.
/// All fields are main-context state; workers only touch their own Job.
const Shared = struct {
    allocator: Allocator,
    refs: usize = 1,
    owner: ?*Service = null,
    arena: std.heap.ArenaAllocator,
    config: Config,
    app: ?*gio.Application,
    context: ?*anyopaque,
    changed: ?*const fn (?*anyopaque) void,
    on_failure: ?*const fn (?*anyopaque, *const Failure) void,
    current: ?Snapshot = null,
    last_failure: ?Failure = null,
    last_query: ?QueryResult = null,
    last_test: ?CommandResult = null,
    started: bool = false,
    active: ?*Job = null,
    queue: std.ArrayList(*Job) = .empty,
    busy_flag: bool = false,
    conflict: bool = false,
    epoch: u64 = 0,

    fn retain(self: *Shared) void {
        self.refs += 1;
    }

    fn release(self: *Shared) void {
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        if (self.refs == 0) self.destroy();
    }

    fn destroy(self: *Shared) void {
        self.owner = null;
        self.started = false;
        self.cancelQueued();
        self.clearState();
        self.queue.deinit(self.allocator);
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn clearState(self: *Shared) void {
        if (self.current) |*snapshot| snapshot.deinit();
        if (self.last_failure) |*failure| failure.deinit();
        if (self.last_query) |*query| query.deinit(self.allocator);
        if (self.last_test) |*test_result| test_result.deinit(self.allocator);
        self.current = null;
        self.last_failure = null;
        self.last_query = null;
        self.last_test = null;
        self.conflict = false;
    }

    fn cancelQueued(self: *Shared) void {
        while (self.queue.items.len > 0) {
            const job = self.queue.orderedRemove(0);
            job.cancel.cancel();
            job.destroy();
        }
        self.busy_flag = self.active != null;
    }

    fn replaceFailure(self: *Shared, failure: ?Failure) void {
        if (self.last_failure) |*old| old.deinit();
        self.last_failure = failure;
    }

    fn emit(self: *Shared) void {
        if (self.owner == null) return;
        if (self.changed) |callback| callback(self.context);
    }

    fn emitFailure(self: *Shared) void {
        if (self.owner == null) return;
        if (self.on_failure) |callback| if (self.last_failure) |*failure| callback(self.context, failure);
    }

    fn dispatch(self: *Shared) void {
        if (self.owner == null or !self.started or self.active != null or self.queue.items.len == 0) {
            self.busy_flag = self.active != null or self.queue.items.len > 0;
            return;
        }
        const job = self.queue.orderedRemove(0);
        self.active = job;
        self.busy_flag = true;
        const task = gio.Task.new(null, job.cancel, completed, job);
        task.setCheckCancellable(0);
        _ = task.setReturnOnCancel(0);
        task.setTaskData(job, null);
        task.runInThread(work);
        task.unref();
    }
};

pub const Service = struct {
    shared: *Shared,

    pub fn init(allocator: Allocator, options: Options) !Service {
        const shared = try allocator.create(Shared);
        errdefer allocator.destroy(shared);
        shared.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .config = undefined,
            .app = options.app,
            .context = options.context,
            .changed = options.changed,
            .on_failure = options.on_failure,
        };
        errdefer shared.arena.deinit();
        shared.config = try makeConfig(shared.arena.allocator(), options);
        return .{ .shared = shared };
    }

    pub fn deinit(self: *Service) void {
        const shared = self.shared;
        shared.owner = null;
        shared.started = false;
        shared.epoch +%= 1;
        if (shared.active) |job| job.cancel.cancel();
        shared.cancelQueued();
        shared.clearState();
        shared.release();
        self.shared = undefined;
    }

    /// Start delivery and queue the initial read-only refresh. The Service must
    /// not be moved after start; callbacks run on the GIO main context.
    pub fn start(self: *Service) !void {
        const shared = self.shared;
        if (shared.started) return;
        shared.owner = self;
        shared.started = true;
        shared.epoch +%= 1;
        shared.conflict = false;
        shared.replaceFailure(null);
        self.refresh() catch |err| {
            shared.started = false;
            return err;
        };
    }

    /// Cancel delivery and queued work. An active worker is detached logically
    /// by advancing the epoch; it remains referenced until its bounded cleanup.
    pub fn stop(self: *Service) void {
        const shared = self.shared;
        if (!shared.started and shared.active == null and shared.queue.items.len == 0) return;
        shared.started = false;
        shared.epoch +%= 1;
        if (shared.active) |job| job.cancel.cancel();
        shared.cancelQueued();
        shared.emit();
    }

    /// Borrowed until the next service state change or deinit; do not deinit it.
    pub fn snapshot(self: *const Service) ?*const Snapshot {
        if (self.shared.current) |*current_snapshot| return current_snapshot;
        return null;
    }

    pub fn busy(self: *const Service) bool {
        return self.shared.busy_flag or self.shared.active != null or self.shared.queue.items.len > 0;
    }

    /// Borrowed diagnostic; its lifetime follows the next service state change.
    pub fn failure(self: *const Service) ?*const Failure {
        if (self.shared.last_failure) |*last_failure| return last_failure;
        return null;
    }

    /// Borrowed query result; do not deinit it through the Service accessor.
    pub fn lastQuery(self: *const Service) ?*const QueryResult {
        if (self.shared.last_query) |*query_result| return query_result;
        return null;
    }

    /// Borrowed test result; do not deinit it through the Service accessor.
    pub fn lastTest(self: *const Service) ?*const CommandResult {
        if (self.shared.last_test) |*result| return result;
        return null;
    }

    pub fn reloadRequired(self: *const Service) bool {
        return self.shared.conflict;
    }

    pub fn refresh(self: *Service) !void {
        if (self.shared.conflict) {
            self.reportError(error.ReloadRequired);
            return error.ReloadRequired;
        }
        return self.enqueue(.{ .refresh = .{} });
    }

    /// Explicitly reread the selected source and clear a config conflict. This
    /// is intentionally distinct from the automatic active-service reload after
    /// a successful write.
    pub fn reload(self: *Service) !void {
        return self.enqueue(.{ .reload = .{} });
    }

    pub fn set(self: *Service, updates: []const Update) !void {
        return self.setInner(updates);
    }

    /// Optimistic variant for callers holding a Snapshot rather than reading the
    /// Service's current one at call time.
    pub fn setExpected(self: *Service, expected: Revision, updates: []const Update) !void {
        const current = self.shared.current orelse {
            self.reportError(error.Unavailable);
            return error.Unavailable;
        };
        if (!current.revision.eql(expected)) {
            self.shared.conflict = true;
            self.reportError(error.ConfigConflict);
            return error.ConfigConflict;
        }
        return self.setInner(updates);
    }

    pub fn testSpeech(self: *Service) !void {
        if (self.shared.conflict) {
            self.reportError(error.ReloadRequired);
            return error.ReloadRequired;
        }
        const current = self.shared.current orelse {
            self.reportError(error.Unavailable);
            return error.Unavailable;
        };
        if (!current.available or !current.spd_say_found) {
            self.reportError(error.Unavailable);
            return error.Unavailable;
        }
        return self.enqueue(.{ .@"test" = .{} });
    }

    pub fn queryModules(self: *Service) !void {
        return self.query(.modules);
    }

    pub fn queryLanguages(self: *Service) !void {
        return self.query(.languages);
    }

    fn query(self: *Service, kind: QueryKind) !void {
        const current = self.shared.current orelse {
            self.reportError(error.Unavailable);
            return error.Unavailable;
        };
        if (!current.available or !current.spd_say_found) {
            self.reportError(error.Unavailable);
            return error.Unavailable;
        }
        return self.enqueue(if (kind == .modules) .query_modules else .query_languages);
    }

    /// Reload only an already-active user service. Inactive units are a no-op.
    pub fn reloadService(self: *Service) !void {
        return self.enqueue(.reload_service);
    }

    fn setInner(self: *Service, updates: []const Update) !void {
        const shared = self.shared;
        if (shared.conflict) {
            self.reportError(error.ReloadRequired);
            return error.ReloadRequired;
        }
        const current = shared.current orelse {
            self.reportError(error.Unavailable);
            return error.Unavailable;
        };
        if (!current.available) {
            self.reportError(error.Unavailable);
            return error.Unavailable;
        }
        var selected: [policy.directive_count]bool = @splat(false);
        for (updates) |update| {
            policy.validateValue(update.directive, update.value) catch |err| {
                self.reportError(err);
                return err;
            };
            const at = update.directive.index();
            if (selected[at]) {
                self.reportError(error.DuplicateUpdate);
                return error.DuplicateUpdate;
            }
            selected[at] = true;
        }
        return self.enqueue(.{ .set = .{ .updates = updates } });
    }

    fn enqueue(self: *Service, action: Action) !void {
        return self.enqueueInner(action) catch |err| {
            self.reportError(err);
            return err;
        };
    }

    fn enqueueInner(self: *Service, action: Action) !void {
        const shared = self.shared;
        if (!shared.started or shared.owner == null) return error.Stopped;
        if (shared.queue.items.len >= max_queued_actions) return error.Busy;

        const job = try shared.allocator.create(Job);
        job.* = .{
            .allocator = shared.allocator,
            .shared = shared,
            .app = shared.app,
            .arena = std.heap.ArenaAllocator.init(shared.allocator),
            .cancel = gio.Cancellable.new(),
            .epoch = shared.epoch,
            .action = action,
            .config = undefined,
        };
        shared.retain();
        errdefer job.destroy();
        job.config = try cloneConfig(job.arena.allocator(), shared.config);
        switch (action) {
            .set => |set_action| {
                const current = shared.current orelse return error.Unavailable;
                const updates = try cloneUpdates(job.arena.allocator(), set_action.updates);
                job.action = .{ .set = .{ .updates = updates } };
                job.set_context = .{
                    .base_source = try job.arena.allocator().dupe(u8, current.source()),
                    .base_kind = current.source_kind,
                    .base_revision = current.revision,
                    .expected_user_exists = current.user_exists,
                    .expected_user_revision = current.user_revision,
                };
            },
            else => {},
        }
        if (shared.app) |app| {
            app.hold();
            job.app_held = true;
        }
        try shared.queue.append(shared.allocator, job);
        shared.busy_flag = true;
        shared.replaceFailure(null);
        shared.dispatch();
        shared.emit();
    }

    fn reportError(self: *Service, err: anyerror) void {
        const shared = self.shared;
        if (err == error.ConfigConflict) shared.conflict = true;
        const owned_failure = Failure.fromError(shared.allocator, err) catch null;
        shared.replaceFailure(owned_failure);
        shared.emitFailure();
        shared.emit();
    }
};

fn cloneOptional(allocator: Allocator, value: ?[]const u8) !?[]const u8 {
    if (value) |text| return try allocator.dupe(u8, text);
    return null;
}

fn cloneConfig(allocator: Allocator, config: Config) !Config {
    return .{
        .user_path = try allocator.dupe(u8, config.user_path),
        .system_path = try allocator.dupe(u8, config.system_path),
        .path_env = try cloneOptional(allocator, config.path_env),
        .systemctl_path = try allocator.dupe(u8, config.systemctl_path),
        .speech_dispatcher_path = try cloneOptional(allocator, config.speech_dispatcher_path),
        .spd_say_path = try cloneOptional(allocator, config.spd_say_path),
        .runner = config.runner,
        .query_timeout_ms = config.query_timeout_ms,
        .test_timeout_ms = config.test_timeout_ms,
    };
}

fn cloneUpdates(allocator: Allocator, updates: []const Update) ![]Update {
    const cloned = try allocator.alloc(Update, updates.len);
    for (updates, 0..) |update, i| {
        cloned[i] = .{
            .directive = update.directive,
            .value = switch (update.value) {
                .number => |number| .{ .number = number },
                .string => |text| .{ .string = try allocator.dupe(u8, text) },
            },
        };
    }
    return cloned;
}

fn boundedTimeout(value: u32, default: u32) !u32 {
    if (value == 0) return default;
    if (value > max_command_timeout_ms) return error.InvalidTimeout;
    return value;
}

fn validateRuntimePath(path: []const u8) !void {
    if (!policy.validPathSyntax(path)) return error.InvalidPath;
    if (path.len > 1 and path[path.len - 1] == '/') return error.InvalidPath;
    if (std.mem.indexOf(u8, path, "//") != null) return error.InvalidPath;
}

fn pathHasPrefix(path: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, path, prefix)) return true;
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    return path.len > prefix.len and path[prefix.len] == '/';
}

fn pathHasComponent(path: []const u8, component: []const u8) bool {
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, component)) return true;
    return false;
}

fn validateUserConfigPath(path: []const u8) !void {
    try validateRuntimePath(path);
    if (!std.mem.eql(u8, std.fs.path.basename(path), "speechd.conf")) return error.UnsafeConfigPath;
    const parent = std.fs.path.dirname(path) orelse return error.UnsafeConfigPath;
    if (!std.mem.eql(u8, std.fs.path.basename(parent), "speech-dispatcher")) return error.UnsafeConfigPath;
    // The resolved user path is always the sole write target. Refuse system
    // roots even if a caller supplies an unusual XDG_CONFIG_HOME.
    for ([_][]const u8{ "/etc", "/usr", "/opt", "/boot" }) |root| {
        if (pathHasPrefix(path, root)) return error.UnsafeConfigPath;
    }
    if (pathHasComponent(path, "modules") or pathHasComponent(path, "clients") or
        pathHasComponent(path, "orca")) return error.UnsafeConfigPath;
}

fn makeConfig(allocator: Allocator, options: Options) !Config {
    const environment = options.environment orelse blk: {
        var captured: policy.Environment = .{};
        if (glib.getenv("XDG_CONFIG_HOME")) |value| captured.xdg_config_home = std.mem.span(value);
        if (glib.getenv("HOME")) |value| captured.home = std.mem.span(value);
        break :blk captured;
    };
    var location = try policy.resolveUserConfigPath(allocator, environment);
    defer location.deinit(allocator);
    const user_path = try allocator.dupe(u8, location.path);
    errdefer allocator.free(user_path);
    try validateUserConfigPath(user_path);

    const system_path = if (options.system_config_path.len == 0)
        try allocator.dupe(u8, "")
    else blk: {
        try validateRuntimePath(options.system_config_path);
        if (std.mem.eql(u8, options.system_config_path, user_path)) return error.UnsafeConfigPath;
        break :blk try allocator.dupe(u8, options.system_config_path);
    };
    errdefer allocator.free(system_path);

    try validateRuntimePath(options.systemctl_path);
    if (options.executables.speech_dispatcher) |path| if (path.len > 0) try validateRuntimePath(path);
    if (options.executables.spd_say) |path| if (path.len > 0) try validateRuntimePath(path);

    const path_value: []const u8 = if (options.path_env) |path|
        path
    else if (glib.getenv("PATH")) |path|
        std.mem.span(path)
    else
        "/usr/bin:/bin";
    if (path_value.len > max_path_env_bytes) return error.InvalidPath;
    const path_env = try allocator.dupe(u8, path_value);
    errdefer allocator.free(path_env);

    return .{
        .user_path = user_path,
        .system_path = system_path,
        .path_env = path_env,
        .systemctl_path = try allocator.dupe(u8, options.systemctl_path),
        .speech_dispatcher_path = try cloneOptional(allocator, options.executables.speech_dispatcher),
        .spd_say_path = try cloneOptional(allocator, options.executables.spd_say),
        .runner = options.runner,
        .query_timeout_ms = try boundedTimeout(options.query_timeout_ms, default_query_timeout_ms),
        .test_timeout_ms = try boundedTimeout(options.test_timeout_ms, default_test_timeout_ms),
    };
}

const PathParts = struct { parent: []const u8, name: []const u8 };

fn splitPath(path: []const u8) !PathParts {
    try validateRuntimePath(path);
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return error.InvalidPath;
    if (slash + 1 >= path.len) return error.InvalidPath;
    return .{
        .parent = if (slash == 0) "/" else path[0..slash],
        .name = path[slash + 1 ..],
    };
}

const PathRole = enum { user, system };

const Identity = struct {
    dev_major: u32,
    dev_minor: u32,
    ino: u64,
    size: u64,
    mode: u16,
    uid: u32,
    nlink: u32,
    mtime_sec: i64,
    mtime_nsec: u32,
    ctime_sec: i64,
    ctime_nsec: u32,

    fn fromStat(stat: *const std.os.linux.Statx) Identity {
        return .{
            .dev_major = stat.dev_major,
            .dev_minor = stat.dev_minor,
            .ino = stat.ino,
            .size = stat.size,
            .mode = stat.mode,
            .uid = stat.uid,
            .nlink = stat.nlink,
            .mtime_sec = stat.mtime.sec,
            .mtime_nsec = stat.mtime.nsec,
            .ctime_sec = stat.ctime.sec,
            .ctime_nsec = stat.ctime.nsec,
        };
    }

    fn sameFile(a: Identity, b: Identity) bool {
        return a.dev_major == b.dev_major and a.dev_minor == b.dev_minor and a.ino == b.ino;
    }

    fn sameVersion(a: Identity, b: Identity) bool {
        return a.sameFile(b) and a.size == b.size and a.mode == b.mode and a.uid == b.uid and
            a.nlink == b.nlink and a.mtime_sec == b.mtime_sec and a.mtime_nsec == b.mtime_nsec and
            a.ctime_sec == b.ctime_sec and a.ctime_nsec == b.ctime_nsec;
    }
};

fn statMask() std.os.linux.STATX {
    return .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true, .GID = true, .INO = true, .SIZE = true, .MTIME = true, .CTIME = true };
}

fn statFd(fd: c_int) !Identity {
    var stat: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, statMask(), &stat);
    if (rc != 0) return error.StatFailed;
    if (!stat.mask.TYPE or !stat.mask.MODE or !stat.mask.NLINK or !stat.mask.UID or
        !stat.mask.INO or !stat.mask.SIZE or !stat.mask.MTIME or !stat.mask.CTIME) return error.StatFailed;
    return Identity.fromStat(&stat);
}

fn statAt(dirfd: c_int, name: [*:0]const u8) !?Identity {
    var stat: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(dirfd, name, std.os.linux.AT.SYMLINK_NOFOLLOW, statMask(), &stat);
    if (rc != 0) {
        return switch (std.os.linux.errno(rc)) {
            .NOENT => null,
            .LOOP => error.SymlinkRejected,
            else => error.StatFailed,
        };
    }
    if (!stat.mask.TYPE or !stat.mask.MODE or !stat.mask.NLINK or !stat.mask.UID or
        !stat.mask.INO or !stat.mask.SIZE or !stat.mask.MTIME or !stat.mask.CTIME) return error.StatFailed;
    if (stat.mode & std.c.S.IFMT == std.c.S.IFLNK) return error.SymlinkRejected;
    return Identity.fromStat(&stat);
}

fn openErrorFromErrno(err: anytype) anyerror {
    return switch (err) {
        .NOENT => error.FileNotFound,
        .LOOP => error.SymlinkRejected,
        .ACCES => error.PermissionDenied,
        .NOTDIR => error.NotDirectory,
        else => error.UnsafePath,
    };
}

fn checkDirectory(fd: c_int, role: PathRole, final: bool) !void {
    const identity = try statFd(fd);
    if (identity.mode & std.c.S.IFMT != std.c.S.IFDIR) return error.NotDirectory;
    const writable = identity.mode & 0o022 != 0;
    const sticky = identity.mode & 0o1000 != 0;
    // A non-sticky group/world-writable ancestor can rename another user's
    // directory entry. Sticky ancestors such as /tmp are safe against that
    // particular attack; the final user config directory must be private.
    if (writable and !sticky) return error.UnsafePermissions;
    if (role == .user and final) {
        if (identity.uid != std.c.geteuid() or writable) return error.UnsafePermissions;
    }
}

fn openParentWalk(allocator: Allocator, parent: []const u8, create: bool, role: PathRole) !c_int {
    try validateRuntimePath(if (std.mem.eql(u8, parent, "/")) "/" else parent);
    var fd = std.c.open("/", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c_uint, 0));
    if (fd < 0) return error.UnsafePath;
    errdefer _ = std.c.close(fd);
    var parts = std.mem.tokenizeScalar(u8, parent, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPath;
        const name = try allocator.dupeSentinel(u8, part, 0);
        defer allocator.free(name);
        var next = std.c.openat(fd, name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c_uint, 0));
        if (next < 0 and std.posix.errno(next) == .NOENT and create) {
            if (std.c.mkdirat(fd, name, 0o700) != 0) {
                const mkdir_errno = std.posix.errno(-1);
                if (mkdir_errno != .EXIST) return openErrorFromErrno(mkdir_errno);
            }
            next = std.c.openat(fd, name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c_uint, 0));
        }
        if (next < 0) {
            const open_errno = std.posix.errno(next);
            if (open_errno == .NOTDIR or open_errno == .LOOP) {
                // Linux may report ENOTDIR instead of ELOOP for a symlink with
                // O_DIRECTORY|O_NOFOLLOW. Inspect the entry without following
                // it so the public error still identifies the actual cause.
                const inspected = statAt(fd, name) catch |err| return err;
                if (inspected != null) return error.NotDirectory;
            }
            return openErrorFromErrno(open_errno);
        }
        checkDirectory(next, role, parts.peek() == null) catch |err| {
            _ = std.c.close(next);
            return err;
        };
        _ = std.c.close(fd);
        fd = next;
    }
    return fd;
}

fn openParent(allocator: Allocator, parent: []const u8, create: bool, role: PathRole) !c_int {
    if (role == .system and !create) {
        // Reuse libpearl's descriptor walk for the read-only system fallback.
        // If it cannot provide a precise error, repeat the walk locally to
        // distinguish missing files from symlinks and permission failures.
        var temporary = std.heap.ArenaAllocator.init(allocator);
        defer temporary.deinit();
        const shared_fd: ?c_int = shared_io.directoryImpl(temporary.allocator(), parent, false) catch null;
        if (shared_fd) |fd| {
            checkDirectory(fd, role, true) catch |err| {
                _ = std.c.close(fd);
                return err;
            };
            return fd;
        }
    }
    return openParentWalk(allocator, parent, create, role);
}

const ReadResult = struct {
    allocation: []u8,
    bytes: []const u8,
    exists: bool,
    identity: ?Identity = null,

    fn deinit(self: *ReadResult, allocator: Allocator) void {
        allocator.free(self.allocation);
        self.allocation = &.{};
        self.bytes = &.{};
    }
};

fn missingRead(allocator: Allocator) !ReadResult {
    const allocation = try allocator.alloc(u8, 0);
    return .{ .allocation = allocation, .bytes = allocation, .exists = false };
}

fn readAt(allocator: Allocator, parent_fd: c_int, name: [*:0]const u8, role: PathRole, cancel: *gio.Cancellable) !ReadResult {
    const fd = std.c.openat(parent_fd, name, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c_uint, 0));
    if (fd < 0) {
        return switch (std.posix.errno(fd)) {
            .NOENT => missingRead(allocator),
            .LOOP => error.SymlinkRejected,
            .ACCES => error.PermissionDenied,
            .NOTDIR => error.NotDirectory,
            else => error.ReadFailed,
        };
    }
    defer _ = std.c.close(fd);
    const before = try statFd(fd);
    if (before.mode & std.c.S.IFMT != std.c.S.IFREG) return error.InvalidConfigFile;
    if (before.size > policy.max_source_bytes) return error.SourceTooLarge;
    if (before.mode & 0o022 != 0) return error.UnsafePermissions;
    if (role == .user and (before.uid != std.c.geteuid() or before.nlink != 1)) return error.UnsafePermissions;

    const allocation = try allocator.alloc(u8, policy.max_source_bytes + 1);
    errdefer allocator.free(allocation);
    var used: usize = 0;
    while (used < allocation.len) {
        if (cancel.isCancelled() != 0) return error.Cancelled;
        const count = std.c.read(fd, allocation[used..].ptr, @min(@as(usize, 65536), allocation.len - used));
        if (count < 0) {
            if (std.posix.errno(count) == .INTR) continue;
            return error.ReadFailed;
        }
        if (count == 0) break;
        used += @intCast(count);
    }
    if (used > policy.max_source_bytes) return error.SourceTooLarge;
    const after = try statFd(fd);
    if (!before.sameVersion(after) or after.size != used) return error.ConfigConflict;
    return .{ .allocation = allocation, .bytes = allocation[0..used], .exists = true, .identity = before };
}

fn readPath(allocator: Allocator, path: []const u8, role: PathRole, cancel: *gio.Cancellable) !ReadResult {
    const parts = try splitPath(path);
    const parent_fd = openParent(allocator, parts.parent, false, role) catch |err| {
        if (err == error.FileNotFound) return missingRead(allocator);
        return err;
    };
    defer _ = std.c.close(parent_fd);
    const name = try allocator.dupeSentinel(u8, parts.name, 0);
    defer allocator.free(name);
    return readAt(allocator, parent_fd, name, role, cancel);
}

const Detection = struct { speech_dispatcher: bool, spd_say: bool };

fn executableAt(allocator: Allocator, path: []const u8) bool {
    if (path.len == 0 or !policy.validPathSyntax(path)) return false;
    const parts = splitPath(path) catch return false;
    const parent_fd = openParent(allocator, parts.parent, false, .system) catch return false;
    defer _ = std.c.close(parent_fd);
    const name = allocator.dupeSentinel(u8, parts.name, 0) catch return false;
    defer allocator.free(name);
    const fd = std.c.openat(parent_fd, name, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c_uint, 0));
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    const identity = statFd(fd) catch return false;
    if (identity.mode & std.c.S.IFMT != std.c.S.IFREG or identity.mode & 0o111 == 0) return false;
    const path_z = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(path_z);
    return std.c.access(path_z, std.c.X_OK) == 0;
}

fn executableOnPath(allocator: Allocator, path_env: ?[]const u8, name: []const u8) bool {
    const paths = path_env orelse return false;
    var parts = std.mem.tokenizeScalar(u8, paths, ':');
    var inspected: usize = 0;
    while (parts.next()) |directory| {
        if (inspected >= 64) break;
        inspected += 1;
        if (directory.len == 0 or directory[0] != '/') continue;
        const candidate = std.fmt.allocPrint(allocator, "{s}/{s}", .{ directory, name }) catch continue;
        defer allocator.free(candidate);
        if (executableAt(allocator, candidate)) return true;
    }
    return false;
}

fn detectExecutables(allocator: Allocator, config: *const Config) Detection {
    const speech_dispatcher = if (config.speech_dispatcher_path) |path|
        executableAt(allocator, path)
    else
        executableOnPath(allocator, config.path_env, "speech-dispatcher");
    const spd_say = if (config.spd_say_path) |path|
        executableAt(allocator, path)
    else
        executableOnPath(allocator, config.path_env, "spd-say");
    return .{ .speech_dispatcher = speech_dispatcher, .spd_say = spd_say };
}

fn snapshotInit(allocator: Allocator, config: *const Config, source_kind: SourceKind, exists: bool, source_path: []const u8, bytes: []const u8) !Snapshot {
    const user_path = try allocator.dupe(u8, config.user_path);
    errdefer allocator.free(user_path);
    const owned_source_path = try allocator.dupe(u8, source_path);
    errdefer allocator.free(owned_source_path);
    var document = try policy.parse(allocator, bytes);
    errdefer document.deinit();
    const detection = detectExecutables(allocator, config);
    const available = detection.speech_dispatcher and detection.spd_say;
    const revision = document.revision();
    return .{
        .allocator = allocator,
        .document = document,
        .user_path = user_path,
        .source_path = owned_source_path,
        .source_kind = source_kind,
        .exists = exists,
        .available = available,
        .speech_dispatcher_found = detection.speech_dispatcher,
        .spd_say_found = detection.spd_say,
        .install_hint = if (available) null else install_hint_text,
        .revision = revision,
        .digest = revision.hex(),
        .user_exists = source_kind == .user and exists,
        .user_revision = if (source_kind == .user and exists) revision else policy.revisionFor(""),
    };
}

fn loadSnapshot(job: *Job) !Snapshot {
    const allocator = job.allocator;
    var user = try readPath(allocator, job.config.user_path, .user, job.cancel);
    defer user.deinit(allocator);
    if (user.exists) return snapshotInit(allocator, &job.config, .user, true, job.config.user_path, user.bytes);

    if (job.config.system_path.len > 0) {
        var system = try readPath(allocator, job.config.system_path, .system, job.cancel);
        defer system.deinit(allocator);
        if (system.exists) return snapshotInit(allocator, &job.config, .system_read_only, true, job.config.system_path, system.bytes);
    }
    return snapshotInit(allocator, &job.config, .missing, false, job.config.user_path, "");
}

const WriteResult = struct {
    durable: bool,
    source: ReadResult,

    fn deinit(self: *WriteResult, allocator: Allocator) void {
        self.source.deinit(allocator);
    }
};

fn checkTarget(parent_fd: c_int, name: [*:0]const u8, expected: ?Identity) !void {
    const current = try statAt(parent_fd, name);
    if (expected) |wanted| {
        const actual = current orelse return error.ConfigConflict;
        if (!wanted.sameVersion(actual)) return error.ConfigConflict;
    } else if (current != null) return error.ConfigConflict;
}

fn writeUserConfig(job: *Job, context: *const SetContext, bytes: []const u8) !WriteResult {
    if (bytes.len > policy.max_source_bytes) return error.SourceTooLarge;
    const allocator = job.allocator;
    const parts = try splitPath(job.config.user_path);
    const name = try allocator.dupeSentinel(u8, parts.name, 0);
    defer allocator.free(name);

    const parent_fd = openParent(allocator, parts.parent, false, .user) catch |err| {
        if (err == error.FileNotFound and !context.expected_user_exists) {
            return writeUserConfigCreatingParents(job, context, bytes, name);
        }
        if (err == error.FileNotFound) return error.ConfigConflict;
        return err;
    };
    defer _ = std.c.close(parent_fd);
    return writeUserConfigAtParent(job, context, bytes, parent_fd, name);
}

fn writeUserConfigCreatingParents(job: *Job, context: *const SetContext, bytes: []const u8, name: [:0]const u8) !WriteResult {
    const parts = try splitPath(job.config.user_path);
    const parent_fd = try openParent(job.allocator, parts.parent, true, .user);
    defer _ = std.c.close(parent_fd);
    return writeUserConfigAtParent(job, context, bytes, parent_fd, name);
}

fn writeUserConfigAtParent(job: *Job, context: *const SetContext, bytes: []const u8, parent_fd: c_int, name: [:0]const u8) !WriteResult {
    const allocator = job.allocator;
    var current = try readAt(allocator, parent_fd, name, .user, job.cancel);
    defer current.deinit(allocator);
    if (context.expected_user_exists) {
        if (!current.exists or current.identity == null) return error.ConfigConflict;
        if (!policy.matchesRevision(current.bytes, context.expected_user_revision)) return error.ConfigConflict;
        if (context.base_kind == .user and !std.mem.eql(u8, current.bytes, context.base_source)) return error.ConfigConflict;
    } else if (current.exists) return error.ConfigConflict;

    const temporary = try makeTemporary(job, parent_fd);
    var remove_temporary = true;
    defer {
        const temporary_name = temporary.name;
        if (remove_temporary) _ = std.c.unlinkat(parent_fd, temporary_name, 0);
        allocator.free(temporary_name);
    }
    var fd = temporary.fd;
    defer {
        if (fd >= 0) _ = std.c.close(fd);
    }
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (job.cancel.isCancelled() != 0) return error.Cancelled;
        const count = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
        if (count < 0) {
            if (std.posix.errno(count) == .INTR) continue;
            return error.WriteFailed;
        }
        if (count == 0) return error.WriteFailed;
        offset += @intCast(count);
    }
    if (std.c.fchmod(fd, 0o600) != 0 or std.c.fsync(fd) != 0) return error.WriteFailed;
    _ = std.c.close(fd);
    fd = -1;

    // Revalidate the directory entry after writing the temporary file. The
    // parent fd remains pinned; rename/link never follows a final symlink.
    try checkTarget(parent_fd, name, if (current.exists) current.identity else null);
    if (job.cancel.isCancelled() != 0) return error.Cancelled;
    if (current.exists) {
        if (std.c.renameat(parent_fd, temporary.name, parent_fd, name) != 0) return error.WriteFailed;
        remove_temporary = false;
    } else {
        // linkat supplies atomic no-replace creation if another writer wins the
        // race after the revision check.
        if (std.c.linkat(parent_fd, temporary.name, parent_fd, name, 0) != 0) {
            if (std.posix.errno(-1) == .EXIST) return error.ConfigConflict;
            return error.WriteFailed;
        }
        if (std.c.unlinkat(parent_fd, temporary.name, 0) != 0) return error.ConfigConflict;
        remove_temporary = false;
    }
    const durable = std.c.fsync(parent_fd) == 0;
    var committed = readAt(allocator, parent_fd, name, .user, job.cancel) catch return error.ConfigConflict;
    if (!committed.exists or !std.mem.eql(u8, committed.bytes, bytes)) {
        committed.deinit(allocator);
        return error.ConfigConflict;
    }
    return .{ .durable = durable, .source = committed };
}

const Temporary = struct { fd: c_int, name: [:0]const u8 };

fn randomU64() !u64 {
    var bytes: [8]u8 = undefined;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = std.os.linux.getrandom(bytes[offset..].ptr, bytes.len - offset, 0);
        const random_errno = std.os.linux.errno(count);
        if (random_errno != .SUCCESS) {
            if (random_errno == .INTR) continue;
            return error.WriteFailed;
        }
        if (count == 0) return error.WriteFailed;
        offset += @intCast(count);
    }
    return std.mem.readInt(u64, &bytes, .little);
}

fn makeTemporary(job: *Job, parent_fd: c_int) !Temporary {
    const allocator = job.allocator;
    for (0..16) |_| {
        const name = try std.fmt.allocPrintSentinel(allocator, ".speechd.conf.{x}.tmp", .{try randomU64()}, 0);
        const fd = std.c.openat(parent_fd, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c_uint, 0o600));
        if (fd >= 0) return .{ .fd = fd, .name = name };
        const temporary_errno = std.posix.errno(fd);
        allocator.free(name);
        if (temporary_errno != .EXIST) return error.WriteFailed;
    }
    return error.WriteFailed;
}

fn trimCommandOutput(bytes: []const u8) []const u8 {
    return std.mem.trim(u8, bytes, " \t\r\n");
}

fn commandArgv(job: *Job, operation: CommandOperation) ![]const [:0]const u8 {
    const allocator = job.arena.allocator();
    switch (operation) {
        .modules, .languages, .@"test" => {
            const executable = if (job.config.spd_say_path) |path| if (path.len > 0) try allocator.dupeSentinel(u8, path, 0) else "spd-say" else "spd-say";
            const argv = try allocator.alloc([:0]const u8, if (operation == .@"test") 3 else 2);
            argv[0] = executable;
            if (operation == .modules) {
                argv[1] = "-O";
            } else if (operation == .languages) {
                argv[1] = "-L";
            } else {
                argv[1] = "-w";
                argv[2] = fixed_test_phrase;
            }
            return argv;
        },
        .service_active, .service_reload, .service_hup => {
            const systemctl = try allocator.dupeSentinel(u8, job.config.systemctl_path, 0);
            const action = switch (operation) {
                .service_active => "is-active",
                .service_reload => "reload",
                .service_hup => "kill",
                else => unreachable,
            };
            if (operation == .service_hup) {
                const argv = try allocator.alloc([:0]const u8, 8);
                argv[0] = systemctl;
                argv[1] = "--user";
                argv[2] = "--no-pager";
                argv[3] = "--no-ask-password";
                argv[4] = action;
                argv[5] = "-s";
                argv[6] = "HUP";
                argv[7] = "speech-dispatcher.service";
                return argv;
            }
            const argv = try allocator.alloc([:0]const u8, 6);
            argv[0] = systemctl;
            argv[1] = "--user";
            argv[2] = "--no-pager";
            argv[3] = "--no-ask-password";
            argv[4] = action;
            argv[5] = "speech-dispatcher.service";
            return argv;
        },
    }
}

fn userEnvironment(job: *Job) ![]const [:0]const u8 {
    const allocator = job.arena.allocator();
    var values: std.ArrayList([:0]const u8) = .empty;
    try values.append(allocator, "PATH=/usr/bin:/bin");
    const names = [_][:0]const u8{ "HOME", "XDG_CONFIG_HOME", "XDG_RUNTIME_DIR", "XDG_DATA_HOME", "XDG_STATE_HOME", "DBUS_SESSION_BUS_ADDRESS", "LANG", "LC_ALL" };
    var have_bus = false;
    var runtime_dir: ?[]const u8 = null;
    for (names) |name| {
        if (glib.getenv(name)) |value| {
            const text = std.mem.span(value);
            if (text.len > policy.max_path_bytes) return error.UserSessionUnavailable;
            const entry = try std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ name, text }, 0);
            try values.append(allocator, entry);
            if (std.mem.eql(u8, name, "DBUS_SESSION_BUS_ADDRESS")) have_bus = true;
            if (std.mem.eql(u8, name, "XDG_RUNTIME_DIR")) runtime_dir = text;
        }
    }
    if (!have_bus) {
        const runtime = if (runtime_dir != null and runtime_dir.?.len > 0 and runtime_dir.?[0] == '/')
            runtime_dir.?
        else
            "/run/user";
        const address = if (std.mem.eql(u8, runtime, "/run/user"))
            try std.fmt.allocPrintSentinel(allocator, "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/{d}/bus", .{std.c.geteuid()}, 0)
        else
            try std.fmt.allocPrintSentinel(allocator, "DBUS_SESSION_BUS_ADDRESS=unix:path={s}/bus", .{runtime}, 0);
        try values.append(allocator, address);
    }
    return values.toOwnedSlice(allocator);
}

fn runOperation(job: *Job, operation: CommandOperation) !CommandResult {
    if (job.cancel.isCancelled() != 0) return emptyCommandResult(job.allocator, .cancelled);
    const is_test = operation == .@"test";
    const is_service = operation == .service_active or operation == .service_reload or operation == .service_hup;
    const command = Command{
        .operation = operation,
        .argv = try commandArgv(job, operation),
        .timeout_ms = if (is_test) job.config.test_timeout_ms else job.config.query_timeout_ms,
        .environment = if (is_service) try userEnvironment(job) else null,
    };
    const runner = job.config.runner orelse Runner{};
    var result = try runner.run(job.allocator, command, job.cancel);
    if (result.stdout.len > max_command_output or result.stderr.len > max_command_output) {
        result.deinit(job.allocator);
        return error.CommandOutputTooLarge;
    }
    return result;
}

fn setJobError(job: *Job, err: anyerror) void {
    if (job.outcome.failure != null) return;
    job.outcome.failure = Failure.fromError(job.allocator, err) catch null;
    if (err == error.ConfigConflict) job.outcome.conflict = true;
}

fn setJobCommandFailure(job: *Job, result: *const CommandResult, operation: CommandOperation) void {
    if (job.outcome.failure != null) return;
    const code: FailureCode = switch (result.outcome) {
        .timeout => .command_timeout,
        .cancelled => .cancelled,
        .output_limit => .output_limit,
        .spawn_failed => .spawn_failed,
        else => if (operation == .service_reload or operation == .service_hup) .reload_failed else .command_failed,
    };
    const message = switch (operation) {
        .@"test" => "The speech test failed.",
        .service_reload, .service_hup => "The active user Speech Dispatcher service could not be reloaded.",
        else => "The Speech Dispatcher query failed.",
    };
    const detail = if (result.stderr.len > 0) result.stderr else result.stdout;
    var failure = Failure.init(job.allocator, code, message, detail) catch return;
    failure.exit_code = result.exit_code;
    failure.term_signal = result.term_signal;
    job.outcome.failure = failure;
}

fn reloadAfterWrite(job: *Job) !void {
    var active = try runOperation(job, .service_active);
    if (!active.success()) {
        if (active.outcome == .exited and (active.exit_code == 3 or active.exit_code == 4)) {
            active.deinit(job.allocator);
            job.outcome.reload_skipped_inactive = true;
            return;
        }
        setJobCommandFailure(job, &active, .service_active);
        active.deinit(job.allocator);
        return;
    }
    const is_active = std.mem.eql(u8, trimCommandOutput(active.stdout), "active");
    active.deinit(job.allocator);
    if (!is_active) {
        job.outcome.reload_skipped_inactive = true;
        return;
    }

    var reloaded = try runOperation(job, .service_reload);
    if (reloaded.success()) {
        reloaded.deinit(job.allocator);
        return;
    }
    const first_failed = reloaded.outcome == .exited or reloaded.outcome == .signaled;
    if (!first_failed) {
        setJobCommandFailure(job, &reloaded, .service_reload);
        reloaded.deinit(job.allocator);
        return;
    }
    reloaded.deinit(job.allocator);

    // Some units have no reload target. Re-check active state before sending
    // SIGHUP; never use restart/reload-or-restart, which could start an inactive
    // unit if it stopped between the first and second checks.
    var still_active = try runOperation(job, .service_active);
    const active_now = still_active.success() and std.mem.eql(u8, trimCommandOutput(still_active.stdout), "active");
    const inactive_now = still_active.outcome == .exited and (still_active.exit_code == 3 or still_active.exit_code == 4);
    still_active.deinit(job.allocator);
    if (!active_now) {
        if (inactive_now) {
            job.outcome.reload_skipped_inactive = true;
            return;
        }
        return error.ReloadFailed;
    }
    var hup = try runOperation(job, .service_hup);
    if (hup.success()) {
        hup.deinit(job.allocator);
        return;
    }
    setJobCommandFailure(job, &hup, .service_hup);
    hup.deinit(job.allocator);
}

fn executeAction(job: *Job) !void {
    if (job.cancel.isCancelled() != 0) return error.Cancelled;
    switch (job.action) {
        .refresh, .reload => {
            job.outcome.snapshot = try loadSnapshot(job);
            job.outcome.clear_conflict = true;
        },
        .set => {
            const context = &job.set_context.?;
            if (context.base_kind != .user) {
                if (job.config.system_path.len > 0) {
                    var system = try readPath(job.allocator, job.config.system_path, .system, job.cancel);
                    defer system.deinit(job.allocator);
                    if (context.base_kind == .system_read_only) {
                        if (!system.exists or !std.mem.eql(u8, system.bytes, context.base_source) or
                            !policy.matchesRevision(system.bytes, context.base_revision)) return error.ConfigConflict;
                    } else if (system.exists) return error.ConfigConflict;
                } else if (context.base_kind == .system_read_only) return error.ConfigConflict;
            }
            var document = try policy.parse(job.allocator, context.base_source);
            defer document.deinit();
            const updates = job.action.set.updates;
            const updated = try document.patch(job.allocator, updates);
            defer job.allocator.free(updated);
            var write = try writeUserConfig(job, context, updated);
            defer write.deinit(job.allocator);
            job.outcome.write_committed = true;
            job.outcome.snapshot = try snapshotInit(job.allocator, &job.config, .user, true, job.config.user_path, write.source.bytes);
            job.outcome.clear_conflict = true;
            if (!write.durable) {
                job.outcome.failure = try Failure.init(job.allocator, .write_failed, "The speech configuration was replaced but could not be made durable.", "");
                return;
            }
            try reloadAfterWrite(job);
        },
        .@"test" => {
            var result = try runOperation(job, .@"test");
            job.outcome.command = result;
            if (!result.success()) setJobCommandFailure(job, &result, .@"test");
        },
        .query_modules, .query_languages => {
            const operation: CommandOperation = if (std.meta.activeTag(job.action) == .query_modules) .modules else .languages;
            var result = try runOperation(job, operation);
            job.outcome.command = result;
            if (!result.success()) setJobCommandFailure(job, &result, operation);
        },
        .reload_service => try reloadAfterWrite(job),
    }
    if (job.cancel.isCancelled() != 0 and job.outcome.failure == null) return error.Cancelled;
}

fn execute(job: *Job) void {
    executeAction(job) catch |err| {
        // A reload failure after a committed write must not invalidate the new
        // snapshot. Only a post-commit snapshot-construction failure needs an
        // explicit reload before another mutation.
        if (job.outcome.write_committed and job.outcome.snapshot == null) job.outcome.conflict = true;
        setJobError(job, err);
    };
}

fn work(task: *gio.Task, _: ?*object.Object, data: ?*anyopaque, _: ?*gio.Cancellable) callconv(.c) void {
    const job: *Job = @ptrCast(@alignCast(data.?));
    execute(job);
    // The outcome lives in Job until the main-context completion moves it.
    task.returnPointer(null, null);
}

fn completed(_: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    _ = result;
    const job: *Job = @ptrCast(@alignCast(data.?));
    const shared = job.shared;
    if (shared.active == job) shared.active = null;
    const deliver = shared.owner != null and shared.started and job.epoch == shared.epoch;
    if (deliver) {
        applyOutcome(shared, job);
    } else {
        shared.busy_flag = shared.active != null or shared.queue.items.len > 0;
        shared.dispatch();
    }
    job.destroy();
}

fn applyOutcome(shared: *Shared, job: *Job) void {
    if (job.outcome.snapshot) |*snapshot| {
        if (shared.current) |*old| old.deinit();
        shared.current = snapshot.*;
        job.outcome.snapshot = null;
    }
    if (job.outcome.command) |*command| {
        switch (job.action) {
            .query_modules, .query_languages => {
                if (shared.last_query) |*old| old.deinit(shared.allocator);
                shared.last_query = .{
                    .kind = if (std.meta.activeTag(job.action) == .query_modules) .modules else .languages,
                    .result = command.*,
                };
                job.outcome.command = null;
            },
            .@"test" => {
                if (shared.last_test) |*old| old.deinit(shared.allocator);
                shared.last_test = command.*;
                job.outcome.command = null;
            },
            else => {},
        }
    }
    if (job.outcome.clear_conflict) shared.conflict = false;
    if (job.outcome.conflict) shared.conflict = true;
    if (job.outcome.failure) |*failure| {
        shared.replaceFailure(failure.*);
        job.outcome.failure = null;
        shared.emitFailure();
    } else shared.replaceFailure(null);
    shared.busy_flag = shared.active != null or shared.queue.items.len > 0;
    shared.dispatch();
    shared.emit();
}

// ---- bounded default process runner -------------------------------------

extern fn prctl(option: c_int, arg2: c_ulong, arg3: c_ulong, arg4: c_ulong, arg5: c_ulong) c_int;
extern fn getppid() c_int;
extern fn setpgid(pid: c_int, pgid: c_int) c_int;
extern fn waitid(idtype: c_int, id: c_uint, info: *std.c.siginfo_t, options: c_int) c_int;

fn streamFd(stream: *gio.InputStream) c_int {
    return @as(*unix.InputStream, @ptrCast(stream)).getFd();
}

fn childSetup(data: ?*anyopaque) callconv(.c) void {
    const parent = @as(*const c_int, @ptrCast(@alignCast(data.?))).*;
    _ = prctl(1, @as(c_ulong, 9), 0, 0, 0); // PR_SET_PDEATHSIG = SIGKILL
    if (getppid() != parent) _ = std.c._exit(1);
    _ = setpgid(0, 0);
}

fn emptyCommandResult(allocator: Allocator, outcome: CommandOutcome) !CommandResult {
    const stdout = try allocator.alloc(u8, 0);
    errdefer allocator.free(stdout);
    const stderr = try allocator.alloc(u8, 0);
    return .{ .stdout = stdout, .stderr = stderr, .outcome = outcome };
}

fn runDefault(allocator: Allocator, command: Command, cancel: *gio.Cancellable) !CommandResult {
    if (command.argv.len == 0) return error.InvalidArgument;
    if (cancel.isCancelled() != 0) return emptyCommandResult(allocator, .cancelled);
    const timeout_ms = @min(command.timeout_ms, max_command_timeout_ms);
    if (timeout_ms == 0) return error.InvalidTimeout;
    const stdout_limit = @min(command.stdout_limit, max_command_output);
    const stderr_limit = @min(command.stderr_limit, max_command_output);

    const launcher = gio.SubprocessLauncher.new(.{ .stdout_pipe = true, .stderr_pipe = true });
    defer launcher.unref();
    if (command.environment) |environment| {
        const env = try allocator.allocSentinel(?[*:0]const u8, environment.len, null);
        defer allocator.free(env);
        for (environment, 0..) |value, i| env[i] = value.ptr;
        launcher.setEnviron(@ptrCast(env.ptr));
    }
    var parent_pid = std.c.getpid();
    launcher.setChildSetup(childSetup, &parent_pid, null);
    const args = try allocator.allocSentinel(?[*:0]const u8, command.argv.len, null);
    defer allocator.free(args);
    const owned_args = try allocator.alloc([:0]const u8, command.argv.len);
    var initialized_args: usize = 0;
    defer {
        for (owned_args[0..initialized_args]) |arg| allocator.free(arg);
        allocator.free(owned_args);
    }
    for (command.argv, 0..) |arg, i| {
        owned_args[i] = try allocator.dupeSentinel(u8, arg, 0);
        initialized_args += 1;
        args[i] = owned_args[i].ptr;
    }
    var spawn_error: ?*glib.Error = null;
    const process = launcher.spawnv(@ptrCast(args.ptr), &spawn_error) orelse {
        if (spawn_error) |err| err.free();
        return emptyCommandResult(allocator, .spawn_failed);
    };
    defer process.unref();
    const identifier = process.getIdentifier() orelse {
        process.forceExit();
        _ = process.wait(null, null);
        return error.SpawnFailed;
    };
    const pid = std.fmt.parseInt(c_int, std.mem.span(identifier), 10) catch {
        process.forceExit();
        _ = process.wait(null, null);
        return error.SpawnFailed;
    };
    var reaped = false;
    defer {
        if (!reaped) {
            _ = std.c.kill(-pid, std.c.SIG.KILL);
            process.forceExit();
            _ = process.wait(null, null);
        }
    }

    var fds = [_]std.c.pollfd{
        .{ .fd = streamFd(process.getStdoutPipe().?), .events = std.c.POLL.IN, .revents = 0 },
        .{ .fd = streamFd(process.getStderrPipe().?), .events = std.c.POLL.IN, .revents = 0 },
    };
    var buffers: [2]std.ArrayList(u8) = .{ .empty, .empty };
    errdefer {
        buffers[0].deinit(allocator);
        buffers[1].deinit(allocator);
    }
    const limits = [_]usize{ stdout_limit, stderr_limit };
    const deadline = glib.getMonotonicTime() + @as(i64, timeout_ms) * 1000;
    var outcome: CommandOutcome = .exited;
    var stop_early = false;
    while (fds[0].fd >= 0 or fds[1].fd >= 0) {
        if (cancel.isCancelled() != 0) {
            outcome = .cancelled;
            stop_early = true;
            break;
        }
        if (glib.getMonotonicTime() >= deadline) {
            outcome = .timeout;
            stop_early = true;
            break;
        }
        const ready = std.c.poll(&fds, fds.len, 50);
        if (ready < 0) {
            if (std.posix.errno(ready) == .INTR) continue;
            return error.CommandReadFailed;
        }
        for (&fds, 0..) |*fd, i| {
            if (fd.fd < 0 or fd.revents == 0) continue;
            var chunk: [8192]u8 = undefined;
            const count = std.c.read(fd.fd, &chunk, chunk.len);
            if (count < 0) return error.CommandReadFailed;
            if (count == 0) {
                fd.fd = -1;
                continue;
            }
            const amount: usize = @intCast(count);
            const remaining = limits[i] -| buffers[i].items.len;
            const take = @min(amount, remaining);
            if (take > 0) try buffers[i].appendSlice(allocator, chunk[0..take]);
            if (amount > remaining) {
                outcome = .output_limit;
                stop_early = true;
                break;
            }
        }
        if (stop_early) break;
    }

    if (!stop_early) {
        while (true) {
            var info: std.c.siginfo_t = undefined;
            const rc = waitid(1, @intCast(pid), &info, std.c.W.EXITED | std.c.W.NOHANG | std.c.W.NOWAIT);
            if (rc == 0 and info.fields.common.first.piduid.pid != 0) break;
            if (rc < 0 and std.posix.errno(rc) == .CHILD) break;
            if (cancel.isCancelled() != 0) {
                outcome = .cancelled;
                stop_early = true;
                break;
            }
            if (glib.getMonotonicTime() >= deadline) {
                outcome = .timeout;
                stop_early = true;
                break;
            }
            _ = std.c.poll(&fds, 0, 20);
        }
    }

    if (stop_early) {
        _ = std.c.kill(-pid, std.c.SIG.KILL);
        process.forceExit();
        _ = process.wait(null, null);
        reaped = true;
    } else {
        if (process.wait(null, null) == 0) return error.CommandWaitFailed;
        reaped = true;
        if (outcome == .exited) {
            if (process.getIfExited() != 0) {
                outcome = .exited;
            } else if (process.getIfSignaled() != 0) {
                outcome = .signaled;
            } else outcome = .internal_error;
        }
    }

    const stdout = try buffers[0].toOwnedSlice(allocator);
    errdefer allocator.free(stdout);
    const stderr = try buffers[1].toOwnedSlice(allocator);
    var result = CommandResult{ .stdout = stdout, .stderr = stderr, .outcome = outcome };
    if (outcome == .exited and process.getIfExited() != 0) result.exit_code = @intCast(process.getExitStatus());
    if (outcome == .signaled and process.getIfSignaled() != 0) result.term_signal = @intCast(process.getTermSig());
    return result;
}

// ---- diagnostics ---------------------------------------------------------

fn failureCode(err: anyerror) FailureCode {
    return switch (err) {
        error.Unavailable, error.HomeNotSet => .unavailable,
        error.InvalidPath, error.UnsafeConfigPath, error.InvalidTimeout, error.NotDirectory, error.UnsafePath => .invalid_path,
        error.SymlinkRejected, error.SymLinkLoop => .symlink_rejected,
        error.UnsafePermissions, error.PermissionDenied => .unsafe_permissions,
        error.InvalidConfig, error.InvalidConfigFile, error.AmbiguousDirective, error.InvalidDirectiveValue, error.InvalidValueType, error.InvalidStringValue, error.InvalidNumericValue, error.NumericOutOfRange, error.StringTooLong, error.DuplicateUpdate => .invalid_config,
        error.SourceTooLarge, error.FileTooLarge => .source_too_large,
        error.CommandOutputTooLarge => .output_limit,
        error.ConfigConflict => .config_conflict,
        error.ReloadRequired => .reload_required,
        error.Busy => .busy,
        error.Stopped => .stopped,
        error.Cancelled => .cancelled,
        error.WriteFailed => .write_failed,
        error.ReadOnlySource => .read_only,
        error.CommandTimedOut => .command_timeout,
        error.SpawnFailed, error.HelperUnavailable => .spawn_failed,
        error.ReloadFailed => .reload_failed,
        error.UserSessionUnavailable => .user_session_unavailable,
        else => .read_failed,
    };
}

fn failureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.ConfigConflict => "The speech configuration changed externally. Reload before editing.",
        error.ReloadRequired => "Reload the speech configuration before editing.",
        error.Unavailable, error.HomeNotSet => install_hint_text,
        error.SymlinkRejected, error.SymLinkLoop => "A speech configuration path contains a symbolic link.",
        error.UnsafePermissions, error.PermissionDenied => "The speech configuration or its parent has unsafe ownership or permissions.",
        error.SourceTooLarge, error.FileTooLarge => "The speech configuration exceeds its bound.",
        error.CommandOutputTooLarge => "The speech command output exceeds its bound.",
        error.WriteFailed => "The speech configuration could not be replaced safely.",
        error.Cancelled => "The speech operation was cancelled.",
        error.CommandTimedOut => "The speech command timed out.",
        error.ReloadFailed => "The active user Speech Dispatcher service could not be reloaded.",
        else => "The speech operation failed.",
    };
}

fn failureFromError(allocator: Allocator, err: anyerror) !Failure {
    return Failure.init(allocator, failureCode(err), failureMessage(err), @errorName(err));
}

// ---- private tests -------------------------------------------------------

const DefaultRunnerCall = struct {
    allocator: Allocator,
    command: Command,
    cancel: *gio.Cancellable,
    result: ?CommandResult = null,
    failure: ?anyerror = null,

    fn run(self: *DefaultRunnerCall) void {
        self.result = runDefault(self.allocator, self.command, self.cancel) catch |err| {
            self.failure = err;
            return;
        };
    }
};

const FakeSpeechRunner = struct {
    calls: usize = 0,
    reloads: usize = 0,
    active: bool = false,
    saw_test: bool = false,

    fn result(allocator: Allocator, stdout: []const u8, stderr: []const u8, code: u8) !CommandResult {
        const out = try allocator.dupe(u8, stdout);
        errdefer allocator.free(out);
        const err = try allocator.dupe(u8, stderr);
        return .{ .stdout = out, .stderr = err, .exit_code = code };
    }

    fn run(context: ?*anyopaque, allocator: Allocator, command: Command, cancel: *gio.Cancellable) !CommandResult {
        _ = cancel;
        const self: *FakeSpeechRunner = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        switch (command.operation) {
            .service_active => return result(allocator, if (self.active) "active\n" else "inactive\n", "", if (self.active) 0 else 3),
            .service_reload, .service_hup => {
                self.reloads += 1;
                return result(allocator, "", "", 0);
            },
            .modules => return result(allocator, "espeak-ng\npiper\n", "", 0),
            .languages => return result(allocator, "en-US\nde\n", "", 0),
            .@"test" => {
                if (command.argv.len != 3 or !std.mem.eql(u8, command.argv[1], "-w") or
                    !std.mem.eql(u8, command.argv[2], fixed_test_phrase)) return error.InvalidFixture;
                self.saw_test = true;
                return result(allocator, "ok", "", 0);
            },
        }
    }
};

fn pumpUntilIdle(service: *Service) !void {
    var iterations: usize = 0;
    while (iterations < 10000) : (iterations += 1) {
        while (glib.MainContext.iteration(glib.MainContext.default(), 0) != 0) {}
        if (!service.busy()) return;
        glib.usleep(1000);
    }
    return error.TestTimeout;
}

fn fixtureChmod(allocator: Allocator, path: []const u8, mode: std.c.mode_t) !void {
    const name = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(name);
    if (std.c.chmod(name, mode) != 0) return error.ChmodFailed;
}

fn fixtureMode(allocator: Allocator, path: []const u8) !u16 {
    const name = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(name);
    const fd = std.c.open(name, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c_uint, 0));
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);
    const identity = try statFd(fd);
    return identity.mode & 0o777;
}

test "runtime path validation rejects relative, parent, and non-default write targets" {
    try std.testing.expectError(error.InvalidPath, validateRuntimePath("relative/speechd.conf"));
    try std.testing.expectError(error.InvalidPath, validateRuntimePath("/tmp/../speechd.conf"));
    try std.testing.expectError(error.UnsafeConfigPath, validateUserConfigPath("/etc/speech-dispatcher/speechd.conf"));
    try std.testing.expectError(error.UnsafeConfigPath, validateUserConfigPath("/tmp/speech-dispatcher/modules/speechd.conf"));
    try validateUserConfigPath("/tmp/private/speech-dispatcher/speechd.conf");
}

test "service initialization and stopped actions are safe without a runner" {
    var service = try Service.init(std.testing.allocator, .{
        .environment = .{ .xdg_config_home = "/tmp/pearl-speech-init", .home = "/tmp/pearl-speech-home" },
        .system_config_path = "",
        .path_env = "",
    });
    defer service.deinit();
    try std.testing.expectError(error.Stopped, service.refresh());
    try std.testing.expect(service.failure() != null);
}

test "command results retain status and respect static fixture ownership" {
    var result = CommandResult{ .stdout = @constCast("modules"), .stderr = @constCast(""), .exit_code = 7, .owned = false };
    try std.testing.expect(!result.success());
    try std.testing.expectEqual(@as(?u8, 7), result.exit_code);
    result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", result.stdout);
}

test "default runner captures status limits timeouts and cancellation" {
    const allocator = std.testing.allocator;
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    var exited = try runDefault(allocator, .{
        .operation = .modules,
        .argv = &.{ "/usr/bin/python3", "-c", "import sys; sys.stdout.write('abc'); sys.stderr.write('err'); sys.exit(7)" },
        .timeout_ms = 2000,
    }, cancel);
    defer exited.deinit(allocator);
    try std.testing.expectEqual(CommandOutcome.exited, exited.outcome);
    try std.testing.expectEqual(@as(?u8, 7), exited.exit_code);
    try std.testing.expectEqualStrings("abc", exited.stdout);
    try std.testing.expectEqualStrings("err", exited.stderr);

    var limited = try runDefault(allocator, .{
        .operation = .languages,
        .argv = &.{ "/usr/bin/python3", "-c", "import sys; sys.stdout.write('x' * 100)" },
        .timeout_ms = 2000,
        .stdout_limit = 8,
    }, cancel);
    defer limited.deinit(allocator);
    try std.testing.expectEqual(CommandOutcome.output_limit, limited.outcome);
    try std.testing.expect(limited.stdout.len <= 8);

    var timed_out = try runDefault(allocator, .{
        .operation = .@"test",
        .argv = &.{ "/usr/bin/python3", "-c", "import time; time.sleep(10)" },
        .timeout_ms = 50,
    }, cancel);
    defer timed_out.deinit(allocator);
    try std.testing.expectEqual(CommandOutcome.timeout, timed_out.outcome);

    const active_cancel = gio.Cancellable.new();
    defer active_cancel.unref();
    var call = DefaultRunnerCall{
        .allocator = allocator,
        .command = .{
            .operation = .@"test",
            .argv = &.{ "/usr/bin/python3", "-c", "import time; time.sleep(10)" },
            .timeout_ms = 5000,
        },
        .cancel = active_cancel,
    };
    const thread = try std.Thread.spawn(.{}, DefaultRunnerCall.run, .{&call});
    glib.usleep(50000);
    active_cancel.cancel();
    thread.join();
    if (call.failure) |err| return err;
    var cancelled = call.result orelse return error.MissingResult;
    defer cancelled.deinit(allocator);
    try std.testing.expectEqual(CommandOutcome.cancelled, cancelled.outcome);
}

test "private fixture serializes writes conflicts reloads and bounded speech actions" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var cwd_buffer: [4096]u8 = undefined;
    const cwd = std.c.getcwd(&cwd_buffer, cwd_buffer.len) orelse return error.GetCwdFailed;
    const cwd_text = std.mem.sliceTo(cwd, 0);
    const root = try std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd_text, tmp.sub_path });
    defer allocator.free(root);
    const xdg = try std.fmt.allocPrint(allocator, "{s}/xdg", .{root});
    defer allocator.free(xdg);
    const config_dir = try std.fmt.allocPrint(allocator, "{s}/speech-dispatcher", .{xdg});
    defer allocator.free(config_dir);
    const user_config = try std.fmt.allocPrint(allocator, "{s}/speechd.conf", .{config_dir});
    defer allocator.free(user_config);
    const system_dir = try std.fmt.allocPrint(allocator, "{s}/system", .{root});
    defer allocator.free(system_dir);
    const system_config = try std.fmt.allocPrint(allocator, "{s}/speechd.conf", .{system_dir});
    defer allocator.free(system_config);
    const bin_dir = try std.fmt.allocPrint(allocator, "{s}/bin", .{root});
    defer allocator.free(bin_dir);
    const dispatcher_exe = try std.fmt.allocPrint(allocator, "{s}/speech-dispatcher", .{bin_dir});
    defer allocator.free(dispatcher_exe);
    const say_exe = try std.fmt.allocPrint(allocator, "{s}/spd-say", .{bin_dir});
    defer allocator.free(say_exe);
    try std.Io.Dir.cwd().createDirPath(io, system_dir);
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);
    const original = "# keep\r\nDefaultRate 10 # rate\r\nUnknown \xff\x00keep\r\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = system_config, .data = original });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dispatcher_exe, .data = "" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = say_exe, .data = "" });
    try fixtureChmod(allocator, dispatcher_exe, 0o755);
    try fixtureChmod(allocator, say_exe, 0o755);

    var fake: FakeSpeechRunner = .{};
    var service = try Service.init(allocator, .{
        .environment = .{ .xdg_config_home = xdg, .home = root },
        .system_config_path = system_config,
        .path_env = "",
        .executables = .{ .speech_dispatcher = dispatcher_exe, .spd_say = say_exe },
        .runner = .{ .context = &fake, .run_fn = FakeSpeechRunner.run },
    });
    defer service.deinit();
    try service.start();
    try pumpUntilIdle(&service);
    const initial = service.snapshot() orelse return error.MissingSnapshot;
    try std.testing.expect(initial.available);
    try std.testing.expectEqual(SourceKind.system_read_only, initial.source_kind);
    try std.testing.expect(initial.isReadOnly());
    try std.testing.expect(!initial.user_exists);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    const initial_revision = initial.revision;

    const missing_dispatcher = try std.fmt.allocPrint(allocator, "{s}/missing/speech-dispatcher", .{root});
    defer allocator.free(missing_dispatcher);
    const missing_say = try std.fmt.allocPrint(allocator, "{s}/missing/spd-say", .{root});
    defer allocator.free(missing_say);
    var missing_fake: FakeSpeechRunner = .{};
    var missing_service = try Service.init(allocator, .{
        .environment = .{ .xdg_config_home = xdg, .home = root },
        .system_config_path = system_config,
        .path_env = "",
        .executables = .{ .speech_dispatcher = missing_dispatcher, .spd_say = missing_say },
        .runner = .{ .context = &missing_fake, .run_fn = FakeSpeechRunner.run },
    });
    defer missing_service.deinit();
    try missing_service.start();
    try pumpUntilIdle(&missing_service);
    const unavailable = missing_service.snapshot() orelse return error.MissingSnapshot;
    try std.testing.expect(!unavailable.available);
    try std.testing.expect(unavailable.install_hint != null);
    try std.testing.expectEqual(@as(usize, 0), missing_fake.calls);
    try std.testing.expectError(error.Unavailable, missing_service.set(&.{.{ .directive = .DefaultRate, .value = .{ .number = 1 } }}));

    try service.set(&.{.{ .directive = .DefaultRate, .value = .{ .number = 20 } }});
    try pumpUntilIdle(&service);
    const written = service.snapshot() orelse return error.MissingSnapshot;
    const good_revision = written.revision;

    try std.testing.expect(!good_revision.eql(initial_revision));
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), fake.reloads);
    try std.testing.expectEqual(@as(u16, 0o600), try fixtureMode(allocator, user_config));
    const updated_bytes = try std.Io.Dir.cwd().readFileAlloc(io, user_config, allocator, .limited(4096));
    defer allocator.free(updated_bytes);
    try std.testing.expect(std.mem.indexOf(u8, updated_bytes, "DefaultRate 20 # rate") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated_bytes, "# keep\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated_bytes, "Unknown \xff\x00keep") != null);
    const fallback_bytes = try std.Io.Dir.cwd().readFileAlloc(io, system_config, allocator, .limited(4096));
    defer allocator.free(fallback_bytes);
    try std.testing.expectEqualStrings(original, fallback_bytes);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = user_config, .data = "DefaultRate 99\n" });
    try service.set(&.{.{ .directive = .DefaultRate, .value = .{ .number = 30 } }});
    try pumpUntilIdle(&service);
    try std.testing.expect(service.reloadRequired());
    try std.testing.expectEqual(FailureCode.config_conflict, service.failure().?.code);
    try std.testing.expect(service.snapshot().?.revision.eql(good_revision));
    try service.reload();
    try pumpUntilIdle(&service);
    try std.testing.expect(!service.reloadRequired());
    try std.testing.expectEqualStrings("DefaultRate 99\n", service.snapshot().?.source());

    fake.active = true;
    try service.set(&.{.{ .directive = .DefaultRate, .value = .{ .number = 40 } }});
    try pumpUntilIdle(&service);
    try std.testing.expectEqual(@as(usize, 1), fake.reloads);
    try std.testing.expect(!service.reloadRequired());
    try std.testing.expect(service.failure() == null);

    try service.queryModules();
    try pumpUntilIdle(&service);
    try std.testing.expectEqualStrings("espeak-ng\npiper\n", service.lastQuery().?.result.stdout);
    try service.queryLanguages();
    try pumpUntilIdle(&service);
    try std.testing.expectEqualStrings("en-US\nde\n", service.lastQuery().?.result.stdout);
    try service.testSpeech();
    try pumpUntilIdle(&service);
    try std.testing.expect(fake.saw_test);
    try std.testing.expect(service.lastTest().?.success());

    const target = try std.fmt.allocPrint(allocator, "{s}/target.conf", .{root});
    defer allocator.free(target);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target, .data = "DefaultRate 1\n" });
    const target_z = try allocator.dupeSentinel(u8, target, 0);
    defer allocator.free(target_z);
    const config_z = try allocator.dupeSentinel(u8, user_config, 0);
    defer allocator.free(config_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.unlink(config_z));
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(target_z, config_z));
    const before_symlink = service.snapshot().?.revision;
    try service.reload();
    try pumpUntilIdle(&service);
    try std.testing.expectEqual(FailureCode.symlink_rejected, service.failure().?.code);
    try std.testing.expect(service.snapshot().?.revision.eql(before_symlink));

    const config_dir_z = try allocator.dupeSentinel(u8, config_dir, 0);
    defer allocator.free(config_dir_z);
    const real_config = try std.fmt.allocPrint(allocator, "{s}/real-config", .{root});
    defer allocator.free(real_config);
    try std.Io.Dir.cwd().createDirPath(io, real_config);
    const real_config_z = try allocator.dupeSentinel(u8, real_config, 0);
    defer allocator.free(real_config_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.unlink(config_z));
    try std.testing.expectEqual(@as(c_int, 0), std.c.rmdir(config_dir_z));
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(real_config_z, config_dir_z));
    const before_parent_symlink = service.snapshot().?.revision;
    try service.reload();
    try pumpUntilIdle(&service);

    try std.testing.expectEqual(FailureCode.symlink_rejected, service.failure().?.code);
    try std.testing.expect(service.snapshot().?.revision.eql(before_parent_symlink));
}
