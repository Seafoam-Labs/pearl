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
const NewChatView = @import("new_chat_view.zig").NewChatView;
const SettingsView = @import("settings_view.zig").SettingsView;
const message_row = @import("message_row.zig");
const i18n = @import("i18n.zig");

pub const Handlers = struct {
    context: ?*anyopaque = null,
    select_chat: *const fn (?*anyopaque, []const u8) void = undefined,
    refresh: *const fn (?*anyopaque) void = undefined,
    send: *const fn (?*anyopaque) void = undefined,
    close_chat: *const fn (?*anyopaque, []const u8) void = undefined,
    retry_outbox: *const fn (?*anyopaque, []const u8, []const u8) void = undefined,
    discard_outbox: *const fn (?*anyopaque, []const u8, []const u8) void = undefined,
    draft_changed: *const fn (?*anyopaque, []const u8) void = undefined,
    attach_file: *const fn (?*anyopaque) void = undefined,
    remove_attachment: *const fn (?*anyopaque, []const u8) void = undefined,
    retry_attachment: *const fn (?*anyopaque, []const u8) void = undefined,
    open_attachment: *const fn (?*anyopaque, []const u8, []const u8) void = undefined,
    banner_action: *const fn (?*anyopaque, view_model.BannerAction) void = undefined,
    navigate: *const fn (?*anyopaque, view_model.Screen) void = undefined,
    subject_changed: *const fn (?*anyopaque, []const u8) void = undefined,
    body_changed: *const fn (?*anyopaque, []const u8) void = undefined,
    system_info_changed: *const fn (?*anyopaque, bool) void = undefined,
    acknowledge_notice: *const fn (?*anyopaque) void = undefined,
    open_chat: *const fn (?*anyopaque) void = undefined,
    retry_registration: *const fn (?*anyopaque) void = undefined,
    diagnostics_default_changed: *const fn (?*anyopaque, bool) void = undefined,
    show_notice: *const fn (?*anyopaque) void = undefined,
    close_requested: *const fn (?*anyopaque) void = undefined,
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

    fn openAttachment(context: ?*anyopaque, attachment_id: []const u8) void {
        const self: *RowCtx = @ptrCast(@alignCast(context.?));
        self.window.handlers.open_attachment(
            self.window.handlers.context,
            self.chat_id,
            attachment_id,
        );
    }

    fn destroy(self: *RowCtx) void {
        ui.allocator.free(self.chat_id);
        ui.allocator.free(self.client_msg_id);
        ui.allocator.destroy(self);
    }
};

const loading_delay_ms: c_uint = 150;

