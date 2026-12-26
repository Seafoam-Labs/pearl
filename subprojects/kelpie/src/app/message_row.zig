//! Message thread row: author/time meta, selectable body, attachment chips and
//! pending/failed state pills with retry/discard actions.

const std = @import("std");
const gtk = @import("gtk4");
const gobject = @import("gobject2");
const wire = @import("wire");
const w = @import("libpearl").widgets;
const attachments_ui = @import("attachments_ui.zig");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");

pub const Actions = struct {
    context: ?*anyopaque = null,
    retry: ?*const fn (?*anyopaque) void = null,
    discard: ?*const fn (?*anyopaque) void = null,
    open_attachment: ?attachments_ui.Action = null,
};

const ActionBinding = struct {
    context: ?*anyopaque,
    invoke: *const fn (?*anyopaque) void,
};

fn actionClicked(_: *gtk.Button, binding: *ActionBinding) callconv(.c) void {
    binding.invoke(binding.context);
}

fn destroyBinding(data: ?*anyopaque) callconv(.c) void {
    if (data) |ptr| ui.allocator.destroy(@as(*ActionBinding, @ptrCast(@alignCast(ptr))));
}

fn actionButton(text: []const u8, context: ?*anyopaque, invoke: *const fn (?*anyopaque) void) ?*gtk.Button {
    const binding = ui.allocator.create(ActionBinding) catch return null;
    binding.* = .{ .context = context, .invoke = invoke };
    const button = ui.wrappingButton(text);
    button.as(gobject.Object).setDataFull("kelpie-row-action", binding, destroyBinding);
    _ = gtk.Button.signals.clicked.connect(button, *ActionBinding, actionClicked, binding, .{});
    return button;
}

pub fn build(message: *const wire.Message, actions: Actions) *gtk.Widget {
    const outer = w.column(4);
    outer.as(gtk.Widget).addCssClass("pearl-row-card");
    outer.as(gtk.Widget).setHexpand(1);

    const meta = w.row(8);
    meta.as(gtk.Widget).setMarginBottom(6);
    const author_text = if (message.direction == .user)
        i18n.tr("You")
    else if (message.author.len != 0)
        message.author
    else
        i18n.tr("Seafoam Community");
    const author = ui.label(author_text, "pearl-section-title");
    author.setWrap(0);
    author.setSelectable(1);
    author.setEllipsize(.end);
    author.setMaxWidthChars(40);
    author.as(gtk.Widget).setHexpand(1);
    meta.append(author.as(gtk.Widget));
    var time_buf: [64]u8 = undefined;
    const time_text = ui.formatTimestamp(&time_buf, message.created_at);
    const timestamp = ui.label(time_text, "pearl-secondary");
    timestamp.setWrap(0);
    timestamp.setSelectable(1);
    timestamp.setXalign(1);
    timestamp.as(gtk.Widget).setHexpand(0);
    timestamp.as(gtk.Widget).setHalign(.end);
    timestamp.as(gtk.Widget).setValign(.center);
    meta.append(timestamp.as(gtk.Widget));
    outer.append(meta.as(gtk.Widget));

    if (message.body.len != 0) {
        const body = ui.label(message.body, null);
        body.setSelectable(1);
        body.setWrap(1);
        body.setWrapMode(.word_char);
        body.as(gtk.Widget).setHexpand(1);
        outer.append(body.as(gtk.Widget));
    }

    if (message.attachments.len != 0) {
        const chips = w.actionFlow(4);
        for (message.attachments) |*attachment| {
            const chip = attachments_ui.buildMessageChip(
                attachment,
                actions.context,
                actions.open_attachment,
            );
            chips.insert(chip, -1);
        }
        outer.append(chips.as(gtk.Widget));
    }

    if (message.state != .sent) {
        const state_row = w.row(8);
        state_row.as(gtk.Widget).setValign(.center);
        if (message.state == .pending) {
            state_row.append(ui.pill(i18n.tr("Sending…"), false).as(gtk.Widget));
        } else {
            state_row.append(ui.pill(i18n.tr("Failed"), false).as(gtk.Widget));
            const detail_text = if (message.@"error") |info|
                if (info.message.len != 0) info.message else info.code
            else
                i18n.tr("Retry or discard this message.");
            const detail = ui.label(detail_text, "pearl-secondary");
            detail.as(gtk.Widget).setHexpand(1);
            state_row.append(detail.as(gtk.Widget));
            if (message.client_msg_id != null) {
                if (actions.retry) |retry_fn| {
                    if (actionButton(i18n.tr("Retry"), actions.context, retry_fn)) |button|
                        state_row.append(button.as(gtk.Widget));
                }
                if (actions.discard) |discard_fn| {
                    if (actionButton(i18n.tr("Discard"), actions.context, discard_fn)) |button|
                        state_row.append(button.as(gtk.Widget));
                }
            }
        }
        outer.append(state_row.as(gtk.Widget));
    }

    return outer.as(gtk.Widget);
}
