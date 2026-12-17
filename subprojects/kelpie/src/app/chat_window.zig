//! Main Support window: header, banner, two-pane chat list/thread layout and
//! the composer. Rendering is an idempotent projection of the view-model.

const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const glib = @import("glib2");
const gobject = @import("gobject2");
const wire = @import("wire");
const pearl = @import("libpearl");
const w = @import("libpearl").widgets;
const view_model = @import("view_model.zig");
const ui = @import("ui.zig");
const ChatList = @import("chat_list.zig").ChatList;
const ComposerView = @import("composer.zig").ComposerView;
const message_row = @import("message_row.zig");

pub const Handlers = struct {
    context: ?*anyopaque = null,
    select_chat: *const fn (?*anyopaque, []const u8) void = undefined,
    refresh: *const fn (?*anyopaque) void = undefined,
    send: *const fn (?*anyopaque) void = undefined,
    close_chat: *const fn (?*anyopaque, []const u8) void = undefined,
    retry_outbox: *const fn (?*anyopaque, []const u8, []const u8) void = undefined,
    discard_outbox: *const fn (?*anyopaque, []const u8, []const u8) void = undefined,
    draft_changed: *const fn (?*anyopaque, []const u8) void = undefined,
    banner_action: *const fn (?*anyopaque, view_model.BannerAction) void = undefined,
};

const RowCtx = struct {
    window: *ChatWindow,
    chat_id: []u8,
    client_msg_id: []u8,

    fn retry(context: ?*anyopaque) void {
        const self: *RowCtx = @ptrCast(@alignCast(context.?));
        self.window.handlers.retry_outbox(
            self.window.handlers.context,
            self.chat_id,
            self.client_msg_id,
        );
    }

    fn discard(context: ?*anyopaque) void {
        const self: *RowCtx = @ptrCast(@alignCast(context.?));
        self.window.handlers.discard_outbox(
            self.window.handlers.context,
            self.chat_id,
            self.client_msg_id,
        );
    }

    fn destroy(self: *RowCtx) void {
        ui.allocator.free(self.chat_id);
        ui.allocator.free(self.client_msg_id);
        ui.allocator.destroy(self);
    }
};