pub const ChatWindow = struct {
    window: *gtk.Window,
    root: *gtk.Box,
    connection_pill: *gtk.ToggleButton,
    refresh_button: *gtk.Button,
    settings_button: *gtk.Button,
    new_chat_button: *gtk.Button,
    stack: *gtk.Stack,
    new_chat_view: *NewChatView,
    settings_view: *SettingsView,
    banner_slot: *gtk.Box,
    banner_digest: u64 = 0,
    banner_action: view_model.BannerAction = .none,
    toast_label: *gtk.Label,
    chat_list: *ChatList,
    thread_content: *gtk.Box,
    thread_clamp: *gtk.Widget,
    thread_empty: *gtk.Box,
    thread_empty_host: *gtk.Widget,
    thread_empty_title: *gtk.Label,
    thread_empty_detail: *gtk.Label,
    subject_label: *gtk.Label,
    short_code_label: *gtk.Label,
    open_pill: *gtk.ToggleButton,
    closed_pill: *gtk.ToggleButton,
    close_button: *gtk.Button,
    messages_scroll: *gtk.ScrolledWindow,
    messages_box: *gtk.Box,
    messages_empty: *gtk.Box,
    messages_empty_title: *gtk.Label,
    messages_empty_detail: *gtk.Label,
    messages_loading: *gtk.Box,
    composer: *ComposerView,
    handlers: Handlers,
    row_contexts: std.ArrayList(*RowCtx) = .empty,
    messages_digest: u64 = 0,
    messages_key: u64 = 0,
    scroll_timer: c_uint = 0,
    loading_timer: c_uint = 0,
    loading_elapsed: bool = false,
    waiting_chat: [wire.chat_id_len]u8 = undefined,
    waiting_chat_len: usize = 0,
    window_destroyed: bool = false,
    selected_chat_id: [wire.chat_id_len]u8 = undefined,
    selected_chat_len: usize = 0,
    has_selection: bool = false,

    pub fn create(app: *gtk.Application, style: *pearl.Style, handlers: Handlers) *ChatWindow {
        const self = ui.allocator.create(ChatWindow) catch @panic("out of memory");

        const win = gtk.ApplicationWindow.new(app).as(gtk.Window);
        win.setTitle(i18n.tr("Kelpie - Support").ptr);
        win.setDefaultSize(960, 640);
        win.as(gtk.Widget).setSizeRequest(680, 480);
        gtk.Window.setDefaultIconName("org.devario.Kelpie");
        win.setIconName("org.devario.Kelpie");

        const root = w.column(12);
        root.as(gtk.Widget).setMarginTop(16);
        root.as(gtk.Widget).setMarginBottom(16);
        root.as(gtk.Widget).setMarginStart(16);
        root.as(gtk.Widget).setMarginEnd(16);
        root.as(gtk.Widget).setHexpand(1);
        root.as(gtk.Widget).setVexpand(1);

        const header = w.row(8);
        const heading = ui.label(i18n.tr("Support"), "pearl-title");
        heading.setWrap(0);
        heading.as(gtk.Widget).setHexpand(1);
        header.append(heading.as(gtk.Widget));
        const connection_pill = ui.pill("Connecting", false);
        header.append(connection_pill.as(gtk.Widget));
        const refresh_button = ui.iconButton("pearl-view-refresh-symbolic", i18n.tr("Refresh"));
        header.append(refresh_button.as(gtk.Widget));
        const settings_button = ui.iconButton("pearl-emblem-system-symbolic", i18n.tr("Settings"));
        header.append(settings_button.as(gtk.Widget));
        const new_chat_button = ui.wrappingButton(i18n.tr("New chat"));
        new_chat_button.as(gtk.Widget).addCssClass("pearl-primary");
        new_chat_button.as(gtk.Widget).setValign(.center);
        header.append(new_chat_button.as(gtk.Widget));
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

        const thread_host = w.column(0);
        thread_host.as(gtk.Widget).setHexpand(1);
        thread_host.as(gtk.Widget).setVexpand(1);
        main.append(thread_host.as(gtk.Widget));

        // Thread pane: header, messages/empty state, composer.
        const thread_content = w.column(8);
        thread_content.as(gtk.Widget).setHexpand(1);
        thread_content.as(gtk.Widget).setVexpand(1);

        // Two header rows: the code/pill/actions chrome needs ~300px, which
        // at the minimum window width would leave a single row almost no
        // space for the subject.
        const thread_header = w.column(4);
        const subject_label = ui.label("", "pearl-title");
        subject_label.setWrap(0);
        subject_label.setSelectable(1);
        subject_label.setEllipsize(.end);
        subject_label.setMaxWidthChars(36);
        subject_label.as(gtk.Widget).setHexpand(1);
        thread_header.append(subject_label.as(gtk.Widget));
        const thread_meta = w.row(8);
        const short_code_label = ui.label("", "pearl-secondary");
        short_code_label.setWrap(0);
        short_code_label.setSelectable(1);
        short_code_label.as(gtk.Widget).setHexpand(1);
        thread_meta.append(short_code_label.as(gtk.Widget));
        const open_pill = ui.pill("Open", true);
        thread_meta.append(open_pill.as(gtk.Widget));
        const closed_pill = ui.pill("Closed", false);
        closed_pill.as(gtk.Widget).setVisible(0);
        thread_meta.append(closed_pill.as(gtk.Widget));
        const close_button = ui.wrappingButton(i18n.tr("Close chat"));
        thread_meta.append(close_button.as(gtk.Widget));
        thread_header.append(thread_meta.as(gtk.Widget));
        thread_content.append(thread_header.as(gtk.Widget));

        const messages_area = w.column(0);
        messages_area.as(gtk.Widget).setHexpand(1);
        messages_area.as(gtk.Widget).setVexpand(1);
        thread_content.append(messages_area.as(gtk.Widget));

        const messages_scroll = gtk.ScrolledWindow.new();
        messages_scroll.setPolicy(.never, .automatic);
        messages_scroll.as(gtk.Widget).setVexpand(1);
        messages_scroll.as(gtk.Widget).setHexpand(1);
        const messages_box = w.column(8);
        messages_box.as(gtk.Widget).setHexpand(1);
        messages_box.as(gtk.Widget).setMarginEnd(4);
        messages_scroll.setChild(messages_box.as(gtk.Widget));
        messages_area.append(messages_scroll.as(gtk.Widget));

        const messages_empty_title = ui.label(i18n.tr("No messages yet"), "pearl-card-title");
        const messages_empty_detail = ui.label(i18n.tr("Write a message to start the conversation."), "pearl-secondary");
        const messages_empty = w.status(.empty, messages_empty_title, messages_empty_detail);
        messages_empty.as(gtk.Widget).setVisible(0);
        messages_empty.as(gtk.Widget).setVexpand(1);
        messages_empty.as(gtk.Widget).setValign(.center);
        messages_area.append(messages_empty.as(gtk.Widget));

        const messages_loading = w.status(
            .pending,
            ui.label(i18n.tr("Loading messages…"), "pearl-card-title"),
            ui.label("", "pearl-secondary"),
        );
        messages_loading.as(gtk.Widget).setVisible(0);
        messages_loading.as(gtk.Widget).setVexpand(1);
        messages_loading.as(gtk.Widget).setValign(.center);
        messages_area.append(messages_loading.as(gtk.Widget));

        const composer = ComposerView.create(.{
            .context = self,
            .draft_changed = composerDraftChanged,
            .send = composerSend,
            .attach_file = composerAttachFile,
            .remove_attachment = composerRemoveAttachment,
            .retry_attachment = composerRetryAttachment,
        });
        thread_content.append(composer.root.as(gtk.Widget));

        const thread_empty_title = ui.label(i18n.tr("Select a conversation"), "pearl-card-title");
        const thread_empty_detail = ui.label(i18n.tr("Choose a chat from the list to read messages."), "pearl-secondary");
        const thread_empty = w.status(.empty, thread_empty_title, thread_empty_detail);
        thread_empty.as(gtk.Widget).setHalign(.center);
        thread_empty.as(gtk.Widget).setValign(.center);
        const thread_empty_host = gtk.CenterBox.new();
        gtk.Orientable.setOrientation(thread_empty_host.as(gtk.Orientable), .vertical);
        thread_empty_host.as(gtk.Widget).setHexpand(1);
        thread_empty_host.as(gtk.Widget).setVexpand(1);
        thread_empty_host.setStartWidget(thread_empty.as(gtk.Widget));

        // Keep the conversation column at a readable width on wide/fullscreen
        // windows, like the clamped new-chat and settings pages.
        const thread_clamp = w.clamp(760, thread_content.as(gtk.Widget));
        thread_clamp.as(gtk.Widget).setHexpand(1);
        thread_clamp.as(gtk.Widget).setVexpand(1);
        thread_host.append(thread_clamp);
        thread_host.append(thread_empty_host.as(gtk.Widget));

        const stack = gtk.Stack.new();
        stack.as(gtk.Widget).setHexpand(1);
        stack.as(gtk.Widget).setVexpand(1);
        stack.setHhomogeneous(0);
        stack.setVhomogeneous(0);
        _ = stack.addNamed(main.as(gtk.Widget), "main");
        root.append(stack.as(gtk.Widget));

        const new_chat_view = NewChatView.create(.{
            .context = self,
            .back = newChatBack,
            .subject_changed = newChatSubjectChanged,
            .body_changed = newChatBodyChanged,
            .system_info_changed = newChatSystemInfoChanged,
            .acknowledge_notice = newChatAckNotice,
            .open_chat = newChatOpen,
        });
        _ = stack.addNamed(new_chat_view.root.as(gtk.Widget), "new_chat");
        const settings_view = SettingsView.create(.{
            .context = self,
            .back = settingsBack,
            .refresh = settingsRefresh,
            .retry_registration = settingsRetryRegistration,
            .diagnostics_default_changed = settingsDiagnosticsDefaultChanged,
            .show_notice = settingsShowNotice,
        });
        _ = stack.addNamed(settings_view.root.as(gtk.Widget), "settings");

        win.setChild(root.as(gtk.Widget));
        style.apply(win.as(gtk.Widget));

        self.* = .{
            .window = win,
            .root = root,
            .connection_pill = connection_pill,
            .refresh_button = refresh_button,
            .settings_button = settings_button,
            .new_chat_button = new_chat_button,
            .stack = stack,
            .new_chat_view = new_chat_view,
            .settings_view = settings_view,
            .banner_slot = banner_slot,
            .toast_label = toast_label,
            .chat_list = chat_list,
            .thread_content = thread_content,
            .thread_clamp = thread_clamp,
            .thread_empty = thread_empty,
            .thread_empty_host = thread_empty_host.as(gtk.Widget),
            .thread_empty_title = thread_empty_title,
            .thread_empty_detail = thread_empty_detail,
            .subject_label = subject_label,
            .short_code_label = short_code_label,
            .open_pill = open_pill,
            .closed_pill = closed_pill,
            .close_button = close_button,
            .messages_scroll = messages_scroll,
            .messages_box = messages_box,
            .messages_empty = messages_empty,
            .messages_empty_title = messages_empty_title,
            .messages_empty_detail = messages_empty_detail,
            .messages_loading = messages_loading,
            .composer = composer,
            .handlers = handlers,
        };

        _ = gtk.Button.signals.clicked.connect(refresh_button, *ChatWindow, refreshClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(close_button, *ChatWindow, closeClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(settings_button, *ChatWindow, settingsClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(new_chat_button, *ChatWindow, newChatClicked, self, .{});
        _ = gtk.Window.signals.close_request.connect(win, *ChatWindow, closeRequest, self, .{});
        win.present();
        return self;
    }

    pub fn destroy(self: *ChatWindow) void {
        if (self.scroll_timer != 0) _ = glib.Source.remove(self.scroll_timer);
        if (self.loading_timer != 0) _ = glib.Source.remove(self.loading_timer);
        if (!self.window_destroyed) self.window.destroy();
        for (self.row_contexts.items) |ctx| ctx.destroy();
        self.row_contexts.deinit(ui.allocator);
        self.chat_list.destroy();
        self.composer.destroy();
        self.new_chat_view.destroy();
        self.settings_view.destroy();
        ui.allocator.destroy(self);
    }

    pub fn setCacheBytes(self: *ChatWindow, bytes: u64) void {
        self.settings_view.setCacheBytes(bytes);
    }

    pub fn render(self: *ChatWindow, state: *const view_model.State) void {
        // A D-Bus callback can race the window close; disposed widgets must
        // not be touched afterwards.
        if (self.window_destroyed) return;
        self.renderHeader(state);
        self.renderBanner(state.banner);
        self.renderToast(state.toast);
        const page_name: [*:0]const u8 = switch (state.screen) {
            .main => "main",
            .new_chat => "new_chat",
            .settings => "settings",
        };
        self.stack.setVisibleChildName(page_name);
        self.new_chat_view.render(state);
        self.settings_view.render(state);
        self.chat_list.render(state.chats, state.selected_chat_id);

        const chat = view_model.selectedChat(state);
        if (chat) |selected| {
            self.has_selection = true;
            const len = @min(selected.chat_id.len, self.selected_chat_id.len);
            @memcpy(self.selected_chat_id[0..len], selected.chat_id[0..len]);
            self.selected_chat_len = len;
            self.thread_clamp.as(gtk.Widget).setVisible(1);
            self.thread_content.as(gtk.Widget).setVisible(1);
            self.thread_empty_host.as(gtk.Widget).setVisible(0);
            self.renderThread(state, selected);
        } else {
            self.has_selection = false;
            self.thread_clamp.as(gtk.Widget).setVisible(0);
            self.thread_content.as(gtk.Widget).setVisible(0);
            self.thread_empty_host.as(gtk.Widget).setVisible(1);
            if (state.chats.len == 0) {
                ui.setLabel(self.thread_empty_title, i18n.tr("Start a conversation"));
                ui.setLabel(self.thread_empty_detail, i18n.tr("Open a new chat to get help from the community."));
            } else {
                ui.setLabel(self.thread_empty_title, i18n.tr("Select a conversation"));
                ui.setLabel(self.thread_empty_detail, i18n.tr("Choose a chat from the list to read messages."));
            }
        }
        self.composer.render(state, view_model.canSendState(state), view_model.canAttach(state));
    }

    fn renderHeader(self: *ChatWindow, state: *const view_model.State) void {
        const connection = view_model.effectiveConnectionState(state);
        const online = state.daemon == .ready and connection != null and connection.? == .online;
        const text = if (state.daemon == .unavailable)
            i18n.tr("Service unavailable")
        else if (connection) |value|
            switch (value) {
                .online => i18n.tr("Online"),
                .offline => i18n.tr("Offline"),
                .revoked => i18n.tr("Revoked"),
                .conflict => i18n.tr("Conflict"),
                .unregistered => i18n.tr("Unregistered"),
                .registered => i18n.tr("Registered"),
                .connecting => i18n.tr("Connecting"),
            }
        else
            i18n.tr("Connecting");
        ui.setPillText(self.connection_pill, text);
        self.connection_pill.setActive(@intFromBool(online));
        self.refresh_button.as(gtk.Widget).setSensitive(@intFromBool(state.daemon == .ready));
        self.new_chat_button.as(gtk.Widget).setSensitive(@intFromBool(view_model.ViewModel.canStartNewChat(state)));
        self.settings_button.as(gtk.Widget).setSensitive(1);
    }

    fn renderBanner(self: *ChatWindow, banner: ?view_model.Banner) void {
        var hash = std.hash.Wyhash.init(0x6261_6e6e_6572_0000);
        var digest: u64 = 0;
        if (banner) |value| {
            hash.update(&[_]u8{@backingInt(value.kind)});
            hash.update(value.title);
            hash.update(value.detail);
            hash.update(&[_]u8{@backingInt(value.action)});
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
                .retry => i18n.tr("Retry"),
                .refresh => i18n.tr("Refresh"),
                .retry_registration => i18n.tr("Retry registration"),
                .open_new_chat => i18n.tr("New chat"),
                .none => "",
            };
            const action_button = ui.button(label);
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
        hash.update(&[_]u8{@intFromBool(state.messages_pending)});
        for (state.messages) |message| {
            hash.update(message.id);
            hash.update(&[_]u8{ @backingInt(message.state), @backingInt(message.direction) });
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
                hash.update(attachment.content_type);
                hash.update(attachment.url);
                const size_bytes = std.mem.asBytes(&attachment.size_bytes);
                hash.update(size_bytes);
            }
        }
        const digest = hash.final();
        if (digest != self.messages_digest) {
            self.messages_digest = digest;
            self.rebuildMessages(state, chat);
        }
    }

    /// Track whether the open thread is still waiting for its first messages.
    /// The loading box only appears after `loading_delay_ms`, so a quick load
    /// shows nothing instead of flashing the placeholder.
    fn updateWaiting(self: *ChatWindow, waiting: bool, chat_id: []const u8) void {
        const same = self.waiting_chat_len == chat_id.len and
            std.mem.eql(u8, self.waiting_chat[0..self.waiting_chat_len], chat_id);
        if (!waiting) {
            self.cancelLoadingTimer();
            self.waiting_chat_len = 0;
            return;
        }
        if (same) {
            if (!self.loading_elapsed and self.loading_timer == 0) self.startLoadingTimer();
            return;
        }
        self.cancelLoadingTimer();
        const len = @min(chat_id.len, self.waiting_chat.len);
        @memcpy(self.waiting_chat[0..len], chat_id[0..len]);
        self.waiting_chat_len = len;
        self.loading_elapsed = false;
        self.startLoadingTimer();
    }

    fn startLoadingTimer(self: *ChatWindow) void {
        self.loading_timer = glib.timeoutAdd(loading_delay_ms, loadingDelayFired, self);
    }

    fn cancelLoadingTimer(self: *ChatWindow) void {
        if (self.loading_timer != 0) _ = glib.Source.remove(self.loading_timer);
        self.loading_timer = 0;
        self.loading_elapsed = false;
    }

    fn loadingDelayFired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *ChatWindow = @ptrCast(@alignCast(data.?));
        self.loading_timer = 0;
        self.loading_elapsed = true;
        if (self.waiting_chat_len != 0 and !self.window_destroyed) self.messages_loading.as(gtk.Widget).setVisible(1);
        return 0;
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
                .open_attachment = RowCtx.openAttachment,
            });
            self.messages_box.append(row);
        }

        const has_messages = state.messages.len != 0;
        const waiting = state.messages_pending and !has_messages and state.daemon == .ready;
        self.updateWaiting(waiting, chat.chat_id);
        self.messages_scroll.as(gtk.Widget).setVisible(@intFromBool(has_messages));
        self.messages_loading.as(gtk.Widget).setVisible(@intFromBool(waiting and self.loading_elapsed));
        const empty = !has_messages and !waiting;
        self.messages_empty.as(gtk.Widget).setVisible(@intFromBool(empty));
        if (empty) {
            ui.setLabel(self.messages_empty_title, i18n.tr("No messages yet"));
            ui.setLabel(
                self.messages_empty_detail,
                if (chat.status == .open)
                    i18n.tr("Write a message to start the conversation.")
                else
                    i18n.tr("There are no messages in this conversation."),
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

    fn composerAttachFile(context: ?*anyopaque) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.attach_file(self.handlers.context);
    }

    fn composerRemoveAttachment(context: ?*anyopaque, key: []const u8) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.remove_attachment(self.handlers.context, key);
    }

    fn composerRetryAttachment(context: ?*anyopaque, key: []const u8) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.retry_attachment(self.handlers.context, key);
    }

    fn refreshClicked(_: *gtk.Button, self: *ChatWindow) callconv(.c) void {
        self.handlers.refresh(self.handlers.context);
    }

    fn closeClicked(_: *gtk.Button, self: *ChatWindow) callconv(.c) void {
        if (!self.has_selection) return;
        self.handlers.close_chat(self.handlers.context, self.selected_chat_id[0..self.selected_chat_len]);
    }

    fn bannerActionClicked(_: *gtk.Button, self: *ChatWindow) callconv(.c) void {
        self.handlers.banner_action(self.handlers.context, self.banner_action);
    }

    fn settingsClicked(_: *gtk.Button, self: *ChatWindow) callconv(.c) void {
        self.handlers.navigate(self.handlers.context, .settings);
    }

    fn newChatClicked(_: *gtk.Button, self: *ChatWindow) callconv(.c) void {
        self.handlers.navigate(self.handlers.context, .new_chat);
    }

    fn newChatBack(context: ?*anyopaque) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.navigate(self.handlers.context, .main);
    }

    fn newChatSubjectChanged(context: ?*anyopaque, text: []const u8) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.subject_changed(self.handlers.context, text);
    }

    fn newChatBodyChanged(context: ?*anyopaque, text: []const u8) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.body_changed(self.handlers.context, text);
    }

    fn newChatSystemInfoChanged(context: ?*anyopaque, enabled: bool) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.system_info_changed(self.handlers.context, enabled);
    }

    fn newChatAckNotice(context: ?*anyopaque) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.acknowledge_notice(self.handlers.context);
    }

    fn newChatOpen(context: ?*anyopaque) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.open_chat(self.handlers.context);
    }

    fn settingsBack(context: ?*anyopaque) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.navigate(self.handlers.context, .main);
    }

    fn settingsRefresh(context: ?*anyopaque) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.refresh(self.handlers.context);
    }

    fn settingsRetryRegistration(context: ?*anyopaque) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.retry_registration(self.handlers.context);
    }

    fn settingsDiagnosticsDefaultChanged(context: ?*anyopaque, enabled: bool) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.diagnostics_default_changed(self.handlers.context, enabled);
    }

    fn settingsShowNotice(context: ?*anyopaque) void {
        const self: *ChatWindow = @ptrCast(@alignCast(context.?));
        self.handlers.show_notice(self.handlers.context);
    }

    fn closeRequest(_: *gtk.Window, self: *ChatWindow) callconv(.c) c_int {
        self.window_destroyed = true;
        self.handlers.close_requested(self.handlers.context);
        return 0;
    }
};
