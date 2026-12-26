//! Local account inventory and management through AccountsService. Discovery
//! is presentation only: the daemon's polkit policy authorizes every mutation
//! and the session's authentication agent presents the conversation. Settings
//! never authenticates anyone and never stores credentials. When the daemon is
//! absent the list degrades to a read-only /etc/passwd inventory.
const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const peer = @import("dbus_peer.zig");
const local = @import("../greeter/local_accounts.zig");
const log = std.log.scoped(.services);
const a = std.heap.c_allocator;

const accounts_name = "org.freedesktop.Accounts";
const accounts_root = "/org/freedesktop/Accounts";
const accounts_if = "org.freedesktop.Accounts";
const user_if = "org.freedesktop.Accounts.User";
const props_if = "org.freedesktop.DBus.Properties";
const login1_name = "org.freedesktop.login1";
const login1_root = "/org/freedesktop/login1";
const login1_if = "org.freedesktop.login1.Manager";
const max_users = 256;
const max_name = 256;
const daemon_unit = "accounts-daemon.service";
/// Events are coalesced into one reload, and automatic reloads are spaced
/// out so signal or owner churn cannot spin the main loop.
const reload_coalesce = 150 * std.time.us_per_ms;
const reload_cooldown = 250 * std.time.us_per_ms;
const unit_check_interval = 10 * std.time.us_per_s;

const FileStamp = struct {
    mtime_us: i64 = 0,
    size: u64 = 0,
    exists: bool = false,

    fn eql(self: FileStamp, other: FileStamp) bool {
        return self.exists == other.exists and (!self.exists or (self.mtime_us == other.mtime_us and self.size == other.size));
    }
};

pub const AccountType = enum { standard, administrator };

pub const User = struct {
    path: peer.Text(256) = .{},
    username: peer.Text(256) = .{},
    real_name: peer.Text(256) = .{},
    icon_file: peer.Text(512) = .{},
    uid: u64 = 0,
    account_type: AccountType = .standard,
    password_mode: u32 = 0,
    locked: bool = false,
    logged_in: bool = false,
    is_self: bool = false,
};

pub const Source = enum { none, accounts, passwd };

/// Upper bits carry the load generation so late replies from an obsolete
/// enumeration can never mutate the current staging list.
fn loadToken(generation: u64, index: u64) u64 {
    return (generation << 32) | index;
}

fn tokenGeneration(token: u64) u64 {
    return token >> 32;
}

/// One asynchronous helper run (unit state read or privileged enable). The
/// owner is detached on stop so a late reply never touches a freed service;
/// the reply still releases the application hold taken at spawn.
const Command = struct {
    owner: ?*Service,
    app: *gio.Application,
    cancel: *gio.Cancellable,
    fn destroy(self: *Command) void {
        self.cancel.unref();
        a.destroy(self);
    }
};

