//! Shared attachment chip widgets: composer upload chips (progress, remove,
//! retry) and clickable message attachment chips.

const std = @import("std");
const gtk = @import("gtk4");
const gobject = @import("gobject2");
const wire = @import("wire");
const w = @import("libpearl").widgets;
const view_model = @import("view_model.zig");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");

pub const Action = *const fn (?*anyopaque, []const u8) void;

const ChipBinding = struct {
    context: ?*anyopaque,
    key: []u8,
    function: Action,
};

fn destroyBinding(data: ?*anyopaque) callconv(.c) void {
    if (data) |ptr| {
        const binding: *ChipBinding = @ptrCast(@alignCast(ptr));
        ui.allocator.free(binding.key);
        ui.allocator.destroy(binding);
    }
}

fn chipClicked(_: *gtk.Button, binding: *ChipBinding) callconv(.c) void {
    binding.function(binding.context, binding.key);
}

fn attachBinding(button: *gtk.Button, context: ?*anyopaque, key: []const u8, function: Action) bool {
    const binding = ui.allocator.create(ChipBinding) catch return false;
    const owned = ui.allocator.dupe(u8, key) catch {
        ui.allocator.destroy(binding);
        return false;
    };
    binding.* = .{ .context = context, .key = owned, .function = function };
    button.as(gobject.Object).setDataFull("kelpie-chip-action", binding, destroyBinding);
    _ = gtk.Button.signals.clicked.connect(button, *ChipBinding, chipClicked, binding, .{});
    return true;
}

fn detailText(buffer: *[512]u8, name: []const u8, size_bytes: u64) []const u8 {
    var size_buf: [32]u8 = undefined;
    const size_text = ui.formatBytes(&size_buf, size_bytes);
    return std.fmt.bufPrint(buffer, "{s} · {s}", .{ name, size_text }) catch name;
}

pub fn buildPendingChip(
    attachment: *const view_model.PendingAttachment,
    context: ?*anyopaque,
    remove: ?Action,
    retry: ?Action,
    progress_out: *?*gtk.ProgressBar,
) *gtk.Widget {
    const chip = w.row(6);
    chip.as(gtk.Widget).addCssClass("pearl-row-card");
    chip.as(gtk.Widget).setValign(.center);
    const glyph = w.icon("pearl-document-symbolic");
    glyph.setPixelSize(16);
    chip.append(glyph.as(gtk.Widget));

    const info = w.column(2);
    info.as(gtk.Widget).setHexpand(1);
    var detail_buf: [512]u8 = undefined;
    const detail = ui.label(detailText(&detail_buf, attachment.name, attachment.size_bytes), "pearl-secondary");
    detail.setWrap(0);
    detail.setEllipsize(.end);
    detail.setMaxWidthChars(32);
    info.append(detail.as(gtk.Widget));

    if (attachment.uploading) {
        const progress = gtk.ProgressBar.new();
        progress.setShowText(1);
        progress.setFraction(@as(f64, @floatFromInt(attachment.progress)) / 100.0);
        progress.as(gtk.Widget).setSizeRequest(120, -1);
        progress.as(gtk.Widget).setHalign(.start);
        ui.name(progress.as(gtk.Widget), i18n.tr("Upload progress"));
        progress_out.* = progress;
        info.append(progress.as(gtk.Widget));
    } else if (attachment.failed) {
        const failed = ui.label(i18n.tr("Upload failed"), "pearl-secondary");
        failed.setWrap(0);
        info.append(failed.as(gtk.Widget));
    }
    chip.append(info.as(gtk.Widget));

    if (attachment.failed) {
        if (retry) |callback| {
            const button = ui.wrappingButton(i18n.tr("Retry"));
            if (attachBinding(button, context, attachment.key, callback)) {
                chip.append(button.as(gtk.Widget));
            }
        }
    }
    if (remove) |callback| {
        const button = ui.iconButton("pearl-window-close-symbolic", i18n.tr("Remove attachment"));
        if (attachBinding(button, context, attachment.key, callback)) {
            chip.append(button.as(gtk.Widget));
        }
    }
    return chip.as(gtk.Widget);
}

pub fn buildMessageChip(
    attachment: *const wire.Attachment,
    context: ?*anyopaque,
    open: ?Action,
) *gtk.Widget {
    const content = w.row(6);
    content.as(gtk.Widget).setValign(.center);
    const glyph = w.icon("pearl-document-symbolic");
    glyph.setPixelSize(16);
    content.append(glyph.as(gtk.Widget));
    var detail_buf: [512]u8 = undefined;
    const detail = ui.label(detailText(&detail_buf, attachment.name, attachment.size_bytes), "pearl-secondary");
    detail.setWrap(0);
    detail.setEllipsize(.end);
    detail.setMaxWidthChars(40);
    content.append(detail.as(gtk.Widget));

    if (open) |callback| {
        if (attachment.id.len != 0) {
            const button = gtk.Button.new();
            button.as(gtk.Widget).addCssClass("pearl-row-card");
            button.setChild(content.as(gtk.Widget));
            ui.name(button.as(gtk.Widget), i18n.tr("Open attachment"));
            if (ui.zstr(attachment.name)) |z| {
                defer ui.allocator.free(z);
                button.as(gtk.Widget).setTooltipText(z.ptr);
            }
            if (attachBinding(button, context, attachment.id, callback)) {
                return button.as(gtk.Widget);
            }
        }
    }
    content.as(gtk.Widget).addCssClass("pearl-row-card");
    return content.as(gtk.Widget);
}
