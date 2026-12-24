//! KDE Connect flyout with device list and in-flyout interaction pages.
const std = @import("std");
const glib = @import("glib2");
const gtk = @import("gtk4");
const object = @import("gobject2");
const w = @import("libpearl").widgets;
const i18n = @import("i18n");
const service_mod = @import("../services/kdeconnect.zig");
const registry = @import("../kdeconnect/plugins/registry.zig");
const ui = @import("../settings/live_protocol.zig");
const Service = @import("../config/service.zig").Service;
const kc = @import("../ui/components/kdeconnect.zig");
const messaging_mod = @import("kdeconnect_messaging.zig");
const a = std.heap.c_allocator;

const Connection = struct { object: *object.Object, id: c_ulong };
const ActionKind = enum { pair, accept_pair, reject_pair, unpair, connect, refresh, retry_conflict, messages, ring, share_text, share_file };
const Action = struct { view: *View, id: []const u8, kind: ActionKind, serial: ?u64 = null };
const ButtonStyle = enum { normal, primary, destructive };
const MainPage = enum { root, messages, share_text, pair, reply };
pub const Size = struct { width: i32, height: i32 };

pub const View = struct {
    service: *service_mod.KdeConnect,
    preferences: ?*Service,
    owner: ?service_mod.Owner,
    root: *gtk.Box,
    stack: *gtk.Stack,
    page: MainPage = .root,
    layout_context: ?*anyopaque = null,
    layout_changed: ?*const fn (?*anyopaque) void = null,
    status_box: *gtk.Box,
    status_icon: *gtk.Image,
    status_title: *gtk.Label,
    status_detail: *gtk.Label,
    devices: *gtk.Box,
    message: *gtk.Label,
    global_action: *gtk.Button,
    global_action_kind: ActionKind = .refresh,
    global_signal: c_ulong = 0,
    arena: std.heap.ArenaAllocator,
    device_connections: std.ArrayList(Connection) = .empty,
    picker: ?*gtk.FileChooserNative = null,
    share_device: [38]u8 = @splat(0),
    share_device_len: usize = 0,
    messaging: ?*messaging_mod.View = null,
    messaging_device: [38]u8 = @splat(0),
    messaging_device_len: usize = 0,
    share_page: ?*gtk.Box = null,
    share_subtitle: ?*gtk.Label = null,
    share_entry: ?*gtk.Entry = null,
    share_message: ?*gtk.Label = null,
    pair_page: ?*gtk.Box = null,
    pair_subtitle: ?*gtk.Label = null,
    pair_key: ?*gtk.Label = null,
    pair_message: ?*gtk.Label = null,
    pair_device_id: [38]u8 = @splat(0),
    pair_device_id_len: usize = 0,
    pair_serial: u64 = 0,
    reply_page: ?*gtk.Box = null,
    reply_entry: ?*gtk.Entry = null,
    reply_message: ?*gtk.Label = null,
    reply_pearl_id: u32 = 0,

    pub fn validOwner(self: *View) ?service_mod.Owner {
        if (self.service.locked) return null;
        const owner = self.owner orelse return null;
        if (!self.service.interest.contains(owner)) return null;
        return owner;
    }

    fn setMessage(self: *View, text: [:0]const u8) void {
        if (std.mem.eql(u8, std.mem.span(self.message.getText()), text)) return;
        self.message.setText(text);
        if (text.len != 0) self.message.as(gtk.Accessible).announce(text, .low);
    }

    fn setInlineMessage(_: *View, label: ?*gtk.Label, text: [:0]const u8) void {
        if (label) |value| value.setText(text);
    }

    pub fn setLayoutChanged(self: *View, context: ?*anyopaque, callback: *const fn (?*anyopaque) void) void {
        self.layout_context = context;
        self.layout_changed = callback;
    }

    fn notifyLayout(self: *View) void {
        if (self.layout_changed) |callback| callback(self.layout_context);
    }

    fn showPage(self: *View, page: MainPage) void {
        self.page = page;
        self.stack.setVisibleChildName(switch (page) {
            .root => "root",
            .messages => "messages",
            .share_text => "share_text",
            .pair => "pair",
            .reply => "reply",
        });
        self.notifyLayout();
    }

    fn showRoot(self: *View) void {
        self.showPage(.root);
    }

    pub fn handleEscape(self: *View) bool {
        if (self.page == .messages) if (self.messaging) |view| {
            if (view.handleBack()) return true;
        };
        if (self.page != .root) {
            self.showRoot();
            return true;
        }
        return false;
    }

    pub fn hasPicker(self: *View) bool {
        if (self.picker != null) return true;
        if (self.messaging) |view| return view.hasPicker();
        return false;
    }

    pub fn preferredSize(self: *View) Size {
        if (self.page == .messages) if (self.messaging) |view| {
            const size = view.preferredSize();
            return .{ .width = size.width, .height = size.height };
        };
        return switch (self.page) {
            .root => .{ .width = 440, .height = 560 },
            .messages => .{ .width = 620, .height = 660 },
            .share_text, .pair, .reply => .{ .width = 480, .height = 540 },
        };
    }

    fn pageBackClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.showRoot();
    }

    fn ensureSharePage(self: *View) !*gtk.Box {
        if (self.share_page) |page| return page;
        const page = w.column(0);
        page.as(gtk.Widget).setVexpand(1);
        page.as(gtk.Widget).setHexpand(1);
        const header = w.row(16);
        header.as(gtk.Widget).addCssClass("settings-page-header");
        const back = w.iconButton(w.backIcon(i18n.rtl()), i18n.dtr("pearl", "Back"));
        back.as(gtk.Widget).setValign(.center);
        _ = gtk.Button.signals.clicked.connect(back, *View, pageBackClicked, self, .{});
        header.append(back.as(gtk.Widget));
        const heading = w.column(4);
        heading.as(gtk.Widget).setHexpand(1);
        heading.as(gtk.Widget).setValign(.center);
        heading.append(w.label(i18n.dtr("pearl", "Share text"), "settings-heading").as(gtk.Widget));
        const subtitle = w.label(i18n.dtr("pearl", "Share with the paired device"), "pearl-secondary");
        heading.append(subtitle.as(gtk.Widget));
        header.append(heading.as(gtk.Widget));
        page.append(header.as(gtk.Widget));
        const body = w.column(16);
        body.as(gtk.Widget).addCssClass("settings-body");
        body.as(gtk.Widget).setVexpand(1);
        const card = kc.group(body, i18n.dtr("pearl", "Text or URL"));
        const entry = gtk.Entry.new();
        entry.setPlaceholderText(i18n.dtr("pearl", "Text or URL"));
        entry.as(gtk.Widget).setHexpand(1);
        _ = kc.fieldRow(card, i18n.dtr("pearl", "Content"), null, entry.as(gtk.Widget));
        w.name(entry.as(gtk.Widget), i18n.dtr("pearl", "Text or URL"));
        page.append(body.as(gtk.Widget));
        const footer = w.column(8);
        footer.as(gtk.Widget).addCssClass("settings-footer");
        const line = w.row(16);
        line.as(gtk.Widget).addCssClass("settings-footer-line");
        const message = w.label("", "pearl-secondary");
        message.setWrap(1);
        message.as(gtk.Widget).setHexpand(1);
        message.as(gtk.Widget).setValign(.center);
        line.append(message.as(gtk.Widget));
        const actions = w.row(8);
        actions.as(gtk.Widget).setValign(.center);
        actions.as(gtk.Widget).setHalign(.end);
        const cancel = w.wrappingButton(i18n.dtr("pearl", "Cancel"));
        const share = w.wrappingButton(i18n.dtr("pearl", "Share"));
        share.as(gtk.Widget).addCssClass("pearl-primary");
        for ([_]*gtk.Button{ cancel, share }) |button| button.as(gtk.Widget).setValign(.center);
        actions.append(cancel.as(gtk.Widget));
        actions.append(share.as(gtk.Widget));
        line.append(actions.as(gtk.Widget));
        footer.append(line.as(gtk.Widget));
        page.append(footer.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(cancel, *View, pageBackClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(share, *View, shareTextSend, self, .{});
        _ = self.stack.addNamed(page.as(gtk.Widget), "share_text");
        self.share_page = page;
        self.share_subtitle = subtitle;
        self.share_entry = entry;
        self.share_message = message;
        return page;
    }

    fn openShareText(self: *View, id: []const u8) void {
        if (id.len == 0 or id.len > self.share_device.len) return;
        if (self.validOwner() == null) {
            self.setMessage(i18n.dtr("pearl", "Session is locked"));
            return;
        }
        _ = self.ensureSharePage() catch |err| {
            self.setMessage(kc.errorText(err));
            return;
        };
        @memcpy(self.share_device[0..id.len], id);
        self.share_device_len = id.len;
        if (self.share_subtitle) |label| {
            if (self.service.devices.findConst(id)) |device| {
                if (device.name.slice().len != 0) {
                    var buffer: [320]u8 = undefined;
                    const text = std.mem.printSentinel(&buffer, "Share with {s}", .{device.name.slice()}, 0) catch i18n.dtr("pearl", "Share with the paired device");
                    label.setText(text);
                } else label.setText(i18n.dtr("pearl", "Share with the paired device"));
            } else label.setText(i18n.dtr("pearl", "Share with the paired device"));
        }
        if (self.share_entry) |entry| entry.as(gtk.Editable).setText("");
        if (self.share_message) |message| message.setText("");
        self.showPage(.share_text);
        if (self.share_entry) |entry| _ = entry.as(gtk.Widget).grabFocus();
    }

    fn shareTextSend(_: *gtk.Button, self: *View) callconv(.c) void {
        const owner = self.validOwner() orelse {
            self.setInlineMessage(self.share_message, i18n.dtr("pearl", "Session is locked"));
            return;
        };
        const entry = self.share_entry orelse {
            self.showRoot();
            return;
        };
        const text = std.mem.span(entry.as(gtk.Editable).getText());
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
            self.setInlineMessage(self.share_message, i18n.dtr("pearl", "Enter text or a URL"));
            return;
        }
        self.service.shareText(owner, self.service.generation, self.share_device[0..self.share_device_len], text) catch |err| {
            self.setInlineMessage(self.share_message, kc.errorText(err));
            return;
        };
        entry.as(gtk.Editable).setText("");
        self.showRoot();
        self.setMessage(i18n.dtr("pearl", "Text shared"));
    }

    fn ensurePairPage(self: *View) !*gtk.Box {
        if (self.pair_page) |page| return page;
        const page = w.column(0);
        page.as(gtk.Widget).setVexpand(1);
        page.as(gtk.Widget).setHexpand(1);
        const header = w.row(16);
        header.as(gtk.Widget).addCssClass("settings-page-header");
        const back = w.iconButton(w.backIcon(i18n.rtl()), i18n.dtr("pearl", "Back"));
        back.as(gtk.Widget).setValign(.center);
        _ = gtk.Button.signals.clicked.connect(back, *View, pageBackClicked, self, .{});
        header.append(back.as(gtk.Widget));
        const heading = w.column(4);
        heading.as(gtk.Widget).setHexpand(1);
        heading.as(gtk.Widget).setValign(.center);
        heading.append(w.label(i18n.dtr("pearl", "Pairing request"), "settings-heading").as(gtk.Widget));
        const subtitle = w.label(i18n.dtr("pearl", "Pairing request from device"), "pearl-secondary");
        heading.append(subtitle.as(gtk.Widget));
        header.append(heading.as(gtk.Widget));
        page.append(header.as(gtk.Widget));
        const body = w.column(16);
        body.as(gtk.Widget).addCssClass("settings-body");
        body.as(gtk.Widget).setVexpand(1);
        const card = kc.group(body, i18n.dtr("pearl", "Verification"));
        const key_row = w.column(4);
        key_row.as(gtk.Widget).addCssClass("settings-form-row");
        key_row.append(w.label(i18n.dtr("pearl", "Verification key"), "settings-row-title").as(gtk.Widget));
        const key_label = w.label(i18n.dtr("pearl", "Unavailable"), "settings-row-title");
        key_label.setSelectable(1);
        key_row.append(key_label.as(gtk.Widget));
        key_row.append(w.label(i18n.dtr("pearl", "Compare this key with the phone before accepting."), "pearl-secondary").as(gtk.Widget));
        card.append(key_row.as(gtk.Widget));
        page.append(body.as(gtk.Widget));
        const footer = w.column(8);
        footer.as(gtk.Widget).addCssClass("settings-footer");
        const line = w.row(16);
        line.as(gtk.Widget).addCssClass("settings-footer-line");
        const message = w.label("", "pearl-secondary");
        message.setWrap(1);
        message.as(gtk.Widget).setHexpand(1);
        message.as(gtk.Widget).setValign(.center);
        line.append(message.as(gtk.Widget));
        const actions = w.row(8);
        actions.as(gtk.Widget).setValign(.center);
        actions.as(gtk.Widget).setHalign(.end);
        const reject = w.wrappingButton(i18n.dtr("pearl", "Reject"));
        const accept = w.wrappingButton(i18n.dtr("pearl", "Accept"));
        accept.as(gtk.Widget).addCssClass("pearl-primary");
        for ([_]*gtk.Button{ reject, accept }) |button| button.as(gtk.Widget).setValign(.center);
        actions.append(reject.as(gtk.Widget));
        actions.append(accept.as(gtk.Widget));
        line.append(actions.as(gtk.Widget));
        footer.append(line.as(gtk.Widget));
        page.append(footer.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(reject, *View, pairRejectClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(accept, *View, pairAcceptClicked, self, .{});
        _ = self.stack.addNamed(page.as(gtk.Widget), "pair");
        self.pair_page = page;
        self.pair_subtitle = subtitle;
        self.pair_key = key_label;
        self.pair_message = message;
        return page;
    }

    pub fn showPairRequest(self: *View, device_id: []const u8, device_name: []const u8, verification_key: []const u8, serial: u64) void {
        if (device_id.len == 0 or device_id.len > self.pair_device_id.len) return;
        _ = self.ensurePairPage() catch |err| {
            self.setMessage(kc.errorText(err));
            return;
        };
        @memcpy(self.pair_device_id[0..device_id.len], device_id);
        self.pair_device_id_len = device_id.len;
        self.pair_serial = serial;
        if (self.pair_subtitle) |label| {
            var buffer: [320]u8 = undefined;
            const text = if (device_name.len != 0)
                std.mem.printSentinel(&buffer, "Pairing request from {s}", .{device_name}, 0) catch i18n.dtr("pearl", "Pairing request from device")
            else
                i18n.dtr("pearl", "Pairing request from device");
            label.setText(text);
        }
        if (self.pair_key) |label| {
            var buffer: [160]u8 = undefined;
            const text = std.mem.printSentinel(&buffer, "{s}", .{verification_key}, 0) catch i18n.dtr("pearl", "Unavailable");
            label.setText(text);
        }
        if (self.pair_message) |label| label.setText("");
        self.showPage(.pair);
    }

    pub fn closePairRequest(self: *View, device_id: []const u8) void {
        if (self.page != .pair) return;
        if (device_id.len != 0) {
            if (device_id.len != self.pair_device_id_len or !std.mem.eql(u8, device_id, self.pair_device_id[0..self.pair_device_id_len])) return;
        }
        self.showRoot();
    }

    fn pairAcceptClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.resolvePair(true);
    }

    fn pairRejectClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.resolvePair(false);
    }

    fn resolvePair(self: *View, accept: bool) void {
        if (self.pair_device_id_len == 0) {
            self.showRoot();
            return;
        }
        if (!self.service.resolvePairRequest(self.pair_device_id[0..self.pair_device_id_len], self.pair_serial, accept)) {
            self.setInlineMessage(self.pair_message, i18n.dtr("pearl", "Pairing request is no longer pending"));
            return;
        }
        self.showRoot();
        self.setMessage(if (accept) i18n.dtr("pearl", "Pairing accepted") else i18n.dtr("pearl", "Pairing rejected"));
    }

    fn ensureReplyPage(self: *View) !*gtk.Box {
        if (self.reply_page) |page| return page;
        const page = w.column(0);
        page.as(gtk.Widget).setVexpand(1);
        page.as(gtk.Widget).setHexpand(1);
        const header = w.row(16);
        header.as(gtk.Widget).addCssClass("settings-page-header");
        const back = w.iconButton(w.backIcon(i18n.rtl()), i18n.dtr("pearl", "Back"));
        back.as(gtk.Widget).setValign(.center);
        _ = gtk.Button.signals.clicked.connect(back, *View, pageBackClicked, self, .{});
        header.append(back.as(gtk.Widget));
        const heading = w.column(4);
        heading.as(gtk.Widget).setHexpand(1);
        heading.as(gtk.Widget).setValign(.center);
        heading.append(w.label(i18n.dtr("pearl", "Reply"), "settings-heading").as(gtk.Widget));
        heading.append(w.label(i18n.dtr("pearl", "Send a reply through the phone notification."), "pearl-secondary").as(gtk.Widget));
        header.append(heading.as(gtk.Widget));
        page.append(header.as(gtk.Widget));
        const body = w.column(16);
        body.as(gtk.Widget).addCssClass("settings-body");
        body.as(gtk.Widget).setVexpand(1);
        const card = kc.group(body, i18n.dtr("pearl", "Message"));
        const entry = gtk.Entry.new();
        entry.setPlaceholderText(i18n.dtr("pearl", "Reply message"));
        entry.as(gtk.Widget).setHexpand(1);
        _ = kc.fieldRow(card, i18n.dtr("pearl", "Message"), null, entry.as(gtk.Widget));
        w.name(entry.as(gtk.Widget), i18n.dtr("pearl", "Reply message"));
        page.append(body.as(gtk.Widget));
        const footer = w.column(8);
        footer.as(gtk.Widget).addCssClass("settings-footer");
        const line = w.row(16);
        line.as(gtk.Widget).addCssClass("settings-footer-line");
        const message = w.label("", "pearl-secondary");
        message.setWrap(1);
        message.as(gtk.Widget).setHexpand(1);
        message.as(gtk.Widget).setValign(.center);
        line.append(message.as(gtk.Widget));
        const actions = w.row(8);
        actions.as(gtk.Widget).setValign(.center);
        actions.as(gtk.Widget).setHalign(.end);
        const cancel = w.wrappingButton(i18n.dtr("pearl", "Cancel"));
        const send_button = w.wrappingButton(i18n.dtr("pearl", "Send"));
        send_button.as(gtk.Widget).addCssClass("pearl-primary");
        for ([_]*gtk.Button{ cancel, send_button }) |button| button.as(gtk.Widget).setValign(.center);
        actions.append(cancel.as(gtk.Widget));
        actions.append(send_button.as(gtk.Widget));
        line.append(actions.as(gtk.Widget));
        footer.append(line.as(gtk.Widget));
        page.append(footer.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(cancel, *View, pageBackClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(send_button, *View, replySubmitClicked, self, .{});
        _ = self.stack.addNamed(page.as(gtk.Widget), "reply");
        self.reply_page = page;
        self.reply_entry = entry;
        self.reply_message = message;
        return page;
    }

    pub fn showReply(self: *View, pearl_id: u32) void {
        _ = self.ensureReplyPage() catch |err| {
            self.setMessage(kc.errorText(err));
            return;
        };
        self.reply_pearl_id = pearl_id;
        if (self.reply_entry) |entry| entry.as(gtk.Editable).setText("");
        if (self.reply_message) |label| label.setText("");
        self.showPage(.reply);
        if (self.reply_entry) |entry| _ = entry.as(gtk.Widget).grabFocus();
    }

    fn replySubmitClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        const entry = self.reply_entry orelse return;
        const text = std.mem.span(entry.as(gtk.Editable).getText());
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
            self.setInlineMessage(self.reply_message, i18n.dtr("pearl", "Enter a reply"));
            return;
        }
        if (!self.service.notificationReply(self.reply_pearl_id, text)) {
            self.setInlineMessage(self.reply_message, i18n.dtr("pearl", "Notification is no longer available"));
            return;
        }
        entry.as(gtk.Editable).setText("");
        self.showRoot();
        self.setMessage(i18n.dtr("pearl", "Reply sent"));
    }

    fn openMessages(self: *View, id: []const u8, name: []const u8) void {
        if (id.len == 0 or id.len > self.messaging_device.len) return;
        if (self.messaging) |view| {
            if (self.messaging_device_len != id.len or !std.mem.eql(u8, self.messaging_device[0..self.messaging_device_len], id)) {
                self.messaging = null;
                self.messaging_device_len = 0;
                const root = view.root.as(gtk.Widget);
                view.destroy();
                self.stack.remove(root);
            }
        }
        if (self.messaging == null) {
            const host = messaging_mod.Host{ .context = self, .owner = messageOwner, .back = messageBack, .layout = messageLayout, .reply = messageReply };
            const view = messaging_mod.View.create(self.service, self.preferences, host, id, name) catch |err| {
                self.setMessage(kc.errorText(err));
                return;
            };
            self.messaging = view;
            @memcpy(self.messaging_device[0..id.len], id);
            self.messaging_device_len = id.len;
            _ = self.stack.addNamed(view.root.as(gtk.Widget), "messages");
        }
        self.showPage(.messages);
        self.service.requestContacts(id) catch {};
        if (self.messaging) |view| {
            _ = view.refreshConversations();
            _ = view.update();
        }
    }

    fn pickShare(self: *View, id: []const u8) void {
        if (self.picker != null or id.len == 0 or id.len > self.share_device.len) return;
        if (self.validOwner() == null) {
            self.setMessage(i18n.dtr("pearl", "Session is locked"));
            return;
        }
        const root_widget = self.root.as(gtk.Widget).getRoot() orelse return;
        const parent = object.ext.cast(gtk.Window, root_widget) orelse return;
        const picker = gtk.FileChooserNative.new(i18n.dtr("pearl", "Choose a file to share"), parent, .open, i18n.dtr("pearl", "Share"), i18n.dtr("pearl", "Cancel"));
        self.picker = picker;
        @memcpy(self.share_device[0..id.len], id);
        self.share_device_len = id.len;
        _ = gtk.NativeDialog.signals.response.connect(picker.as(gtk.NativeDialog), *View, sharePicked, self, .{});
        picker.as(gtk.NativeDialog).show();
    }

    fn sharePicked(_: *gtk.NativeDialog, response: c_int, self: *View) callconv(.c) void {
        const picker = self.picker orelse return;
        self.picker = null;
        defer {
            picker.as(gtk.NativeDialog).destroy();
            picker.unref();
        }
        if (response != @backingInt(gtk.ResponseType.accept)) return;
        const owner = self.validOwner() orelse return;
        const file = picker.as(gtk.FileChooser).getFile() orelse return;
        defer file.unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        self.service.shareFile(owner, self.service.generation, self.share_device[0..self.share_device_len], std.mem.span(path)) catch |err| {
            self.setMessage(kc.errorText(err));
        };
    }

    fn send(self: *View, id: []const u8, kind: ActionKind, serial: ?u64) void {
        self.setMessage("");
        const owner = self.validOwner() orelse {
            self.setMessage(i18n.dtr("pearl", "Session is locked"));
            return;
        };
        switch (kind) {
            .messages => {
                const device = self.service.devices.findConst(id) orelse {
                    self.setMessage(kc.errorText(error.DeviceNotFound));
                    return;
                };
                self.openMessages(id, device.name.slice());
            },
            .share_file => self.pickShare(id),
            .share_text => self.openShareText(id),
            .ring => self.service.ringPhone(owner, self.service.generation, id) catch |err| self.setMessage(kc.errorText(err)),
            .refresh => self.service.action(owner, self.service.generation, null, .refresh, null) catch |err| self.setMessage(kc.errorText(err)),
            .pair, .accept_pair, .reject_pair, .unpair, .connect, .retry_conflict => {
                const action: service_mod.Action = switch (kind) {
                    .pair => .pair,
                    .accept_pair => .accept_pair,
                    .reject_pair => .reject_pair,
                    .unpair => .unpair,
                    .connect => .connect,
                    .retry_conflict => .retry_conflict,
                    else => unreachable,
                };
                self.service.action(owner, self.service.generation, if (id.len == 0) null else id, action, serial) catch |err| {
                    self.setMessage(kc.errorText(err));
                };
            },
        }
    }

    fn actionClicked(_: *gtk.Button, action: *Action) callconv(.c) void {
        action.view.send(action.id, action.kind, action.serial);
    }

    fn globalClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.send("", self.global_action_kind, null);
    }

    fn clearDevices(self: *View) void {
        for (self.device_connections.items) |connection| object.signalHandlerDisconnect(connection.object, connection.id);
        self.device_connections.clearRetainingCapacity();
        while (self.devices.as(gtk.Widget).getFirstChild()) |child| self.devices.remove(child);
        self.arena.deinit();
        self.arena = .init(a);
    }

    fn addAction(self: *View, flow: *gtk.FlowBox, label: [:0]const u8, id: []const u8, kind: ActionKind, serial: ?u64, style: ButtonStyle) !void {
        const button = w.wrappingButton(label);
        switch (style) {
            .normal => {},
            .primary => button.as(gtk.Widget).addCssClass("pearl-primary"),
            .destructive => button.as(gtk.Widget).addCssClass("pearl-destructive"),
        }
        button.as(gtk.Widget).setHalign(.start);
        button.as(gtk.Widget).setValign(.center);
        button.as(gtk.Widget).setSensitive(@intFromBool(self.validOwner() != null));
        w.name(button.as(gtk.Widget), label);
        const action = try self.arena.allocator().create(Action);
        action.* = .{
            .view = self,
            .id = try self.arena.allocator().dupe(u8, id),
            .kind = kind,
            .serial = serial,
        };
        const connection = gtk.Button.signals.clicked.connect(button, *Action, actionClicked, action, .{});
        try self.device_connections.append(a, .{ .object = button.as(object.Object), .id = connection });
        flow.insert(button.as(gtk.Widget), -1);
    }

    fn addEmpty(self: *View) !void {
        const card = w.column(0);
        card.as(gtk.Widget).addCssClass("settings-card");
        const row = w.column(4);
        row.as(gtk.Widget).addCssClass("settings-form-row");
        row.append(w.label(i18n.dtr("pearl", "No devices discovered"), "settings-row-title").as(gtk.Widget));
        row.append(w.label(i18n.dtr("pearl", "Open KDE Connect on your phone and keep both devices on the same network."), "pearl-secondary").as(gtk.Widget));
        card.append(row.as(gtk.Widget));
        self.devices.append(card.as(gtk.Widget));
    }

    fn addDevice(self: *View, device: ui.KdeConnectDevice) !void {
        const card = w.column(0);
        card.as(gtk.Widget).addCssClass("settings-card");
        self.devices.append(card.as(gtk.Widget));

        const header = w.row(12);
        header.as(gtk.Widget).addCssClass("settings-form-row");
        const glyph = w.icon(kc.deviceIcon(device.device_type));
        glyph.setPixelSize(22);
        glyph.as(gtk.Widget).setValign(.center);
        header.append(glyph.as(gtk.Widget));
        const labels = w.column(2);
        labels.as(gtk.Widget).setHexpand(1);
        labels.as(gtk.Widget).setValign(.center);
        var name_buffer: [320]u8 = undefined;
        const name_text = if (device.name.len != 0) device.name else i18n.dtr("pearl", "Unnamed device");
        const name_z = std.mem.printSentinel(&name_buffer, "{s}", .{name_text}, 0) catch i18n.dtr("pearl", "Unnamed device");
        labels.append(w.label(name_z, "settings-row-title").as(gtk.Widget));
        labels.append(w.label(kc.connectionText(device.connection), "pearl-secondary").as(gtk.Widget));
        header.append(labels.as(gtk.Widget));
        card.append(header.as(gtk.Widget));

        if (device.battery) |level| {
            var battery_buffer: [80]u8 = undefined;
            const battery = if (device.charging) i18n.fmt(&battery_buffer, "{d}% · charging", .{level}) else i18n.fmt(&battery_buffer, "{d}%", .{level});
            kc.factRow(card, i18n.dtr("pearl", "Battery"), battery, false);
        }
        if (device.signal) |signal| {
            var signal_buffer: [96]u8 = undefined;
            const cellular = i18n.fmt(&signal_buffer, "{s} · {d}%", .{ kc.cellularText(device.cellular_type), signal });
            kc.factRow(card, i18n.dtr("pearl", "Mobile network"), cellular, false);
        }
        kc.factRow(card, i18n.dtr("pearl", "Device ID"), device.id, false);

        if (device.pending_pairing_serial != null) {
            const verify = w.column(2);
            verify.as(gtk.Widget).addCssClass("settings-form-row");
            verify.append(w.label(i18n.dtr("pearl", "Verification key"), "settings-row-title").as(gtk.Widget));
            var key_buffer: [160]u8 = undefined;
            const key_z = std.mem.printSentinel(&key_buffer, "{s}", .{device.verification_key}, 0) catch i18n.dtr("pearl", "Unavailable");
            const key_label = w.label(key_z, "settings-row-title");
            key_label.setSelectable(1);
            verify.append(key_label.as(gtk.Widget));
            verify.append(w.label(i18n.dtr("pearl", "Compare this key with the phone before accepting."), "pearl-secondary").as(gtk.Widget));
            card.append(verify.as(gtk.Widget));
        }

        const flow = w.actionFlow(4);
        flow.as(gtk.Widget).addCssClass("settings-form-row");
        if (device.pending_pairing_serial) |serial| {
            try self.addAction(flow, i18n.dtr("pearl", "Accept"), device.id, .accept_pair, serial, .primary);
            try self.addAction(flow, i18n.dtr("pearl", "Reject"), device.id, .reject_pair, serial, .normal);
        } else if (!device.paired) {
            try self.addAction(flow, i18n.dtr("pearl", "Pair"), device.id, .pair, null, .primary);
        } else {
            if (device.reachable and (device.enabled_plugins & @as(u64, @intCast(registry.bit(.sms)))) != 0) {
                try self.addAction(flow, i18n.dtr("pearl", "Messages"), device.id, .messages, null, .primary);
            }
            if (device.reachable and (device.enabled_plugins & @as(u64, @intCast(registry.bit(.findmyphone)))) != 0) {
                try self.addAction(flow, i18n.dtr("pearl", "Ring"), device.id, .ring, null, .normal);
            }
            if (device.reachable and (device.enabled_plugins & @as(u64, @intCast(registry.bit(.share)))) != 0) {
                try self.addAction(flow, i18n.dtr("pearl", "Share text"), device.id, .share_text, null, .normal);
                try self.addAction(flow, i18n.dtr("pearl", "Send file"), device.id, .share_file, null, .normal);
            }
            if (!device.reachable) try self.addAction(flow, i18n.dtr("pearl", "Connect"), device.id, .connect, null, .primary);
            try self.addAction(flow, i18n.dtr("pearl", "Unpair"), device.id, .unpair, null, .destructive);
        }
        card.append(flow.as(gtk.Widget));
    }

    fn updateStatus(self: *View, snapshot: *const ui.KdeConnectPage) void {
        self.status_box.as(gtk.Widget).removeCssClass("pearl-error");
        if (std.mem.eql(u8, snapshot.state, "running")) {
            self.status_title.setText(i18n.dtr("pearl", "Phone Connection is running"));
            var buffer: [160]u8 = undefined;
            const detail = if (snapshot.error_code) |err|
                err
            else if (snapshot.devices.len == 0)
                i18n.dtr("pearl", "Searching for devices on your network.")
            else if (snapshot.devices.len == 1)
                i18n.dtr("pearl", "1 device discovered.")
            else
                i18n.fmt(&buffer, "{d} devices discovered.", .{snapshot.devices.len});
            setTextSlice(self.status_detail, detail);
            self.status_icon.setFromIconName("pearl-emblem-ok-symbolic");
            return;
        }
        if (std.mem.eql(u8, snapshot.state, "conflict")) {
            self.status_title.setText(i18n.dtr("pearl", "Phone Connection is unavailable"));
            const detail = if (snapshot.error_code) |err|
                err
            else if (snapshot.conflict_reason.len != 0)
                snapshot.conflict_reason
            else
                i18n.dtr("pearl", "Another Phone Connection service may be using the connection.");
            setTextSlice(self.status_detail, detail);
            self.status_icon.setFromIconName("pearl-dialog-warning-symbolic");
            self.status_box.as(gtk.Widget).addCssClass("pearl-error");
            return;
        }
        self.status_title.setText(if (std.mem.eql(u8, snapshot.state, "disabled"))
            i18n.dtr("pearl", "Phone Connection is disabled")
        else
            i18n.dtr("pearl", "Phone Connection is stopped"));
        setTextSlice(self.status_detail, if (snapshot.error_code) |err| err else i18n.dtr("pearl", "Phone Connection is not active in this session."));
        self.status_icon.setFromIconName("pearl-content-loading-symbolic");
    }

    fn updateGlobalAction(self: *View, snapshot: *const ui.KdeConnectPage) void {
        const running = std.mem.eql(u8, snapshot.state, "running");
        self.global_action_kind = if (running) .refresh else .retry_conflict;
        self.global_action.setLabel(if (running) i18n.dtr("pearl", "Refresh") else i18n.dtr("pearl", "Retry"));
        if (running) self.global_action.as(gtk.Widget).removeCssClass("pearl-primary") else self.global_action.as(gtk.Widget).addCssClass("pearl-primary");
        self.global_action.as(gtk.Widget).setSensitive(@intFromBool((running or std.mem.eql(u8, snapshot.state, "conflict")) and self.validOwner() != null));
    }

    pub fn create(host: *gtk.Box, service: *service_mod.KdeConnect, preferences: ?*Service) !*View {
        const self = try a.create(View);
        const root = w.column(12);
        root.as(gtk.Widget).setVexpand(1);
        root.as(gtk.Widget).setHexpand(1);

        const title = w.label(i18n.dtr("pearl", "Phone Connection"), "pearl-title");
        title.as(object.Object).set("accessible-role", @backingInt(gtk.AccessibleRole.heading), @as(?[*:0]const u8, null));
        title.as(gtk.Accessible).updateProperty(.level, @as(c_int, 1), @as(c_int, -1));
        root.append(title.as(gtk.Widget));

        const status_title = w.label("", "pearl-card-title");
        const status_detail = w.label("", "pearl-secondary");
        const status_box = w.status(.empty, status_title, status_detail);
        const status_icon = object.ext.cast(gtk.Image, status_box.as(gtk.Widget).getFirstChild().?).?;
        root.append(status_box.as(gtk.Widget));

        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.as(gtk.Widget).setVexpand(1);
        scroll.as(gtk.Widget).setHexpand(1);
        const content = w.column(12);
        content.append(w.label(i18n.dtr("pearl", "Devices"), "settings-group-heading").as(gtk.Widget));
        const devices = w.column(12);
        content.append(devices.as(gtk.Widget));
        scroll.setChild(content.as(gtk.Widget));
        root.append(scroll.as(gtk.Widget));

        const footer = w.row(16);
        footer.as(gtk.Widget).addCssClass("settings-footer-line");
        const message = w.label("", "pearl-secondary");
        message.setWrap(1);
        message.as(gtk.Widget).setHexpand(1);
        message.as(gtk.Widget).setValign(.center);
        footer.append(message.as(gtk.Widget));
        const actions = w.row(8);
        actions.as(gtk.Widget).setHalign(.end);
        actions.as(gtk.Widget).setValign(.center);
        const global_action = w.wrappingButton(i18n.dtr("pearl", "Refresh"));
        global_action.as(gtk.Widget).setValign(.center);
        actions.append(global_action.as(gtk.Widget));
        footer.append(actions.as(gtk.Widget));
        root.append(footer.as(gtk.Widget));

        const stack = gtk.Stack.new();
        stack.setHhomogeneous(0);
        stack.setVhomogeneous(0);
        stack.as(gtk.Widget).setVexpand(1);
        stack.as(gtk.Widget).setHexpand(1);
        _ = stack.addNamed(root.as(gtk.Widget), "root");

        self.* = .{
            .service = service,
            .preferences = preferences,
            .owner = service.acquireView() catch null,
            .root = root,
            .stack = stack,
            .status_box = status_box,
            .status_icon = status_icon,
            .status_title = status_title,
            .status_detail = status_detail,
            .devices = devices,
            .message = message,
            .global_action = global_action,
            .arena = .init(a),
        };
        host.append(stack.as(gtk.Widget));
        self.global_signal = gtk.Button.signals.clicked.connect(global_action, *View, globalClicked, self, .{});
        errdefer self.destroy();
        try self.update();
        return self;
    }

    pub fn update(self: *View) !void {
        const bytes = try self.service.statusPageJson(a, 0);
        defer a.free(bytes);
        var snapshot_arena = std.heap.ArenaAllocator.init(a);
        defer snapshot_arena.deinit();
        const snapshot = try ui.decodeKdeConnectPage(snapshot_arena.allocator(), bytes);
        self.updateStatus(&snapshot);
        self.updateGlobalAction(&snapshot);
        self.clearDevices();
        for (snapshot.devices) |device| try self.addDevice(device);
        if (snapshot.devices.len == 0) try self.addEmpty();
        if (self.messaging) |view| _ = view.update();
        if (self.page == .pair and self.pair_device_id_len != 0) {
            const device = self.service.devices.findConst(self.pair_device_id[0..self.pair_device_id_len]);
            const pending = if (device) |value| value.pairing_state.pending() and value.pairing_state.serial == self.pair_serial else false;
            if (!pending) self.showRoot();
        }
    }

    pub fn destroy(self: *View) void {
        disconnectWidgets(self.stack.as(gtk.Widget), self);
        if (self.global_signal != 0 and object.signalHandlerIsConnected(self.global_action.as(object.Object), self.global_signal) != 0) object.signalHandlerDisconnect(self.global_action.as(object.Object), self.global_signal);
        for (self.device_connections.items) |connection| if (object.signalHandlerIsConnected(connection.object, connection.id) != 0) object.signalHandlerDisconnect(connection.object, connection.id);
        if (self.messaging) |view| {
            self.messaging = null;
            const root = view.root.as(gtk.Widget);
            view.destroy();
            self.stack.remove(root);
        }
        if (self.picker) |picker| {
            self.picker = null;
            _ = object.signalHandlersDisconnectMatched(picker.as(object.Object), .{ .data = true }, 0, 0, null, null, self);
            picker.as(gtk.NativeDialog).destroy();
            picker.unref();
        }
        self.device_connections.deinit(a);
        if (self.owner) |owner| self.service.releaseView(owner);
        self.arena.deinit();
        a.destroy(self);
    }
};

