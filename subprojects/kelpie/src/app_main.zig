//! kelpie - standalone libpearl GTK4 community client.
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
const attachment_rules = @import("app/attachment_rules.zig");
const s3_upload = @import("app/s3_upload.zig");
const notifications_mod = @import("app/notifications.zig");

const allocator = std.heap.c_allocator;

const activation_timeout_ms: u32 = 15_000;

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

fn findChatIndex(chats: []const wire.Chat, chat_id: []const u8) ?usize {
    for (chats, 0..) |chat, index| {
        if (std.mem.eql(u8, chat.chat_id, chat_id)) return index;
    }
    return null;
}

fn transportInfo(kind: dbus_client.TransportError) wire.ErrorInfo {
    return switch (kind) {
        .unavailable => .{ .code = "OFFLINE", .message = "Kelpie is not running." },
        .timeout => .{ .code = "NETWORK", .message = "Kelpie did not respond." },
        .failed => .{ .code = "NETWORK", .message = "The request to Kelpie failed." },
        .invalid_reply => .{ .code = "DB_ERROR", .message = "Kelpie returned an invalid response." },
        .out_of_memory => .{ .code = "DB_ERROR", .message = "Out of memory." },
    };
}

const UploadPhase = enum { creating, uploading };

const UploadTransfer = struct {
    token: u64,
    key: []u8,
    name: []u8,
    content_type: []u8,
    size_bytes: u64,
    chat_id: []u8,
    cancel: *s3_upload.CancelToken,
    phase: UploadPhase = .creating,
    retried: bool = false,
    removed: bool = false,

    fn destroy(self: *UploadTransfer) void {
        allocator.free(self.key);
        allocator.free(self.name);
        allocator.free(self.content_type);
        allocator.free(self.chat_id);
        allocator.destroy(self.cancel);
        allocator.destroy(self);
    }
};

const DownloadKind = enum { own, reply };

const DownloadTransfer = struct {
    token: u64,
    chat_id: []u8,
    attachment_id: []u8,
    name: []u8,
    kind: DownloadKind,
    cancel: *s3_upload.CancelToken,
    refreshed: bool = false,

    fn destroy(self: *DownloadTransfer) void {
        allocator.free(self.chat_id);
        allocator.free(self.attachment_id);
        allocator.free(self.name);
        allocator.destroy(self.cancel);
        allocator.destroy(self);
    }
};

