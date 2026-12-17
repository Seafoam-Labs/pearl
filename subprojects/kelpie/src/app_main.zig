//! kelpie - standalone libpearl GTK4 support client.
//!
//! Bootstraps GTK4 + libpearl, selects the dark/light palette from GTK settings
//! and the XDG appearance portal (live), and binds the D-Bus daemon client to
//! the GTK-free view-model and chat window.

const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const pearl = @import("libpearl");
const wire = @import("wire");
const dbus_client = @import("dbus_client");
const build_options = @import("build_options");
const i18n = @import("app/i18n.zig");
const view_model = @import("app/view_model.zig");
const chat_window = @import("app/chat_window.zig");
const ui = @import("app/ui.zig");
const prefs_mod = @import("app/prefs.zig");
const variant = @import("app/variant.zig");

const allocator = std.heap.c_allocator;

fn printLine(comptime fmt: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buffer, fmt, args, 0) catch return;
    glib.print("%s", text.ptr);
}

const SelectionSnapshot = struct {
    buf: [wire.chat_id_len]u8 = undefined,
    len: usize = 0,
};

fn captureSelection(state: *const view_model.State) SelectionSnapshot {
    var snapshot: SelectionSnapshot = .{};
    if (state.selected_chat_id) |selected| {
        snapshot.len = @min(selected.len, snapshot.buf.len);
        @memcpy(snapshot.buf[0..snapshot.len], selected[0..snapshot.len]);
    }
    return snapshot;
}

fn selectionChanged(self: *App, snapshot: SelectionSnapshot) bool {
    const current = self.vm.state.selected_chat_id orelse "";
    return current.len != snapshot.len or !std.mem.eql(u8, current, snapshot.buf[0..snapshot.len]);
}

