//! New community chat page: subject/message form with code-point validation,
//! per-chat diagnostics switch, first-run retention notice acknowledgement,
//! inline mapped errors and busy handling. Rendering is a projection of the
//! view-model state.

const std = @import("std");
const gtk = @import("gtk4");
const glib = @import("glib2");
const gobject = @import("gobject2");
const wire = @import("wire");
const w = @import("libpearl").widgets;
const view_model = @import("view_model.zig");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");

pub const Callbacks = struct {
    context: ?*anyopaque = null,
    back: *const fn (?*anyopaque) void = undefined,
    subject_changed: *const fn (?*anyopaque, []const u8) void = undefined,
    body_changed: *const fn (?*anyopaque, []const u8) void = undefined,
    system_info_changed: *const fn (?*anyopaque, bool) void = undefined,
    acknowledge_notice: *const fn (?*anyopaque) void = undefined,
    open_chat: *const fn (?*anyopaque) void = undefined,
};

pub const NewChatView = struct {
    root: *gtk.Box,
    back_button: *gtk.Button,
    notice_card: *gtk.Box,
    notice_ack_button: *gtk.Button,
    form_card: *gtk.Box,
    subject_entry: *gtk.Entry,
    subject_counter: *gtk.Label,
    subject_hint: *gtk.Label,
    body_view: *gtk.TextView,
    body_buffer: *gtk.TextBuffer,
    body_placeholder: *gtk.Label,
    body_counter: *gtk.Label,
    body_hint: *gtk.Label,
    diagnostics_switch: *gtk.Switch,
    error_box: *gtk.Box,
    error_title: *gtk.Label,
    error_detail: *gtk.Label,
    open_button: *gtk.Button,
    callbacks: Callbacks,
    syncing_subject: bool = false,
    syncing_body: bool = false,
    syncing_switch: bool = false,

    pub fn create(callbacks: Callbacks) *NewChatView {
        const self = ui.allocator.create(NewChatView) catch @panic("out of memory");

        const root = w.column(12);
        root.as(gtk.Widget).setHexpand(1);
        root.as(gtk.Widget).setVexpand(1);

        const header = w.row(8);
        const back_button = ui.iconButton("pearl-go-previous-symbolic", i18n.tr("Back"));
        header.append(back_button.as(gtk.Widget));
        const heading = ui.label(i18n.tr("New community chat"), "pearl-title");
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
        scroll.setChild(w.clamp(680, content.as(gtk.Widget)));
        root.append(scroll.as(gtk.Widget));

        // First-run retention notice card.
        const notice_card = w.card();
        const notice_title = ui.label(i18n.tr("Retention notice"), "pearl-section-title");
        notice_card.append(notice_title.as(gtk.Widget));
        const notice_text = ui.label(
            i18n.tr("Chats are stored for 30 days, handled by community volunteers and the Seafoam Labs team, and tied to this machine rather than an account."),
            "pearl-secondary",
        );
        notice_text.setWrap(1);
        notice_card.append(notice_text.as(gtk.Widget));
        const community_detail = ui.label(
            i18n.tr("Meet the community and follow discussions on Fluxer."),
            "pearl-secondary",
        );
        community_detail.setWrap(1);
        notice_card.append(community_detail.as(gtk.Widget));
        const community_link = ui.linkButton(
            "https://fluxer.gg/seafoam-labs",
            i18n.tr("Join the Seafoam Labs community on Fluxer"),
        );
        community_link.as(gtk.Widget).setHalign(.start);
        notice_card.append(community_link.as(gtk.Widget));
        const notice_detail = ui.label(
            i18n.tr("Submitting a chat also acknowledges this notice."),
            "pearl-secondary",
        );
        notice_detail.setWrap(1);
        notice_card.append(notice_detail.as(gtk.Widget));
        const notice_ack_button = ui.wrappingButton(i18n.tr("Acknowledge"));
        notice_ack_button.as(gtk.Widget).addCssClass("pearl-primary");
        notice_ack_button.as(gtk.Widget).setHalign(.start);
        notice_card.append(notice_ack_button.as(gtk.Widget));
        content.append(notice_card.as(gtk.Widget));

        // Form card.
        const form_card = w.card();
        content.append(form_card.as(gtk.Widget));

        const subject_title = ui.label(i18n.tr("Subject"), "settings-row-title");
        form_card.append(subject_title.as(gtk.Widget));
        const subject_entry = gtk.Entry.new();
        subject_entry.setPlaceholderText(i18n.tr("Short summary of the issue"));
        subject_entry.as(gtk.Widget).setHexpand(1);
        ui.name(subject_entry.as(gtk.Widget), i18n.tr("Subject"));
        form_card.append(subject_entry.as(gtk.Widget));
        const subject_meta = w.row(8);
        const subject_counter = ui.label("0/100", "pearl-secondary");
        subject_counter.setWrap(0);
        subject_counter.as(gtk.Widget).setHexpand(1);
        subject_meta.append(subject_counter.as(gtk.Widget));
        const subject_hint = ui.label(i18n.tr("Subject must be 1–100 characters."), "pearl-secondary");
        subject_hint.setWrap(0);
        subject_hint.as(gtk.Widget).setVisible(0);
        subject_meta.append(subject_hint.as(gtk.Widget));
        form_card.append(subject_meta.as(gtk.Widget));

        const body_title = ui.label(i18n.tr("Message"), "settings-row-title");
        form_card.append(body_title.as(gtk.Widget));
        const body_view = gtk.TextView.new();
        body_view.setWrapMode(.word_char);
        body_view.setAcceptsTab(0);
        body_view.setTopMargin(6);
        body_view.setBottomMargin(6);
        body_view.setLeftMargin(6);
        body_view.setRightMargin(6);
        body_view.as(gtk.Widget).setSizeRequest(-1, 160);
        ui.name(body_view.as(gtk.Widget), i18n.tr("Describe the issue"));
        const body_buffer = body_view.getBuffer();
        const body_placeholder = ui.label(i18n.tr("Describe the issue…"), "pearl-secondary");
        body_placeholder.as(gtk.Widget).setHalign(.start);
        body_placeholder.as(gtk.Widget).setValign(.start);
        body_placeholder.as(gtk.Widget).setMarginStart(10);
        body_placeholder.as(gtk.Widget).setMarginTop(10);
        body_placeholder.as(gtk.Widget).setCanTarget(0);
        const body_overlay = gtk.Overlay.new();
        body_overlay.setChild(body_view.as(gtk.Widget));
        body_overlay.addOverlay(body_placeholder.as(gtk.Widget));
        const body_scroll = gtk.ScrolledWindow.new();
        body_scroll.setPolicy(.never, .automatic);
        body_scroll.setMaxContentHeight(220);
        body_scroll.setPropagateNaturalHeight(1);
        body_scroll.setChild(body_overlay.as(gtk.Widget));
        form_card.append(body_scroll.as(gtk.Widget));
        const body_meta = w.row(8);
        const body_counter = ui.label("0/4000", "pearl-secondary");
        body_counter.setWrap(0);
        body_counter.as(gtk.Widget).setHexpand(1);
        body_meta.append(body_counter.as(gtk.Widget));
        const body_hint = ui.label(i18n.tr("Message must be 1–4000 characters."), "pearl-secondary");
        body_hint.setWrap(0);
        body_hint.as(gtk.Widget).setVisible(0);
        body_meta.append(body_hint.as(gtk.Widget));
        form_card.append(body_meta.as(gtk.Widget));

        const diagnostics_switch = gtk.Switch.new();
        diagnostics_switch.as(gtk.Widget).setHalign(.end);
        w.formRow(
            form_card,
            i18n.tr("Include system details"),
            i18n.tr("Sends OS version, kernel and app version to help diagnose this issue."),
            diagnostics_switch.as(gtk.Widget),
        );

        const error_title = ui.label("", null);
        const error_detail = ui.label("", "pearl-secondary");
        error_detail.setWrap(1);
        const error_box = w.status(.failure, error_title, error_detail);
        error_box.as(gtk.Widget).setVisible(0);
        form_card.append(error_box.as(gtk.Widget));

        const actions = w.row(8);
        actions.as(gtk.Widget).setHalign(.end);
        const open_button = ui.wrappingButton(i18n.tr("Open chat"));
        open_button.as(gtk.Widget).addCssClass("pearl-primary");
        open_button.as(gtk.Widget).setSizeRequest(160, 44);
        open_button.as(gtk.Widget).setValign(.center);
        actions.append(open_button.as(gtk.Widget));
        form_card.append(actions.as(gtk.Widget));

        self.* = .{
            .root = root,
            .back_button = back_button,
            .notice_card = notice_card,
            .notice_ack_button = notice_ack_button,
            .form_card = form_card,
            .subject_entry = subject_entry,
            .subject_counter = subject_counter,
            .subject_hint = subject_hint,
            .body_view = body_view,
            .body_buffer = body_buffer,
            .body_placeholder = body_placeholder,
            .body_counter = body_counter,
            .body_hint = body_hint,
            .diagnostics_switch = diagnostics_switch,
            .error_box = error_box,
            .error_title = error_title,
            .error_detail = error_detail,
            .open_button = open_button,
            .callbacks = callbacks,
        };

        _ = gtk.Button.signals.clicked.connect(back_button, *NewChatView, backClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(notice_ack_button, *NewChatView, noticeAckClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(open_button, *NewChatView, openClicked, self, .{});
        _ = gtk.Editable.signals.changed.connect(
            subject_entry.as(gtk.Editable),
            *NewChatView,
            subjectChanged,
            self,
            .{},
        );
        _ = gtk.TextBuffer.signals.changed.connect(body_buffer, *NewChatView, bodyChanged, self, .{});
        _ = gobject.Object.signals.notify.connect(
            diagnostics_switch.as(gobject.Object),
            *NewChatView,
            switchToggled,
            self,
            .{ .detail = "active" },
        );

        return self;
    }

    pub fn destroy(self: *NewChatView) void {
        ui.allocator.destroy(self);
    }

    pub fn render(self: *NewChatView, state: *const view_model.State) void {
        const form = state.new_chat;
        const busy = form.busy;

        const current_subject = readEntry(self.subject_entry);
        if (!std.mem.eql(u8, current_subject, form.subject)) {
            self.syncing_subject = true;
            if (ui.zstr(form.subject)) |z| {
                defer ui.allocator.free(z);
                gtk.Editable.setText(self.subject_entry.as(gtk.Editable), z.ptr);
            }
            self.syncing_subject = false;
        }

        const subject_count = wire.codepointCount(form.subject) orelse 0;
        var counter_buf: [64]u8 = undefined;
        ui.setLabel(
            self.subject_counter,
            std.fmt.bufPrint(&counter_buf, "{d}/{d}", .{ subject_count, view_model.max_subject_chars }) catch "0/100",
        );
        self.subject_hint.as(gtk.Widget).setVisible(
            @intFromBool(form.subject.len != 0 and !view_model.ViewModel.subjectValid(form.subject)),
        );

        const current_body = readBuffer(self.body_buffer);
        defer glib.free(current_body);
        if (!std.mem.eql(u8, std.mem.span(current_body), form.body)) {
            self.syncing_body = true;
            if (ui.zstr(form.body)) |z| {
                defer ui.allocator.free(z);
                gtk.TextBuffer.setText(self.body_buffer, z.ptr, @intCast(form.body.len));
            }
            self.syncing_body = false;
        }
        self.body_placeholder.as(gtk.Widget).setVisible(@intFromBool(form.body.len == 0));
        const body_count = wire.codepointCount(form.body) orelse 0;
        ui.setLabel(
            self.body_counter,
            std.fmt.bufPrint(&counter_buf, "{d}/{d}", .{ body_count, view_model.max_message_chars }) catch "0/4000",
        );
        self.body_hint.as(gtk.Widget).setVisible(
            @intFromBool(form.body.len != 0 and !view_model.ViewModel.newChatBodyValid(form.body)),
        );

        const wanted_switch = form.include_system_info;
        if ((self.diagnostics_switch.getActive() != 0) != wanted_switch) {
            self.syncing_switch = true;
            self.diagnostics_switch.setActive(@intFromBool(wanted_switch));
            self.syncing_switch = false;
        }

        const show_notice = state.notice_required or state.notice_forced;
        self.notice_card.as(gtk.Widget).setVisible(@intFromBool(show_notice));

        if (view_model.ViewModel.newChatErrorBanner(state)) |banner| {
            ui.setLabel(self.error_title, banner.title);
            var detail_buf: [128]u8 = undefined;
            var detail = banner.detail;
            if (form.@"error") |info| {
                if (std.mem.eql(u8, info.code, "RATE_LIMITED")) {
                    detail = view_model.formatRateLimitDetail(&detail_buf, info.retry_after orelse 0);
                }
            }
            ui.setLabel(self.error_detail, detail);
            self.error_box.as(gtk.Widget).setVisible(1);
        } else {
            self.error_box.as(gtk.Widget).setVisible(0);
        }

        self.subject_entry.as(gtk.Widget).setSensitive(@intFromBool(!busy));
        self.body_view.setEditable(@intFromBool(!busy));
        self.body_view.setCursorVisible(@intFromBool(!busy));
        self.diagnostics_switch.as(gtk.Widget).setSensitive(@intFromBool(!busy));
        self.open_button.as(gtk.Button).setLabel(
            if (busy) i18n.tr("Opening chat…").ptr else i18n.tr("Open chat").ptr,
        );
        self.open_button.as(gtk.Widget).setSensitive(
            @intFromBool(view_model.ViewModel.canOpenNewChat(state)),
        );
    }

    fn readEntry(entry: *gtk.Entry) []const u8 {
        return std.mem.span(gtk.Editable.getText(entry.as(gtk.Editable)));
    }

    fn readBuffer(buffer: *gtk.TextBuffer) [*:0]u8 {
        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;
        buffer.getBounds(&start, &end);
        return buffer.getText(&start, &end, 0);
    }

    fn backClicked(_: *gtk.Button, self: *NewChatView) callconv(.c) void {
        self.callbacks.back(self.callbacks.context);
    }

    fn noticeAckClicked(_: *gtk.Button, self: *NewChatView) callconv(.c) void {
        self.callbacks.acknowledge_notice(self.callbacks.context);
    }

    fn openClicked(_: *gtk.Button, self: *NewChatView) callconv(.c) void {
        self.callbacks.open_chat(self.callbacks.context);
    }

    fn subjectChanged(_: *gtk.Editable, self: *NewChatView) callconv(.c) void {
        if (self.syncing_subject) return;
        self.callbacks.subject_changed(self.callbacks.context, readEntry(self.subject_entry));
    }

    fn bodyChanged(_: *gtk.TextBuffer, self: *NewChatView) callconv(.c) void {
        if (self.syncing_body) return;
        const text = readBuffer(self.body_buffer);
        defer glib.free(text);
        self.callbacks.body_changed(self.callbacks.context, std.mem.span(text));
    }

    fn switchToggled(_: *gobject.Object, _: *gobject.ParamSpec, self: *NewChatView) callconv(.c) void {
        if (self.syncing_switch) return;
        self.callbacks.system_info_changed(self.callbacks.context, self.diagnostics_switch.getActive() != 0);
    }
};