const App = struct {
    gtk_app: *gtk.Application,
    style: *pearl.Style,
    io: std.Io,
    vm: view_model.ViewModel,
    client: dbus_client.Client,
    notifications: notifications_mod.Notifications = undefined,
    window: ?*chat_window.ChatWindow = null,
    shutting_down: bool = false,
    prefs_path: ?[]u8 = null,
    cache_path: ?[]u8 = null,
    prefs: prefs_mod.Prefs = .{},
    cache_bytes: u64 = 0,
    s3_worker: s3_upload.Worker = undefined,
    file_dialog: ?*gtk.FileDialog = null,
    file_dialog_filters: ?*gio.ListStore = null,
    uploads: std.ArrayList(*UploadTransfer) = .empty,
    downloads: std.ArrayList(*DownloadTransfer) = .empty,
    next_transfer_token: u64 = 1,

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
    activation_timer: c_uint = 0,
    rate_timer: c_uint = 0,
    new_chat_timer: c_uint = 0,
    status_timer: c_uint = 0,
    cache_prune_timer: c_uint = 0,

    // Call state
    sync_after_token: ?u64 = null,
    last_toast_digest: u64 = 0,
    pending_notify_chat: [wire.chat_id_len]u8 = undefined,
    pending_notify_len: usize = 0,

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
        cancelTimer(&self.activation_timer);
        cancelTimer(&self.chats_timer);
        cancelTimer(&self.messages_timer);
        cancelTimer(&self.new_chat_timer);
        cancelTimer(&self.status_timer);
        self.cancelAllUploads();
        self.vm.daemonUnavailable() catch return;
        self.render();
    }

    fn clearPendingNotificationChat(self: *App) void {
        self.pending_notify_len = 0;
    }

    fn setPendingNotificationChat(self: *App, chat_id: []const u8) void {
        self.pending_notify_len = @min(chat_id.len, self.pending_notify_chat.len);
        @memcpy(self.pending_notify_chat[0..self.pending_notify_len], chat_id[0..self.pending_notify_len]);
    }

    fn pendingNotificationMatches(self: *const App, chat_id: []const u8) bool {
        if (self.pending_notify_len == 0) return false;
        return std.mem.eql(u8, self.pending_notify_chat[0..self.pending_notify_len], chat_id);
    }

    /// Notifications only fire while the window is hidden or unfocused; DND
    /// and lock-screen policy remain with the notification server.
    fn shouldNotifyWindow(self: *const App) bool {
        const win = self.window orelse return false;
        if (win.window_destroyed) return false;
        return !(win.window.isActive() != 0 and win.window.as(gtk.Widget).getVisible() != 0);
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

    fn showCopyNotice(self: *App, copy: view_model.Copy) void {
        var buf: [1024]u8 = undefined;
        self.vm.setComposerNotice(copyText(&buf, copy)) catch return;
        self.render();
    }

    fn showCopyToast(self: *App, copy: view_model.Copy) void {
        var buf: [1024]u8 = undefined;
        self.showToastText(copyText(&buf, copy));
    }

    fn showToastText(self: *App, text: []const u8) void {
        self.vm.setToast(text) catch return;
        self.render();
    }

    fn pruneAttachmentCache(self: *App) void {
        const root = self.cache_path orelse return;
        const now = @divTrunc(glib.getRealTime(), 1_000_000);
        _ = attachment_rules.pruneCache(self.io, allocator, root, now, attachment_rules.cache_max_age_seconds);
    }

    fn cachePruneTimerFired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.cache_prune_timer = 0;
        self.pruneAttachmentCache();
        self.cache_prune_timer = glib.timeoutAdd(24 * 60 * 60 * 1000, cachePruneTimerFired, self);
        return 0;
    }

    // ---------------------------------------------------------- attachments

    fn nextToken(self: *App) u64 {
        const value = self.next_transfer_token;
        self.next_transfer_token +%= 1;
        if (self.next_transfer_token == 0) self.next_transfer_token = 1;
        return value;
    }

    fn findUploadByToken(self: *App, token: u64) ?usize {
        for (self.uploads.items, 0..) |transfer, index| {
            if (transfer.token == token) return index;
        }
        return null;
    }

    fn findUploadByKey(self: *App, key: []const u8) ?usize {
        for (self.uploads.items, 0..) |transfer, index| {
            if (!transfer.removed and std.mem.eql(u8, transfer.key, key)) return index;
        }
        return null;
    }

    fn cancelUploadAt(self: *App, index: usize) void {
        const transfer = self.uploads.items[index];
        if (transfer.phase == .uploading) {
            if (!transfer.removed) {
                transfer.removed = true;
                transfer.cancel.cancel();
            }
            return;
        }
        self.destroyUploadAt(index);
    }

    fn cancelAllUploads(self: *App) void {
        var index: usize = 0;
        while (index < self.uploads.items.len) {
            if (self.uploads.items[index].phase == .uploading) {
                self.cancelUploadAt(index);
                index += 1;
            } else {
                self.destroyUploadAt(index);
            }
        }
    }

    fn cancelUploadsForChat(self: *App, chat_id: []const u8) void {
        var index: usize = 0;
        while (index < self.uploads.items.len) {
            const transfer = self.uploads.items[index];
            if (!std.mem.eql(u8, transfer.chat_id, chat_id)) {
                index += 1;
                continue;
            }
            if (transfer.phase == .uploading) {
                self.cancelUploadAt(index);
                index += 1;
            } else {
                self.destroyUploadAt(index);
            }
        }
    }

    fn removeCachedForChat(self: *App, chat_id: []const u8) void {
        const cache_root = self.cache_path orelse return;
        var changed = false;
        for (self.vm.state.messages) |message| {
            if (!std.mem.eql(u8, message.chat_id, chat_id)) continue;
            for (message.attachments) |attachment| {
                if (attachment.id.len == 0) continue;
                if (attachment_rules.removeCachedAttachment(self.io, allocator, cache_root, attachment.id)) {
                    changed = true;
                }
            }
        }
        if (changed and self.vm.state.screen == .settings) self.refreshCacheBytes();
    }

    fn destroyUploadAt(self: *App, index: usize) void {
        const transfer = self.uploads.orderedRemove(index);
        transfer.destroy();
    }

    fn findDownloadByToken(self: *App, token: u64) ?usize {
        for (self.downloads.items, 0..) |transfer, index| {
            if (transfer.token == token) return index;
        }
        return null;
    }

    fn findDownloadActive(self: *App, chat_id: []const u8, attachment_id: []const u8) ?usize {
        for (self.downloads.items, 0..) |transfer, index| {
            if (std.mem.eql(u8, transfer.chat_id, chat_id) and
                std.mem.eql(u8, transfer.attachment_id, attachment_id)) return index;
        }
        return null;
    }

    fn destroyDownloadAt(self: *App, index: usize) void {
        const transfer = self.downloads.orderedRemove(index);
        transfer.destroy();
    }

    /// Allocate and enqueue an upload transfer; `key` is the picked file path,
    /// which doubles as the upload source. Each field has its own errdefer so a
    /// mid-allocation failure frees exactly what was allocated.
    fn createUploadTransfer(
        self: *App,
        key: []const u8,
        name: []const u8,
        content_type: []const u8,
        size_bytes: u64,
        chat_id: []const u8,
    ) error{OutOfMemory}!*UploadTransfer {
        const transfer = try allocator.create(UploadTransfer);
        errdefer allocator.destroy(transfer);
        const cancel = try allocator.create(s3_upload.CancelToken);
        errdefer allocator.destroy(cancel);
        cancel.* = .{};
        const key_copy = try allocator.dupe(u8, key);
        errdefer allocator.free(key_copy);
        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        const type_copy = try allocator.dupe(u8, content_type);
        errdefer allocator.free(type_copy);
        const chat_copy = try allocator.dupe(u8, chat_id);
        errdefer allocator.free(chat_copy);
        transfer.* = .{
            .token = self.nextToken(),
            .key = key_copy,
            .name = name_copy,
            .content_type = type_copy,
            .size_bytes = size_bytes,
            .chat_id = chat_copy,
            .cancel = cancel,
        };
        try self.uploads.append(allocator, transfer);
        return transfer;
    }

    fn createDownloadTransfer(
        self: *App,
        chat_id: []const u8,
        attachment_id: []const u8,
        name: []const u8,
        kind: DownloadKind,
    ) error{OutOfMemory}!*DownloadTransfer {
        const transfer = try allocator.create(DownloadTransfer);
        errdefer allocator.destroy(transfer);
        const cancel = try allocator.create(s3_upload.CancelToken);
        errdefer allocator.destroy(cancel);
        cancel.* = .{};
        const chat_copy = try allocator.dupe(u8, chat_id);
        errdefer allocator.free(chat_copy);
        const id_copy = try allocator.dupe(u8, attachment_id);
        errdefer allocator.free(id_copy);
        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        transfer.* = .{
            .token = self.nextToken(),
            .chat_id = chat_copy,
            .attachment_id = id_copy,
            .name = name_copy,
            .kind = kind,
            .cancel = cancel,
        };
        try self.downloads.append(allocator, transfer);
        return transfer;
    }

    fn failUploadTransfer(self: *App, index: usize, info: wire.ErrorInfo) void {
        const transfer = self.uploads.items[index];
        const copy = view_model.errorCopy(.create_attachment, info);
        self.vm.setAttachmentUploadFailed(transfer.key, copy.detail) catch {};
        self.showCopyNotice(copy);
        self.destroyUploadAt(index);
        self.handleCallError(.create_attachment, info);
    }

    fn failUploadTransferCopy(self: *App, index: usize, copy: view_model.Copy) void {
        const transfer = self.uploads.items[index];
        self.vm.setAttachmentUploadFailed(transfer.key, copy.detail) catch {};
        self.showCopyNotice(copy);
        self.destroyUploadAt(index);
        self.render();
    }

    fn requestCreateAttachment(self: *App, transfer: *UploadTransfer) void {
        self.vm.setAttachmentUploading(transfer.key) catch return;
        const chat_v = stringVariant(transfer.chat_id) orelse {
            if (self.findUploadByToken(transfer.token)) |index|
                self.failUploadTransfer(index, .{ .code = "DB_ERROR", .message = "Out of memory." });
            return;
        };
        const name_v = stringVariant(transfer.name) orelse {
            _ = chat_v.refSink();
            chat_v.unref();
            if (self.findUploadByToken(transfer.token)) |index|
                self.failUploadTransfer(index, .{ .code = "DB_ERROR", .message = "Out of memory." });
            return;
        };
        const size_v = glib.Variant.newUint64(transfer.size_bytes);
        const type_v = stringVariant(transfer.content_type) orelse {
            _ = chat_v.refSink();
            chat_v.unref();
            _ = name_v.refSink();
            name_v.unref();
            _ = size_v.refSink();
            size_v.unref();
            if (self.findUploadByToken(transfer.token)) |index|
                self.failUploadTransfer(index, .{ .code = "DB_ERROR", .message = "Out of memory." });
            return;
        };
        var children = [_]*glib.Variant{ chat_v, name_v, size_v, type_v };
        const params = glib.Variant.newTuple(&children, 4);
        if (!dbus_client.Client.callAsync(
            wire.AttachmentCreatedResponse,
            &self.client,
            "CreateAttachment",
            params,
            dbus_client.default_timeouts.network_ms,
            transfer.token,
            self,
            onCreateAttachmentDone,
        )) {
            discardParams(params);
            if (self.findUploadByToken(transfer.token)) |index|
                self.failUploadTransfer(index, .{ .code = "OFFLINE", .message = "Kelpie is offline." });
        }
    }

    fn onCreateAttachmentDone(
        context: ?*anyopaque,
        token: u64,
        outcome: dbus_client.Outcome(wire.AttachmentCreatedResponse),
    ) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        const index = self.findUploadByToken(token) orelse return;
        const transfer = self.uploads.items[index];
        if (transfer.removed) {
            self.destroyUploadAt(index);
            return;
        }
        switch (outcome) {
            .ok => |created| {
                self.vm.setAttachmentCreated(transfer.key, created.attachment_id) catch {
                    self.failUploadTransfer(index, .{ .code = "DB_ERROR", .message = "Could not store attachment metadata." });
                    return;
                };
                transfer.phase = .uploading;
                self.s3_worker.submit(.{ .upload = .{
                    .url = created.upload_url,
                    .file_path = transfer.key,
                    .content_type = transfer.content_type,
                    .size_bytes = transfer.size_bytes,
                } }, .{
                    .token = transfer.token,
                    .cancel = transfer.cancel,
                    .completion = .{ .context = self, .function = onUploadDone },
                }) catch {
                    self.failUploadTransfer(index, .{ .code = "BUSY", .message = "Could not start the upload." });
                    return;
                };
                self.render();
            },
            .daemon_error => |info| self.failUploadTransfer(index, info),
            .transport => |kind| self.failUploadTransfer(index, transportInfo(kind)),
        }
    }

    fn onUploadDone(context: ?*anyopaque, token: u64, outcome: s3_upload.Outcome) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        const index = self.findUploadByToken(token) orelse return;
        const transfer = self.uploads.items[index];
        if (transfer.removed) {
            self.destroyUploadAt(index);
            return;
        }
        switch (outcome) {
            .upload_ok => {
                self.vm.setAttachmentUploaded(transfer.key) catch {};
                self.vm.clearComposerNotice() catch {};
                self.destroyUploadAt(index);
                self.render();
            },
            .failure => |failure| {
                if (failure.kind != .aborted and !transfer.retried) {
                    transfer.retried = true;
                    transfer.phase = .creating;
                    transfer.cancel.reset();
                    self.requestCreateAttachment(transfer);
                    self.render();
                    return;
                }
                self.failUploadTransferCopy(index, view_model.uploadDownloadCopy(true, false));
            },
            .download_ok => {
                self.destroyUploadAt(index);
            },
        }
    }

    fn s3Progress(context: ?*anyopaque, token: u64, done: u64, total: u64) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        const index = self.findUploadByToken(token) orelse return;
        const transfer = self.uploads.items[index];
        if (transfer.removed or transfer.phase != .uploading) return;
        self.vm.setAttachmentProgress(transfer.key, done, total) catch return;
        self.render();
    }

    fn onAttachFile(context: ?*anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        if (!view_model.canAttach(&self.vm.state)) {
            self.render();
            return;
        }
        self.setupFileDialog();
        const dialog = self.file_dialog orelse return;
        const win = if (self.window) |w| w.window else null;
        gtk.FileDialog.open(dialog, win, null, attachDialogFinished, self);
    }

    fn setupFileDialog(self: *App) void {
        if (self.file_dialog != null) return;
        const filter = gtk.FileFilter.new();
        filter.setName(i18n.tr("Supported attachments").ptr);
        for (wire.allowed_content_types) |mime| {
            if (attachment_rules.isExcludedContentType(mime)) continue;
            if (ui.zstr(mime)) |z| {
                defer ui.allocator.free(z);
                filter.addMimeType(z.ptr);
            }
        }
        for ([_][]const u8{ "txt", "log", "csv", "json", "zip", "gz", "gzip", "tar" }) |suffix| {
            if (ui.zstr(suffix)) |z| {
                defer ui.allocator.free(z);
                filter.addSuffix(z.ptr);
            }
        }
        const store = gio.ListStore.new(gtk.FileFilter.getGObjectType());
        store.append(filter.as(gobject.Object));
        filter.unref();
        const dialog = gtk.FileDialog.new();
        dialog.setTitle(i18n.tr("Attach file").ptr);
        dialog.setModal(1);
        dialog.setFilters(store.as(gio.ListModel));
        self.file_dialog = dialog;
        self.file_dialog_filters = store;
    }

    fn attachDialogFinished(
        _: ?*gobject.Object,
        result: *gio.AsyncResult,
        data: ?*anyopaque,
    ) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(data.?));
        if (self.shutting_down) return;
        const dialog = self.file_dialog orelse return;
        var err: ?*glib.Error = null;
        const file = gtk.FileDialog.openFinish(dialog, result, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        if (err) |e| e.free();
        defer file.unref();
        const path_z = gio.File.getPath(file) orelse {
            self.showCopyNotice(view_model.attachmentErrorCopy("INVALID_BODY"));
            return;
        };
        defer glib.free(path_z);
        const path = std.mem.span(path_z);

        var info_err: ?*glib.Error = null;
        const info = gio.File.queryInfo(
            file,
            "standard::type,standard::size,standard::content-type,standard::is-symlink",
            gio.FileQueryInfoFlags.flags_nofollow_symlinks,
            null,
            &info_err,
        ) orelse {
            if (info_err) |e| e.free();
            self.showCopyNotice(view_model.attachmentErrorCopy("INVALID_BODY"));
            return;
        };
        if (info_err) |e| e.free();
        defer info.unref();
        if (gio.FileInfo.getFileType(info) != .regular or gio.FileInfo.getIsSymlink(info) != 0) {
            self.showCopyNotice(view_model.attachmentErrorCopy("INVALID_BODY"));
            return;
        }
        const size_signed = gio.FileInfo.getSize(info);
        if (size_signed <= 0) {
            self.showCopyNotice(view_model.attachmentErrorCopy("ATTACHMENT_TOO_LARGE"));
            return;
        }
        const detected: ?[]const u8 = if (gio.FileInfo.getContentType(info)) |content_type|
            std.mem.span(content_type)
        else
            null;
        const picked = attachment_rules.validatePickedFile(path, @intCast(size_signed), detected) catch |pick_err| {
            switch (pick_err) {
                error.InvalidSize, error.InvalidContentType => self.showCopyNotice(view_model.attachmentErrorCopy("ATTACHMENT_TOO_LARGE")),
                else => self.showCopyNotice(view_model.attachmentErrorCopy("INVALID_BODY")),
            }
            return;
        };
        self.startPickedAttachment(path, picked.name, @intCast(size_signed), picked.content_type);
    }

    fn startPickedAttachment(
        self: *App,
        path: []const u8,
        name: []const u8,
        size_bytes: u64,
        content_type: []const u8,
    ) void {
        const chat_id = self.vm.state.selected_chat_id orelse return;
        self.vm.addAttachment(path, name, size_bytes, content_type) catch |err| {
            const copy: view_model.Copy = switch (err) {
                error.TooManyAttachments => .{ .title = "Too many attachments", .detail = "You can attach up to 4 files per message." },
                error.DuplicateAttachment => .{ .title = "Already attached", .detail = "That file is already attached." },
                error.InvalidSize, error.InvalidContentType => view_model.attachmentErrorCopy("ATTACHMENT_TOO_LARGE"),
                error.InvalidName => view_model.attachmentErrorCopy("INVALID_BODY"),
                else => .{ .title = "Attachment could not be added", .detail = "Out of memory." },
            };
            self.showCopyNotice(copy);
            return;
        };

        const transfer = self.createUploadTransfer(path, name, content_type, size_bytes, chat_id) catch {
            self.vm.removeAttachment(path) catch {};
            self.showCopyNotice(.{ .title = "Attachment could not be added", .detail = "Out of memory." });
            return;
        };
        self.requestCreateAttachment(transfer);
        self.render();
    }

    fn onRemoveAttachment(context: ?*anyopaque, key: []const u8) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        if (self.findUploadByKey(key)) |index| {
            const transfer = self.uploads.items[index];
            if (transfer.phase == .uploading) {
                transfer.removed = true;
                transfer.cancel.cancel();
            } else {
                self.destroyUploadAt(index);
            }
        }
        self.vm.removeAttachment(key) catch return;
        self.render();
    }

    fn onRetryAttachment(context: ?*anyopaque, key: []const u8) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        if (self.findUploadByKey(key) != null) return;
        const attachment = view_model.ViewModel.pendingAttachment(&self.vm.state, key) orelse return;
        if (!attachment.failed) return;
        const chat_id = self.vm.state.selected_chat_id orelse return;
        const transfer = self.createUploadTransfer(key, attachment.name, attachment.content_type, attachment.size_bytes, chat_id) catch return;
        self.requestCreateAttachment(transfer);
        self.render();
    }

    fn requestAttachmentDownload(self: *App, chat_id: []const u8, attachment_id: []const u8) void {
        var found_direction: ?wire.Direction = null;
        var found_attachment: ?wire.Attachment = null;
        for (self.vm.state.messages) |message| {
            if (!std.mem.eql(u8, message.chat_id, chat_id)) continue;
            for (message.attachments) |attachment| {
                if (std.mem.eql(u8, attachment.id, attachment_id)) {
                    found_direction = message.direction;
                    found_attachment = attachment;
                    break;
                }
            }
            if (found_attachment != null) break;
        }
        const attachment = found_attachment orelse {
            self.showCopyToast(view_model.attachmentErrorCopy("UNKNOWN_ATTACHMENT"));
            return;
        };
        const cache_root = self.cache_path orelse {
            self.showCopyToast(view_model.uploadDownloadCopy(true, false));
            return;
        };
        const paths = attachment_rules.cachePaths(allocator, cache_root, attachment.id, attachment.name) catch {
            self.showCopyToast(view_model.attachmentErrorCopy("UNKNOWN_ATTACHMENT"));
            return;
        };
        defer paths.deinit(allocator);
        if (std.Io.Dir.cwd().statFile(self.io, paths.file, .{})) |stat| {
            if (stat.kind == .file) {
                self.openFileDefault(paths.file);
                return;
            }
        } else |_| {}
        if (self.findDownloadActive(chat_id, attachment_id) != null) return;

        const kind: DownloadKind = if (found_direction.? == .user) .own else .reply;
        const transfer = self.createDownloadTransfer(chat_id, attachment.id, attachment.name, kind) catch return;
        if (kind == .own) {
            self.requestAttachmentUrlFor(transfer.token);
        } else if (attachment.url.len != 0) {
            self.startS3Download(transfer.token, attachment.url);
        } else {
            transfer.refreshed = true;
            self.requestReplyRefresh(transfer.token);
        }
    }

    fn requestAttachmentUrlFor(self: *App, token: u64) void {
        const index = self.findDownloadByToken(token) orelse return;
        const transfer = self.downloads.items[index];
        const chat_v = stringVariant(transfer.chat_id) orelse {
            self.failDownloadWithToast(index, view_model.uploadDownloadCopy(true, false));
            return;
        };
        const att_v = stringVariant(transfer.attachment_id) orelse {
            _ = chat_v.refSink();
            chat_v.unref();
            self.failDownloadWithToast(index, view_model.uploadDownloadCopy(true, false));
            return;
        };
        var children = [_]*glib.Variant{ chat_v, att_v };
        const params = glib.Variant.newTuple(&children, 2);
        if (!dbus_client.Client.callAsync(
            wire.AttachmentUrlResponse,
            &self.client,
            "GetAttachmentUrl",
            params,
            dbus_client.default_timeouts.network_ms,
            token,
            self,
            onAttachmentUrlForDownload,
        )) {
            discardParams(params);
            self.failDownloadWithToast(index, view_model.uploadDownloadCopy(true, false));
        }
    }

    fn onAttachmentUrlForDownload(
        context: ?*anyopaque,
        token: u64,
        outcome: dbus_client.Outcome(wire.AttachmentUrlResponse),
    ) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        const index = self.findDownloadByToken(token) orelse return;
        switch (outcome) {
            .ok => |result| self.startS3Download(token, result.url),
            .daemon_error => |info| self.failDownloadWithToast(index, view_model.downloadDaemonErrorCopy(info.code)),
            .transport => |kind| {
                _ = kind;
                self.failDownloadWithToast(index, view_model.uploadDownloadCopy(true, false));
            },
        }
    }

    fn startS3Download(self: *App, token: u64, url: []const u8) void {
        const index = self.findDownloadByToken(token) orelse return;
        const transfer = self.downloads.items[index];
        const cache_root = self.cache_path orelse {
            self.failDownloadWithToast(index, view_model.uploadDownloadCopy(true, false));
            return;
        };
        self.s3_worker.submit(.{ .download = .{
            .url = url,
            .cache_root = cache_root,
            .attachment_id = transfer.attachment_id,
            .name = transfer.name,
        } }, .{
            .token = transfer.token,
            .cancel = transfer.cancel,
            .completion = .{ .context = self, .function = onDownloadDone },
        }) catch {
            self.failDownloadWithToast(index, view_model.uploadDownloadCopy(true, false));
        };
    }

    fn onDownloadDone(context: ?*anyopaque, token: u64, outcome: s3_upload.Outcome) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        const index = self.findDownloadByToken(token) orelse return;
        const transfer = self.downloads.items[index];
        switch (outcome) {
            .download_ok => |value| {
                self.openFileDefault(value.path);
                self.destroyDownloadAt(index);
                if (self.vm.state.screen == .settings) self.refreshCacheBytes();
            },
            .upload_ok => self.destroyDownloadAt(index),
            .failure => |failure| switch (failure.kind) {
                .aborted => self.destroyDownloadAt(index),
                .not_found => {
                    if (transfer.kind == .reply and !transfer.refreshed) {
                        transfer.refreshed = true;
                        self.requestReplyRefresh(token);
                        return;
                    }
                    self.failDownloadWithToast(index, view_model.uploadDownloadCopy(false, true));
                },
                .http => {
                    if (failure.http_status == 403 and !transfer.refreshed) {
                        transfer.refreshed = true;
                        if (transfer.kind == .own) {
                            self.requestAttachmentUrlFor(token);
                        } else {
                            self.requestReplyRefresh(token);
                        }
                        return;
                    }
                    self.failDownloadWithToast(index, view_model.uploadDownloadCopy(true, false));
                },
                else => self.failDownloadWithToast(index, view_model.uploadDownloadCopy(true, false)),
            },
        }
    }

    fn failDownloadWithToast(self: *App, index: usize, copy: view_model.Copy) void {
        self.showCopyToast(copy);
        self.destroyDownloadAt(index);
    }

    fn requestReplyRefresh(self: *App, token: u64) void {
        const index = self.findDownloadByToken(token) orelse return;
        const transfer = self.downloads.items[index];
        const chat_v = stringVariant(transfer.chat_id) orelse {
            self.failDownloadWithToast(index, view_model.attachmentErrorCopy("UNKNOWN_ATTACHMENT"));
            return;
        };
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
            onDownloadSyncDone,
        )) {
            discardParams(params);
            self.failDownloadWithToast(index, view_model.uploadDownloadCopy(true, false));
        }
    }

    fn onDownloadSyncDone(
        context: ?*anyopaque,
        token: u64,
        outcome: dbus_client.Outcome(wire.SyncChatResult),
    ) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        const index = self.findDownloadByToken(token) orelse return;
        switch (outcome) {
            .ok => self.requestMessagesForDownload(token),
            .daemon_error => |info| self.failDownloadWithToast(index, view_model.downloadDaemonErrorCopy(info.code)),
            .transport => self.failDownloadWithToast(index, view_model.uploadDownloadCopy(true, false)),
        }
    }

    fn requestMessagesForDownload(self: *App, token: u64) void {
        const index = self.findDownloadByToken(token) orelse return;
        const transfer = self.downloads.items[index];
        const chat_v = stringVariant(transfer.chat_id) orelse {
            self.failDownloadWithToast(index, view_model.attachmentErrorCopy("UNKNOWN_ATTACHMENT"));
            return;
        };
        const after_v = glib.Variant.newString("");
        const limit_v = glib.Variant.newUint32(0);
        var children = [_]*glib.Variant{ chat_v, after_v, limit_v };
        const params = glib.Variant.newTuple(&children, 3);
        if (!dbus_client.Client.callAsync(
            wire.MessagesResult,
            &self.client,
            "GetMessages",
            params,
            dbus_client.default_timeouts.cache_ms,
            token,
            self,
            onDownloadMessagesDone,
        )) {
            discardParams(params);
            self.failDownloadWithToast(index, view_model.uploadDownloadCopy(true, false));
        }
    }

    fn onDownloadMessagesDone(
        context: ?*anyopaque,
        token: u64,
        outcome: dbus_client.Outcome(wire.MessagesResult),
    ) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        const index = self.findDownloadByToken(token) orelse return;
        const transfer = self.downloads.items[index];
        switch (outcome) {
            .ok => |result| {
                for (result.messages) |message| {
                    for (message.attachments) |attachment| {
                        if (std.mem.eql(u8, attachment.id, transfer.attachment_id) and attachment.url.len != 0) {
                            self.startS3Download(token, attachment.url);
                            return;
                        }
                    }
                }
                self.failDownloadWithToast(index, view_model.attachmentErrorCopy("UNKNOWN_ATTACHMENT"));
            },
            .daemon_error => |info| self.failDownloadWithToast(index, view_model.downloadDaemonErrorCopy(info.code)),
            .transport => self.failDownloadWithToast(index, view_model.uploadDownloadCopy(true, false)),
        }
    }

    fn openFileDefault(self: *App, path: []const u8) void {
        const z = ui.zstr(path) orelse {
            self.showCopyToast(view_model.uploadDownloadCopy(true, false));
            return;
        };
        defer ui.allocator.free(z);
        const file = gio.File.newForPath(z.ptr);
        defer file.unref();
        const uri = gio.File.getUri(file);
        defer glib.free(uri);
        var err: ?*glib.Error = null;
        const launched = gio.AppInfo.launchDefaultForUri(uri, null, &err);
        if (err) |e| e.free();
        if (launched == 0) self.showCopyToast(view_model.uploadDownloadCopy(true, false));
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
        cancelTimer(&self.activation_timer);
        cancelTimer(&self.rate_timer);
        cancelTimer(&self.new_chat_timer);
        cancelTimer(&self.status_timer);
        cancelTimer(&self.cache_prune_timer);
        for (self.uploads.items) |transfer| transfer.cancel.cancel();
        for (self.downloads.items) |transfer| transfer.cancel.cancel();
        self.s3_worker.deinit();
        self.client.stop();
        self.notifications.deinit();
        self.pruneAttachmentCache();
        if (self.window) |win| {
            win.destroy();
            self.window = null;
        }
        if (self.prefs_path) |path| allocator.free(path);
        self.prefs_path = null;
        if (self.cache_path) |path| allocator.free(path);
        self.cache_path = null;
        if (self.file_dialog) |dialog| {
            dialog.unref();
            self.file_dialog = null;
        }
        if (self.file_dialog_filters) |filters| {
            filters.as(gobject.Object).unref();
            self.file_dialog_filters = null;
        }
        for (self.uploads.items) |transfer| transfer.destroy();
        self.uploads.deinit(allocator);
        for (self.downloads.items) |transfer| transfer.destroy();
        self.downloads.deinit(allocator);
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

    fn daemonAvailable(self: *App) void {
        cancelTimer(&self.activation_timer);
        self.vm.daemonReady() catch return;
        self.render();
        self.requestStatus();
        self.requestChats();
        if (self.vm.state.selected_chat_id != null) self.loadSelected(true);
    }

    fn onAvailability(context: ?*anyopaque, available: bool) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        if (available) {
            self.daemonAvailable();
        } else {
            self.handleDaemonUnavailable();
        }
    }

    fn onActivationFinished(context: ?*anyopaque, ok: bool) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        if (ok) return;
        if (self.client.isAvailable()) return;
        cancelTimer(&self.activation_timer);
        if (self.vm.state.daemon != .unavailable) self.handleDaemonUnavailable();
    }

    fn onNotificationAction(context: ?*anyopaque, chat_id: []const u8) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        if (self.window) |win| {
            if (!win.window_destroyed) win.window.present();
        }
        if (self.vm.state.screen != .main) {
            self.vm.goMain() catch return;
        }
        const before = captureSelection(&self.vm.state);
        if (findChatIndex(self.vm.state.chats, chat_id) != null) {
            _ = self.vm.selectChat(chat_id) catch return;
            self.clearPendingNotificationChat();
            if (selectionChanged(self, before)) self.cancelAllUploads();
            self.render();
            self.loadSelected(true);
            return;
        }
        self.setPendingNotificationChat(chat_id);
        self.render();
        if (self.client.isAvailable()) {
            self.requestChats();
            self.requestStatus();
        } else {
            self.retryDaemon();
        }
    }

    fn onWindowClosed(context: ?*anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        self.gtk_app.as(gio.Application).quit();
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
            const notify = view_model.ViewModel.shouldNotify(&self.vm.state, &message);
            self.vm.messageReceived(message) catch return;
            self.render();
            if (notify and self.shouldNotifyWindow()) {
                _ = self.notifications.notifyMessage(chat_id, message.author, message.body);
            }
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
            _ = self.notifications.dismissChat(chat_id);
            if (self.pendingNotificationMatches(chat_id)) self.clearPendingNotificationChat();
            self.vm.chatClosed(chat_id) catch return;
            self.cancelUploadsForChat(chat_id);
            self.render();
            self.scheduleChatsReload();
            if (selected_match) self.scheduleMessagesReload();
            return;
        }
        if (std.mem.eql(u8, name, "ChatRemoved")) {
            if (params.nChildren() < 2) return;
            const chat_id = childString(a, params, 0) orelse return;
            const reason = childString(a, params, 1) orelse return;
            _ = self.notifications.dismissChat(chat_id);
            if (self.pendingNotificationMatches(chat_id)) self.clearPendingNotificationChat();
            self.removeCachedForChat(chat_id);
            self.cancelUploadsForChat(chat_id);
            const before = captureSelection(&self.vm.state);
            self.vm.chatRemoved(chat_id, reason) catch return;
            self.render();
            if (selectionChanged(self, before)) {
                self.cancelAllUploads();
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

    fn activationTimeoutFired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.activation_timer = 0;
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
                var pending_selected = false;
                if (self.pending_notify_len != 0) {
                    const pending = self.pending_notify_chat[0..self.pending_notify_len];
                    if (findChatIndex(self.vm.state.chats, pending) != null) {
                        _ = self.vm.selectChat(pending) catch {};
                        pending_selected = true;
                    } else {
                        self.vm.setToast("This chat is no longer available.") catch {};
                    }
                    self.clearPendingNotificationChat();
                }
                self.render();
                if (selectionChanged(self, before)) {
                    self.cancelAllUploads();
                    if (self.vm.state.selected_chat_id != null) self.loadSelected(true);
                } else if (pending_selected) {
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
            .daemon_error => |info| {
                _ = self.vm.messagesFailed(token) catch false;
                self.handleCallError(.get_messages, info);
            },
            .transport => |kind| {
                _ = self.vm.messagesFailed(token) catch false;
                self.handleTransportError(.get_messages, kind);
            },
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
                    self.cancelAllUploads();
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
        const ids = self.vm.uploadedAttachmentIds(allocator) catch return;
        defer allocator.free(ids);
        var sentinel_ids: std.ArrayList([:0]const u8) = .empty;
        defer {
            for (sentinel_ids.items) |item| allocator.free(item);
            sentinel_ids.deinit(allocator);
        }
        var id_strings: std.ArrayList(?[*:0]const u8) = .empty;
        defer id_strings.deinit(allocator);
        for (ids) |id| {
            const z = ui.zstr(id) orelse return;
            sentinel_ids.append(allocator, z) catch {
                allocator.free(z);
                return;
            };
            id_strings.append(allocator, z.ptr) catch return;
        }
        const chat_v = stringVariant(chat_id) orelse return;
        const body_v = stringVariant(draft) orelse {
            _ = chat_v.refSink();
            chat_v.unref();
            return;
        };
        const ids_v = if (id_strings.items.len == 0) blk: {
            var empty_ids = [_]?[*:0]const u8{null};
            break :blk glib.Variant.newStrv(&empty_ids, 0);
        } else glib.Variant.newStrv(id_strings.items.ptr, @intCast(id_strings.items.len));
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
                _ = self.notifications.dismissChat(result.chat.chat_id);
                self.cancelUploadsForChat(result.chat.chat_id);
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
        const chat_removed = std.mem.eql(u8, info.code, "CHAT_EXPIRED") or
            std.mem.eql(u8, info.code, "UNKNOWN_CHAT");
        if (chat_removed) {
            if (self.vm.state.selected_chat_id) |selected| {
                _ = self.notifications.dismissChat(selected);
                self.removeCachedForChat(selected);
                self.cancelUploadsForChat(selected);
            }
        }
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
            self.cancelAllUploads();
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
                .message = "Kelpie did not respond.",
            }),
            .failed => self.handleCallError(call, .{
                .code = "NETWORK",
                .message = "The request to Kelpie failed.",
            }),
            .invalid_reply => self.handleCallError(call, .{
                .code = "DB_ERROR",
                .message = "Kelpie returned an invalid response.",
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

    fn beginDaemonActivation(self: *App) void {
        cancelTimer(&self.activation_timer);
        if (self.client.isAvailable()) {
            self.daemonAvailable();
            return;
        }
        self.vm.daemonConnecting() catch return;
        self.render();
        if (!self.client.requestActivation()) {
            self.handleDaemonUnavailable();
            return;
        }
        self.activation_timer = glib.timeoutAdd(activation_timeout_ms, activationTimeoutFired, self);
    }

    fn retryDaemon(self: *App) void {
        if (self.client.isAvailable()) {
            self.daemonAvailable();
            return;
        }
        self.client.stop();
        self.client.start();
        self.beginDaemonActivation();
    }

    // ------------------------------------------------------- UI callbacks

    fn onSelectChat(context: ?*anyopaque, chat_id: []const u8) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        self.clearPendingNotificationChat();
        _ = self.notifications.dismissChat(chat_id);
        const before = captureSelection(&self.vm.state);
        _ = self.vm.selectChat(chat_id) catch return;
        if (selectionChanged(self, before)) self.cancelAllUploads();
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

    fn onOpenAttachment(context: ?*anyopaque, chat_id: []const u8, attachment_id: []const u8) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.shutting_down) return;
        self.requestAttachmentDownload(chat_id, attachment_id);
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
            if (!win.window_destroyed) {
                win.window.present();
                return;
            }
            win.destroy();
            self.window = null;
        }
        self.setupAppearance();
        self.notifications.start();
        self.window = chat_window.ChatWindow.create(self.gtk_app, self.style, .{
            .context = self,
            .select_chat = onSelectChat,
            .refresh = onRefresh,
            .send = onSend,
            .close_chat = onCloseChat,
            .retry_outbox = onRetryOutbox,
            .discard_outbox = onDiscardOutbox,
            .draft_changed = onDraftChanged,
            .attach_file = onAttachFile,
            .remove_attachment = onRemoveAttachment,
            .retry_attachment = onRetryAttachment,
            .open_attachment = onOpenAttachment,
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
            .close_requested = onWindowClosed,
        });
        self.client.start();
        self.beginDaemonActivation();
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

/// Join a copy title/detail into one line for a notice or toast.
fn copyText(buf: *[1024]u8, copy: view_model.Copy) []const u8 {
    if (copy.title.len != 0 and copy.detail.len != 0)
        return std.fmt.bufPrint(buf, "{s}: {s}", .{ copy.title, copy.detail }) catch copy.detail;
    if (copy.detail.len != 0) return copy.detail;
    return copy.title;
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
        .activation_finished = App.onActivationFinished,
        .signal_received = App.onSignal,
    });
    state.notifications = notifications_mod.Notifications.init(allocator, .{
        .context = &state,
        .action_invoked = App.onNotificationAction,
    });
    state.s3_worker = s3_upload.Worker.init(.{
        .io = init.io,
        .allow_insecure_http = build_options.test_hooks,
        .progress = .{ .context = &state, .function = App.s3Progress },
    });
    state.s3_worker.start() catch {
        glib.printerr("kelpie: could not start attachment worker\n");
        std.process.exit(1);
    };
    defer state.cleanup();
    state.pruneAttachmentCache();
    state.cache_prune_timer = glib.timeoutAdd(24 * 60 * 60 * 1000, App.cachePruneTimerFired, &state);

    _ = gio.Application.signals.activate.connect(
        gtk_app.as(gio.Application),
        *App,
        App.activate,
        &state,
        .{},
    );
    _ = gtk_app.as(gio.Application).run(0, null);
}