const App = struct {
    gtk_app: *gtk.Application,
    style: *pearl.Style,
    io: std.Io,
    vm: view_model.ViewModel,
    client: dbus_client.Client,
    window: ?*chat_window.ChatWindow = null,
    shutting_down: bool = false,
    prefs_path: ?[]u8 = null,
    cache_path: ?[]u8 = null,
    prefs: prefs_mod.Prefs = .{},
    cache_bytes: u64 = 0,

    // Appearance
    settings: ?*gtk.Settings = null,
    settings_signal: c_ulong = 0,
    portal_conn: ?*gio.DBusConnection = null,
    portal_subscription: c_uint = 0,
    portal_watch: c_uint = 0,
    portal_scheme: ?u32 = null,

    // Timers
    chats_timer: c_uint = 0,
    messages_timer: c_uint = 0,
    toast_timer: c_uint = 0,
    probe_timer: c_uint = 0,
    rate_timer: c_uint = 0,
    new_chat_timer: c_uint = 0,
    status_timer: c_uint = 0,

    // Call state
    sync_after_token: ?u64 = null,
    last_toast_digest: u64 = 0,

    fn render(self: *App) void {
        if (self.window) |win| win.render(&self.vm.state);
        if (self.vm.state.toast) |text| {
            var hash = std.hash.Wyhash.init(0x746f_6173_7400_0000);
            hash.update(text);
            const digest = hash.final();
            if (digest != self.last_toast_digest) {
                self.last_toast_digest = digest;
                if (self.toast_timer != 0) _ = glib.Source.remove(self.toast_timer);
                self.toast_timer = glib.timeoutAdd(6000, toastTimerFired, self);
            }
        } else {
            self.last_toast_digest = 0;
        }
    }

    fn cancelTimer(timer: *c_uint) void {
        if (timer.* != 0) {
            _ = glib.Source.remove(timer.*);
            timer.* = 0;
        }
    }

    fn handleDaemonUnavailable(self: *App) void {
        cancelTimer(&self.chats_timer);
        cancelTimer(&self.messages_timer);
        cancelTimer(&self.new_chat_timer);
        cancelTimer(&self.status_timer);
        self.vm.daemonUnavailable() catch return;
        self.render();
    }

    fn savePrefs(self: *App) void {
        const path = self.prefs_path orelse return;
        prefs_mod.save(self.io, allocator, path, self.prefs) catch {};
    }

    /// Walk the attachment cache only when the settings page is entered or
    /// refreshed; render() also runs on countdown/poll timers and must not
    /// do filesystem IO.
    fn refreshCacheBytes(self: *App) void {
        const cache_path = self.cache_path orelse "";
        self.cache_bytes = if (cache_path.len != 0)
            prefs_mod.directoryBytes(self.io, allocator, cache_path)
        else
            0;
        if (self.window) |win| win.setCacheBytes(self.cache_bytes);
    }

    // ---------------------------------------------------------- appearance

    fn setupAppearance(self: *App) void {
        self.settings = gtk.Settings.getDefault();
        if (self.settings) |settings| {
            self.settings_signal = gobject.Object.signals.notify.connect(
                settings.as(gobject.Object),
                *App,
                gtkSettingsChanged,
                self,
                .{ .detail = "gtk-application-prefer-dark-theme" },
            );
        }
        self.connectPortal();
        self.applyPalette();
    }

    fn connectPortal(self: *App) void {
        var err: ?*glib.Error = null;
        const conn = gio.busGetSync(.session, null, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        if (err) |e| e.free();
        conn.setExitOnClose(0);
        self.portal_conn = conn;
        self.portal_subscription = conn.signalSubscribe(
            "org.freedesktop.portal.Desktop",
            "org.freedesktop.portal.Settings",
            "SettingChanged",
            "/org/freedesktop/portal/desktop",
            null,
            gio.DBusSignalFlags.flags_none,
            portalSettingChanged,
            self,
            null,
        );
        self.portal_watch = gio.busWatchNameOnConnection(
            conn,
            "org.freedesktop.portal.Desktop",
            .{},
            portalAppeared,
            portalVanished,
            self,
            null,
        );
        self.readPortalScheme();
    }

    fn readPortalScheme(self: *App) void {
        const conn = self.portal_conn orelse return;
        const ns = glib.Variant.newString("org.freedesktop.appearance");
        const key = glib.Variant.newString("color-scheme");
        var children = [_]*glib.Variant{ ns, key };
        const params = glib.Variant.newTuple(&children, 2);
        _ = params.refSink();
        defer params.unref();

        const reply_type = glib.VariantType.new("(v)");
        defer reply_type.free();
        var err: ?*glib.Error = null;
        const reply = conn.callSync(
            "org.freedesktop.portal.Desktop",
            "/org/freedesktop/portal/desktop",
            "org.freedesktop.portal.Settings",
            "Read",
            params,
            reply_type,
            .{ .no_auto_start = true },
            1_000,
            null,
            &err,
        );
        if (err) |e| e.free();
        const reply_v = reply orelse {
            self.portal_scheme = null;
            self.applyPalette();
            return;
        };
        defer reply_v.unref();
        if (reply_v.nChildren() < 1) {
            self.portal_scheme = null;
            self.applyPalette();
            return;
        }
        const wrapped = reply_v.getChildValue(0);
        defer wrapped.unref();
        self.portal_scheme = variant.uint32(wrapped);
        self.applyPalette();
    }

    fn effectiveDark(self: *const App) bool {
        if (self.portal_scheme) |scheme| {
            if (scheme == 1) return true;
            if (scheme == 2) return false;
        }
        if (self.settings) |settings| {
            var dark: c_int = 0;
            settings.as(gobject.Object).get(
                "gtk-application-prefer-dark-theme",
                &dark,
                @as(?*anyopaque, null),
            );
            return dark != 0;
        }
        return true;
    }

    fn applyPalette(self: *App) void {
        if (self.effectiveDark()) {
            self.style.setPalette("pearl-dark", pearl.theme.dark);
        } else {
            self.style.setPalette("pearl-light", pearl.theme.light);
        }
    }

    fn gtkSettingsChanged(_: *gobject.Object, _: *gobject.ParamSpec, self: *App) callconv(.c) void {
        self.applyPalette();
    }

    fn portalAppeared(_: *gio.DBusConnection, _: [*:0]const u8, _: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.readPortalScheme();
    }

    fn portalVanished(_: *gio.DBusConnection, _: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.portal_scheme = null;
        self.applyPalette();
    }

    fn portalSettingChanged(
        _: *gio.DBusConnection,
        _: ?[*:0]const u8,
        _: [*:0]const u8,
        _: [*:0]const u8,
        _: [*:0]const u8,
        params: *glib.Variant,
        data: ?*anyopaque,
    ) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(data.?));
        if (params.nChildren() < 3) return;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const namespace = childString(arena.allocator(), params, 0) orelse return;
        const key = childString(arena.allocator(), params, 1) orelse return;
        if (!std.mem.eql(u8, namespace, "org.freedesktop.appearance") or
            !std.mem.eql(u8, key, "color-scheme")) return;
        const wrapped = params.getChildValue(2);
        defer wrapped.unref();
        self.portal_scheme = variant.uint32(wrapped);
        self.applyPalette();
    }

    fn cleanup(self: *App) void {
        if (self.shutting_down) return;
        self.shutting_down = true;
        cancelTimer(&self.chats_timer);
        cancelTimer(&self.messages_timer);
        cancelTimer(&self.toast_timer);
        cancelTimer(&self.probe_timer);
        cancelTimer(&self.rate_timer);
        cancelTimer(&self.new_chat_timer);
        cancelTimer(&self.status_timer);
        self.client.stop();
        if (self.window) |win| {
            win.destroy();
            self.window = null;
        }
        if (self.prefs_path) |path| allocator.free(path);
        self.prefs_path = null;
        if (self.cache_path) |path| allocator.free(path);
        self.cache_path = null;
        i18n.deinit();
        if (self.portal_conn) |conn| {
            if (self.portal_subscription != 0) conn.signalUnsubscribe(self.portal_subscription);
            if (self.portal_watch != 0) gio.busUnwatchName(self.portal_watch);
            conn.unref();
            self.portal_conn = null;
        }
        if (self.settings) |settings| {
            if (self.settings_signal != 0)
                gobject.signalHandlerDisconnect(settings.as(gobject.Object), self.settings_signal);
        }
        self.vm.deinit();
    }

    // ----------------------------------------------------------- daemon I/O

    fn onAvailability(context: ?*anyopaque, available: bool) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        if (available) {
            cancelTimer(&self.probe_timer);
            self.vm.daemonReady() catch return;
            self.render();
            self.requestStatus();
            self.requestChats();
            if (self.vm.state.selected_chat_id != null) self.loadSelected(true);
        } else {
            self.handleDaemonUnavailable();
        }
    }

    fn onSignal(context: ?*anyopaque, name: []const u8, params: *glib.Variant) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        self.handleSignal(name, params);
    }

    fn handleSignal(self: *App, name: []const u8, params: *glib.Variant) void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();

        if (std.mem.eql(u8, name, "MessageReceived")) {
            if (params.nChildren() < 2) return;
            const chat_id = childString(a, params, 0) orelse return;
            const json = childString(a, params, 1) orelse return;
            const message = wire.parseMessageJson(a, json) catch return;
            if (!std.mem.eql(u8, chat_id, message.chat_id)) return;
            self.vm.messageReceived(message) catch return;
            self.render();
            if (self.vm.state.chats_dirty) self.scheduleChatsReload();
            return;
        }
        if (std.mem.eql(u8, name, "MessagesChanged")) {
            const chat_id = childString(a, params, 0) orelse return;
            self.vm.messagesChanged(chat_id);
            if (self.vm.state.messages_dirty) self.scheduleMessagesReload();
            return;
        }
        if (std.mem.eql(u8, name, "ChatListChanged")) {
            self.vm.chatListChanged();
            self.scheduleChatsReload();
            self.requestStatus();
            return;
        }
        if (std.mem.eql(u8, name, "ChatClosed")) {
            const chat_id = childString(a, params, 0) orelse return;
            const selected_match = if (self.vm.state.selected_chat_id) |selected|
                std.mem.eql(u8, selected, chat_id)
            else
                false;
            self.vm.chatClosed(chat_id) catch return;
            self.render();
            self.scheduleChatsReload();
            if (selected_match) self.scheduleMessagesReload();
            return;
        }
        if (std.mem.eql(u8, name, "ChatRemoved")) {
            if (params.nChildren() < 2) return;
            const chat_id = childString(a, params, 0) orelse return;
            const reason = childString(a, params, 1) orelse return;
            const before = captureSelection(&self.vm.state);
            self.vm.chatRemoved(chat_id, reason) catch return;
            self.render();
            if (selectionChanged(self, before)) {
                if (self.vm.state.selected_chat_id != null) self.loadSelected(true);
            }
            self.scheduleChatsReload();
            return;
        }
        if (std.mem.eql(u8, name, "ConnectionStateChanged")) {
            const state_text = childString(a, params, 0) orelse return;
            const connection = wire.ConnectionState.parse(state_text) orelse return;
            self.vm.connectionChanged(connection) catch return;
            self.render();
            self.requestStatus();
            if (connection == .online) {
                self.scheduleChatsReload();
                if (self.vm.state.selected_chat_id != null) self.scheduleMessagesReload();
            }
            return;
        }
    }

    fn probeAvailability(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.probe_timer = 0;
        if (!self.client.isAvailable() and self.vm.state.daemon != .unavailable) {
            self.handleDaemonUnavailable();
        }
        return 0;
    }

    fn requestStatus(self: *App) void {
        if (!dbus_client.Client.callAsync(
            wire.Status,
            &self.client,
            "GetStatus",
            null,
            dbus_client.default_timeouts.cache_ms,
            0,
            self,
            onStatus,
        )) {
            self.handleDaemonUnavailable();
        }
    }

    fn onStatus(context: ?*anyopaque, _: u64, outcome: dbus_client.Outcome(wire.Status)) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        switch (outcome) {
            .ok => |status| {
                self.vm.statusLoaded(status) catch return;
                if (self.vm.state.screen == .settings) self.refreshCacheBytes();
                self.render();
                if (status.sync.catching_up and self.status_timer == 0) {
                    self.status_timer = glib.timeoutAdd(500, statusTimerFired, self);
                }
            },
            .daemon_error => |info| self.handleCallError(.status, info),
            .transport => |kind| self.handleTransportError(.status, kind),
        }
    }

    fn requestChats(self: *App) void {
        cancelTimer(&self.chats_timer);
        const token = self.vm.beginChatsLoad();
        if (!dbus_client.Client.callAsync(
            wire.ChatListResponse,
            &self.client,
            "ListChats",
            null,
            dbus_client.default_timeouts.cache_ms,
            token,
            self,
            onChats,
        )) {
            self.handleDaemonUnavailable();
        }
    }

    fn onChats(
        context: ?*anyopaque,
        token: u64,
        outcome: dbus_client.Outcome(wire.ChatListResponse),
    ) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        switch (outcome) {
            .ok => |list| {
                const before = captureSelection(&self.vm.state);
                const accepted = self.vm.chatsLoaded(token, list.chats) catch return;
                if (!accepted) return;
                self.render();
                if (selectionChanged(self, before)) {
                    if (self.vm.state.selected_chat_id != null) self.loadSelected(true);
                }
            },
            .daemon_error => |info| self.handleCallError(.list_chats, info),
            .transport => |kind| self.handleTransportError(.list_chats, kind),
        }
    }

    fn scheduleChatsReload(self: *App) void {
        if (self.chats_timer == 0) {
            self.chats_timer = glib.timeoutAdd(view_model.reload_debounce_ms, chatsTimerFired, self);
        }
    }

    fn chatsTimerFired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.chats_timer = 0;
        if (self.client.isAvailable()) self.requestChats();
        return 0;
    }

    fn scheduleMessagesReload(self: *App) void {
        if (self.messages_timer == 0) {
            self.messages_timer = glib.timeoutAdd(view_model.reload_debounce_ms, messagesTimerFired, self);
        }
    }

    fn messagesTimerFired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.messages_timer = 0;
        if (self.vm.state.selected_chat_id != null) self.loadSelected(false);
        return 0;
    }

    fn loadSelected(self: *App, sync_after: bool) void {
        cancelTimer(&self.messages_timer);
        const token = self.vm.beginMessagesLoad() orelse {
            self.render();
            return;
        };
        const chat_id = self.vm.state.selected_chat_id orelse return;
        const chat_v = stringVariant(chat_id) orelse return;
        const after_v = glib.Variant.newString("");
        const limit_v = glib.Variant.newUint32(0);
        var children = [_]*glib.Variant{ chat_v, after_v, limit_v };
        const params = glib.Variant.newTuple(&children, 3);
        self.sync_after_token = if (sync_after) token else null;
        if (!dbus_client.Client.callAsync(
            wire.MessagesResult,
            &self.client,
            "GetMessages",
            params,
            dbus_client.default_timeouts.cache_ms,
            token,
            self,
            onMessages,
        )) {
            discardParams(params);
            self.handleDaemonUnavailable();
        }
    }

    fn onMessages(context: ?*anyopaque, token: u64, outcome: dbus_client.Outcome(wire.MessagesResult)) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        switch (outcome) {
            .ok => |result| {
                const chat_id = self.vm.state.selected_chat_id orelse return;
                const accepted = self.vm.messagesLoaded(chat_id, token, result.messages) catch return;
                if (!accepted) return;
                self.render();
                if (self.sync_after_token == token) {
                    self.sync_after_token = null;
                    const connection = view_model.effectiveConnectionState(&self.vm.state);
                    if (connection != null and connection.? == .online) {
                        if (self.vm.state.selected_chat_id) |selected|
                            self.requestSyncChat(selected, token);
                    }
                }
            },
            .daemon_error => |info| self.handleCallError(.get_messages, info),
            .transport => |kind| self.handleTransportError(.get_messages, kind),
        }
    }

    fn requestSyncChat(self: *App, chat_id: []const u8, token: u64) void {
        const chat_v = stringVariant(chat_id) orelse return;
        var children = [_]*glib.Variant{chat_v};
        const params = glib.Variant.newTuple(&children, 1);
        if (!dbus_client.Client.callAsync(
            wire.SyncChatResult,
            &self.client,
            "SyncChat",
            params,
            dbus_client.default_timeouts.network_ms,
            token,
            self,
            onSyncChat,
        )) {
            discardParams(params);
            self.handleDaemonUnavailable();
        }
    }

    fn onSyncChat(context: ?*anyopaque, token: u64, outcome: dbus_client.Outcome(wire.SyncChatResult)) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        switch (outcome) {
            .ok => |result| {
                if (token != self.vm.messages_generation) return;
                const selected = self.vm.state.selected_chat_id orelse return;
                if (!std.mem.eql(u8, selected, result.chat.chat_id)) return;
                self.vm.callSucceeded(.sync_chat) catch return;
                self.render();
                if (result.new_messages != 0) self.scheduleMessagesReload();
            },
            .daemon_error => |info| self.handleCallError(.sync_chat, info),
            .transport => |kind| self.handleTransportError(.sync_chat, kind),
        }
    }

    fn requestOpenChat(self: *App) void {
        if (!view_model.ViewModel.canOpenNewChat(&self.vm.state)) {
            self.render();
            return;
        }
        self.vm.startOpenChat() catch return;
        cancelTimer(&self.new_chat_timer);
        self.render();

        const subject_v = stringVariant(self.vm.state.new_chat.subject) orelse {
            self.handleCallError(.open_chat, .{ .code = "DB_ERROR", .message = "Out of memory." });
            return;
        };
        const body_v = stringVariant(self.vm.state.new_chat.body) orelse {
            _ = subject_v.refSink();
            subject_v.unref();
            self.handleCallError(.open_chat, .{ .code = "DB_ERROR", .message = "Out of memory." });
            return;
        };
        const include_v = glib.Variant.newBoolean(@intFromBool(self.vm.state.new_chat.include_system_info));
        var children = [_]*glib.Variant{ subject_v, body_v, include_v };
        const params = glib.Variant.newTuple(&children, 3);
        if (!dbus_client.Client.callAsync(
            wire.OpenChatResult,
            &self.client,
            "OpenChat",
            params,
            dbus_client.default_timeouts.network_ms,
            0,
            self,
            onOpenChatDone,
        )) {
            discardParams(params);
            self.handleDaemonUnavailable();
        }
    }

    fn onOpenChatDone(context: ?*anyopaque, _: u64, outcome: dbus_client.Outcome(wire.OpenChatResult)) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        switch (outcome) {
            .ok => |result| {
                const before = captureSelection(&self.vm.state);
                self.vm.openChatSucceeded(result.chat, result.message) catch return;
                if (!self.prefs.notice_acknowledged) {
                    self.prefs.notice_acknowledged = true;
                    self.savePrefs();
                }
                self.render();
                if (selectionChanged(self, before)) {
                    if (self.vm.state.selected_chat_id != null) self.loadSelected(true);
                }
                self.scheduleChatsReload();
                self.requestStatus();
            },
            .daemon_error => |info| self.handleCallError(.open_chat, info),
            .transport => |kind| self.handleTransportError(.open_chat, kind),
        }
    }

    fn requestRefresh(self: *App) void {
        if (!dbus_client.Client.callAsync(
            wire.EmptyResult,
            &self.client,
            "Refresh",
            null,
            dbus_client.default_timeouts.cache_ms,
            0,
            self,
            onRefreshDone,
        )) {
            self.handleDaemonUnavailable();
        }
    }

    fn onRefreshDone(context: ?*anyopaque, _: u64, outcome: dbus_client.Outcome(wire.EmptyResult)) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        switch (outcome) {
            .ok => {
                self.vm.callSucceeded(.refresh) catch return;
                self.render();
            },
            .daemon_error => |info| self.handleCallError(.refresh, info),
            .transport => |kind| self.handleTransportError(.refresh, kind),
        }
    }

    fn requestSend(self: *App) void {
        if (!view_model.canSendState(&self.vm.state)) {
            self.render();
            return;
        }
        const chat_id = self.vm.state.selected_chat_id orelse return;
        const draft = self.vm.state.composer.draft;
        const chat_v = stringVariant(chat_id) orelse return;
        const body_v = stringVariant(draft) orelse {
            _ = chat_v.refSink();
            chat_v.unref();
            return;
        };
        var empty_ids = [_]?[*:0]const u8{null};
        const ids_v = glib.Variant.newStrv(&empty_ids, 0);
        var children = [_]*glib.Variant{ chat_v, body_v, ids_v };
        const params = glib.Variant.newTuple(&children, 3);
        if (!dbus_client.Client.callAsync(
            wire.SendMessageResult,
            &self.client,
            "SendMessage",
            params,
            dbus_client.default_timeouts.cache_ms,
            0,
            self,
            onSendDone,
        )) {
            discardParams(params);
            self.handleDaemonUnavailable();
        }
    }

    fn onSendDone(context: ?*anyopaque, _: u64, outcome: dbus_client.Outcome(wire.SendMessageResult)) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        switch (outcome) {
            .ok => |result| {
                self.vm.sendAccepted(result.message) catch return;
                self.render();
                self.scheduleMessagesReload();
            },
            .daemon_error => |info| self.handleCallError(.send_message, info),
            .transport => |kind| self.handleTransportError(.send_message, kind),
        }
    }

    fn requestCloseChat(self: *App, chat_id: []const u8) void {
        const chat_v = stringVariant(chat_id) orelse return;
        var children = [_]*glib.Variant{chat_v};
        const params = glib.Variant.newTuple(&children, 1);
        if (!dbus_client.Client.callAsync(
            wire.CloseChatResult,
            &self.client,
            "CloseChat",
            params,
            dbus_client.default_timeouts.cache_ms,
            0,
            self,
            onCloseChatDone,
        )) {
            discardParams(params);
            self.handleDaemonUnavailable();
        }
    }

    fn onCloseChatDone(context: ?*anyopaque, _: u64, outcome: dbus_client.Outcome(wire.CloseChatResult)) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        switch (outcome) {
            .ok => |result| {
                const selected_match = if (self.vm.state.selected_chat_id) |selected|
                    std.mem.eql(u8, selected, result.chat.chat_id)
                else
                    false;
                self.vm.closeSucceeded(result.chat) catch return;
                self.render();
                self.scheduleChatsReload();
                if (selected_match) self.scheduleMessagesReload();
            },
            .daemon_error => |info| self.handleCallError(.close_chat, info),
            .transport => |kind| self.handleTransportError(.close_chat, kind),
        }
    }

    fn requestRetryOutbox(self: *App, chat_id: []const u8, client_msg_id: []const u8) void {
        self.requestOutboxAction("RetryOutboxItem", chat_id, client_msg_id);
    }

    fn requestDiscardOutbox(self: *App, chat_id: []const u8, client_msg_id: []const u8) void {
        self.requestOutboxAction("DiscardOutboxItem", chat_id, client_msg_id);
    }

    fn requestOutboxAction(
        self: *App,
        method: [:0]const u8,
        chat_id: []const u8,
        client_msg_id: []const u8,
    ) void {
        const chat_v = stringVariant(chat_id) orelse return;
        const id_v = stringVariant(client_msg_id) orelse {
            _ = chat_v.refSink();
            chat_v.unref();
            return;
        };
        var children = [_]*glib.Variant{ chat_v, id_v };
        const params = glib.Variant.newTuple(&children, 2);
        if (!dbus_client.Client.callAsync(
            wire.EmptyResult,
            &self.client,
            method,
            params,
            dbus_client.default_timeouts.cache_ms,
            0,
            self,
            onOutboxAction,
        )) {
            discardParams(params);
            self.handleDaemonUnavailable();
        }
    }

    fn onOutboxAction(context: ?*anyopaque, _: u64, outcome: dbus_client.Outcome(wire.EmptyResult)) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        switch (outcome) {
            .ok => {
                self.vm.clearTransient() catch return;
                self.render();
                self.scheduleMessagesReload();
            },
            .daemon_error => |info| self.handleCallError(.retry_outbox, info),
            .transport => |kind| self.handleTransportError(.retry_outbox, kind),
        }
    }

    fn requestRegister(self: *App) void {
        if (!dbus_client.Client.callAsync(
            wire.Status,
            &self.client,
            "Register",
            null,
            dbus_client.default_timeouts.network_ms,
            0,
            self,
            onRegister,
        )) {
            self.handleDaemonUnavailable();
        }
    }

    fn onRegister(context: ?*anyopaque, _: u64, outcome: dbus_client.Outcome(wire.Status)) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        switch (outcome) {
            .ok => |status| {
                self.vm.statusLoaded(status) catch return;
                if (self.vm.state.screen == .settings) self.refreshCacheBytes();
                self.render();
                self.requestChats();
            },
            .daemon_error => |info| {
                self.handleCallError(.register, info);
                self.requestStatus();
            },
            .transport => |kind| self.handleTransportError(.register, kind),
        }
    }

    fn handleCallError(self: *App, call: view_model.CallKind, info: wire.ErrorInfo) void {
        const before = captureSelection(&self.vm.state);
        self.vm.callFailed(call, info) catch return;
        if (std.mem.eql(u8, info.code, "RATE_LIMITED") and call == .open_chat and
            (info.retry_after orelse 0) > 0)
        {
            cancelTimer(&self.new_chat_timer);
            self.new_chat_timer = glib.timeoutAdd(1000, newChatRateTimerFired, self);
        } else if (std.mem.eql(u8, info.code, "RATE_LIMITED") and call != .open_chat and
            self.vm.state.rate_limit_seconds != null)
        {
            cancelTimer(&self.rate_timer);
            self.rate_timer = glib.timeoutAdd(
                view_model.rateLimitTimerMs(self.vm.state.rate_limit_seconds.?),
                rateTimerFired,
                self,
            );
        }
        self.render();
        if (selectionChanged(self, before)) {
            if (self.vm.state.selected_chat_id != null) self.loadSelected(true);
        }
        if (self.vm.state.chats_dirty) self.scheduleChatsReload();
        if (std.mem.eql(u8, info.code, "DEVICE_REVOKED") or
            std.mem.eql(u8, info.code, "DEVICE_KEY_CONFLICT"))
        {
            self.requestStatus();
        }
    }

    fn handleTransportError(self: *App, call: view_model.CallKind, kind: dbus_client.TransportError) void {
        switch (kind) {
            .unavailable => self.handleDaemonUnavailable(),
            .timeout => self.handleCallError(call, .{
                .code = "NETWORK",
                .message = "The support service did not respond.",
            }),
            .failed => self.handleCallError(call, .{
                .code = "NETWORK",
                .message = "The support service request failed.",
            }),
            .invalid_reply => self.handleCallError(call, .{
                .code = "DB_ERROR",
                .message = "The support service returned an invalid response.",
            }),
            .out_of_memory => self.handleCallError(call, .{
                .code = "DB_ERROR",
                .message = "Out of memory.",
            }),
        }
    }

    fn statusTimerFired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.status_timer = 0;
        if (self.client.isAvailable()) self.requestStatus();
        return 0;
    }

    fn rateTimerFired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.rate_timer = 0;
        self.vm.clearRateLimit() catch return 0;
        self.render();
        return 0;
    }

    fn newChatRateTimerFired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.new_chat_timer = 0;
        const keep = self.vm.tickNewChatRateLimit() catch false;
        self.render();
        if (keep) self.new_chat_timer = glib.timeoutAdd(1000, newChatRateTimerFired, self);
        return 0;
    }

    fn toastTimerFired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.toast_timer = 0;
        self.vm.clearToast() catch return 0;
        self.render();
        return 0;
    }

    fn retryDaemon(self: *App) void {
        if (self.client.isAvailable()) {
            self.requestStatus();
            self.requestChats();
            return;
        }
        self.client.stop();
        self.client.start();
        cancelTimer(&self.probe_timer);
        self.probe_timer = glib.timeoutAdd(300, probeAvailability, self);
        self.vm.daemonReady() catch return;
        self.render();
    }

    // ------------------------------------------------------- UI callbacks

    fn onSelectChat(context: ?*anyopaque, chat_id: []const u8) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        _ = self.vm.selectChat(chat_id) catch return;
        self.render();
        self.loadSelected(true);
    }

    fn onRefresh(context: ?*anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.requestRefresh();
        self.requestStatus();
    }

    fn onNavigate(context: ?*anyopaque, screen: view_model.Screen) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        switch (screen) {
            .main => self.vm.goMain() catch return,
            .new_chat => self.vm.goNewChat() catch return,
            .settings => self.vm.goSettings() catch return,
        }
        if (screen == .settings) self.refreshCacheBytes();
        self.render();
    }

    fn onSubjectChanged(context: ?*anyopaque, text: []const u8) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.vm.updateNewChatSubject(text) catch return;
        self.render();
    }

    fn onBodyChanged(context: ?*anyopaque, text: []const u8) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.vm.updateNewChatBody(text) catch return;
        self.render();
    }

    fn onSystemInfoChanged(context: ?*anyopaque, enabled: bool) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.vm.setIncludeSystemInfo(enabled) catch return;
        self.render();
    }

    fn onAcknowledgeNotice(context: ?*anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.vm.ackNotice() catch return;
        if (!self.prefs.notice_acknowledged) {
            self.prefs.notice_acknowledged = true;
            self.savePrefs();
        }
        self.render();
    }

    fn onShowNotice(context: ?*anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.vm.showRetentionNotice() catch return;
        self.render();
    }

    fn onDiagnosticsDefaultChanged(context: ?*anyopaque, enabled: bool) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.vm.setDiagnosticsDefault(enabled) catch return;
        self.prefs.diagnostics_default = enabled;
        self.savePrefs();
        self.render();
    }

    fn onRetryRegistration(context: ?*anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.requestRegister();
    }

    fn onOpenChat(context: ?*anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.requestOpenChat();
    }

    fn onSend(context: ?*anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.requestSend();
    }

    fn onCloseChat(context: ?*anyopaque, chat_id: []const u8) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.requestCloseChat(chat_id);
    }

    fn onRetryOutbox(context: ?*anyopaque, chat_id: []const u8, client_msg_id: []const u8) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.requestRetryOutbox(chat_id, client_msg_id);
    }

    fn onDiscardOutbox(context: ?*anyopaque, chat_id: []const u8, client_msg_id: []const u8) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.requestDiscardOutbox(chat_id, client_msg_id);
    }

    fn onDraftChanged(context: ?*anyopaque, text: []const u8) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        self.vm.updateDraft(text) catch return;
        self.render();
    }

    fn onBannerAction(context: ?*anyopaque, action: view_model.BannerAction) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        switch (action) {
            .retry => self.retryDaemon(),
            .refresh => {
                self.requestRefresh();
                self.requestChats();
            },
            .retry_registration => self.requestRegister(),
            .open_new_chat => {
                self.vm.goNewChat() catch return;
                self.render();
            },
            .none => {},
        }
    }

    fn activate(_: *gio.Application, self: *App) callconv(.c) void {
        if (self.window) |win| {
            win.window.present();
            return;
        }
        self.setupAppearance();
        self.window = chat_window.ChatWindow.create(self.gtk_app, self.style, .{
            .context = self,
            .select_chat = onSelectChat,
            .refresh = onRefresh,
            .send = onSend,
            .close_chat = onCloseChat,
            .retry_outbox = onRetryOutbox,
            .discard_outbox = onDiscardOutbox,
            .draft_changed = onDraftChanged,
            .banner_action = onBannerAction,
            .navigate = onNavigate,
            .subject_changed = onSubjectChanged,
            .body_changed = onBodyChanged,
            .system_info_changed = onSystemInfoChanged,
            .acknowledge_notice = onAcknowledgeNotice,
            .open_chat = onOpenChat,
            .retry_registration = onRetryRegistration,
            .diagnostics_default_changed = onDiagnosticsDefaultChanged,
            .show_notice = onShowNotice,
        });
        self.client.start();
        self.probe_timer = glib.timeoutAdd(300, probeAvailability, self);
        self.render();
    }
};

