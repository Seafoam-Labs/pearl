//! Users page: account inventory, own profile editing and administrator
//! account management. Mutations go through the accounts service; the daemon's
//! polkit policy and the session's authentication agent own authorization.
//! Secret entries are wiped before any dialog is destroyed.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const pixbuf = @import("gdkpixbuf2");
const cairo = @import("cairo1");
const w = @import("libpearl").widgets;
const files = @import("file_chooser");
const accounts = @import("../services/accounts.zig");
const avatar_crop = @import("avatar_crop.zig");
const crop_policy = @import("../config/crop_policy.zig");
const Service = accounts.Service;
const log = std.log.scoped(.settings);
const a = std.heap.c_allocator;
const Connection = struct { obj: *object.Object, id: c_ulong };
const avatar_size = 512;
const crop_source_size = 2048;
const max_source_image = 64 * 1024 * 1024;

const swatches = [_][3]f64{
    .{ 0.42, 0.31, 0.77 },
    .{ 0.25, 0.49, 0.36 },
    .{ 0.54, 0.35, 0.24 },
    .{ 0.24, 0.43, 0.54 },
    .{ 0.54, 0.24, 0.37 },
    .{ 0.36, 0.36, 0.54 },
};

pub const View = struct {
    service: *Service,
    root: *gtk.Box,
    status: *gtk.Label,
    me_host: *gtk.Box,
    account_host: *gtk.Box,
    others_host: *gtk.Box,
    unavailable_host: *gtk.Box,
    add_button: ?*gtk.Button = null,
    retry_button: ?*gtk.Button = null,
    enable_button: ?*gtk.Button = null,
    css: *gtk.CssProvider,
    name_entry: ?*gtk.Entry = null,
    name_save: ?*gtk.Button = null,
    avatar_button: ?*gtk.Button = null,
    password_button: ?*gtk.Button = null,
    arena: std.heap.ArenaAllocator = .init(a),
    connections: std.ArrayList(Connection) = .empty,
    dialog_connections: std.ArrayList(Connection) = .empty,
    signature: u64 = 0,
    built: bool = false,
    connected: bool = false,
    /// Own password change is a session-owned PAM conversation (U4).
    password_action: ?*const fn (*anyopaque) void = null,
    cancel_action: ?*const fn (*anyopaque) void = null,
    password_context: *anyopaque = undefined,
    password_running: bool = false,
    focus_context: *anyopaque = undefined,
    invalidate: *const fn (*anyopaque, @import("../desktop/settings_navigation.zig").Route) void = undefined,
    password_status: ?[:0]const u8 = null,
    dialog: ?*gtk.Dialog = null,
    dialog_kind: DialogKind = .none,
    dialog_user: [256:0]u8 = @splat(0),
    secrets: [4]?*gtk.Entry = @splat(null),
    user_dialog: ?*UserDialogBinding = null,
    add_dialog: ?*AddBinding = null,
    remove_delete: ?*gtk.CheckButton = null,
    remove_keep: ?*gtk.CheckButton = null,
    color_bindings: [swatches.len]?*ColorBinding = @splat(null),
    accept_button: ?*gtk.Button = null,
    row_buttons: std.ArrayList(RowButton) = .empty,
    picker: ?*gtk.Dialog = null,
    crop: ?*avatar_crop.Window = null,
    crop_user: [256:0]u8 = @splat(0),
    job: ?*Job = null,

    const DialogKind = enum { none, avatar, user, reset, add, remove };

    const Job = struct {
        owner: ?*View,
        arena: std.heap.ArenaAllocator,
        cancel: *gio.Cancellable,
        source: [:0]u8,
        username: [256:0]u8,
        rect: ?avatar_crop.Rect = null,
        result: ?[:0]u8 = null,
        err: bool = false,
        fn destroy(self: *Job) void {
            self.cancel.unref();
            self.arena.deinit();
            a.destroy(self);
        }
        fn work(task: *gio.Task, _: ?*object.Object, data: ?*anyopaque, _: ?*gio.Cancellable) callconv(.c) void {
            const self: *Job = @ptrCast(@alignCast(data.?));
            self.run() catch {
                self.err = true;
            };
            task.returnBoolean(1);
        }
        fn run(self: *Job) !void {
            const alloc = self.arena.allocator();
            var threaded: std.Io.Threaded = .init_single_threaded;
            const bytes = try std.Io.Dir.cwd().readFileAlloc(threaded.io(), self.source, alloc, .limited(max_source_image));
            const storage = glib.Bytes.new(bytes.ptr, bytes.len);
            defer storage.unref();
            const stream = gio.MemoryInputStream.newFromBytes(storage);
            defer stream.unref();
            // Decode bounded but larger than the avatar so a zoomed-in crop
            // still has pixels to spare when scaled down to avatar_size.
            const image = pixbuf.Pixbuf.newFromStreamAtScale(stream.as(gio.InputStream), crop_source_size, crop_source_size, 1, self.cancel, null) orelse return error.InvalidImage;
            defer image.unref();
            const width = image.getWidth();
            const height = image.getHeight();
            const square = if (self.rect) |placed| blk: {
                const region = crop_policy.pixels(.{ .x = placed.x, .y = placed.y, .width = placed.width, .height = placed.height }, width, height) orelse break :blk image.ref();
                break :blk pixbuf.Pixbuf.newSubpixbuf(image, region.x, region.y, region.width, region.height);
            } else blk: {
                // No placement: center-crop to a square before re-encoding.
                const side = @min(width, height);
                break :blk if (width == height) image.ref() else pixbuf.Pixbuf.newSubpixbuf(image, @divTrunc(width - side, 2), @divTrunc(height - side, 2), side, side);
            };
            defer square.unref();
            const final = if (square.getWidth() == avatar_size and square.getHeight() == avatar_size) square.ref() else (pixbuf.Pixbuf.scaleSimple(square, avatar_size, avatar_size, .bilinear) orelse return error.InvalidImage);
            defer final.unref();
            const path = try avatarPath(alloc);
            // Avatars render as a circle everywhere; bake the circle into the
            // PNG with transparent corners so no consumer shows square edges.
            const surface = cairo.Surface.imageCreate(.argb32, avatar_size, avatar_size);
            defer cairo.Surface.destroy(surface);
            const cr = cairo.Context.create(surface);
            defer cairo.Context.destroy(cr);
            cairo.Context.arc(cr, avatar_size / 2, avatar_size / 2, avatar_size / 2, 0, 2 * std.math.pi);
            cairo.Context.clip(cr);
            gdk.cairoSetSourcePixbuf(cr, final, 0, 0);
            cairo.Context.paint(cr);
            if (cairo.Surface.writeToPng(surface, path) != .success) return error.Write;
            self.result = path;
        }
        fn completed(_: ?*object.Object, _: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
            const self: *Job = @ptrCast(@alignCast(data.?));
            const owner = self.owner;
            const path = self.result;
            const failed = self.err;
            const username = self.username;
            self.destroy();
            const view = owner orelse return;
            view.job = null;
            if (failed or path == null) {
                view.status.setText(@import("i18n").dtr("pearl", "The image could not be used as a profile picture."));
                return;
            }
            view.service.setIconFile(username[0 .. std.mem.indexOfScalar(u8, &username, 0) orelse 255], path.?) catch |err| {
                view.status.setText(errorText(err));
            };
        }
    };

    pub fn create(host: *gtk.Box, service: *Service, focus_context: *anyopaque, invalidate: *const fn (*anyopaque, @import("../desktop/settings_navigation.zig").Route) void) !*View {
        const self = try a.create(View);
        errdefer a.destroy(self);
        self.* = .{
            .service = service,
            .focus_context = focus_context,
            .invalidate = invalidate,
            .root = w.column(16),
            .status = undefined,
            .me_host = undefined,
            .account_host = undefined,
            .others_host = undefined,
            .unavailable_host = undefined,
            .css = gtk.CssProvider.new(),
        };
        errdefer self.arena.deinit();
        host.append(self.root.as(gtk.Widget));
        var css: std.ArrayList(u8) = .empty;
        defer css.deinit(a);
        for (swatches, 0..) |color, i| {
            css.appendSlice(a, std.fmt.allocPrint(a, ".users-swatch-{d} {{ background: rgb({d}%, {d}%, {d}%); border-radius: 50%; min-width: 44px; min-height: 44px; padding: 0; }}\n", .{ i, color[0] * 100, color[1] * 100, color[2] * 100 }) catch unreachable) catch unreachable;
        }
        const zcss = css.toOwnedSliceSentinel(a, 0) catch unreachable;
        defer a.free(zcss);
        self.css.loadFromString(zcss);
        const display = self.root.as(gtk.Widget).getDisplay();
        gtk.StyleContext.addProviderForDisplay(display, self.css.as(gtk.StyleProvider), 600);
        self.status = w.label("", "pearl-secondary");
        self.status.setWrap(1);
        self.root.append(self.status.as(gtk.Widget));
        self.unavailable_host = w.column(12);
        self.unavailable_host.as(gtk.Widget).addCssClass("settings-card");
        self.root.append(self.unavailable_host.as(gtk.Widget));
        self.me_host = w.column(8);
        self.me_host.as(gtk.Widget).addCssClass("settings-card");
        self.root.append(self.me_host.as(gtk.Widget));
        self.account_host = w.column(0);
        self.account_host.as(gtk.Widget).addCssClass("settings-card");
        self.root.append(self.account_host.as(gtk.Widget));
        self.others_host = w.column(0);
        self.others_host.as(gtk.Widget).addCssClass("settings-card");
        self.root.append(self.others_host.as(gtk.Widget));
        self.update();
        return self;
    }

    pub fn destroy(self: *View) void {
        if (self.job) |job| job.owner = null;
        self.closePicker();
        self.closeCrop();
        self.closeDialog();
        self.disconnect();
        self.connections.deinit(a);
        self.dialog_connections.deinit(a);
        self.row_buttons.deinit(a);
        const display = self.root.as(gtk.Widget).getDisplay();
        gtk.StyleContext.removeProviderForDisplay(display, self.css.as(gtk.StyleProvider));
        self.css.unref();
        self.arena.deinit();
        a.destroy(self);
    }

    pub fn setConnected(self: *View, connected: bool) void {
        self.connected = connected;
        self.update();
    }

    pub fn setPasswordStatus(self: *View, text: ?[:0]const u8) void {
        self.password_status = text;
        self.update();
    }
    pub fn setPasswordRunning(self: *View, running: bool) void {
        self.password_running = running;
        self.update();
    }
    /// Release any modal grab when the page is left, so navigation is never
    /// blocked by a dialog the user can no longer see.
    pub fn dismiss(self: *View) void {
        self.closePicker();
        self.closeCrop();
        self.closeDialog();
    }

    pub fn update(self: *View) void {
        const signature = self.stateSignature();
        if (self.built and signature == self.signature) return;
        self.rebuild() catch |err| {
            self.built = false;
            log.warn("event=users-view-failed error={s}", .{@errorName(err)});
            return;
        };
        self.signature = signature;
        self.built = true;
    }

    fn stateSignature(self: *const View) u64 {
        var hash = std.hash.Wyhash.init(0);
        hash.update(&[_]u8{ @backingInt(self.service.source), @intFromBool(self.service.busy), @intFromBool(self.service.enabled), @intFromBool(self.connected), @intFromBool(self.password_status != null), @intFromBool(self.password_running), @intFromBool(self.service.daemon_off), @intFromBool(self.service.enabling) });
        if (self.service.err) |message| hash.update(message);
        if (self.password_status) |message| hash.update(message);
        for (self.service.users) |user| {
            hash.update(user.username.slice());
            hash.update(user.real_name.slice());
            hash.update(user.icon_file.slice());
            hash.update(&[_]u8{ @backingInt(user.account_type), @intFromBool(user.locked), @intFromBool(user.logged_in), @intFromBool(user.is_self) });
        }
        return hash.final();
    }

    fn disconnect(self: *View) void {
        for (self.connections.items) |c| object.signalHandlerDisconnect(c.obj, c.id);
        self.connections.clearRetainingCapacity();
        self.row_buttons.clearRetainingCapacity();
    }

    fn disconnectDialog(self: *View) void {
        for (self.dialog_connections.items) |c| object.signalHandlerDisconnect(c.obj, c.id);
        self.dialog_connections.clearRetainingCapacity();
    }

    fn rebuild(self: *View) !void {
        // Rebuilding destroys the focused body widget; drop the window's cached
        // page focus first so restore() never dereferences a freed widget.
        self.invalidate(self.focus_context, .users);
        self.disconnect();
        self.name_entry = null;
        self.name_save = null;
        self.avatar_button = null;
        self.password_button = null;
        self.add_button = null;
        self.retry_button = null;
        self.enable_button = null;
        for ([_]*gtk.Box{ self.unavailable_host, self.me_host, self.account_host, self.others_host }) |host| {
            while (host.as(gtk.Widget).getFirstChild()) |child| host.remove(child);
        }
        _ = self.arena.reset(.retain_capacity);
        const alloc = self.arena.allocator();
        const editable = self.service.source == .accounts and self.service.enabled and !self.service.busy;
        if (self.service.err) |message| {
            self.status.setText(message);
        } else if (self.password_status) |message| {
            self.status.setText(message);
        } else switch (self.service.source) {
            .none => self.status.setText(@import("i18n").dtr("pearl", "Accounts are unavailable on this computer.")),
            .passwd => self.status.setText(@import("i18n").dtr("pearl", "Read-only list from the local account database. The accounts service is unavailable, so accounts cannot be changed here.")),
            .accounts => self.status.setText(@import("i18n").dtr("pearl", "Changes on this page take effect immediately and apply to the whole system.")),
        }
        if (self.service.source == .none) {
            self.unavailable_host.as(gtk.Widget).setVisible(1);
            self.me_host.as(gtk.Widget).setVisible(0);
            self.account_host.as(gtk.Widget).setVisible(0);
            self.others_host.as(gtk.Widget).setVisible(0);
            self.unavailable_host.append(w.label(@import("i18n").dtr("pearl", "Account service unavailable"), "settings-row-title").as(gtk.Widget));
            self.unavailable_host.append(w.label(@import("i18n").dtr("pearl", "Neither the accounts service nor a readable local account database was found. Accounts cannot be listed or managed right now."), "pearl-secondary").as(gtk.Widget));
            const retry = w.wrappingButton(@import("i18n").dtr("pearl", "Retry"));
            _ = gtk.Button.signals.clicked.connect(retry, *View, retryClicked, self, .{});
            self.retry_button = retry;
            self.unavailable_host.append(retry.as(gtk.Widget));
            if (self.service.daemon_off) self.appendEnable(self.unavailable_host);
            return;
        }
        if (self.service.daemon_off) {
            self.unavailable_host.as(gtk.Widget).setVisible(1);
            self.unavailable_host.append(w.label(@import("i18n").dtr("pearl", "Account service is off"), "settings-row-title").as(gtk.Widget));
            self.unavailable_host.append(w.label(@import("i18n").dtr("pearl", "The accounts service is installed but not running. Enable it to list and manage accounts here."), "pearl-secondary").as(gtk.Widget));
            self.appendEnable(self.unavailable_host);
        } else {
            self.unavailable_host.as(gtk.Widget).setVisible(0);
        }
        self.me_host.as(gtk.Widget).setVisible(1);
        self.account_host.as(gtk.Widget).setVisible(1);
        self.others_host.as(gtk.Widget).setVisible(1);
        const me = self.service.selfUser();
        if (me) |user| {
            const row = w.row(16);
            row.as(gtk.Widget).addCssClass("settings-summary-row");
            row.append(avatarImage(user, 64));
            const texts = w.column(4);
            texts.as(gtk.Widget).setHexpand(1);
            texts.append(w.label(try alloc.dupeSentinel(u8, displayName(user), 0), "pearl-title").as(gtk.Widget));
            texts.append(w.label(try alloc.dupeSentinel(u8, try std.fmt.allocPrint(alloc, "@{s}", .{user.username.slice()}), 0), "pearl-secondary").as(gtk.Widget));
            const chips = w.row(6);
            chips.as(gtk.Widget).setMarginTop(2);
            chips.append(chip(if (user.account_type == .administrator) @import("i18n").dtr("pearl", "Administrator") else @import("i18n").dtr("pearl", "Standard"), user.account_type == .administrator));
            if (user.logged_in) chips.append(chip(@import("i18n").dtr("pearl", "Logged in"), false));
            if (user.locked) chips.append(chip(@import("i18n").dtr("pearl", "Disabled"), false));
            texts.append(chips.as(gtk.Widget));
            row.append(texts.as(gtk.Widget));
            self.me_host.append(row.as(gtk.Widget));
        }
        self.account_host.append(w.label(@import("i18n").dtr("pearl", "Your account"), "settings-group-heading").as(gtk.Widget));
        const name_row = w.row(12);
        name_row.as(gtk.Widget).addCssClass("settings-form-row");
        const name_labels = w.column(2);
        name_labels.as(gtk.Widget).setHexpand(1);
        name_labels.append(w.label(@import("i18n").dtr("pearl", "Full name"), "settings-row-title").as(gtk.Widget));
        name_labels.append(w.label(@import("i18n").dtr("pearl", "Shown on the lock screen and in the greeter."), "pearl-secondary").as(gtk.Widget));
        name_row.append(name_labels.as(gtk.Widget));
        const entry = gtk.Entry.new();
        entry.as(gtk.Widget).setValign(.center);
        if (me) |user| entry.getBuffer().setText(user.real_name.z(), @intCast(user.real_name.len));
        entry.as(gtk.Widget).setSensitive(@intFromBool(editable and me != null));
        w.name(entry.as(gtk.Widget), @import("i18n").dtr("pearl", "Full name"));
        self.name_entry = entry;
        name_row.append(entry.as(gtk.Widget));
        const save = w.wrappingButton(@import("i18n").dtr("pearl", "Save"));
        save.as(gtk.Widget).setValign(.center);
        save.as(gtk.Widget).setSensitive(@intFromBool(editable and me != null));
        _ = gtk.Button.signals.clicked.connect(save, *View, nameSaveClicked, self, .{});
        self.name_save = save;
        name_row.append(save.as(gtk.Widget));
        self.account_host.append(name_row.as(gtk.Widget));
        const avatar_row = w.row(12);
        avatar_row.as(gtk.Widget).addCssClass("settings-form-row");
        const avatar_labels = w.column(2);
        avatar_labels.as(gtk.Widget).setHexpand(1);
        avatar_labels.append(w.label(@import("i18n").dtr("pearl", "Profile picture"), "settings-row-title").as(gtk.Widget));
        avatar_labels.append(w.label(@import("i18n").dtr("pearl", "Used by the greeter, lock screen and system dialogs."), "pearl-secondary").as(gtk.Widget));
        avatar_row.append(avatar_labels.as(gtk.Widget));
        if (me) |user| avatar_row.append(avatarImage(user, 40));
        const change = w.wrappingButton(@import("i18n").dtr("pearl", "Change…"));
        change.as(gtk.Widget).setValign(.center);
        change.as(gtk.Widget).setSensitive(@intFromBool(editable and me != null));
        w.name(change.as(gtk.Widget), @import("i18n").dtr("pearl", "Change profile picture"));
        _ = gtk.Button.signals.clicked.connect(change, *View, avatarClicked, self, .{});
        self.avatar_button = change;
        avatar_row.append(change.as(gtk.Widget));
        self.account_host.append(avatar_row.as(gtk.Widget));
        const password_row = w.row(12);
        password_row.as(gtk.Widget).addCssClass("settings-form-row");
        const password_labels = w.column(2);
        password_labels.as(gtk.Widget).setHexpand(1);
        password_labels.append(w.label(@import("i18n").dtr("pearl", "Password"), "settings-row-title").as(gtk.Widget));
        password_labels.append(w.label(if (self.connected) @import("i18n").dtr("pearl", "Changed through your session's private PAM conversation.") else @import("i18n").dtr("pearl", "Connect to a Pearl session to change your password."), "pearl-secondary").as(gtk.Widget));
        password_row.append(password_labels.as(gtk.Widget));
        const password = w.wrappingButton(if (self.password_running) @import("i18n").dtr("pearl", "Cancel") else @import("i18n").dtr("pearl", "Change…"));
        password.as(gtk.Widget).setValign(.center);
        password.as(gtk.Widget).setSensitive(@intFromBool(self.connected and self.password_action != null and self.service.enabled));
        w.name(password.as(gtk.Widget), if (self.password_running) @import("i18n").dtr("pearl", "Cancel password change") else @import("i18n").dtr("pearl", "Change your password"));
        _ = gtk.Button.signals.clicked.connect(password, *View, passwordClicked, self, .{});
        self.password_button = password;
        password_row.append(password.as(gtk.Widget));
        self.account_host.append(password_row.as(gtk.Widget));
        self.others_host.append(w.label(@import("i18n").dtr("pearl", "Other users"), "settings-group-heading").as(gtk.Widget));
        self.others_host.append(w.label(@import("i18n").dtr("pearl", "Accounts on this computer. Managing them requires administrator authorization."), "pearl-secondary").as(gtk.Widget));
        var others: usize = 0;
        for (self.service.users) |user| {
            if (user.is_self) continue;
            others += 1;
            const row = gtk.Button.new();
            row.as(gtk.Widget).addCssClass("flat");
            const inner = w.row(12);
            inner.append(avatarImage(&user, 40));
            const texts = w.column(2);
            texts.as(gtk.Widget).setHexpand(1);
            texts.append(w.label(try alloc.dupeSentinel(u8, displayName(&user), 0), "settings-row-title").as(gtk.Widget));
            texts.append(w.label(try alloc.dupeSentinel(u8, try std.fmt.allocPrint(alloc, "@{s} · {s}{s}{s}", .{
                user.username.slice(),
                if (user.account_type == .administrator) @import("i18n").tr(@import("i18n").mark("Administrator")) else @import("i18n").tr(@import("i18n").mark("Standard")),
                if (user.logged_in) @import("i18n").tr(@import("i18n").mark(" · Logged in")) else "",
                if (user.locked) @import("i18n").tr(@import("i18n").mark(" · Disabled")) else "",
            }), 0), "pearl-secondary").as(gtk.Widget));
            inner.append(texts.as(gtk.Widget));
            const chevron = gtk.Image.newFromIconName("pan-end-symbolic");
            chevron.as(gtk.Widget).addCssClass("settings-chevron");
            inner.append(chevron.as(gtk.Widget));
            row.setChild(inner.as(gtk.Widget));
            w.name(row.as(gtk.Widget), try alloc.dupeSentinel(u8, try std.fmt.allocPrint(alloc, "Manage {s}", .{user.username.slice()}), 0));
            const binding = try alloc.create(UserBinding);
            binding.* = .{ .view = self, .username = try alloc.dupeSentinel(u8, user.username.slice(), 0) };
            const connection = try self.connections.addOne(a);
            connection.* = .{ .obj = row.as(gtk.Widget).as(object.Object), .id = gtk.Button.signals.clicked.connect(row, *UserBinding, userClicked, binding, .{}) };
            try self.row_buttons.append(a, .{ .username = binding.username, .button = row });
            self.others_host.append(row.as(gtk.Widget));
        }
        if (others == 0) self.others_host.append(w.label(@import("i18n").dtr("pearl", "No other accounts."), "pearl-secondary").as(gtk.Widget));
        const add_row = w.row(12);
        add_row.as(gtk.Widget).addCssClass("settings-form-row");
        const add_labels = w.column(2);
        add_labels.as(gtk.Widget).setHexpand(1);
        add_labels.append(w.label(@import("i18n").dtr("pearl", "Add an account"), "settings-row-title").as(gtk.Widget));
        add_labels.append(w.label(@import("i18n").dtr("pearl", "Create a new local user."), "pearl-secondary").as(gtk.Widget));
        add_row.append(add_labels.as(gtk.Widget));
        const add = w.wrappingButton(@import("i18n").dtr("pearl", "Add user…"));
        _ = gtk.Button.signals.clicked.connect(add, *View, addClicked, self, .{});
        add.as(gtk.Widget).setSensitive(@intFromBool(editable));
        add.as(gtk.Widget).setValign(.center);
        self.add_button = add;
        add_row.append(add.as(gtk.Widget));
        self.others_host.append(add_row.as(gtk.Widget));
        // GTK may re-cache a body focus while widgets are destroyed/created
        // above; drop it again so restore() never sees a freed widget.
        self.invalidate(self.focus_context, .users);
    }

    const UserBinding = struct { view: *View, username: [:0]const u8 };
    pub const RowButton = struct { username: [:0]const u8, button: *gtk.Button };

    fn displayName(user: *const accounts.User) []const u8 {
        return if (user.real_name.len > 0) user.real_name.slice() else user.username.slice();
    }

    fn chip(text: [:0]const u8, accent: bool) *gtk.Widget {
        const label = w.label(text, "pearl-secondary");
        // w.label expands to fill; chips must hug their text instead.
        label.as(gtk.Widget).setHexpand(0);
        label.as(gtk.Widget).setHalign(.start);
        label.setWrap(0);
        label.as(gtk.Widget).addCssClass("settings-chip");
        if (accent) label.as(gtk.Widget).addCssClass("settings-chip-accent");
        return label.as(gtk.Widget);
    }

    fn avatarImage(user: *const accounts.User, size: c_int) *gtk.Widget {
        if (user.icon_file.len > 0) {
            if (pixbuf.Pixbuf.newFromFileAtScale(user.icon_file.z(), size, size, 1, null)) |loaded| {
                defer loaded.unref();
                const texture = gdk.Texture.newForPixbuf(loaded);
                defer texture.unref();
                const image = gtk.Image.newFromPaintable(texture.as(gdk.Paintable));
                image.setPixelSize(size);
                // Clip to a circle here too, so pictures saved before the
                // circular encode still render round.
                image.as(gtk.Widget).addCssClass("users-avatar");
                image.as(gtk.Widget).setOverflow(.hidden);
                return image.as(gtk.Widget);
            }
        }
        const image = w.icon("pearl-avatar-default-symbolic");
        image.setPixelSize(size);
        return image.as(gtk.Widget);
    }

    fn retryClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.service.reload();
    }

    /// The enable offer exists only while the daemon's unit is installed and
    /// off; the service withdraws it once the daemon answers.
    fn appendEnable(self: *View, host: *gtk.Box) void {
        const button = w.wrappingButton(if (self.service.enabling) @import("i18n").dtr("pearl", "Enabling…") else @import("i18n").dtr("pearl", "Enable accounts service"));
        button.as(gtk.Widget).setHalign(.start);
        button.as(gtk.Widget).setSensitive(@intFromBool(self.service.enabled and !self.service.enabling));
        w.name(button.as(gtk.Widget), @import("i18n").dtr("pearl", "Enable and start the accounts service"));
        _ = gtk.Button.signals.clicked.connect(button, *View, enableClicked, self, .{});
        self.enable_button = button;
        host.append(button.as(gtk.Widget));
    }

    fn enableClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.service.enableDaemon();
    }

    fn nameSaveClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        const entry = self.name_entry orelse return;
        const me = self.service.selfUser() orelse return;
        const text = std.mem.span(entry.as(gtk.Editable).getText());
        self.service.setRealName(me.username.slice(), text) catch |err| {
            self.status.setText(errorText(err));
        };
    }

    fn avatarClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        const me = self.service.selfUser() orelse return;
        self.openDialog(.avatar, me.username.slice());
    }

    fn passwordClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        if (self.password_running) {
            if (self.cancel_action) |action| action(self.password_context);
        } else if (self.password_action) |action| action(self.password_context);
    }

    fn addClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.openDialog(.add, "");
    }

    fn userClicked(_: *gtk.Button, binding: *UserBinding) callconv(.c) void {
        binding.view.openDialog(.user, binding.username);
    }

    fn parentWindow(self: *View) ?*gtk.Window {
        const root = self.root.as(gtk.Widget).getRoot() orelse return null;
        return object.ext.cast(gtk.Window, root);
    }

    fn dialogUsername(self: *const View) []const u8 {
        return self.dialog_user[0 .. std.mem.indexOfScalar(u8, &self.dialog_user, 0) orelse 255];
    }

    fn openDialog(self: *View, kind: DialogKind, username: []const u8) void {
        self.closeDialog();
        const parent = self.parentWindow() orelse return;
        const dialog = gtk.Dialog.new();
        _ = dialog.ref();
        self.dialog = dialog;
        self.dialog_kind = kind;
        var incoming: [256:0]u8 = @splat(0);
        const len = @min(username.len, 255);
        @memcpy(incoming[0..len], username[0..len]);
        self.dialog_user = incoming;
        self.secrets = @splat(null);
        const window = dialog.as(gtk.Window);
        window.setTransientFor(parent);
        window.setModal(0);
        window.setDefaultSize(480, -1);
        const box = dialog.getContentArea();
        box.setSpacing(12);
        box.as(gtk.Widget).setMarginTop(16);
        box.as(gtk.Widget).setMarginBottom(16);
        box.as(gtk.Widget).setMarginStart(16);
        box.as(gtk.Widget).setMarginEnd(16);
        switch (kind) {
            .avatar => self.buildAvatarDialog(box),
            .user => self.buildUserDialog(box),
            .reset => self.buildResetDialog(box),
            .add => self.buildAddDialog(box),
            .remove => self.buildRemoveDialog(box),
            .none => unreachable,
        }
        _ = dialog.addButton(@import("i18n").dtr("pearl", "Cancel"), @backingInt(gtk.ResponseType.cancel));
        _ = gtk.Dialog.signals.response.connect(dialog, *View, dialogResponse, self, .{});
        window.present();
        switch (kind) {
            .add => {
                if (self.add_dialog) |b| _ = b.name.as(gtk.Widget).grabFocus();
            },
            .reset => {
                if (self.secrets[0]) |e| _ = e.as(gtk.Widget).grabFocus();
            },
            .user => {
                if (self.user_dialog) |b| _ = b.combo.as(gtk.Widget).grabFocus();
            },
            .remove => {
                if (self.remove_keep) |k| _ = k.as(gtk.Widget).grabFocus();
            },
            else => {},
        }
    }

    fn closeDialog(self: *View) void {
        const dialog = self.dialog orelse return;
        for (&self.color_bindings) |*slot| {
            if (slot.*) |binding| a.destroy(binding);
            slot.* = null;
        }
        self.dialog = null;
        self.dialog_kind = .none;
        for (self.secrets) |entry| {
            if (entry) |secret| secret.getBuffer().setText("", 0);
        }
        self.secrets = @splat(null);
        self.disconnectDialog();
        if (self.user_dialog) |binding| a.destroy(binding);
        self.user_dialog = null;
        if (self.add_dialog) |binding| a.destroy(binding);
        self.add_dialog = null;
        self.remove_delete = null;
        self.remove_keep = null;
        self.accept_button = null;
        dialog.as(gtk.Window).destroy();
        dialog.unref();
    }

    fn dialogResponse(dialog: *gtk.Dialog, response: c_int, self: *View) callconv(.c) void {
        _ = dialog;
        const kind = self.dialog_kind;
        if (response == @backingInt(gtk.ResponseType.accept)) {
            switch (kind) {
                .add => self.createAccepted(),
                .remove => self.removeAccepted(),
                .reset => self.resetAccepted(),
                .user => self.userAccepted(),
                else => {},
            }
        }
        self.closeDialog();
    }

    fn secretEntry(self: *View, box: *gtk.Box, label_text: [:0]const u8, index: usize) *gtk.Entry {
        const field = w.column(4);
        field.append(w.label(label_text, "settings-row-title").as(gtk.Widget));
        const entry = gtk.Entry.new();
        entry.setVisibility(0);
        w.name(entry.as(gtk.Widget), label_text);
        field.append(entry.as(gtk.Widget));
        box.append(field.as(gtk.Widget));
        if (index < self.secrets.len) self.secrets[index] = entry;
        return entry;
    }

    fn addAcceptButton(self: *View, text: [:0]const u8) void {
        const dialog = self.dialog orelse return;
        const button = dialog.addButton(text, @backingInt(gtk.ResponseType.accept));
        button.addCssClass("suggested-action");
        self.accept_button = object.ext.cast(gtk.Button, button);
    }

    fn buildAvatarDialog(self: *View, box: *gtk.Box) void {
        box.append(w.label(@import("i18n").dtr("pearl", "Profile picture"), "pearl-title").as(gtk.Widget));
        box.append(w.label(@import("i18n").dtr("pearl", "Choose a color, or pick an image. Images are re-encoded and size-limited before they reach the accounts service."), "pearl-secondary").as(gtk.Widget));
        const colors = w.row(8);
        for (swatches, 0..) |_, i| {
            const button = gtk.Button.new();
            button.as(gtk.Widget).addCssClass("settings-swatch");
            button.as(gtk.Widget).addCssClass(std.fmt.allocPrintSentinel(self.arena.allocator(), "users-swatch-{d}", .{i}, 0) catch return);
            w.name(button.as(gtk.Widget), @import("i18n").dtr("pearl", "Profile color"));
            const binding = a.create(ColorBinding) catch return;
            binding.* = .{ .view = self, .index = i };
            self.color_bindings[i] = binding;
            const connection = self.dialog_connections.addOne(a) catch return;
            connection.* = .{ .obj = button.as(gtk.Widget).as(object.Object), .id = gtk.Button.signals.clicked.connect(button, *ColorBinding, colorClicked, binding, .{}) };
            colors.append(button.as(gtk.Widget));
        }
        box.append(colors.as(gtk.Widget));
        const choose = w.wrappingButton(@import("i18n").dtr("pearl", "Choose image…"));
        const connection = self.dialog_connections.addOne(a) catch return;
        connection.* = .{ .obj = choose.as(gtk.Widget).as(object.Object), .id = gtk.Button.signals.clicked.connect(choose, *View, chooseImageClicked, self, .{}) };
        box.append(choose.as(gtk.Widget));
    }

    const ColorBinding = struct { view: *View, index: usize };

    fn colorClicked(_: *gtk.Button, binding: *ColorBinding) callconv(.c) void {
        const self = binding.view;
        const me = self.service.selfUser() orelse return;
        const alloc = self.arena.allocator();
        const path = avatarPath(alloc) catch return;
        writeColorAvatar(path, swatches[binding.index], displayName(me)) catch {
            self.status.setText(@import("i18n").dtr("pearl", "The profile picture could not be written."));
            return;
        };
        self.service.setIconFile(me.username.slice(), path) catch |err| {
            self.status.setText(errorText(err));
        };
        self.closeDialog();
    }

    fn chooseImageClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        if (self.job != null or self.picker != null or self.crop != null) return;
        const parent = self.parentWindow() orelse return;
        const picker = files.create(@import("i18n").dtr("pearl", "Profile picture"), .open);
        files.setStateKey(picker, "first-party/users-avatar");
        self.picker = picker;
        _ = picker.ref();
        const window = picker.as(gtk.Window);
        window.setTransientFor(parent);
        window.setModal(0);
        window.setDefaultSize(1040, 680);
        files.setLocalOnly(picker, 1);
        const filter = gtk.FileFilter.new();
        filter.addMimeType("image/png");
        filter.addMimeType("image/jpeg");
        filter.setName(@import("i18n").dtr("pearl", "Images"));
        files.addFilter(picker, filter);
        filter.unref();
        _ = gtk.Dialog.signals.response.connect(picker, *View, imagePicked, self, .{});
        window.present();
    }

    fn closePicker(self: *View) void {
        const picker = self.picker orelse return;
        self.picker = null;
        picker.as(gtk.Window).destroy();
        picker.unref();
    }

    fn imagePicked(dialog: *gtk.Dialog, response: c_int, self: *View) callconv(.c) void {
        if (response != @backingInt(gtk.ResponseType.accept)) {
            self.closePicker();
            return;
        }
        const picked: ?[:0]u8 = blk: {
            const file = files.getFile(dialog) orelse break :blk null;
            defer file.unref();
            const path = file.getPath() orelse break :blk null;
            defer glib.free(path);
            break :blk a.dupeSentinel(u8, std.mem.span(path), 0) catch null;
        };
        // Retire the chooser and the avatar dialog before presenting the crop
        // editor: destroying an older transient afterwards can raise it back
        // over the new window, and the avatar dialog has served its purpose
        // once an image is chosen (the color swatches close it too).
        self.closePicker();
        const path = picked orelse return;
        defer a.free(path);
        if (self.job != null or self.crop != null) return;
        const parent = self.parentWindow() orelse return;
        // Freeze the account now: another dialog opened while the crop editor
        // is up would overwrite dialog_user before the job reads it.
        self.crop_user = self.dialog_user;
        self.closeDialog();
        self.crop = avatar_crop.Window.open(parent, path, .{
            .context = self,
            .applied = cropApplied,
            .closed = cropClosed,
        }) catch {
            self.status.setText(@import("i18n").dtr("pearl", "The image could not be used as a profile picture."));
            return;
        };
    }

    fn cropApplied(context: *anyopaque, path: [:0]const u8, rect: avatar_crop.Rect) void {
        const self: *View = @ptrCast(@alignCast(context));
        self.startImageJob(path, rect);
    }

    fn cropClosed(context: *anyopaque) void {
        const self: *View = @ptrCast(@alignCast(context));
        self.crop = null;
    }

    fn closeCrop(self: *View) void {
        const crop = self.crop orelse return;
        self.crop = null;
        crop.destroy();
    }

    fn startImageJob(self: *View, path: [:0]const u8, rect: ?avatar_crop.Rect) void {
        const job = a.create(Job) catch return;
        job.* = .{ .owner = self, .arena = .init(a), .cancel = gio.Cancellable.new(), .source = undefined, .username = self.crop_user, .rect = rect };
        job.source = job.arena.allocator().dupeSentinel(u8, path, 0) catch {
            job.destroy();
            return;
        };
        self.job = job;
        self.status.setText(@import("i18n").dtr("pearl", "Preparing profile picture…"));
        const task = gio.Task.new(null, job.cancel, Job.completed, job);
        task.setCheckCancellable(0);
        _ = task.setReturnOnCancel(0);
        task.setTaskData(job, null);
        task.runInThread(Job.work);
        task.unref();
    }

    fn buildUserDialog(self: *View, box: *gtk.Box) void {
        const user = self.service.find(self.dialogUsername()) orelse return;
        box.append(w.label(self.arena.allocator().dupeSentinel(u8, displayName(user), 0) catch return, "pearl-title").as(gtk.Widget));
        box.append(w.label(user.username.z(), "pearl-secondary").as(gtk.Widget));
        const type_field = w.column(4);
        type_field.append(w.label(@import("i18n").dtr("pearl", "Account type"), "settings-row-title").as(gtk.Widget));
        const combo = gtk.ComboBoxText.new();
        combo.append("standard", @import("i18n").dtr("pearl", "Standard"));
        combo.append("administrator", @import("i18n").dtr("pearl", "Administrator"));
        _ = combo.as(gtk.ComboBox).setActiveId(if (user.account_type == .administrator) "administrator" else "standard");
        type_field.append(combo.as(gtk.Widget));
        box.append(type_field.as(gtk.Widget));
        const locked_row = w.row(12);
        const locked_labels = w.column(2);
        locked_labels.as(gtk.Widget).setHexpand(1);
        locked_labels.append(w.label(@import("i18n").dtr("pearl", "Account disabled"), "settings-row-title").as(gtk.Widget));
        locked_labels.append(w.label(@import("i18n").dtr("pearl", "Prevents login without deleting the account."), "pearl-secondary").as(gtk.Widget));
        locked_row.append(locked_labels.as(gtk.Widget));
        const locked = gtk.Switch.new();
        locked.setActive(@intFromBool(user.locked));
        locked.as(gtk.Widget).setValign(.center);
        w.name(locked.as(gtk.Widget), @import("i18n").dtr("pearl", "Account disabled"));
        locked_row.append(locked.as(gtk.Widget));
        box.append(locked_row.as(gtk.Widget));
        const reset = w.wrappingButton(@import("i18n").dtr("pearl", "Reset password…"));
        const reset_connection = self.dialog_connections.addOne(a) catch return;
        reset_connection.* = .{ .obj = reset.as(gtk.Widget).as(object.Object), .id = gtk.Button.signals.clicked.connect(reset, *View, resetClicked, self, .{}) };
        box.append(reset.as(gtk.Widget));
        const remove = w.wrappingButton(@import("i18n").dtr("pearl", "Remove user…"));
        remove.as(gtk.Widget).addCssClass("destructive-action");
        const remove_connection = self.dialog_connections.addOne(a) catch return;
        remove_connection.* = .{ .obj = remove.as(gtk.Widget).as(object.Object), .id = gtk.Button.signals.clicked.connect(remove, *View, removeClicked, self, .{}) };
        box.append(remove.as(gtk.Widget));
        const binding = a.create(UserDialogBinding) catch return;
        binding.* = .{ .view = self, .combo = combo, .locked = locked, .reset_button = reset, .remove_button = remove };
        self.user_dialog = binding;
        self.addAcceptButton(@import("i18n").dtr("pearl", "Apply"));
    }

    const UserDialogBinding = struct { view: *View, combo: *gtk.ComboBoxText, locked: *gtk.Switch, reset_button: *gtk.Button, remove_button: *gtk.Button };

    fn userAccepted(self: *View) void {
        const binding = self.user_dialog orelse return;
        const username = self.dialogUsername();
        const user = self.service.find(username) orelse return;
        const id = binding.combo.as(gtk.ComboBox).getActiveId() orelse return;
        const administrator = std.mem.eql(u8, std.mem.span(id), "administrator");
        if (administrator != (user.account_type == .administrator)) {
            self.service.setAccountType(username, administrator) catch |err| {
                self.status.setText(errorText(err));
                return;
            };
        }
        const locked = binding.locked.getActive() != 0;
        if (locked != user.locked) {
            self.service.setLocked(username, locked) catch |err| {
                self.status.setText(errorText(err));
            };
        }
    }

    fn resetClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.openDialog(.reset, self.dialogUsername());
    }

    fn removeClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.openDialog(.remove, self.dialogUsername());
    }

    fn buildResetDialog(self: *View, box: *gtk.Box) void {
        box.append(w.label(@import("i18n").dtr("pearl", "Reset password"), "pearl-title").as(gtk.Widget));
        box.append(w.label(@import("i18n").dtr("pearl", "Administrator authorization applies to this operation. The accounts service hashes the password; it is never logged."), "pearl-secondary").as(gtk.Widget));
        _ = self.secretEntry(box, @import("i18n").dtr("pearl", "New password"), 0);
        _ = self.secretEntry(box, @import("i18n").dtr("pearl", "Confirm password"), 1);
        self.addAcceptButton(@import("i18n").dtr("pearl", "Reset password"));
    }

    fn resetAccepted(self: *View) void {
        const username = self.dialogUsername();
        const pw = self.secrets[0] orelse return;
        const confirm = self.secrets[1] orelse return;
        const password = std.mem.span(pw.as(gtk.Editable).getText());
        const repeated = std.mem.span(confirm.as(gtk.Editable).getText());
        if (!std.mem.eql(u8, password, repeated)) {
            self.status.setText(@import("i18n").dtr("pearl", "The passwords do not match."));
            return;
        }
        self.service.setPassword(username, password) catch |err| {
            self.status.setText(errorText(err));
        };
    }

    fn buildRemoveDialog(self: *View, box: *gtk.Box) void {
        const user = self.service.find(self.dialogUsername()) orelse return;
        box.append(w.label(@import("i18n").dtr("pearl", "Remove account"), "pearl-title").as(gtk.Widget));
        box.append(w.label(user.username.z(), "pearl-secondary").as(gtk.Widget));
        box.append(w.label(@import("i18n").dtr("pearl", "This removes the account from this computer. This cannot be undone."), "pearl-secondary").as(gtk.Widget));
        const keep = gtk.CheckButton.newWithLabel(@import("i18n").dtr("pearl", "Keep files (home directory remains)"));
        keep.setActive(1);
        const delete = gtk.CheckButton.newWithLabel(@import("i18n").dtr("pearl", "Delete files (home directory is removed)"));
        delete.setGroup(keep);
        box.append(keep.as(gtk.Widget));
        box.append(delete.as(gtk.Widget));
        self.remove_delete = delete;
        self.remove_keep = keep;
        self.addAcceptButton(@import("i18n").dtr("pearl", "Remove user"));
    }

    fn removeAccepted(self: *View) void {
        const delete = self.remove_delete orelse return;
        self.service.deleteUser(self.dialogUsername(), delete.getActive() != 0) catch |err| {
            self.status.setText(errorText(err));
        };
    }

    fn buildAddDialog(self: *View, box: *gtk.Box) void {
        box.append(w.label(@import("i18n").dtr("pearl", "Add user"), "pearl-title").as(gtk.Widget));
        box.append(w.label(@import("i18n").dtr("pearl", "Create a local account. The username must be unique and start with a lowercase letter or underscore."), "pearl-secondary").as(gtk.Widget));
        const name_field = w.column(4);
        name_field.append(w.label(@import("i18n").dtr("pearl", "Full name"), "settings-row-title").as(gtk.Widget));
        const name = gtk.Entry.new();
        w.name(name.as(gtk.Widget), @import("i18n").dtr("pearl", "Full name"));
        name_field.append(name.as(gtk.Widget));
        box.append(name_field.as(gtk.Widget));
        const username_field = w.column(4);
        username_field.append(w.label(@import("i18n").dtr("pearl", "Username"), "settings-row-title").as(gtk.Widget));
        const username = gtk.Entry.new();
        w.name(username.as(gtk.Widget), @import("i18n").dtr("pearl", "Username"));
        username_field.append(username.as(gtk.Widget));
        box.append(username_field.as(gtk.Widget));
        const type_field = w.column(4);
        type_field.append(w.label(@import("i18n").dtr("pearl", "Account type"), "settings-row-title").as(gtk.Widget));
        const combo = gtk.ComboBoxText.new();
        combo.append("standard", @import("i18n").dtr("pearl", "Standard"));
        combo.append("administrator", @import("i18n").dtr("pearl", "Administrator"));
        _ = combo.as(gtk.ComboBox).setActiveId("standard");
        type_field.append(combo.as(gtk.Widget));
        box.append(type_field.as(gtk.Widget));
        const now = gtk.CheckButton.newWithLabel(@import("i18n").dtr("pearl", "Set password now"));
        now.setActive(1);
        const later = gtk.CheckButton.newWithLabel(@import("i18n").dtr("pearl", "Choose password at next login"));
        later.setGroup(now);
        box.append(now.as(gtk.Widget));
        box.append(later.as(gtk.Widget));
        const warning = w.label(@import("i18n").dtr("pearl", "The Pearl greeter cannot change an expired password at sign-in yet. An administrator will need to reset this password before the first login."), "pearl-secondary");
        warning.setWrap(1);
        warning.as(gtk.Widget).setVisible(0);
        box.append(warning.as(gtk.Widget));
        const pw = self.secretEntry(box, @import("i18n").dtr("pearl", "Password"), 0);
        const pw2 = self.secretEntry(box, @import("i18n").dtr("pearl", "Confirm password"), 1);
        const binding = a.create(AddBinding) catch return;
        binding.* = .{ .view = self, .name = name, .username = username, .combo = combo, .now = now, .later = later, .warning = warning, .pw = pw, .pw2 = pw2 };
        self.add_dialog = binding;
        const later_connection = self.dialog_connections.addOne(a) catch return;
        later_connection.* = .{ .obj = later.as(gtk.Widget).as(object.Object), .id = object.Object.signals.notify.connect(later.as(gtk.Widget).as(object.Object), *AddBinding, laterToggled, binding, .{ .detail = "active" }) };
        const name_connection = self.dialog_connections.addOne(a) catch return;
        name_connection.* = .{ .obj = name.as(gtk.Widget).as(object.Object), .id = object.Object.signals.notify.connect(name.as(gtk.Widget).as(object.Object), *AddBinding, nameChanged, binding, .{ .detail = "text" }) };
        self.addAcceptButton(@import("i18n").dtr("pearl", "Create account"));
    }

    const AddBinding = struct {
        view: *View,
        name: *gtk.Entry,
        username: *gtk.Entry,
        combo: *gtk.ComboBoxText,
        now: *gtk.CheckButton,
        later: *gtk.CheckButton,
        warning: *gtk.Label,
        pw: *gtk.Entry,
        pw2: *gtk.Entry,
        username_touched: bool = false,
    };

    fn laterToggled(_: *object.Object, _: *object.ParamSpec, binding: *AddBinding) callconv(.c) void {
        const later = binding.later.getActive() != 0;
        binding.warning.as(gtk.Widget).setVisible(@intFromBool(later));
        binding.pw.as(gtk.Widget).setSensitive(@intFromBool(!later));
        binding.pw2.as(gtk.Widget).setSensitive(@intFromBool(!later));
    }

    fn nameChanged(_: *object.Object, _: *object.ParamSpec, binding: *AddBinding) callconv(.c) void {
        if (binding.username_touched) return;
        const text = std.mem.span(binding.name.as(gtk.Editable).getText());
        var buffer: [33:0]u8 = @splat(0);
        var len: usize = 0;
        for (text) |c| {
            const lower = std.ascii.toLower(c);
            if ((lower >= 'a' and lower <= 'z') or (lower >= '0' and lower <= '9')) {
                if (len == 32) break;
                buffer[len] = lower;
                len += 1;
            }
        }
        binding.username.getBuffer().setText(&buffer, @intCast(len));
    }

    fn createAccepted(self: *View) void {
        const binding = self.add_dialog orelse return;
        const name = std.mem.span(binding.name.as(gtk.Editable).getText());
        const username = std.mem.span(binding.username.as(gtk.Editable).getText());
        const id = binding.combo.as(gtk.ComboBox).getActiveId() orelse return;
        const later = binding.later.getActive() != 0;
        const password = std.mem.span(binding.pw.as(gtk.Editable).getText());
        const repeated = std.mem.span(binding.pw2.as(gtk.Editable).getText());
        if (!later and !std.mem.eql(u8, password, repeated)) {
            self.status.setText(@import("i18n").dtr("pearl", "The passwords do not match."));
            return;
        }
        self.service.createUser(.{
            .username = username,
            .real_name = name,
            .administrator = std.mem.eql(u8, std.mem.span(id), "administrator"),
            .password = if (later) null else password,
            .password_at_login = later,
        }) catch |err| {
            self.status.setText(errorText(err));
        };
    }

    fn errorText(err: anyerror) [:0]const u8 {
        return switch (err) {
            error.Locked => @import("i18n").dtr("pearl", "The session is locked. Account changes are unavailable."),
            error.Unavailable => @import("i18n").dtr("pearl", "The accounts service is unavailable."),
            error.Busy => @import("i18n").dtr("pearl", "Another account change is still in progress."),
            error.LastAdministrator => @import("i18n").dtr("pearl", "The last administrator account cannot be demoted, disabled or removed."),
            error.SelfRemove => @import("i18n").dtr("pearl", "You cannot remove your own account."),
            error.SelfLock => @import("i18n").dtr("pearl", "You cannot disable your own account."),
            error.LoggedIn => @import("i18n").dtr("pearl", "This account is logged in. Log out before removing it."),
            error.InvalidUsername => @import("i18n").dtr("pearl", "Usernames start with a lowercase letter or underscore and use lowercase letters, digits, hyphens and underscores."),
            error.DuplicateUsername => @import("i18n").dtr("pearl", "That username is already taken."),
            error.InvalidName => @import("i18n").dtr("pearl", "Enter a full name (1–256 characters)."),
            error.InvalidPassword => @import("i18n").dtr("pearl", "Use a password of 8–256 characters."),
            else => @import("i18n").dtr("pearl", "The accounts service rejected the change."),
        };
    }
};