pub const Service = struct {
    app: *gio.Application,
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
    /// Mutations are allowed only while the session is unlocked.
    enabled: bool = true,
    peer: peer.Peer = undefined,
    logind: peer.Peer = undefined,
    arena: std.heap.ArenaAllocator = .init(a),
    users: []User = &.{},
    source: Source = .none,
    err: ?[:0]const u8 = null,
    busy: bool = false,
    loading: bool = false,
    pending: usize = 0,
    reload_timer: c_uint = 0,
    /// A reload was asked for while one was under way or cooling down.
    reload_wanted: bool = false,
    /// Earliest monotonic time for the next automatic reload.
    reload_after: i64 = 0,
    /// Earliest monotonic time to spawn another unit-state check.
    unit_check_after: i64 = 0,
    /// Last seen files backing the passwd fallback, to avoid rereading them.
    passwd_stamp: FileStamp = .{},
    defs_stamp: FileStamp = .{},
    passwd_cached: bool = false,
    started: bool = false,
    generation: u64 = 0,
    staging: std.ArrayList(User) = .empty,
    staging_paths: std.ArrayList(peer.Text(256)) = .empty,
    create_password: ?[:0]u8 = null,
    create_at_login: bool = false,
    create_path: peer.Text(256) = .{},
    /// The daemon's unit is installed but not running: the page offers to
    /// enable and start it. Never set while the daemon owns its bus name.
    daemon_off: bool = false,
    enabling: bool = false,
    unit_command: ?*Command = null,
    enable_command: ?*Command = null,

    pub fn start(self: *Service) void {
        if (self.started) return;
        self.started = true;
        self.reload_wanted = false;
        self.reload_after = 0;
        self.unit_check_after = 0;
        self.passwd_cached = false;
        self.passwd_stamp = .{};
        self.defs_stamp = .{};
        self.peer = .{
            .app = self.app,
            .context = self,
            .changed = peerChanged,
            .name = accounts_name,
            .root = accounts_root,
            .managed = false,
            .signal_received = signalReceived,
        };
        self.logind = .{
            .app = self.app,
            .context = self,
            .changed = logindChanged,
            .name = login1_name,
            .root = login1_root,
            .managed = false,
        };
        self.peer.start();
        self.logind.start();
        self.reload();
    }

    pub fn stop(self: *Service) void {
        if (!self.started) return;
        self.started = false;
        if (self.reload_timer != 0) _ = glib.Source.remove(self.reload_timer);
        self.reload_timer = 0;
        self.reload_wanted = false;
        self.reload_after = 0;
        self.unit_check_after = 0;
        self.passwd_cached = false;
        self.passwd_stamp = .{};
        self.defs_stamp = .{};
        if (self.unit_command) |command| {
            command.owner = null;
            command.cancel.cancel();
            self.unit_command = null;
        }
        if (self.enable_command) |command| {
            command.owner = null;
            command.cancel.cancel();
            self.enable_command = null;
        }
        self.daemon_off = false;
        self.enabling = false;
        self.peer.stop();
        self.logind.stop();
        self.staging.deinit(a);
        self.staging_paths.deinit(a);
        if (self.create_password) |pw| std.crypto.secureZero(u8, pw);
        self.create_password = null;
        _ = self.arena.reset(.free_all);
        self.users = &.{};
        self.source = .none;
        self.pending = 0;
        self.loading = false;
        self.busy = false;
    }

    pub fn find(self: *const Service, username: []const u8) ?*const User {
        for (self.users) |*user| if (std.mem.eql(u8, user.username.slice(), username)) return user;
        return null;
    }

    pub fn selfUser(self: *const Service) ?*const User {
        for (self.users) |*user| if (user.is_self) return user;
        return null;
    }

    pub fn administrators(self: *const Service) usize {
        var count: usize = 0;
        for (self.users) |user| {
            if (user.account_type == .administrator and !user.locked) count += 1;
        }
        return count;
    }

    /// Read-only inventory; also the entry point for the Retry action.
    pub fn reload(self: *Service) void {
        if (!self.started) return;
        // An explicit request skips the coalescing timer and cooldown.
        self.reload_after = 0;
        self.unit_check_after = 0;
        self.reload_wanted = false;
        if (self.reload_timer != 0) {
            _ = glib.Source.remove(self.reload_timer);
            self.reload_timer = 0;
        }
        self.startReload();
    }

    fn startReload(self: *Service) void {
        if (!self.started) return;
        if (self.loading) {
            self.reload_wanted = true;
            return;
        }
        const now = glib.getMonotonicTime();
        if (now < self.reload_after) {
            self.reload_wanted = true;
            self.scheduleReload();
            return;
        }
        self.reload_after = now + reload_cooldown;
        self.reload_wanted = false;
        if (self.peer.owner.len == 0) {
            self.passwdFallback();
            self.checkUnit();
            return;
        }
        self.daemon_off = false;
        self.generation += 1;
        self.loading = true;
        self.peer.call(loadToken(self.generation, 0), accounts_root, accounts_if, "ListCachedUsers", null, "(ao)", 5000, listed) catch {
            self.loading = false;
            self.passwdFallback();
        };
    }

    fn scheduleReload(self: *Service) void {
        if (!self.started) return;
        self.reload_wanted = true;
        if (self.reload_timer != 0) return;
        const now = glib.getMonotonicTime();
        self.reload_timer = glib.timeoutAdd(delayMs(@max(reload_coalesce, self.reload_after - now)), reloadTick, self);
    }

    fn reloadTick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Service = @ptrCast(@alignCast(data.?));
        self.reload_timer = 0;
        if (!self.started) return 0;
        self.reload_wanted = false;
        self.startReload();
        return 0;
    }

    fn reloadFinished(self: *Service) void {
        if (self.reload_wanted) self.scheduleReload();
    }

    fn peerChanged(context: *anyopaque, cleared: bool) void {
        const self: *Service = @ptrCast(@alignCast(context));
        if (cleared) {
            // Owner or subscription reset: invalidate in-flight replies and
            // coalesce what may be several owner transitions into one reload.
            self.generation += 1;
            self.pending = 0;
            self.loading = false;
            self.unit_check_after = 0;
            self.reload_wanted = false;
            self.scheduleReload();
            return;
        }
        if (self.peer.owner.len != 0) self.scheduleReload();
    }

    fn logindChanged(context: *anyopaque, cleared: bool) void {
        const self: *Service = @ptrCast(@alignCast(context));
        _ = cleared;
        if (self.logind.owner.len != 0 and self.source == .accounts) self.refreshSessions();
    }

    fn signalReceived(context: *anyopaque, _: []const u8, _: []const u8, _: []const u8, _: *glib.Variant) void {
        const self: *Service = @ptrCast(@alignCast(context));
        self.scheduleReload();
    }

    fn listed(context: *anyopaque, token: u64, result: ?*glib.Variant, err: ?[]const u8) void {
        const self: *Service = @ptrCast(@alignCast(context));
        if (tokenGeneration(token) != self.generation) return;
        const value = result orelse {
            _ = err;
            self.loading = false;
            self.passwdFallback();
            return;
        };
        if (!peer.is(value, "(ao)")) {
            self.loading = false;
            self.passwdFallback();
            return;
        }
        const list = value.getChildValue(0);
        defer list.unref();
        if (list.nChildren() > max_users) {
            self.loading = false;
            self.err = "Too many accounts to list.";
            self.changed(self.context);
            self.reloadFinished();
            return;
        }
        self.staging.clearRetainingCapacity();
        self.staging_paths.clearRetainingCapacity();
        self.pending = 0;
        for (0..list.nChildren()) |i| {
            const item = list.getChildValue(i);
            defer item.unref();
            if (!peer.is(item, "o")) continue;
            const path = std.mem.span(item.getString(null));
            if (path.len == 0 or path.len > 256) continue;
            var slot: peer.Text(256) = .{};
            slot.set(path);
            self.staging_paths.append(a, slot) catch continue;
            self.staging.append(a, .{}) catch {
                _ = self.staging_paths.pop();
                continue;
            };
            const args = [_]*glib.Variant{glib.Variant.newString(user_if)};
            const params = glib.Variant.newTuple(&args, args.len);
            self.pending += 1;
            self.peer.call(loadToken(self.generation, i + 1), slot.z(), props_if, "GetAll", params, "(a{sv})", 2000, propsDone) catch {
                self.pending -= 1;
                _ = self.staging.pop();
                _ = self.staging_paths.pop();
            };
        }
        if (self.pending == 0) self.commit();
    }

    fn propsDone(context: *anyopaque, token: u64, result: ?*glib.Variant, _: ?[]const u8) void {
        const self: *Service = @ptrCast(@alignCast(context));
        if (tokenGeneration(token) != self.generation) return;
        const index: usize = @intCast(token & 0xffff_ffff);
        if (index >= 1 and index - 1 < self.staging.items.len) {
            if (result) |value| {
                if (peer.is(value, "(a{sv})")) {
                    const dict = value.getChildValue(0);
                    defer dict.unref();
                    const user = &self.staging.items[index - 1];
                    user.path = self.staging_paths.items[index - 1];
                    user.username.set(peer.string(dict, "UserName", "s").slice());
                    user.real_name.set(peer.string(dict, "RealName", "s").slice());
                    user.icon_file = peer.string(dict, "IconFile", "s");
                    user.uid = blk: {
                        const child = peer.lookup(dict, "Uid", "t") orelse break :blk 0;
                        defer child.unref();
                        break :blk child.getUint64();
                    };
                    user.account_type = blk: {
                        const child = peer.lookup(dict, "AccountType", "i") orelse break :blk .standard;
                        defer child.unref();
                        break :blk if (child.getInt32() == 1) .administrator else .standard;
                    };
                    user.password_mode = peer.number(dict, "PasswordMode");
                    user.locked = peer.boolean(dict, "Locked");
                    user.is_self = user.uid != 0 and user.uid == @as(u64, std.os.linux.getuid());
                    if (peer.boolean(dict, "SystemAccount")) user.username.len = 0;
                }
            }
        }
        if (self.pending > 0) self.pending -= 1;
        if (self.pending == 0) self.commit();
    }

    fn commit(self: *Service) void {
        self.loading = false;
        const same = self.source == .accounts and self.err == null and self.stagedMatches();
        if (!same) {
            _ = self.arena.reset(.retain_capacity);
            const alloc = self.arena.allocator();
            var users: std.ArrayList(User) = .empty;
            for (self.staging.items) |user| {
                if (user.username.len == 0) continue;
                users.append(alloc, user) catch continue;
            }
            self.users = users.toOwnedSlice(alloc) catch &.{};
            self.source = .accounts;
            self.err = null;
            self.refreshSessions();
            self.changed(self.context);
        }
        self.reloadFinished();
    }

    fn stagedMatches(self: *const Service) bool {
        var count: usize = 0;
        for (self.staging.items) |user| {
            if (user.username.len == 0) continue;
            if (count >= self.users.len or !sameUser(user, self.users[count])) return false;
            count += 1;
        }
        return count == self.users.len;
    }

    fn refreshSessions(self: *Service) void {
        if (self.logind.owner.len == 0) return;
        self.logind.call(loadToken(self.generation, 0), login1_root, login1_if, "ListSessions", null, "(a(susso))", 2000, sessionsDone) catch {};
    }

    fn sessionsDone(context: *anyopaque, token: u64, result: ?*glib.Variant, _: ?[]const u8) void {
        const self: *Service = @ptrCast(@alignCast(context));
        if (tokenGeneration(token) != self.generation) return;
        const value = result orelse return;
        if (!peer.is(value, "(a(susso))")) return;
        const list = value.getChildValue(0);
        defer list.unref();
        if (list.nChildren() > max_users) return;
        var changed = false;
        for (self.users) |*user| if (user.logged_in) {
            user.logged_in = false;
            changed = true;
        };
        for (0..list.nChildren()) |i| {
            const session = list.getChildValue(i);
            defer session.unref();
            if (session.nChildren() < 3) continue;
            const name = session.getChildValue(2);
            defer name.unref();
            if (!peer.is(name, "s")) continue;
            const username = std.mem.span(name.getString(null));
            for (self.users) |*user| if (std.mem.eql(u8, user.username.slice(), username)) {
                if (!user.logged_in) {
                    user.logged_in = true;
                    changed = true;
                }
            };
        }
        if (changed) self.changed(self.context);
    }

    fn passwdFallback(self: *Service) void {
        const passwd_path = blk: {
            if (@import("build_options").test_hooks) {
                if (glib.getenv("PEARL_TEST_ACCOUNTS_PASSWD")) |path| break :blk std.mem.span(path);
            }
            break :blk "/etc/passwd";
        };
        const passwd_stamp = fileStamp(passwd_path);
        const defs_stamp = fileStamp("/etc/login.defs");
        if (self.passwd_cached and self.source == .passwd and self.err == null and
            self.passwd_stamp.eql(passwd_stamp) and self.defs_stamp.eql(defs_stamp))
        {
            self.reloadFinished();
            return;
        }
        var next_arena = std.heap.ArenaAllocator.init(a);
        const alloc = next_arena.allocator();
        var threaded: std.Io.Threaded = .init_single_threaded;
        const io = threaded.io();
        const passwd = std.Io.Dir.cwd().readFileAlloc(io, passwd_path, alloc, .limited(1024 * 1024)) catch {
            next_arena.deinit();
            self.fallbackUnavailable();
            return;
        };
        const definitions = std.Io.Dir.cwd().readFileAlloc(io, "/etc/login.defs", alloc, .limited(65536)) catch "";
        const accounts = local.parse(alloc, passwd, definitions) catch {
            next_arena.deinit();
            self.fallbackUnavailable();
            return;
        };
        var users: std.ArrayList(User) = .empty;
        const me = std.mem.span(glib.getUserName());
        for (accounts) |account| {
            var user: User = .{};
            user.username.set(account.username);
            user.real_name.set(account.label);
            user.is_self = std.mem.eql(u8, account.username, me);
            users.append(alloc, user) catch continue;
        }
        const next_users: []User = users.toOwnedSlice(alloc) catch &.{};
        const same = self.source == .passwd and self.err == null and sameUsers(self.users, next_users);
        if (same) {
            next_arena.deinit();
        } else {
            self.arena.deinit();
            self.arena = next_arena;
            self.users = next_users;
            self.source = .passwd;
            self.err = null;
            self.changed(self.context);
        }
        self.passwd_stamp = passwd_stamp;
        self.defs_stamp = defs_stamp;
        self.passwd_cached = true;
        self.reloadFinished();
    }

    fn fallbackUnavailable(self: *Service) void {
        const message = "Account service unavailable.";
        const same = self.source == .none and self.users.len == 0 and
            if (self.err) |err| std.mem.eql(u8, err, message) else false;
        if (!same) {
            _ = self.arena.reset(.free_all);
            self.users = &.{};
            self.source = .none;
            self.err = message;
            self.changed(self.context);
        }
        self.passwd_cached = false;
        self.passwd_stamp = .{};
        self.defs_stamp = .{};
        self.reloadFinished();
    }

    /// Read the daemon unit's state without privileges. Only an installed,
    /// stopped unit earns the enable offer; a missing unit cannot be enabled
    /// and a running daemon needs no offer.
    fn checkUnit(self: *Service) void {
        if (!self.started or self.unit_command != null) return;
        const now = glib.getMonotonicTime();
        if (now < self.unit_check_after) return;
        self.unit_check_after = now + unit_check_interval;
        if (@import("build_options").test_hooks) {
            if (glib.getenv("PEARL_TEST_ACCOUNTS_UNIT")) |path| {
                var threaded: std.Io.Threaded = .init_single_threaded;
                const show = std.Io.Dir.cwd().readFileAlloc(threaded.io(), std.mem.span(path), self.arena.allocator(), .limited(4096)) catch "";
                const off = unitOff(show);
                if (off != self.daemon_off) {
                    self.daemon_off = off;
                    self.changed(self.context);
                }
                return;
            }
        }
        const command = a.create(Command) catch {
            self.unit_check_after = 0;
            return;
        };
        command.* = .{ .owner = self, .app = self.app, .cancel = gio.Cancellable.new() };
        var argv = [_:null]?[*:0]const u8{ "/usr/bin/systemctl", "show", daemon_unit, "--property=LoadState,ActiveState" };
        var err: ?*glib.Error = null;
        const process = gio.Subprocess.newv(@ptrCast(&argv), .{ .stdout_pipe = true, .stderr_silence = true }, &err) orelse {
            if (err) |e| e.free();
            command.destroy();
            self.unit_check_after = 0;
            return;
        };
        self.unit_command = command;
        self.app.hold();
        process.communicateUtf8Async(null, command.cancel, unitDone, command);
    }

    fn unitDone(source: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const command: *Command = @ptrCast(@alignCast(data.?));
        const owner = command.owner;
        const process = object.ext.cast(gio.Subprocess, source.?).?;
        var stdout: [*:0]u8 = undefined;
        var err: ?*glib.Error = null;
        const finished = process.communicateUtf8Finish(result, &stdout, null, &err) != 0;
        if (err) |e| e.free();
        const off = finished and unitOff(std.mem.span(stdout));
        if (finished) glib.free(stdout) else process.forceExit();
        process.unref();
        command.app.release();
        command.destroy();
        const self = owner orelse return;
        self.unit_command = null;
        // A daemon that appeared while systemctl ran owns the inventory; the
        // offer belongs only to a daemon that is still absent.
        const wanted = off and self.peer.owner.len == 0;
        if (wanted != self.daemon_off) {
            self.daemon_off = wanted;
            self.changed(self.context);
        }
    }

    /// Enable and start the daemon's unit: the polkit-authorized counterpart
    /// of `sudo systemctl enable --now accounts-daemon.service`, with the
    /// session's authentication agent presenting the conversation.
    pub fn enableDaemon(self: *Service) void {
        if (!self.started or !self.enabled or !self.daemon_off or self.enabling) return;
        const command = a.create(Command) catch return;
        command.* = .{ .owner = self, .app = self.app, .cancel = gio.Cancellable.new() };
        var argv = [_:null]?[*:0]const u8{ "/usr/bin/pkexec", "/usr/bin/systemctl", "enable", "--now", daemon_unit };
        var first_arg: usize = 0;
        if (@import("build_options").test_hooks) {
            if (glib.getenv("PEARL_TEST_ACCOUNTS_ENABLE")) |helper| {
                argv[1] = helper;
                first_arg = 1;
            }
        }
        var err: ?*glib.Error = null;
        const process = gio.Subprocess.newv(@ptrCast(argv[first_arg..].ptr), .{ .stdout_pipe = true, .stderr_pipe = true }, &err) orelse {
            if (err) |e| e.free();
            command.destroy();
            self.err = "The accounts service could not be enabled.";
            self.changed(self.context);
            return;
        };
        self.enable_command = command;
        self.enabling = true;
        self.err = null;
        self.changed(self.context);
        self.app.hold();
        process.communicateUtf8Async(null, command.cancel, enableDone, command);
    }

    fn enableDone(source: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const command: *Command = @ptrCast(@alignCast(data.?));
        const owner = command.owner;
        const process = object.ext.cast(gio.Subprocess, source.?).?;
        var stdout: [*:0]u8 = undefined;
        var stderr: [*:0]u8 = undefined;
        var err: ?*glib.Error = null;
        const finished = process.communicateUtf8Finish(result, &stdout, &stderr, &err) != 0;
        if (err) |e| e.free();
        const code: ?c_int = if (finished and process.getIfExited() != 0) process.getExitStatus() else null;
        if (finished) {
            glib.free(stdout);
            glib.free(stderr);
        } else process.forceExit();
        process.unref();
        command.app.release();
        command.destroy();
        const self = owner orelse return;
        self.enable_command = null;
        self.enabling = false;
        if (code == 0) {
            log.info("event=accounts-daemon-enable result=ok", .{});
            self.daemon_off = false;
            self.err = null;
            self.reload();
        } else if (code == 126 or code == 127) {
            // pkexec reports a dismissed or refused authentication as 126 or 127.
            log.info("event=accounts-daemon-enable result=denied", .{});
            self.err = "Administrator authorization was denied or cancelled.";
        } else {
            log.warn("event=accounts-daemon-enable result=failed code={d}", .{code orelse -1});
            self.err = "The accounts service could not be enabled.";
        }
        self.changed(self.context);
    }

    fn mutable(self: *Service) !void {
        if (!self.enabled) return error.Locked;
        if (self.source != .accounts) return error.Unavailable;
        if (self.busy) return error.Busy;
    }

    fn userPath(self: *Service, username: []const u8) ![:0]const u8 {
        const user = self.find(username) orelse return error.Unavailable;
        if (user.path.len == 0) return error.Unavailable;
        return user.path.z();
    }

    fn beginOp(self: *Service) void {
        self.busy = true;
        self.err = null;
        self.changed(self.context);
    }

    fn opDone(self: *Service, err: ?[]const u8) void {
        self.busy = false;
        self.err = if (err) |remote| mapError(remote) else null;
        self.reload();
        self.changed(self.context);
    }

    pub fn setRealName(self: *Service, username: []const u8, name: []const u8) !void {
        try self.mutable();
        if (name.len == 0 or name.len > max_name) return error.InvalidName;
        const path = try self.userPath(username);
        const alloc = self.arena.allocator();
        const zname = try alloc.dupeSentinel(u8, name, 0);
        self.beginOp();
        self.peer.call(10, path, user_if, "SetRealName", peer.tuple(&.{peer.str(zname)}), "()", 30000, nameDone) catch |err| {
            self.busy = false;
            return err;
        };
    }

    fn nameDone(context: *anyopaque, _: u64, _: ?*glib.Variant, err: ?[]const u8) void {
        const self: *Service = @ptrCast(@alignCast(context));
        self.opDone(err);
    }

    pub fn setIconFile(self: *Service, username: []const u8, path: [:0]const u8) !void {
        try self.mutable();
        const target = try self.userPath(username);
        self.beginOp();
        self.peer.call(11, target, user_if, "SetIconFile", peer.tuple(&.{peer.str(path)}), "()", 30000, nameDone) catch |err| {
            self.busy = false;
            return err;
        };
    }

    pub fn setAccountType(self: *Service, username: []const u8, administrator: bool) !void {
        try self.mutable();
        const user = self.find(username) orelse return error.Unavailable;
        if (!administrator and user.account_type == .administrator and self.administrators() <= 1) return error.LastAdministrator;
        const path = try self.userPath(username);
        self.beginOp();
        self.peer.call(12, path, user_if, "SetAccountType", peer.tuple(&.{glib.Variant.newInt32(if (administrator) 1 else 0)}), "()", 30000, nameDone) catch |err| {
            self.busy = false;
            return err;
        };
    }

    pub fn setLocked(self: *Service, username: []const u8, locked: bool) !void {
        try self.mutable();
        const user = self.find(username) orelse return error.Unavailable;
        if (locked and user.account_type == .administrator and self.administrators() <= 1) return error.LastAdministrator;
        if (locked and user.is_self) return error.SelfLock;
        const path = try self.userPath(username);
        self.beginOp();
        self.peer.call(13, path, user_if, "SetLocked", peer.tuple(&.{glib.Variant.newBoolean(@intFromBool(locked))}), "()", 30000, nameDone) catch |err| {
            self.busy = false;
            return err;
        };
    }

    /// Administrator password reset. The daemon hashes the value; the secret
    /// never enters logs, probes or status text.
    pub fn setPassword(self: *Service, username: []const u8, password: []const u8) !void {
        try self.mutable();
        if (password.len < 8 or password.len > 256) return error.InvalidPassword;
        const path = try self.userPath(username);
        const alloc = self.arena.allocator();
        const zpw = try alloc.dupeSentinel(u8, password, 0);
        defer std.crypto.secureZero(u8, zpw);
        self.beginOp();
        self.peer.call(14, path, user_if, "SetPassword", peer.tuple(&.{ peer.str(zpw), peer.str("") }), "()", 30000, nameDone) catch |err| {
            self.busy = false;
            return err;
        };
    }

    pub const Create = struct {
        username: []const u8,
        real_name: []const u8,
        administrator: bool = false,
        password: ?[]const u8 = null,
        /// PASSWORD_MODE_ACTION: the daemon expires the password so the next
        /// login must change it. Pearl's greeter cannot do that yet; the view
        /// warns before this is chosen.
        password_at_login: bool = false,
    };

    pub fn createUser(self: *Service, request: Create) !void {
        try self.mutable();
        if (!validUsername(request.username)) return error.InvalidUsername;
        if (self.find(request.username) != null) return error.DuplicateUsername;
        if (request.real_name.len == 0 or request.real_name.len > max_name) return error.InvalidName;
        if (request.password) |pw| if (pw.len < 8 or pw.len > 256) return error.InvalidPassword;
        const alloc = self.arena.allocator();
        const zuser = try alloc.dupeSentinel(u8, request.username, 0);
        const zname = try alloc.dupeSentinel(u8, request.real_name, 0);
        self.create_password = if (request.password) |pw| alloc.dupeSentinel(u8, pw, 0) catch null else null;
        self.create_at_login = request.password_at_login;
        self.create_path = .{};
        self.beginOp();
        self.peer.call(15, accounts_root, accounts_if, "CreateUser", peer.tuple(&.{ peer.str(zuser), peer.str(zname), glib.Variant.newInt32(if (request.administrator) 1 else 0) }), "(o)", 30000, created) catch |err| {
            self.busy = false;
            if (self.create_password) |pw| std.crypto.secureZero(u8, pw);
            self.create_password = null;
            return err;
        };
    }

    fn created(context: *anyopaque, _: u64, result: ?*glib.Variant, err: ?[]const u8) void {
        const self: *Service = @ptrCast(@alignCast(context));
        const value = result orelse {
            self.finishCreate(err);
            return;
        };
        if (!peer.is(value, "(o)")) {
            self.finishCreate(err);
            return;
        }
        const path = value.getChildValue(0);
        defer path.unref();
        self.create_path.set(std.mem.span(path.getString(null)));
        if (self.create_password != null) {
            self.peer.call(16, self.create_path.z(), user_if, "SetPassword", peer.tuple(&.{ peer.str(self.create_password.?), peer.str("") }), "()", 30000, createdPassword) catch {
                self.finishCreate(null);
            };
            return;
        }
        if (self.create_at_login) {
            self.setCreateMode();
            return;
        }
        self.finishCreate(null);
    }

    fn setCreateMode(self: *Service) void {
        self.peer.call(17, self.create_path.z(), user_if, "SetPasswordMode", peer.tuple(&.{glib.Variant.newInt32(1)}), "()", 30000, createdMode) catch {
            self.finishCreate(null);
        };
    }

    fn createdPassword(context: *anyopaque, _: u64, _: ?*glib.Variant, err: ?[]const u8) void {
        const self: *Service = @ptrCast(@alignCast(context));
        if (err != null) {
            self.finishCreate(err);
            return;
        }
        // Mode must follow the password: SetPassword resets the mode.
        if (self.create_at_login) {
            self.setCreateMode();
            return;
        }
        self.finishCreate(null);
    }

    fn createdMode(context: *anyopaque, _: u64, _: ?*glib.Variant, err: ?[]const u8) void {
        const self: *Service = @ptrCast(@alignCast(context));
        self.finishCreate(err);
    }

    fn finishCreate(self: *Service, err: ?[]const u8) void {
        if (self.create_password) |pw| {
            std.crypto.secureZero(u8, pw);
            self.create_password = null;
        }
        self.create_at_login = false;
        self.opDone(err);
    }

    pub fn deleteUser(self: *Service, username: []const u8, remove_files: bool) !void {
        try self.mutable();
        const user = self.find(username) orelse return error.Unavailable;
        if (user.is_self) return error.SelfRemove;
        if (user.logged_in) return error.LoggedIn;
        if (user.account_type == .administrator and self.administrators() <= 1) return error.LastAdministrator;
        if (user.uid == 0) return error.Unavailable;
        self.beginOp();
        self.peer.call(18, accounts_root, accounts_if, "DeleteUser", peer.tuple(&.{ glib.Variant.newInt64(@intCast(user.uid)), glib.Variant.newBoolean(@intFromBool(remove_files)) }), "()", 30000, nameDone) catch |err| {
            self.busy = false;
            return err;
        };
    }
};