// ------------------------------------------------------------- variant glue

fn stringVariant(text: []const u8) ?*glib.Variant {
    const z = ui.zstr(text) orelse return null;
    defer ui.allocator.free(z);
    return glib.Variant.newString(z.ptr);
}

fn discardParams(params: ?*glib.Variant) void {
    if (params) |value| {
        _ = value.refSink();
        value.unref();
    }
}

fn childString(arena: std.mem.Allocator, params: *glib.Variant, index: usize) ?[]const u8 {
    const child = childValue(params, index) orelse return null;
    defer child.unref();
    if (!std.mem.eql(u8, std.mem.span(child.getTypeString()), "s")) return null;
    var len: usize = 0;
    const ptr = child.getString(&len);
    return arena.dupe(u8, ptr[0..len]) catch null;
}

fn childValue(params: *glib.Variant, index: usize) ?*glib.Variant {
    if (params.nChildren() <= index) return null;
    return params.getChildValue(index);
}

pub fn main(init: std.process.Init) void {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch std.process.exit(2);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        printLine("kelpie {s} ({s})\n", .{ build_options.app_version, i18n.domain });
        return;
    }

    i18n.init(init.io, init.environ_map);
    gtk.init();
    pearl.init();
    const display = gdk.Display.getDefault() orelse {
        glib.printerr("kelpie: no display available\n");
        std.process.exit(1);
    };
    gtk.IconTheme.getForDisplay(display).addResourcePath("/org/libpearl/icons");

    var style = pearl.Style.init(display);
    defer style.deinit();

    const gtk_app = gtk.Application.new("org.devario.Kelpie", .{});
    defer gtk_app.unref();

    var state: App = .{
        .gtk_app = gtk_app,
        .style = &style,
        .io = init.io,
        .vm = view_model.ViewModel.init(allocator),
        .client = undefined,
    };
    state.prefs_path = prefs_mod.configPath(allocator, init.environ_map) catch null;
    state.cache_path = prefs_mod.cacheDirPath(allocator, init.environ_map) catch null;
    if (state.prefs_path) |path| state.prefs = prefs_mod.load(init.io, allocator, path);
    state.vm.prefsLoaded(.{
        .notice_acknowledged = state.prefs.notice_acknowledged,
        .diagnostics_default = state.prefs.diagnostics_default,
    }) catch {};
    state.client = dbus_client.Client.init(allocator, .{
        .context = &state,
        .availability_changed = App.onAvailability,
        .signal_received = App.onSignal,
    });
    defer state.cleanup();

    _ = gio.Application.signals.activate.connect(
        gtk_app.as(gio.Application),
        *App,
        App.activate,
        &state,
        .{},
    );
    _ = gtk_app.as(gio.Application).run(0, null);
}