fn disconnectWidgets(widget: *gtk.Widget, self: *View) void {
    _ = object.signalHandlersDisconnectMatched(widget.as(object.Object), .{ .data = true }, 0, 0, null, null, self);
    var child = widget.getFirstChild();
    while (child) |value| {
        disconnectWidgets(value, self);
        child = value.getNextSibling();
    }
}

fn messageOwner(context: ?*anyopaque) ?service_mod.Owner {
    const self: *View = @ptrCast(@alignCast(context.?));
    return self.validOwner();
}

fn messageBack(context: ?*anyopaque) void {
    const self: *View = @ptrCast(@alignCast(context.?));
    self.showRoot();
}

fn messageLayout(context: ?*anyopaque) void {
    const self: *View = @ptrCast(@alignCast(context.?));
    self.notifyLayout();
}

fn messageReply(context: ?*anyopaque, pearl_id: u32) void {
    const self: *View = @ptrCast(@alignCast(context.?));
    self.showReply(pearl_id);
}

fn setTextSlice(label: *gtk.Label, text: []const u8) void {
    var buffer: [1024]u8 = undefined;
    const clipped = if (text.len < buffer.len) text else text[0 .. buffer.len - 1];
    const z = std.mem.printSentinel(&buffer, "{s}", .{clipped}, 0) catch return;
    label.setText(z);
}