pub fn validUsername(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    for (name, 0..) |c, i| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_' or c == '-';
        if (!ok) return false;
        if (i == 0 and (c == '-' or (c >= '0' and c <= '9'))) return false;
    }
    return true;
}

/// `systemctl show` output for the daemon unit: the enable offer is made
/// only for a loaded unit that is not running. A missing, masked or broken
/// unit cannot be enabled, and an active one needs no offer.
fn unitOff(show: []const u8) bool {
    var loaded = false;
    var seen_active = false;
    var running = false;
    var lines = std.mem.tokenizeScalar(u8, show, '\n');
    while (lines.next()) |line| {
        const value = std.mem.trim(u8, line, "\r ");
        if (std.mem.startsWith(u8, value, "LoadState=")) {
            loaded = std.mem.eql(u8, value["LoadState=".len..], "loaded");
        } else if (std.mem.startsWith(u8, value, "ActiveState=")) {
            seen_active = true;
            const state = value["ActiveState=".len..];
            running = std.mem.eql(u8, state, "active") or std.mem.eql(u8, state, "activating") or std.mem.eql(u8, state, "reloading");
        }
    }
    return loaded and seen_active and !running;
}

fn mapError(remote: []const u8) [:0]const u8 {
    if (std.mem.indexOf(u8, remote, "AccessDenied") != null or
        std.mem.indexOf(u8, remote, "PermissionDenied") != null or
        std.mem.indexOf(u8, remote, "NotAuthorized") != null or
        std.mem.indexOf(u8, remote, "Cancelled") != null or
        std.mem.indexOf(u8, remote, "Dismissed") != null)
        return "Administrator authorization was denied or cancelled.";
    if (std.mem.indexOf(u8, remote, "org.freedesktop.Accounts.Error") != null)
        return "The accounts service rejected the change.";
    return "The accounts service is unavailable.";
}

