//! In-app Support settings page: connection diagnostics, usage/limits,
//! privacy notice and app-local diagnostics preference. Read-only values are
//! projected from daemon Status plus build-time endpoints; actions only emit
//! callbacks (Refresh, Retry registration, Show first-run notice).

const std = @import("std");
const gtk = @import("gtk4");
const gobject = @import("gobject2");
const wire = @import("wire");
const w = @import("libpearl").widgets;
const view_model = @import("view_model.zig");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");

pub const Callbacks = struct {
    context: ?*anyopaque = null,
    back: *const fn (?*anyopaque) void = undefined,
    refresh: *const fn (?*anyopaque) void = undefined,
    retry_registration: *const fn (?*anyopaque) void = undefined,
    diagnostics_default_changed: *const fn (?*anyopaque, bool) void = undefined,
    show_notice: *const fn (?*anyopaque) void = undefined,
};

const Field = struct {
    value: *gtk.Label,
};

pub const SettingsView = struct {
    root: *gtk.Box,
    back_button: *gtk.Button,
    state_field: Field,
    last_error_field: Field,
    device_id_field: Field,
    registered_at_field: Field,
    clock_offset_field: Field,
    refresh_button: *gtk.Button,
    retry_button: *gtk.Button,
    open_chats_field: Field,
    outbox_field: Field,
    storage_field: Field,
    limits_field: Field,
    diagnostics_switch: *gtk.Switch,
    show_notice_button: *gtk.Button,
    version_field: Field,
    api_base_field: Field,
    ws_url_field: Field,
    callbacks: Callbacks,
    cache_bytes: u64 = 0,
    syncing_switch: bool = false,

    pub fn create(callbacks: Callbacks) *SettingsView {
        const self = ui.allocator.create(SettingsView) catch @panic("out of memory");

        const root = w.column(12);
        root.as(gtk.Widget).setHexpand(1);
        root.as(gtk.Widget).setVexpand(1);

        const header = w.row(8);
        const back_button = ui.iconButton("pearl-go-previous-symbolic", i18n.tr("Back"));
        header.append(back_button.as(gtk.Widget));
        const heading = ui.label(i18n.tr("Support settings"), "pearl-title");
        heading.as(gtk.Widget).setHexpand(1);
        header.append(heading.as(gtk.Widget));
        root.append(header.as(gtk.Widget));

        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.as(gtk.Widget).setHexpand(1);
        scroll.as(gtk.Widget).setVexpand(1);
        const content = w.column(12);
        content.as(gtk.Widget).setMarginStart(4);
        content.as(gtk.Widget).setMarginEnd(4);
        content.as(gtk.Widget).setMarginBottom(12);
        scroll.setChild(w.clamp(760, content.as(gtk.Widget)));
        root.append(scroll.as(gtk.Widget));

        // Connection section.
        const connection_card = w.card();
        connection_card.append(ui.label(i18n.tr("Connection"), "pearl-section-title").as(gtk.Widget));
        const state_field = addField(connection_card, i18n.tr("State"), false);
        const last_error_field = addField(connection_card, i18n.tr("Last error"), true);
        const device_id_field = addField(connection_card, i18n.tr("Device ID"), true);
        const registered_at_field = addField(connection_card, i18n.tr("Registered at"), false);
        const clock_offset_field = addField(connection_card, i18n.tr("Clock offset"), false);
        const actions = w.row(8);
        const refresh_button = ui.wrappingButton(i18n.tr("Refresh"));
        const retry_button = ui.wrappingButton(i18n.tr("Retry registration"));
        actions.append(refresh_button.as(gtk.Widget));
        actions.append(retry_button.as(gtk.Widget));
        connection_card.append(actions.as(gtk.Widget));
        content.append(connection_card.as(gtk.Widget));

        // Usage section.
        const usage_card = w.card();
        usage_card.append(ui.label(i18n.tr("Usage"), "pearl-section-title").as(gtk.Widget));
        const open_chats_field = addField(usage_card, i18n.tr("Open chats"), false);
        const outbox_field = addField(usage_card, i18n.tr("Outbox"), false);
        const storage_field = addField(usage_card, i18n.tr("Storage (database + cache)"), false);
        const limits_field = addField(usage_card, i18n.tr("Limits"), false);
        content.append(usage_card.as(gtk.Widget));

        // Privacy section.
        const privacy_card = w.card();
        privacy_card.append(ui.label(i18n.tr("Privacy"), "pearl-section-title").as(gtk.Widget));
        const notice_text = ui.label(
            i18n.tr("Chats are stored for 30 days from last activity and handled by community volunteers and the Seafoam Labs team; no analytics or telemetry is sent over the support channel."),
            "pearl-secondary",
        );
        notice_text.setWrap(1);
        privacy_card.append(notice_text.as(gtk.Widget));
        const diagnostics_switch = gtk.Switch.new();
        diagnostics_switch.as(gtk.Widget).setHalign(.end);
        w.formRow(
            privacy_card,
            i18n.tr("Include system details by default"),
            i18n.tr("New chats start with system details included; you can change it per chat."),
            diagnostics_switch.as(gtk.Widget),
        );
        const show_notice_button = ui.wrappingButton(i18n.tr("Show first-run notice"));
        show_notice_button.as(gtk.Widget).setHalign(.start);
        privacy_card.append(show_notice_button.as(gtk.Widget));
        content.append(privacy_card.as(gtk.Widget));

        // About section.
        const about_card = w.card();
        about_card.append(ui.label(i18n.tr("About"), "pearl-section-title").as(gtk.Widget));
        const version_field = addField(about_card, i18n.tr("App version"), false);
        const api_base_field = addField(about_card, i18n.tr("API endpoint"), true);
        const ws_url_field = addField(about_card, i18n.tr("WebSocket endpoint"), true);
        const community_title = ui.label(i18n.tr("Fluxer community"), null);
        community_title.setWrap(0);
        about_card.append(community_title.as(gtk.Widget));
        const community_link = ui.linkButton(
            "https://fluxer.gg/seafoam-labs",
            "https://fluxer.gg/seafoam-labs",
        );
        community_link.as(gtk.Widget).setHalign(.start);
        about_card.append(community_link.as(gtk.Widget));
        content.append(about_card.as(gtk.Widget));

        self.* = .{
            .root = root,
            .back_button = back_button,
            .state_field = state_field,
            .last_error_field = last_error_field,
            .device_id_field = device_id_field,
            .registered_at_field = registered_at_field,
            .clock_offset_field = clock_offset_field,
            .refresh_button = refresh_button,
            .retry_button = retry_button,
            .open_chats_field = open_chats_field,
            .outbox_field = outbox_field,
            .storage_field = storage_field,
            .limits_field = limits_field,
            .diagnostics_switch = diagnostics_switch,
            .show_notice_button = show_notice_button,
            .version_field = version_field,
            .api_base_field = api_base_field,
            .ws_url_field = ws_url_field,
            .callbacks = callbacks,
        };

        _ = gtk.Button.signals.clicked.connect(back_button, *SettingsView, backClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(refresh_button, *SettingsView, refreshClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(retry_button, *SettingsView, retryClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(show_notice_button, *SettingsView, showNoticeClicked, self, .{});
        _ = gobject.Object.signals.notify.connect(
            diagnostics_switch.as(gobject.Object),
            *SettingsView,
            switchToggled,
            self,
            .{ .detail = "active" },
        );
        return self;
    }

    fn addField(card: *gtk.Box, title_text: []const u8, selectable: bool) Field {
        const box = w.column(2);
        const title = ui.label(title_text, null);
        title.setWrap(0);
        box.append(title.as(gtk.Widget));
        const value = ui.label("-", "pearl-secondary");
        value.setWrap(1);
        value.setWrapMode(.word_char);
        value.setSelectable(@intFromBool(selectable));
        box.append(value.as(gtk.Widget));
        card.append(box.as(gtk.Widget));
        return .{ .value = value };
    }

    pub fn setCacheBytes(self: *SettingsView, bytes: u64) void {
        self.cache_bytes = bytes;
    }

    pub fn destroy(self: *SettingsView) void {
        ui.allocator.destroy(self);
    }

    pub fn render(self: *SettingsView, state: *const view_model.State) void {
        const connection = view_model.effectiveConnectionState(state);
        const ready = state.daemon == .ready;
        const terminal = connection != null and (connection.? == .revoked or connection.? == .conflict);

        ui.setLabel(self.state_field.value, connectionLabel(state));
        var line_buf: [768]u8 = undefined;
        if (state.daemon == .unavailable) {
            ui.setLabel(self.last_error_field.value, i18n.tr("Kelpie is not running"));
        } else if (state.status) |status| {
            if (status.last_error) |info| {
                const text = if (info.message.len != 0)
                    std.fmt.bufPrint(&line_buf, "{s}: {s}", .{ info.code, info.message }) catch info.code
                else
                    info.code;
                ui.setLabel(self.last_error_field.value, text);
            } else {
                ui.setLabel(self.last_error_field.value, i18n.tr("None"));
            }
        } else {
            ui.setLabel(self.last_error_field.value, i18n.tr("None"));
        }

        if (state.status) |status| {
            ui.setLabel(self.device_id_field.value, if (status.device_id.len != 0) status.device_id else "-");
            ui.setLabel(
                self.registered_at_field.value,
                if (status.registered_at.len != 0) status.registered_at else "-",
            );
            var offset_buf: [64]u8 = undefined;
            ui.setLabel(
                self.clock_offset_field.value,
                std.fmt.bufPrint(&offset_buf, "{d} s", .{status.server_offset_seconds}) catch "0 s",
            );
        } else {
            ui.setLabel(self.device_id_field.value, "-");
            ui.setLabel(self.registered_at_field.value, "-");
            ui.setLabel(self.clock_offset_field.value, "-");
        }

        self.refresh_button.as(gtk.Widget).setVisible(@intFromBool(ready and !terminal));
        self.refresh_button.as(gtk.Widget).setSensitive(@intFromBool(ready and !terminal));
        const can_register = ready and connection != null and connection.? == .unregistered;
        self.retry_button.as(gtk.Widget).setVisible(@intFromBool(can_register));
        self.retry_button.as(gtk.Widget).setSensitive(@intFromBool(can_register));

        if (state.status) |status| {
            const limits = status.limits;
            var open_buf: [64]u8 = undefined;
            ui.setLabel(
                self.open_chats_field.value,
                std.fmt.bufPrint(&open_buf, "{d}/{d}", .{ status.open_chats, limits.max_open_chats }) catch "-",
            );
            var outbox_buf: [96]u8 = undefined;
            ui.setLabel(
                self.outbox_field.value,
                std.fmt.bufPrint(&outbox_buf, "{d} pending, {d} failed", .{
                    status.outbox.pending,
                    status.outbox.failed,
                }) catch "-",
            );
            var storage_buf: [64]u8 = undefined;
            var bytes_buf: [32]u8 = undefined;
            const total = status.storage_bytes +| self.cache_bytes;
            ui.setLabel(
                self.storage_field.value,
                std.fmt.bufPrint(&storage_buf, "{s}", .{ui.formatBytes(&bytes_buf, total)}) catch "-",
            );
            var limits_buf: [512]u8 = undefined;
            ui.setLabel(
                self.limits_field.value,
                std.fmt.bufPrint(
                    &limits_buf,
                    "{d} messages/h · {d} attachments/h · {d} MB/file · {d} chars/message · {d} WSS connections",
                    .{
                        limits.msg_rate_per_hour,
                        limits.attach_rate_per_hour,
                        limits.max_attachment_bytes / (1024 * 1024),
                        limits.max_message_chars,
                        limits.wss_connections_per_device,
                    },
                ) catch "-",
            );
        } else {
            ui.setLabel(self.open_chats_field.value, "-");
            ui.setLabel(self.outbox_field.value, "-");
            ui.setLabel(self.storage_field.value, "-");
            ui.setLabel(self.limits_field.value, "-");
        }

        const wanted_switch = state.prefs.diagnostics_default;
        if ((self.diagnostics_switch.getActive() != 0) != wanted_switch) {
            self.syncing_switch = true;
            self.diagnostics_switch.setActive(@intFromBool(wanted_switch));
            self.syncing_switch = false;
        }

        const version = if (state.status) |status|
            if (status.app_version.len != 0) status.app_version else view_model.app_version
        else
            view_model.app_version;
        ui.setLabel(self.version_field.value, version);
        const api_base = if (state.status) |status|
            if (status.api_base.len != 0) status.api_base else view_model.api_url
        else
            view_model.api_url;
        ui.setLabel(self.api_base_field.value, api_base);
        const ws_url = if (state.status) |status|
            if (status.ws_url.len != 0) status.ws_url else view_model.ws_url
        else
            view_model.ws_url;
        ui.setLabel(self.ws_url_field.value, ws_url);
    }

    fn connectionLabel(state: *const view_model.State) []const u8 {
        if (state.daemon == .unavailable) return i18n.tr("Service unavailable");
        const connection = view_model.effectiveConnectionState(state) orelse return i18n.tr("Connecting");
        return switch (connection) {
            .unregistered => i18n.tr("Unregistered"),
            .registered => i18n.tr("Registered"),
            .connecting => i18n.tr("Connecting"),
            .online => i18n.tr("Online"),
            .offline => i18n.tr("Offline"),
            .revoked => i18n.tr("Revoked"),
            .conflict => i18n.tr("Conflict"),
        };
    }

    fn backClicked(_: *gtk.Button, self: *SettingsView) callconv(.c) void {
        self.callbacks.back(self.callbacks.context);
    }

    fn refreshClicked(_: *gtk.Button, self: *SettingsView) callconv(.c) void {
        self.callbacks.refresh(self.callbacks.context);
    }

    fn retryClicked(_: *gtk.Button, self: *SettingsView) callconv(.c) void {
        self.callbacks.retry_registration(self.callbacks.context);
    }

    fn showNoticeClicked(_: *gtk.Button, self: *SettingsView) callconv(.c) void {
        self.callbacks.show_notice(self.callbacks.context);
    }

    fn switchToggled(_: *gobject.Object, _: *gobject.ParamSpec, self: *SettingsView) callconv(.c) void {
        if (self.syncing_switch) return;
        self.callbacks.diagnostics_default_changed(
            self.callbacks.context,
            self.diagnostics_switch.getActive() != 0,
        );
    }
};