pub const ChatWindow = struct {
    window: *gtk.Window,
    root: *gtk.Box,
    connection_pill: *gtk.ToggleButton,
    refresh_button: *gtk.Button,
    banner_slot: *gtk.Box,
    banner_digest: u64 = 0,
    banner_action: view_model.BannerAction = .none,
    toast_label: *gtk.Label,
    chat_list: *ChatList,
    thread_content: *gtk.Box,
    thread_empty: *gtk.Box,
    thread_empty_title: *gtk.Label,
    thread_empty_detail: *gtk.Label,
    subject_label: *gtk.Label,
    short_code_label: *gtk.Label,
    copy_button: *gtk.Button,
    open_pill: *gtk.ToggleButton,
    closed_pill: *gtk.ToggleButton,
    close_button: *gtk.Button,
    messages_scroll: *gtk.ScrolledWindow,
    messages_box: *gtk.Box,
    messages_empty: *gtk.Box,
    messages_empty_title: *gtk.Label,
    messages_empty_detail: *gtk.Label,
    composer: *ComposerView,
    handlers: Handlers,
    row_contexts: std.ArrayList(*RowCtx) = .empty,
    messages_digest: u64 = 0,
    messages_key: u64 = 0,
    scroll_timer: c_uint = 0,
    window_destroyed: bool = false,
    selected_chat_id: [wire.chat_id_len]u8 = undefined,
    selected_chat_len: usize = 0,
    has_selection: bool = false,

    pub fn create(app: *gtk.Application, style: *pearl.Style, handlers: Handlers) *ChatWindow {
        const self = ui.allocator.create(ChatWindow) catch @panic("out of memory");

        const win = gtk.ApplicationWindow.new(app).as(gtk.Window);
        win.setTitle("Support");
        win.setDefaultSize(960, 640);
        win.as(gtk.Widget).setSizeRequest(680, 480);

        const root = w.column(12);
        root.as(gtk.Widget).setMarginTop(16);
        root.as(gtk.Widget).setMarginBottom(16);
        root.as(gtk.Widget).setMarginStart(16);
        root.as(gtk.Widget).setMarginEnd(16);
        root.as(gtk.Widget).setHexpand(1);
        root.as(gtk.Widget).setVexpand(1);

        const header = w.row(8);
        const heading = ui.label("Support", "pearl-title");
        heading.setWrap(0);
        heading.as(gtk.Widget).setHexpand(1);
        header.append(heading.as(gtk.Widget));
        const connection_pill = ui.pill("Connecting", false);
        header.append(connection_pill.as(gtk.Widget));
        const refresh_button = ui.iconButton("pearl-view-refresh-symbolic", "Refresh");
        header.append(refresh_button.as(gtk.Widget));
        root.append(header.as(gtk.Widget));

        const banner_slot = w.row(8);
        banner_slot.as(gtk.Widget).setVisible(0);
        root.append(banner_slot.as(gtk.Widget));

        const toast_label = ui.label("", "pearl-secondary");
        toast_label.setWrap(1);
        toast_label.as(gtk.Widget).setVisible(0);
        root.append(toast_label.as(gtk.Widget));

        const chat_list = ChatList.create(.{ .context = self, .select = chatSelected });

        const main = w.row(12);
        main.as(gtk.Widget).setHexpand(1);
        main.as(gtk.Widget).setVexpand(1);
        main.append(chat_list.root.as(gtk.Widget));
        const separator = gtk.Separator.new(.vertical);
        main.append(separator.as(gtk.Widget));
        const thread_host = w.column(0);
        thread_host.as(gtk.Widget).setHexpand(1);
        thread_host.as(gtk.Widget).setVexpand(1);
        main.append(thread_host.as(gtk.Widget));
        root.append(main.as(gtk.Widget));

        // Thread pane: header, messages/empty state, composer.
        const thread_content = w.column(8);
        thread_content.as(gtk.Widget).setHexpand(1);
        thread_content.as(gtk.Widget).setVexpand(1);

        const thread_header = w.row(8);
        const subject_label = ui.label("", "pearl-title");
        subject_label.setWrap(0);
        subject_label.setEllipsize(.end);
        subject_label.setMaxWidthChars(36);
        subject_label.as(gtk.Widget).setHexpand(1);
        thread_header.append(subject_label.as(gtk.Widget));
        const short_code_label = ui.label("", "pearl-secondary");
        short_code_label.setWrap(0);
        thread_header.append(short_code_label.as(gtk.Widget));
        const copy_button = ui.iconButton("pearl-edit-copy-symbolic", "Copy code to quote support");
        thread_header.append(copy_button.as(gtk.Widget));
        const open_pill = ui.pill("Open", true);
        thread_header.append(open_pill.as(gtk.Widget));
        const closed_pill = ui.pill("Closed", false);
        closed_pill.as(gtk.Widget).setVisible(0);
        thread_header.append(closed_pill.as(gtk.Widget));
        const close_button = ui.wrappingButton("Close chat");
        thread_header.append(close_button.as(gtk.Widget));
        thread_content.append(thread_header.as(gtk.Widget));

        const messages_scroll = gtk.ScrolledWindow.new();
        messages_scroll.setPolicy(.never, .automatic);
        messages_scroll.as(gtk.Widget).setVexpand(1);
        messages_scroll.as(gtk.Widget).setHexpand(1);
        const messages_box = w.column(8);
        messages_box.as(gtk.Widget).setHexpand(1);
        messages_box.as(gtk.Widget).setMarginEnd(4);
        messages_scroll.setChild(messages_box.as(gtk.Widget));
        thread_content.append(messages_scroll.as(gtk.Widget));

        const messages_empty_title = ui.label("No messages yet", "pearl-card-title");
        const messages_empty_detail = ui.label("Write a message to start the conversation.", "pearl-secondary");
        const messages_empty = w.status(.empty, messages_empty_title, messages_empty_detail);
        messages_empty.as(gtk.Widget).setVisible(0);
        thread_content.append(messages_empty.as(gtk.Widget));

        const composer = ComposerView.create(.{
            .context = self,
            .draft_changed = composerDraftChanged,
            .send = composerSend,
        });
        thread_content.append(composer.root.as(gtk.Widget));

        const thread_empty_title = ui.label("Select a conversation", "pearl-card-title");
        const thread_empty_detail = ui.label("Choose a chat from the list to read messages.", "pearl-secondary");
        const thread_empty = w.status(.empty, thread_empty_title, thread_empty_detail);
        thread_empty.as(gtk.Widget).setVexpand(1);

        thread_host.append(thread_content.as(gtk.Widget));
        thread_host.append(thread_empty.as(gtk.Widget));

        win.setChild(root.as(gtk.Widget));
        style.apply(win.as(gtk.Widget));

        self.* = .{
            .window = win,
            .root = root,
            .connection_pill = connection_pill,
            .refresh_button = refresh_button,
            .banner_slot = banner_slot,
            .toast_label = toast_label,
            .chat_list = chat_list,
            .thread_content = thread_content,
            .thread_empty = thread_empty,
            .thread_empty_title = thread_empty_title,
            .thread_empty_detail = thread_empty_detail,
            .subject_label = subject_label,
            .short_code_label = short_code_label,
            .copy_button = copy_button,
            .open_pill = open_pill,
            .closed_pill = closed_pill,
            .close_button = close_button,
            .messages_scroll = messages_scroll,
            .messages_box = messages_box,
            .messages_empty = messages_empty,
            .messages_empty_title = messages_empty_title,
            .messages_empty_detail = messages_empty_detail,
            .composer = composer,
            .handlers = handlers,
        };

        _ = gtk.Button.signals.clicked.connect(refresh_button, *ChatWindow, refreshClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(copy_button, *ChatWindow, copyClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(close_button, *ChatWindow, closeClicked, self, .{});
        _ = gtk.Window.signals.close_request.connect(win, *ChatWindow, closeRequest, self, .{});
        win.present();
        return self;
    }

    pub fn destroy(self: *ChatWindow) void {
        if (self.scroll_timer != 0) _ = glib.Source.remove(self.scroll_timer);
        if (!self.window_destroyed) self.window.destroy();
        for (self.row_contexts.items) |ctx| ctx.destroy();
        self.row_contexts.deinit(ui.allocator);
        self.chat_list.destroy();
        self.composer.destroy();
        ui.allocator.destroy(self);
    }

    pub fn render(self: *ChatWindow, state: *const view_model.State) void {
        // A D-Bus callback can race the window close; disposed widgets must
        // not be touched afterwards.
        if (self.window_destroyed) return;
        self.renderHeader(state);
        self.renderBanner(state.banner);
        self.renderToast(state.toast);
        self.chat_list.render(state.chats, state.selected_chat_id);

        const chat = view_model.selectedChat(state);
        if (chat) |selected| {
            self.has_selection = true;
            const len = @min(selected.chat_id.len, self.selected_chat_id.len);
            @memcpy(self.selected_chat_id[0..len], selected.chat_id[0..len]);
            self.selected_chat_len = len;
            self.thread_content.as(gtk.Widget).setVisible(1);
            self.thread_empty.as(gtk.Widget).setVisible(0);
            self.renderThread(state, selected);
        } else {
            self.has_selection = false;
            self.thread_content.as(gtk.Widget).setVisible(0);
            self.thread_empty.as(gtk.Widget).setVisible(1);
            if (state.chats.len == 0) {
                ui.setLabel(self.thread_empty_title, "No support chats");
                ui.setLabel(self.thread_empty_detail, "Chats you open with Support appear here.");
            } else {
                ui.setLabel(self.thread_empty_title, "Select a conversation");
                ui.setLabel(self.thread_empty_detail, "Choose a chat from the list to read messages.");
            }
        }
        self.composer.render(state, view_model.canSendState(state));
    }

    fn renderHeader(self: *ChatWindow, state: *const view_model.State) void {
        const connection = view_model.effectiveConnectionState(state);
        const online = state.daemon == .ready and connection != null and connection.? == .online;
        const text = if (state.daemon == .unavailable)
            "Service unavailable"
        else if (connection) |value|
            switch (value) {
                .online => "Online",
                .offline => "Offline",
                .revoked => "Revoked",
                .conflict => "Conflict",
                .unregistered => "Unregistered",
                .registered => "Registered",
                .connecting => "Connecting",
            }
        else
            "Connecting";
        ui.setPillText(self.connection_pill, text);
        self.connection_pill.setActive(@intFromBool(online));
        self.refresh_button.as(gtk.Widget).setSensitive(@intFromBool(state.daemon == .ready));
    }

    fn renderBanner(self: *ChatWindow, banner: ?view_model.Banner) void {
        var hash = std.hash.Wyhash.init(0x6261_6e6e_6572_0000);
        var digest: u64 = 0;
        if (banner) |value| {
            hash.update(&[_]u8{@intFromEnum(value.kind)});
            hash.update(value.title);
            hash.update(value.detail);
            hash.update(&[_]u8{@intFromEnum(value.action)});
            digest = hash.final();
        }
        if (digest == self.banner_digest) return;
        self.banner_digest = digest;
        while (self.banner_slot.as(gtk.Widget).getFirstChild()) |child| {
            self.banner_slot.remove(child);
        }
        const value = banner orelse {
            self.banner_slot.as(gtk.Widget).setVisible(0);
            return;
        };
        const title = ui.label(value.title, null);
        const detail = ui.label(value.detail, "pearl-secondary");
        const kind: w.Status = if (value.kind == .failure) .failure else .pending;
        const status_box = w.status(kind, title, detail);
        status_box.as(gtk.Widget).setHexpand(1);
        self.banner_slot.append(status_box.as(gtk.Widget));
        self.banner_action = value.action;
        if (value.action != .none) {
            const label = switch (value.action) {
                .retry => "Retry",
                .refresh => "Refresh",
                .retry_registration => "Retry registration",
                .open_new_chat => "New chat",
                .none => "",
            };
            const action_button = ui.wrappingButton(label);
            action_button.as(gtk.Widget).setValign(.center);
            _ = gtk.Button.signals.clicked.connect(action_button, *ChatWindow, bannerActionClicked, self, .{});
            self.banner_slot.append(action_button.as(gtk.Widget));
        }
        self.banner_slot.as(gtk.Widget).setVisible(1);
    }

    fn renderToast(self: *ChatWindow, toast: ?[]const u8) void {
        if (toast) |text| {
            ui.setLabel(self.toast_label, text);
            self.toast_label.as(gtk.Widget).setVisible(1);
        } else {
            self.toast_label.as(gtk.Widget).setVisible(0);
        }
    }

    fn renderThread(self: *ChatWindow, state: *const view_model.State, chat: wire.Chat) void {
        ui.setLabel(self.subject_label, chat.subject);
        // Narrow panes ellipsize the subject; keep the full text on hover.
        if (ui.zstr(chat.subject)) |z| {
            defer ui.allocator.free(z);
            self.subject_label.as(gtk.Widget).setTooltipText(z.ptr);
        }
        ui.setLabel(self.short_code_label, chat.short_code);
        const open = chat.status == .open;
        self.open_pill.as(gtk.Widget).setVisible(@intFromBool(open));
        self.closed_pill.as(gtk.Widget).setVisible(@intFromBool(!open));
        self.close_button.as(gtk.Widget).setVisible(@intFromBool(open));
        const connection = view_model.effectiveConnectionState(state);
        const can_close = state.daemon == .ready and (connection == null or
            (connection.? != .unregistered and connection.? != .revoked and connection.? != .conflict));
        self.close_button.as(gtk.Widget).setSensitive(@intFromBool(can_close));

        var hash = std.hash.Wyhash.init(0x6d65_7373_6167_6573);
        hash.update(chat.chat_id);
        hash.update(chat.status.text());
        hash.update(chat.subject);
        for (state.messages) |message| {
            hash.update(message.id);
            hash.update(&[_]u8{ @intFromEnum(message.state), @intFromEnum(message.direction) });
            hash.update(message.body);
            hash.update(message.author);
            hash.update(message.created_at);
            if (message.client_msg_id) |id| hash.update(id);
            if (message.@"error") |info| {
                hash.update(info.code);
                hash.update(info.message);
            }
            for (message.attachments) |attachment| {
                hash.update(attachment.id);
                hash.update(attachment.name);
                hash.update(attachment.url);
            }
        }
        const digest = hash.final();
        if (digest != self.messages_digest) {
            self.messages_digest = digest;
            self.rebuildMessages(state, chat);
        }
    }

    fn rebuildMessages(self: *ChatWindow, state: *const view_model.State, chat: wire.Chat) void {
        while (self.messages_box.as(gtk.Widget).getFirstChild()) |child| {
            self.messages_box.remove(child);
        }
        for (self.row_contexts.items) |ctx| ctx.destroy();
        self.row_contexts.clearRetainingCapacity();

        for (state.messages) |message| {
            const chat_id = ui.allocator.dupe(u8, message.chat_id) catch continue;
            const client_msg_id = ui.allocator.dupe(u8, message.client_msg_id orelse "") catch {
                ui.allocator.free(chat_id);
                continue;
            };
            const ctx = ui.allocator.create(RowCtx) catch {
                ui.allocator.free(chat_id);
                ui.allocator.free(client_msg_id);
                continue;
            };
            ctx.* = .{ .window = self, .chat_id = chat_id, .client_msg_id = client_msg_id };
            self.row_contexts.append(ui.allocator, ctx) catch {
                ctx.destroy();
                continue;
            };
            const row = message_row.build(&message, .{
                .context = ctx,
                .retry = RowCtx.retry,
                .discard = RowCtx.discard,
            });
            self.messages_box.append(row);
        }

        const empty = state.messages.len == 0;
        self.messages_scroll.as(gtk.Widget).setVisible(@intFromBool(!empty));
        self.messages_empty.as(gtk.Widget).setVisible(@intFromBool(empty));
        if (empty) {
            ui.setLabel(self.messages_empty_title, "No messages yet");
            ui.setLabel(
                self.messages_empty_detail,
                if (chat.status == .open)
                    "Write a message to start the conversation."
                else
                    "There are no messages in this conversation.",
            );
        }

        var key_hash = std.hash.Wyhash.init(0x7363_726f_6c6c_0000);
        key_hash.update(chat.chat_id);
        const count_bytes = std.mem.asBytes(&state.messages.len);
        key_hash.update(count_bytes);
        const key = key_hash.final();
        if (key != self.messages_key) {
            self.messages_key = key;
            if (self.scroll_timer == 0) {
                self.scroll_timer = glib.timeoutAdd(50, scrollBottom, self);
            }
        }
    }

    fn scrollBottom(data: ?*anyopaque) callconv(.c) c_int {
        const self: *ChatWindow = @ptrCast(@alignCast(data.?));
        self.scroll_timer = 0;
        const adjustment = self.messages_scroll.getVadjustment();
        adjustment.setValue(adjustment.getUpper());
        return 0;
    }

    fn chatSelected(context: ?*anyopaque, chat_id: []const u8) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.select_chat(self.handlers.context, chat_id);
    }

    fn composerDraftChanged(context: ?*anyopaque, text: []const u8) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.draft_changed(self.handlers.context, text);
    }

    fn composerSend(context: ?*anyopaque) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.send(self.handlers.context);
    }

    fn refreshClicked(_: *gtk.Button, self: *ChatWindow) callconv(.c) void {
        self.handlers.refresh(self.handlers.context);
    }

    fn copyClicked(_: *gtk.Button, self: *ChatWindow) callconv(.c) void {
        const text = self.short_code_label.getText();
        ui.copyText(self.copy_button.as(gtk.Widget), std.mem.span(text));
    }

    fn closeClicked(_: *gtk.Button, self: *ChatWindow) callconv(.c) void {
        if (!self.has_selection) return;
        self.handlers.close_chat(self.handlers.context, self.selected_chat_id[0..self.selected_chat_len]);
    }

    fn bannerActionClicked(_: *gtk.Button, self: *ChatWindow) callconv(.c) void {
        self.handlers.banner_action(self.handlers.context, self.banner_action);
    }

    fn closeRequest(_: *gtk.Window, self: *ChatWindow) callconv(.c) c_int {
        self.window_destroyed = true;
        return 0;
    }
};