fn delayMs(microseconds: i64) c_uint {
    const limit = @as(i64, std.math.maxInt(c_uint)) * std.time.us_per_ms;
    const clamped = @max(@min(microseconds, limit), 0);
    const ms = @divTrunc(clamped + 999, 1000);
    return @intCast(@max(ms, 1));
}

fn fileStamp(path: []const u8) FileStamp {
    var buffer: [512]u8 = undefined;
    const name = std.mem.printSentinel(&buffer, "{s}", .{path}, 0) catch return .{};
    var stat: std.os.linux.Statx = std.mem.zeroes(std.os.linux.Statx);
    if (std.os.linux.statx(std.os.linux.AT.FDCWD, name, 0, .{ .MTIME = true, .SIZE = true }, &stat) != 0) return .{};
    return .{
        .mtime_us = stat.mtime.sec * std.time.us_per_s + @divTrunc(@as(i64, @intCast(stat.mtime.nsec)), std.time.ns_per_us),
        .size = stat.size,
        .exists = true,
    };
}

fn sameUser(left: User, right: User) bool {
    return std.mem.eql(u8, left.path.slice(), right.path.slice()) and
        std.mem.eql(u8, left.username.slice(), right.username.slice()) and
        std.mem.eql(u8, left.real_name.slice(), right.real_name.slice()) and
        std.mem.eql(u8, left.icon_file.slice(), right.icon_file.slice()) and
        left.uid == right.uid and
        left.account_type == right.account_type and
        left.password_mode == right.password_mode and
        left.locked == right.locked and
        left.is_self == right.is_self;
}

