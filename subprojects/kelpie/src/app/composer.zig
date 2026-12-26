//! Composer card: GtkTextView with placeholder, IME-aware Enter/Shift+Enter,
//! code-point counter and send gating projected from the view-model.

const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const glib = @import("glib2");
const w = @import("libpearl").widgets;
const view_model = @import("view_model.zig");
const attachments_ui = @import("attachments_ui.zig");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");

pub const Callbacks = struct {
    context: ?*anyopaque = null,
    draft_changed: *const fn (?*anyopaque, []const u8) void = undefined,
    send: *const fn (?*anyopaque) void = undefined,
    attach_file: *const fn (?*anyopaque) void = undefined,
    remove_attachment: *const fn (?*anyopaque, []const u8) void = undefined,
    retry_attachment: *const fn (?*anyopaque, []const u8) void = undefined,
};

/// An in-progress upload chip's progress bar, keyed by attachment key so
/// progress ticks can update it in place instead of rebuilding every chip.
const ChipBar = struct {
    key: []u8,
    bar: *gtk.ProgressBar,
};

pub const ComposerView = struct {
    root: *gtk.Box,
    text_view: *gtk.TextView,
    buffer: *gtk.TextBuffer,
    placeholder: *gtk.Label,
    counter: *gtk.Label,
    attach_button: *gtk.Button,
    send_button: *gtk.Button,
    closed_notice: *gtk.Label,
    attachments_area: *gtk.FlowBox,
    attachments_digest: u64 = 0,
    chip_bars: std.ArrayList(ChipBar) = .empty,
    notice_label: *gtk.Label,
    callbacks: Callbacks,
    composing: bool = false,
    syncing: bool = false,

    pub fn create(callbacks: Callbacks) *ComposerView {
        const self = ui.allocator.create(ComposerView) catch @panic("out of memory");
        const root = w.card();
        root.as(gtk.Widget).setValign(.end);
        root.setSpacing(8);

        const closed_notice = ui.label(i18n.tr("This chat is closed. Open a new chat to continue."), "pearl-secondary");
        closed_notice.setWrap(1);
        closed_notice.as(gtk.Widget).setVisible(0);
        root.append(closed_notice.as(gtk.Widget));

        const text_view = gtk.TextView.new();
        text_view.setWrapMode(.word_char);
        text_view.setAcceptsTab(0);
        text_view.setTopMargin(6);
        text_view.setBottomMargin(6);
        text_view.setLeftMargin(6);
        text_view.setRightMargin(6);
        text_view.as(gtk.Widget).setSizeRequest(-1, 64);
        ui.name(text_view.as(gtk.Widget), i18n.tr("Write a message; Enter sends, Shift+Enter adds a line"));

        const buffer = text_view.getBuffer();
        const placeholder = ui.label(i18n.tr("Write a message…"), "pearl-secondary");
        placeholder.as(gtk.Widget).setHalign(.start);
        placeholder.as(gtk.Widget).setValign(.start);
        placeholder.as(gtk.Widget).setMarginStart(10);
        placeholder.as(gtk.Widget).setMarginTop(10);
        placeholder.as(gtk.Widget).setCanTarget(0);

        const overlay = gtk.Overlay.new();
        overlay.setChild(text_view.as(gtk.Widget));
        overlay.addOverlay(placeholder.as(gtk.Widget));

        const input_scroll = gtk.ScrolledWindow.new();
        input_scroll.setPolicy(.never, .automatic);
        input_scroll.setMaxContentHeight(140);
        input_scroll.setPropagateNaturalHeight(1);
        input_scroll.setChild(overlay.as(gtk.Widget));
        root.append(input_scroll.as(gtk.Widget));

        const attachments_area = w.actionFlow(4);
        attachments_area.as(gtk.Widget).setVisible(0);
        root.append(attachments_area.as(gtk.Widget));

        const notice_label = ui.label("", "pearl-secondary");
        notice_label.setWrap(1);
        notice_label.as(gtk.Widget).setVisible(0);
        root.append(notice_label.as(gtk.Widget));

        const actions = w.row(8);
        const attach_button = ui.iconButton("pearl-document-symbolic", i18n.tr("Attach file"));
        actions.append(attach_button.as(gtk.Widget));
        const counter = ui.label("0/4000", "pearl-secondary");
        counter.as(gtk.Widget).setHexpand(1);
        counter.as(gtk.Widget).setValign(.center);
        actions.append(counter.as(gtk.Widget));
        const send_button = ui.wrappingButton(i18n.tr("Send"));
        send_button.as(gtk.Widget).addCssClass("pearl-primary");
        send_button.as(gtk.Widget).setValign(.center);
        ui.name(send_button.as(gtk.Widget), i18n.tr("Send message"));
        actions.append(send_button.as(gtk.Widget));
        root.append(actions.as(gtk.Widget));

        self.* = .{
            .root = root,
            .text_view = text_view,
            .buffer = buffer,
            .placeholder = placeholder,
            .counter = counter,
            .attach_button = attach_button,
            .send_button = send_button,
            .closed_notice = closed_notice,
            .attachments_area = attachments_area,
            .notice_label = notice_label,
            .callbacks = callbacks,
        };

        _ = gtk.TextBuffer.signals.changed.connect(buffer, *ComposerView, bufferChanged, self, .{});
        _ = gtk.TextView.signals.preedit_changed.connect(text_view, *ComposerView, preeditChanged, self, .{});
        _ = gtk.Button.signals.clicked.connect(send_button, *ComposerView, sendClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(attach_button, *ComposerView, attachClicked, self, .{});

        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *ComposerView, keyPressed, self, .{});
        text_view.as(gtk.Widget).addController(keys.as(gtk.EventController));
        return self;
    }

    pub fn destroy(self: *ComposerView) void {
        for (self.chip_bars.items) |chip| ui.allocator.free(chip.key);
        self.chip_bars.deinit(ui.allocator);
        ui.allocator.destroy(self);
    }

    pub fn render(self: *ComposerView, state: *const view_model.State, can_send: bool, can_attach: bool) void {
        const draft = state.composer.draft;
        const current = readText(self.buffer);
        defer glib.free(current);
        if (!std.mem.eql(u8, std.mem.span(current), draft)) {
            self.syncing = true;
            if (ui.zstr(draft)) |z| {
                defer ui.allocator.free(z);
                self.buffer.setText(z.ptr, @intCast(draft.len));
            }
            self.syncing = false;
        }

        self.placeholder.as(gtk.Widget).setVisible(@intFromBool(draft.len == 0));

        var attachment_hash = std.hash.Wyhash.init(0x6174_7461_6368_0000);
        for (state.composer.attachments) |attachment| {
            attachment_hash.update(attachment.key);
            attachment_hash.update(attachment.name);
            attachment_hash.update(attachment.attachment_id);
            attachment_hash.update(&[_]u8{
                @intFromBool(attachment.uploaded),
                @intFromBool(attachment.uploading),
                @intFromBool(attachment.failed),
            });
            attachment_hash.update(attachment.error_message);
        }
        const attachment_digest = attachment_hash.final();
        if (attachment_digest != self.attachments_digest) {
            self.attachments_digest = attachment_digest;
            for (self.chip_bars.items) |chip| ui.allocator.free(chip.key);
            self.chip_bars.clearRetainingCapacity();
            while (self.attachments_area.as(gtk.Widget).getFirstChild()) |child| {
                self.attachments_area.remove(child);
            }
            for (state.composer.attachments) |*attachment| {
                var bar: ?*gtk.ProgressBar = null;
                const chip = attachments_ui.buildPendingChip(
                    attachment,
                    self,
                    composerRemoveAttachment,
                    composerRetryAttachment,
                    &bar,
                );
                self.attachments_area.insert(chip, -1);
                if (bar) |progress| {
                    const key = ui.allocator.dupe(u8, attachment.key) catch continue;
                    self.chip_bars.append(ui.allocator, .{ .key = key, .bar = progress }) catch {
                        ui.allocator.free(key);
                    };
                }
            }
        } else {
            // Structure unchanged: a progress tick only needs the bar fraction.
            for (state.composer.attachments) |attachment| {
                if (!attachment.uploading) continue;
                for (self.chip_bars.items) |chip| {
                    if (std.mem.eql(u8, chip.key, attachment.key)) {
                        chip.bar.setFraction(@as(f64, @floatFromInt(attachment.progress)) / 100.0);
                        break;
                    }
                }
            }
        }
        self.attachments_area.as(gtk.Widget).setVisible(@intFromBool(state.composer.attachments.len != 0));

        ui.setLabel(self.notice_label, state.composer.notice);
        self.notice_label.as(gtk.Widget).setVisible(@intFromBool(state.composer.notice.len != 0));

        var counter_buf: [48]u8 = undefined;
        const counter_text = std.fmt.bufPrint(
            &counter_buf,
            "{d}/{d}",
            .{ state.composer.char_count, view_model.max_message_chars },
        ) catch "0/4000";
        ui.setLabel(self.counter, counter_text);

        const chat = view_model.selectedChat(state);
        const closed = chat != null and chat.?.status == .closed;
        self.closed_notice.as(gtk.Widget).setVisible(@intFromBool(closed));

        const enabled = view_model.composerEnabled(state);
        self.text_view.setEditable(@intFromBool(enabled));
        self.text_view.setCursorVisible(@intFromBool(enabled));
        self.send_button.as(gtk.Widget).setSensitive(@intFromBool(can_send and enabled));
        self.attach_button.as(gtk.Widget).setSensitive(@intFromBool(can_attach and enabled));
    }

    fn readText(buffer: *gtk.TextBuffer) [*:0]u8 {
        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;
        buffer.getBounds(&start, &end);
        return buffer.getText(&start, &end, 0);
    }

    fn bufferChanged(buffer: *gtk.TextBuffer, self: *ComposerView) callconv(.c) void {
        if (self.syncing) return;
        const value = readText(buffer);
        defer glib.free(value);
        self.callbacks.draft_changed(self.callbacks.context, std.mem.span(value));
    }

    fn preeditChanged(_: *gtk.TextView, text: [*:0]u8, self: *ComposerView) callconv(.c) void {
        self.composing = text[0] != 0;
    }

    fn keyPressed(_: *gtk.EventControllerKey, value: c_uint, _: c_uint, modifiers: gdk.ModifierType, self: *ComposerView) callconv(.c) c_int {
        if (self.composing) return 0;
        if ((value == gdk.KEY_Return or value == gdk.KEY_KP_Enter) and !modifiers.shift_mask) {
            self.callbacks.send(self.callbacks.context);
            return 1;
        }
        return 0;
    }

    fn sendClicked(_: *gtk.Button, self: *ComposerView) callconv(.c) void {
        self.callbacks.send(self.callbacks.context);
    }

    fn attachClicked(_: *gtk.Button, self: *ComposerView) callconv(.c) void {
        self.callbacks.attach_file(self.callbacks.context);
    }

    fn composerRemoveAttachment(context: ?*anyopaque, key: []const u8) void {
        const self: *ComposerView = @ptrCast(@alignCast(context.?));
        self.callbacks.remove_attachment(self.callbacks.context, key);
    }

    fn composerRetryAttachment(context: ?*anyopaque, key: []const u8) void {
        const self: *ComposerView = @ptrCast(@alignCast(context.?));
        self.callbacks.retry_attachment(self.callbacks.context, key);
    }
};