fn avatarPath(alloc: std.mem.Allocator) ![:0]u8 {
    const cache = std.mem.span(glib.getUserCacheDir());
    const dir = try std.fmt.allocPrintSentinel(alloc, "{s}/pearl", .{cache}, 0);
    _ = glib.mkdirWithParents(dir, 0o700);
    return std.fmt.allocPrintSentinel(alloc, "{s}/avatar.png", .{dir}, 0);
}

fn writeColorAvatar(path: [:0]const u8, color: [3]f64, name: []const u8) !void {
    const surface = cairo.Surface.imageCreate(.argb32, avatar_size, avatar_size);
    defer cairo.Surface.destroy(surface);
    const cr = cairo.Context.create(surface);
    defer cairo.Context.destroy(cr);
    cairo.Context.setSourceRgb(cr, color[0], color[1], color[2]);
    cairo.Context.arc(cr, avatar_size / 2, avatar_size / 2, avatar_size / 2, 0, 2 * std.math.pi);
    cairo.Context.fill(cr);
    var initials: [2:0]u8 = .{ ' ', ' ' };
    var count: usize = 0;
    var words = std.mem.tokenizeScalar(u8, name, ' ');
    while (words.next()) |word| {
        if (count == 2) break;
        if (word.len == 0) continue;
        initials[count] = std.ascii.toUpper(word[0]);
        count += 1;
    }
    if (count == 0) {
        initials[0] = '?';
        count = 1;
    }
    cairo.Context.selectFontFace(cr, "sans", .normal, .bold);
    cairo.Context.setFontSize(cr, 200);
    var extents: cairo.TextExtents = undefined;
    cairo.Context.textExtents(cr, &initials, &extents);
    cairo.Context.setSourceRgb(cr, 1, 1, 1);
    cairo.Context.moveTo(cr, avatar_size / 2 - extents.width / 2 - extents.x_bearing, avatar_size / 2 - extents.height / 2 - extents.y_bearing);
    cairo.Context.showText(cr, &initials);
    if (cairo.Surface.writeToPng(surface, path) != .success) return error.Write;
}