fn sameUsers(left: []const User, right: []const User) bool {
    if (left.len != right.len) return false;
    for (left, right) |first, second| if (!sameUser(first, second)) return false;
    return true;
}

test "username validation matches POSIX local account rules" {
    try std.testing.expect(validUsername("zoey"));
    try std.testing.expect(validUsername("_service"));
    try std.testing.expect(validUsername("a-b_2"));
    try std.testing.expect(!validUsername(""));
    try std.testing.expect(!validUsername("Zoey"));
    try std.testing.expect(!validUsername("2cool"));
    try std.testing.expect(!validUsername("-lead"));
    try std.testing.expect(!validUsername("has space"));
    try std.testing.expect(!validUsername("root:x"));
    try std.testing.expect(!validUsername("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
}

test "last administrator and self guards are computed from the inventory" {
    var service: Service = undefined;
    var zoey: User = .{ .account_type = .administrator, .is_self = true, .uid = 1000 };
    zoey.username.set("zoey");
    var mika: User = .{ .account_type = .standard, .uid = 1001 };
    mika.username.set("mika");
    var users = [_]User{ zoey, mika };
    service.users = &users;
    try std.testing.expectEqual(@as(usize, 1), service.administrators());
    try std.testing.expect(service.selfUser() != null);
    try std.testing.expectEqualStrings("zoey", service.selfUser().?.username.slice());
    try std.testing.expect(service.find("mika") != null);
    try std.testing.expect(service.find("nobody") == null);
}

test "load tokens separate generations from indices" {
    try std.testing.expectEqual(@as(u64, 7), tokenGeneration(loadToken(7, 3)));
    try std.testing.expectEqual(@as(u64, 3), loadToken(7, 3) & 0xffff_ffff);
}

test "the enable offer needs a loaded unit that is not running" {
    try std.testing.expect(unitOff("LoadState=loaded\nActiveState=inactive\n"));
    try std.testing.expect(unitOff("LoadState=loaded\nActiveState=failed\n"));
    try std.testing.expect(unitOff("ActiveState=inactive\r\nLoadState=loaded\r\n"));
    try std.testing.expect(!unitOff("LoadState=loaded\nActiveState=active\n"));
    try std.testing.expect(!unitOff("LoadState=loaded\nActiveState=activating\n"));
    try std.testing.expect(!unitOff("LoadState=loaded\nActiveState=reloading\n"));
    try std.testing.expect(!unitOff("LoadState=not-found\nActiveState=inactive\n"));
    try std.testing.expect(!unitOff("LoadState=masked\nActiveState=inactive\n"));
    try std.testing.expect(!unitOff("LoadState=loaded\n"));
    try std.testing.expect(!unitOff(""));
}

test "reload delays round up to whole milliseconds" {
    try std.testing.expectEqual(@as(c_uint, 1), delayMs(0));
    try std.testing.expectEqual(@as(c_uint, 150), delayMs(150 * std.time.us_per_ms));
    try std.testing.expectEqual(@as(c_uint, 151), delayMs(150 * std.time.us_per_ms + 1));
    try std.testing.expectEqual(std.math.maxInt(c_uint), delayMs(std.math.maxInt(i64)));
}

test "unchanged inventories keep the existing list including session state" {
    var first: User = .{ .uid = 1000, .logged_in = true };
    first.username.set("zoey");
    first.real_name.set("Zoey");
    var second: User = .{ .uid = 1000 };
    second.username.set("zoey");
    second.real_name.set("Zoey");
    try std.testing.expect(sameUser(first, second));
    second.real_name.set("Someone else");
    try std.testing.expect(!sameUser(first, second));
    var list_first = [_]User{first};
    var list_second = [_]User{second};
    try std.testing.expect(!sameUsers(&list_first, &list_second));
    list_second[0].real_name.set("Zoey");
    try std.testing.expect(sameUsers(&list_first, &list_second));
    var list_copy = [_]User{first};
    try std.testing.expect(sameUsers(&list_first, &list_copy));
}

test "peer proxy retry backoff is capped and resets" {
    var backoff: peer.Backoff = .{};
    try std.testing.expectEqual(@as(c_uint, 1000), backoff.next());
    try std.testing.expectEqual(@as(c_uint, 2000), backoff.next());
    try std.testing.expectEqual(@as(c_uint, 4000), backoff.next());
    try std.testing.expectEqual(@as(c_uint, 8000), backoff.next());
    try std.testing.expectEqual(@as(c_uint, 16000), backoff.next());
    try std.testing.expectEqual(@as(c_uint, 30000), backoff.next());
    try std.testing.expectEqual(@as(c_uint, 30000), backoff.next());
    backoff.reset();
    try std.testing.expectEqual(@as(c_uint, 1000), backoff.next());
}

test "file stamps compare identity and existence" {
    try std.testing.expect((FileStamp{}).eql(.{}));
    const stamp: FileStamp = .{ .exists = true, .mtime_us = 10, .size = 4 };
    try std.testing.expect(stamp.eql(stamp));
    try std.testing.expect(!stamp.eql(.{ .exists = true, .mtime_us = 11, .size = 4 }));
    try std.testing.expect(!stamp.eql(.{ .exists = true, .mtime_us = 10, .size = 5 }));
    try std.testing.expect(!stamp.eql(.{}));
}
