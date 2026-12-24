//! Sticky note editor content. The window (layer surface or ordinary desktop
//! window) is supplied by the caller; this module builds the note chrome and
//! edits the allowlisted rich-text subset through `rich.zig`, never raw HTML.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gdkpixbuf = @import("gdkpixbuf2");
const w = @import("libpearl").widgets;
const tr = @import("../../desktop/text.zig").tr;
const i18n = @import("i18n");
const model = @import("../model.zig");
const rich = @import("../rich.zig");
const scheduler = @import("../scheduler.zig");
const service_mod = @import("../service.zig");
const common = @import("common.zig");
const intake = @import("image_intake.zig");
const image = @import("../image.zig");
const a = std.heap.c_allocator;

const Service = service_mod.Service;

pub const Host = struct {
    service: *Service,
    context: *anyopaque,
    new_note: ?*const fn (ctx: *anyopaque, output: []const u8) void = null,
};

const FormatKind = enum { bold, italic, underline, strike };
const FormatData = struct { editor: *Editor, kind: FormatKind };
const ColorData = struct { editor: *Editor, color: model.Color };
const ListData = struct { editor: *Editor, kind: rich.BlockKind };

const ImageActionData = struct {
    editor: *Editor,
    index: usize,
};

const ActionData = struct {
    editor: *Editor,
    action: Action,
};

const Action = enum { reminder_later, reminder_tomorrow, reminder_week, snooze_short, snooze_long, dismiss, remove_reminder, pin, delete, add_image };

/// Shared state for an in-flight clipboard read. The editor clears `editor`
/// in `deinit`; the async callback still owns and frees the context.
const PasteCtx = struct { editor: ?*Editor };

/// One off-thread image decode/encode job. The worker only touches the job's
/// owned copies; completion returns to the GTK main loop via an idle callback,
/// and the editor is kept allocated until its last pending job finishes.
const ImageJob = struct {
    editor: *Editor,
    bytes: []u8,
    name: []u8,
    prepared: ?intake.Prepared = null,
    err: ?intake.Error = null,
};

pub const Editor = struct {
    service: *Service,
    context: *anyopaque,
    new_note_cb: ?*const fn (ctx: *anyopaque, output: []const u8) void,
    error_text: ?[]u8 = null,
    id: []u8,
    window: *gtk.Window,
    root: *gtk.Box,
    header: *gtk.Box,
    grip: *gtk.Box,
    pin_button: *gtk.ToggleButton,
    color_button: *gtk.MenuButton,
    reminder_button: *gtk.MenuButton,
    delete_button: *gtk.Button,
    close_button: *gtk.Button,
    reminder_chip: *gtk.Label,
    reminder_entry: *gtk.Entry,
    state_label: *gtk.Label,
    reminder_snooze_short: *gtk.Button,
    reminder_snooze_long: *gtk.Button,
    reminder_dismiss: *gtk.Button,
    reminder_remove: *gtk.Button,
    images_box: *gtk.Box,
    view: *gtk.TextView,
    buffer: *gtk.TextBuffer,
    tags: [4]*gtk.TextTag,
    format_buttons: [4]*gtk.ToggleButton,
    swatch_buttons: [7]*gtk.ToggleButton,
    format_data: [4]FormatData = undefined,
    list_data: [2]ListData = undefined,
    list_buttons: [2]*gtk.Button = undefined,
    action_data: [10]ActionData = undefined,
    swatch_data: [7]ColorData = undefined,
    image_data: [model.max_images_per_note]ImageActionData = undefined,
    image_refs: std.ArrayList(model.ImageRef) = .empty,
    line_kinds: std.ArrayList(rich.BlockKind) = .empty,
    last_written: ?[]u8 = null,
    paste_ctx: ?*PasteCtx = null,
    pending_image_jobs: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    deferred_free: bool = false,
    loading: bool = false,
    syncing_ui: bool = false,
    destroyed: bool = false,

    pub fn create(host: Host, window: *gtk.Window, id: []const u8) !*Editor {
        const self = try a.create(Editor);
        errdefer a.destroy(self);
        const id_copy = try a.dupe(u8, id);
        errdefer a.free(id_copy);

        const root = gtk.Box.new(.vertical, 0);
        root.as(gtk.Widget).addCssClass("note-window");
        root.as(gtk.Widget).setHexpand(1);
        root.as(gtk.Widget).setVexpand(1);

        // Header: pin, colour, reminder, flexible space, delete.
        const header = gtk.Box.new(.horizontal, 2);
        header.as(gtk.Widget).addCssClass("note-header");
        const pin = gtk.ToggleButton.new();
        pin.as(gtk.Button).setIconName("view-pin-symbolic");
        pin.as(gtk.Widget).addCssClass("flat");
        common.setTooltip(pin.as(gtk.Widget), tr("Pin note"));
        w.name(pin.as(gtk.Widget), tr("Pin note"));
        header.append(pin.as(gtk.Widget));

        const color_button = gtk.MenuButton.new();
        color_button.setIconName("emblem-system-symbolic");
        color_button.as(gtk.Widget).addCssClass("flat");
        color_button.as(gtk.Widget).setTooltipText(tr("Note colour"));
        w.name(color_button.as(gtk.Widget), tr("Note colour"));
        const color_pop = gtk.Popover.new();
        const color_row = gtk.Box.new(.horizontal, 4);
        color_row.as(gtk.Widget).addCssClass("notes-palette");
        var swatch_buttons: [7]*gtk.ToggleButton = undefined;
        for (model.colors, 0..) |color, i| {
            const swatch = gtk.ToggleButton.new();
            swatch.as(gtk.Widget).addCssClass("notes-swatch");
            swatch.as(gtk.Widget).addCssClass(common.colorClass(color));
            common.setTooltip(swatch.as(gtk.Widget), common.colorLabel(color));
            w.name(swatch.as(gtk.Widget), common.colorLabel(color));
            color_row.append(swatch.as(gtk.Widget));
            swatch_buttons[i] = swatch;
        }
        color_pop.setChild(color_row.as(gtk.Widget));
        color_pop.setPosition(.bottom);
        color_button.setPopover(color_pop);
        header.append(color_button.as(gtk.Widget));

        const reminder_button = gtk.MenuButton.new();
        reminder_button.setIconName("alarm-symbolic");
        reminder_button.as(gtk.Widget).addCssClass("flat");
        reminder_button.as(gtk.Widget).setTooltipText(tr("Reminder"));
        w.name(reminder_button.as(gtk.Widget), tr("Reminder"));
        const reminder_pop = gtk.Popover.new();
        const reminder_box = gtk.Box.new(.vertical, 4);
        reminder_box.as(gtk.Widget).addCssClass("notes-reminder-menu");
        const quick_title = w.label(tr("Remind me"), "pearl-secondary");
        reminder_box.append(quick_title.as(gtk.Widget));
        const later = menuActionButton(tr("Later today"), .reminder_later);
        const tomorrow = menuActionButton(tr("Tomorrow morning"), .reminder_tomorrow);
        const week = menuActionButton(tr("Next week"), .reminder_week);
        const snooze_short = menuActionButton(tr("Snooze 10 minutes"), .snooze_short);
        const snooze_long = menuActionButton(tr("Snooze 1 hour"), .snooze_long);
        const dismiss = menuActionButton(tr("Dismiss reminder"), .dismiss);
        const remove = menuActionButton(tr("Remove reminder"), .remove_reminder);
        reminder_box.append(later.button.as(gtk.Widget));
        reminder_box.append(tomorrow.button.as(gtk.Widget));
        reminder_box.append(week.button.as(gtk.Widget));
        const custom_row = gtk.Box.new(.horizontal, 4);
        const reminder_entry = gtk.Entry.new();
        reminder_entry.setPlaceholderText(tr("YYYY-MM-DD HH:MM"));
        reminder_entry.as(gtk.Widget).setHexpand(1);
        reminder_entry.as(gtk.Widget).setTooltipText(tr("Date and time for the reminder"));
        w.name(reminder_entry.as(gtk.Widget), tr("Reminder date and time"));
        const custom_set = gtk.Button.newWithLabel(tr("Set"));
        custom_set.as(gtk.Widget).setTooltipText(tr("Set reminder for this time"));
        custom_row.append(reminder_entry.as(gtk.Widget));
        custom_row.append(custom_set.as(gtk.Widget));
        reminder_box.append(custom_row.as(gtk.Widget));
        reminder_box.append(gtk.Separator.new(.horizontal).as(gtk.Widget));
        reminder_box.append(snooze_short.button.as(gtk.Widget));
        reminder_box.append(snooze_long.button.as(gtk.Widget));
        reminder_box.append(dismiss.button.as(gtk.Widget));
        reminder_box.append(gtk.Separator.new(.horizontal).as(gtk.Widget));
        reminder_box.append(remove.button.as(gtk.Widget));
        reminder_pop.setChild(reminder_box.as(gtk.Widget));
        reminder_pop.setPosition(.bottom);
        reminder_button.setPopover(reminder_pop);
        header.append(reminder_button.as(gtk.Widget));

        const state_label = w.label("", "note-state");
        state_label.as(gtk.Widget).setHexpand(1);
        state_label.setXalign(1.0);
        header.append(state_label.as(gtk.Widget));

        const delete_button = gtk.Button.newFromIconName("user-trash-symbolic");
        delete_button.as(gtk.Widget).addCssClass("flat");
        common.setTooltip(delete_button.as(gtk.Widget), tr("Delete note"));
        w.name(delete_button.as(gtk.Widget), tr("Delete note"));
        header.append(delete_button.as(gtk.Widget));

        const close_button = gtk.Button.newFromIconName("window-close-symbolic");
        close_button.as(gtk.Widget).addCssClass("flat");
        common.setTooltip(close_button.as(gtk.Widget), tr("Close note"));
        w.name(close_button.as(gtk.Widget), tr("Close note"));
        header.append(close_button.as(gtk.Widget));
        root.append(header.as(gtk.Widget));

        // Format toolbar and image button.
        const toolbar = gtk.Box.new(.horizontal, 4);
        toolbar.as(gtk.Widget).addCssClass("note-toolbar");
        const format_pill = gtk.Box.new(.horizontal, 2);
        format_pill.as(gtk.Widget).addCssClass("note-format");
        const format_icons = [_][*:0]const u8{ "format-text-bold-symbolic", "format-text-italic-symbolic", "format-text-underline-symbolic", "format-text-strikethrough-symbolic" };
        const format_names = [_][:0]const u8{ tr("Bold"), tr("Italic"), tr("Underline"), tr("Strikethrough") };
        var format_buttons: [4]*gtk.ToggleButton = undefined;
        for (0..4) |i| {
            const toggle = gtk.ToggleButton.new();
            toggle.as(gtk.Button).setIconName(format_icons[i]);
            toggle.as(gtk.Widget).addCssClass("flat");
            common.setTooltip(toggle.as(gtk.Widget), format_names[i]);
            w.name(toggle.as(gtk.Widget), format_names[i]);
            format_pill.append(toggle.as(gtk.Widget));
            format_buttons[i] = toggle;
        }
        toolbar.append(format_pill.as(gtk.Widget));
        const list_pill = gtk.Box.new(.horizontal, 2);
        list_pill.as(gtk.Widget).addCssClass("note-format");
        const bullet_button = gtk.Button.newWithLabel("•");
        bullet_button.as(gtk.Widget).addCssClass("flat");
        common.setTooltip(bullet_button.as(gtk.Widget), tr("Bulleted list"));
        w.name(bullet_button.as(gtk.Widget), tr("Bulleted list"));
        const number_button = gtk.Button.newWithLabel("1.");
        number_button.as(gtk.Widget).addCssClass("flat");
        common.setTooltip(number_button.as(gtk.Widget), tr("Numbered list"));
        w.name(number_button.as(gtk.Widget), tr("Numbered list"));
        list_pill.append(bullet_button.as(gtk.Widget));
        list_pill.append(number_button.as(gtk.Widget));
        toolbar.append(list_pill.as(gtk.Widget));
        const toolbar_spacer = gtk.Box.new(.horizontal, 0);
        toolbar_spacer.as(gtk.Widget).setHexpand(1);
        toolbar.append(toolbar_spacer.as(gtk.Widget));
        const image_button = gtk.Button.newFromIconName("insert-image-symbolic");
        image_button.as(gtk.Widget).addCssClass("flat");
        common.setTooltip(image_button.as(gtk.Widget), tr("Add image"));
        w.name(image_button.as(gtk.Widget), tr("Add image"));
        toolbar.append(image_button.as(gtk.Widget));
        root.append(toolbar.as(gtk.Widget));

        // Image list (chips with thumbnails).
        const images_box = gtk.Box.new(.horizontal, 6);
        images_box.as(gtk.Widget).addCssClass("note-images");
        images_box.as(gtk.Widget).setVisible(0);
        root.append(images_box.as(gtk.Widget));

        // Text area.
        const scroller = gtk.ScrolledWindow.new();
        scroller.setPolicy(.never, .automatic);
        scroller.as(gtk.Widget).setVexpand(1);
        scroller.as(gtk.Widget).setHexpand(1);
        scroller.as(gtk.Widget).addCssClass("note-text");
        const view = gtk.TextView.new();
        view.setWrapMode(.word_char);
        view.setLeftMargin(12);
        view.setRightMargin(12);
        view.setTopMargin(6);
        view.setBottomMargin(6);
        view.as(gtk.Widget).addCssClass("note-text");
        view.as(gtk.Widget).setVexpand(1);
        scroller.setChild(view.as(gtk.Widget));
        root.append(scroller.as(gtk.Widget));
        const buffer = view.getBuffer();

        const tag_table = buffer.getTagTable();
        const bold = makeTag("note-bold", "weight", @as(c_int, 700));
        const italic = makeTag("note-italic", "style", @as(c_int, 2));
        const underline = makeTag("note-underline", "underline", @as(c_int, 1));
        const strike = makeTag("note-strike", "strikethrough", @as(c_int, 1));
        inline for (.{ bold, italic, underline, strike }) |tag| _ = tag_table.add(tag);

        // Footer: reminder chip, spacer, resize grip.
        const footer = gtk.Box.new(.horizontal, 6);
        footer.as(gtk.Widget).addCssClass("note-footer");
        const reminder_chip = w.label("", "note-chip");
        reminder_chip.as(gtk.Widget).setHexpand(0);
        reminder_chip.setWrap(0);
        reminder_chip.as(gtk.Widget).setVisible(0);
        footer.append(reminder_chip.as(gtk.Widget));
        const footer_spacer = gtk.Box.new(.horizontal, 0);
        footer_spacer.as(gtk.Widget).setHexpand(1);
        footer.append(footer_spacer.as(gtk.Widget));
        const grip = gtk.Box.new(.horizontal, 0);
        grip.as(gtk.Widget).addCssClass("note-grip");
        grip.as(gtk.Widget).setSizeRequest(14, 14);
        grip.as(gtk.Widget).setValign(.end);
        grip.as(gtk.Widget).setHalign(.end);
        common.setTooltip(grip.as(gtk.Widget), tr("Resize note"));
        footer.append(grip.as(gtk.Widget));
        root.append(footer.as(gtk.Widget));

        self.* = .{
            .service = host.service,
            .context = host.context,
            .new_note_cb = host.new_note,
            .id = id_copy,
            .window = window,
            .root = root,
            .header = header,
            .grip = grip,
            .pin_button = pin,
            .color_button = color_button,
            .reminder_button = reminder_button,
            .delete_button = delete_button,
            .close_button = close_button,
            .reminder_chip = reminder_chip,
            .reminder_entry = reminder_entry,
            .state_label = state_label,
            .reminder_snooze_short = snooze_short.button,
            .reminder_snooze_long = snooze_long.button,
            .reminder_dismiss = dismiss.button,
            .reminder_remove = remove.button,
            .images_box = images_box,
            .view = view,
            .buffer = buffer,
            .tags = .{ bold, italic, underline, strike },
            .format_buttons = format_buttons,
            .swatch_buttons = swatch_buttons,
            .list_buttons = .{ bullet_button, number_button },
        };
        self.list_data = .{
            .{ .editor = self, .kind = .bullet },
            .{ .editor = self, .kind = .number },
        };
        self.action_data = .{
            .{ .editor = self, .action = .reminder_later },
            .{ .editor = self, .action = .reminder_tomorrow },
            .{ .editor = self, .action = .reminder_week },
            .{ .editor = self, .action = .snooze_short },
            .{ .editor = self, .action = .snooze_long },
            .{ .editor = self, .action = .dismiss },
            .{ .editor = self, .action = .remove_reminder },
            .{ .editor = self, .action = .pin },
            .{ .editor = self, .action = .delete },
            .{ .editor = self, .action = .add_image },
        };
        for (0..7) |i| {
            self.swatch_data[i] = .{ .editor = self, .color = model.colors[i] };
            _ = gtk.ToggleButton.signals.toggled.connect(swatch_buttons[i], *ColorData, swatchToggled, &self.swatch_data[i], .{});
        }
        for (0..4) |i| {
            self.format_data[i] = .{ .editor = self, .kind = @fromBackingInt(@intCast(i)) };
            _ = gtk.ToggleButton.signals.toggled.connect(format_buttons[i], *FormatData, formatToggled, &self.format_data[i], .{});
        }
        for (0..2) |i| {
            _ = gtk.Button.signals.clicked.connect(self.list_buttons[i], *ListData, listClicked, &self.list_data[i], .{});
        }
        _ = gtk.ToggleButton.signals.toggled.connect(pin, *Editor, pinToggled, self, .{});
        _ = gtk.Button.signals.clicked.connect(delete_button, *ActionData, actionClicked, &self.action_data[8], .{});
        _ = gtk.Button.signals.clicked.connect(close_button, *Editor, closeClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(image_button, *Editor, imageClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(later.button, *ActionData, actionClicked, &self.action_data[0], .{});
        _ = gtk.Button.signals.clicked.connect(tomorrow.button, *ActionData, actionClicked, &self.action_data[1], .{});
        _ = gtk.Button.signals.clicked.connect(week.button, *ActionData, actionClicked, &self.action_data[2], .{});
        _ = gtk.Button.signals.clicked.connect(snooze_short.button, *ActionData, actionClicked, &self.action_data[3], .{});
        _ = gtk.Button.signals.clicked.connect(snooze_long.button, *ActionData, actionClicked, &self.action_data[4], .{});
        _ = gtk.Button.signals.clicked.connect(dismiss.button, *ActionData, actionClicked, &self.action_data[5], .{});
        _ = gtk.Button.signals.clicked.connect(remove.button, *ActionData, actionClicked, &self.action_data[6], .{});
        _ = gtk.Button.signals.clicked.connect(custom_set, *Editor, reminderSetClicked, self, .{});
        _ = gtk.TextBuffer.signals.changed.connect(buffer, *Editor, bufferChanged, self, .{});

        // Clipboard image paste (Ctrl+V) and image file drop share
        // `addImageBytes` with the picker. Plain text paste falls through to
        // the TextView's own key handling.
        const key_ctl = gtk.EventControllerKey.new();
        key_ctl.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(key_ctl, *Editor, keyPressed, self, .{});
        // Attach at the window so formatting/New note shortcuts work wherever
        // focus sits in the note, not only while the text view is focused.
        window.as(gtk.Widget).addController(key_ctl.as(gtk.EventController));
        const drop = gtk.DropTarget.new(gio.File.getGObjectType(), .{ .copy = true });
        _ = gtk.DropTarget.signals.drop.connect(drop, *Editor, fileDropped, self, .{});
        view.as(gtk.Widget).addController(drop.as(gtk.EventController));

        common.scopeNote(window.as(gtk.Widget));
        window.setChild(root.as(gtk.Widget));
        self.refresh();
        return self;
    }

    pub fn deinit(self: *Editor) void {
        if (self.destroyed) return;
        self.destroyed = true;
        self.freeRefs();
        self.image_refs.deinit(a);
        self.line_kinds.deinit(a);
        if (self.last_written) |lw| a.free(lw);
        self.last_written = null;
        if (self.error_text) |msg| a.free(msg);
        self.error_text = null;
        if (self.paste_ctx) |ctx| {
            ctx.editor = null;
            self.paste_ctx = null;
        }
        a.free(self.id);
        if (self.pending_image_jobs.load(.acquire) == 0) {
            a.destroy(self);
        } else {
            // A worker thread still holds `self` for its idle completion.
            self.deferred_free = true;
        }
    }

    fn freeRefs(self: *Editor) void {
        for (self.image_refs.items) |ref| {
            a.free(@constCast(ref.id));
            a.free(@constCast(ref.name));
        }
        self.image_refs.clearRetainingCapacity();
    }

    fn setLastWritten(self: *Editor, html: []const u8) void {
        const copy = a.dupe(u8, html) catch return;
        if (self.last_written) |old| a.free(old);
        self.last_written = copy;
    }

    /// Per-note error line. Errors stay in this window's header until a
    /// subsequent action succeeds; `refresh` state updates do not clear them.
    fn showMessage(self: *Editor, text: []const u8) void {
        if (self.error_text) |old| a.free(old);
        self.error_text = null;
        if (a.dupe(u8, text)) |copy| {
            self.error_text = copy;
            common.setLabel(self.state_label, copy);
        } else |_| {
            common.setLabel(self.state_label, text);
        }
    }

    fn clearMessage(self: *Editor) void {
        if (self.error_text) |old| a.free(old);
        self.error_text = null;
    }

    fn note(self: *Editor) ?model.Note {
        const index = model.find(self.service.core.doc, self.id) orelse return null;
        return self.service.core.doc.notes[index];
    }

    fn updateState(self: *Editor) void {
        if (self.error_text) |err| {
            common.setLabel(self.state_label, err);
            return;
        }
        const text = if (self.service.locked)
            tr("Locked")
        else if (!self.service.available)
            tr("Notes unavailable")
        else if (self.service.saving_failed)
            tr("Not saved")
        else if (self.service.core.dirty())
            tr("Saving…")
        else
            tr("Saved");
        common.setLabel(self.state_label, text);
    }

    /// Re-read the note from the service: colour, pin, reminder chip, image
    /// chips and (only when the canonical body differs from our last write)
    /// the text buffer. Safe to call after every service publish.
    pub fn refresh(self: *Editor) void {
        if (self.destroyed) return;
        const current = self.note() orelse {
            common.setLabel(self.state_label, tr("Note deleted"));
            return;
        };
        common.applyColor(self.root.as(gtk.Widget), current.color);
        self.syncing_ui = true;
        self.pin_button.setActive(@intFromBool(current.pinned));
        for (self.swatch_buttons, 0..) |button, i| {
            button.setActive(@intFromBool(model.colors[i] == current.color));
        }
        self.syncing_ui = false;

        if (current.reminder) |reminder| {
            var when_buf: [64]u8 = undefined;
            const when = common.formatDue(&when_buf, reminder.due_at);
            var text_buf: [160]u8 = undefined;
            const text = switch (reminder.state) {
                .scheduled, .snoozed => i18n.fmt(&text_buf, "{s} · {s}", .{ if (reminder.state == .snoozed) i18n.tr("Snoozed") else i18n.tr("Reminder"), when }),
                .fired => tr("Reminder due"),
                .missed => tr("Missed reminder"),
            };
            common.setLabel(self.reminder_chip, text);
            self.reminder_chip.as(gtk.Widget).setVisible(1);
            for ([_]*gtk.Button{ self.reminder_snooze_short, self.reminder_snooze_long, self.reminder_dismiss, self.reminder_remove }) |button| {
                button.as(gtk.Widget).setSensitive(1);
            }
        } else {
            self.reminder_chip.as(gtk.Widget).setVisible(0);
            for ([_]*gtk.Button{ self.reminder_snooze_short, self.reminder_snooze_long, self.reminder_dismiss, self.reminder_remove }) |button| {
                button.as(gtk.Widget).setSensitive(0);
            }
        }
        self.updateState();

        self.syncRefs(current.images);
        const same_body = if (self.last_written) |lw| std.mem.eql(u8, lw, current.body) else false;
        if (!same_body) self.loadBody(current.body);
    }

    fn syncRefs(self: *Editor, images: []const model.ImageRef) void {
        var same = images.len == self.image_refs.items.len;
        if (same) {
            for (images, 0..) |img, i| {
                if (!std.mem.eql(u8, img.id, self.image_refs.items[i].id)) {
                    same = false;
                    break;
                }
            }
        }
        if (same) return;
        self.freeRefs();
        for (images) |img| {
            const id = a.dupe(u8, img.id) catch continue;
            const name = a.dupe(u8, img.name) catch {
                a.free(id);
                continue;
            };
            self.image_refs.append(a, .{ .id = id, .name = name, .w = img.w, .h = img.h }) catch {
                a.free(id);
                a.free(name);
            };
        }
        self.rebuildImages();
    }

    fn loadBody(self: *Editor, html: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const doc = rich.parse(alloc, html) catch return;

        const KindRange = struct { start: usize, end: usize, flags: rich.Flags };
        var text: std.ArrayList(u8) = .empty;
        var ranges: std.ArrayList(KindRange) = .empty;
        var kinds: std.ArrayList(rich.BlockKind) = .empty;
        var chars: usize = 0;

        var saw_text_block = false;
        for (doc.blocks) |block| {
            if (block.kind == .image) continue;
            if (saw_text_block) {
                text.append(alloc, '\n') catch return;
                chars += 1;
            }
            saw_text_block = true;
            var line_open = false;
            for (block.spans) |span| {
                var start: usize = 0;
                while (start <= span.text.len) {
                    const nl = std.mem.indexOfScalarPos(u8, span.text, start, '\n');
                    const end = nl orelse span.text.len;
                    const piece = span.text[start..end];
                    if (!line_open) {
                        kinds.append(alloc, block.kind) catch return;
                        line_open = true;
                    }
                    const count = std.unicode.utf8CountCodepoints(piece) catch piece.len;
                    if (count > 0) {
                        text.appendSlice(alloc, piece) catch return;
                        ranges.append(alloc, .{ .start = chars, .end = chars + count, .flags = span.flags }) catch return;
                        chars += count;
                    }
                    if (nl == null) break;
                    text.append(alloc, '\n') catch return;
                    chars += 1;
                    kinds.append(alloc, block.kind) catch return;
                    start = end + 1;
                }
            }
            if (!line_open) {
                kinds.append(alloc, block.kind) catch return;
            }
        }
        if (!saw_text_block) {
            kinds.append(alloc, .paragraph) catch return;
        }

        self.loading = true;
        defer self.loading = false;
        const z = alloc.dupeSentinel(u8, text.items, 0) catch return;
        self.buffer.setText(z, @intCast(text.items.len));
        self.line_kinds.clearRetainingCapacity();
        self.line_kinds.appendSlice(a, kinds.items) catch {};

        for (ranges.items) |range| {
            if (range.end <= range.start) continue;
            if (range.flags.eql(.{})) continue;
            var start_iter: gtk.TextIter = undefined;
            var end_iter: gtk.TextIter = undefined;
            self.buffer.getIterAtOffset(&start_iter, @intCast(range.start));
            self.buffer.getIterAtOffset(&end_iter, @intCast(range.end));
            for (0..4) |i| {
                const flag = switch (i) {
                    0 => range.flags.bold,
                    1 => range.flags.italic,
                    2 => range.flags.underline,
                    else => range.flags.strike,
                };
                if (flag) self.buffer.applyTag(self.tags[i], &start_iter, &end_iter);
            }
        }
        self.buffer.setModified(0);
        self.syncing_ui = true;
        for (self.format_buttons) |button| button.setActive(0);
        self.syncing_ui = false;
        self.setLastWritten(html);
    }

    fn syncLineKinds(self: *Editor) void {
        const count = self.buffer.getLineCount();
        if (count <= 0) return;
        const target: usize = @intCast(count);
        while (self.line_kinds.items.len < target) {
            self.line_kinds.append(a, .paragraph) catch return;
        }
        if (self.line_kinds.items.len > target) self.line_kinds.shrinkRetainingCapacity(target);
    }

    fn flagsAt(self: *Editor, iter: *const gtk.TextIter) rich.Flags {
        return .{
            .bold = iter.hasTag(self.tags[0]) != 0,
            .italic = iter.hasTag(self.tags[1]) != 0,
            .underline = iter.hasTag(self.tags[2]) != 0,
            .strike = iter.hasTag(self.tags[3]) != 0,
        };
    }

    fn serializeCurrent(self: *Editor, alloc: std.mem.Allocator) ![]const u8 {
        self.syncLineKinds();
        var blocks: std.ArrayList(rich.Block) = .empty;
        const line_count = self.buffer.getLineCount();
        var line: c_int = 0;
        while (line < line_count) : (line += 1) {
            const index: usize = @intCast(line);
            const raw_kind = if (index < self.line_kinds.items.len) self.line_kinds.items[index] else .paragraph;
            const kind: rich.BlockKind = if (raw_kind == .image) .paragraph else raw_kind;

            var iter: gtk.TextIter = undefined;
            _ = self.buffer.getIterAtLine(&iter, line);
            var spans: std.ArrayList(rich.Span) = .empty;
            var current: std.ArrayList(u8) = .empty;
            var current_flags: rich.Flags = .{};
            while (iter.endsLine() == 0) {
                const flags = self.flagsAt(&iter);
                if (!flags.eql(current_flags) and current.items.len > 0) {
                    try spans.append(alloc, .{ .text = try alloc.dupe(u8, current.items), .flags = current_flags });
                    current.clearRetainingCapacity();
                }
                current_flags = flags;
                var encoded: [4]u8 = undefined;
                const cp = iter.getChar();
                if (cp != 0) {
                    const n = std.unicode.utf8Encode(@intCast(cp), &encoded) catch 0;
                    if (n > 0) try current.appendSlice(alloc, encoded[0..n]);
                }
                _ = iter.forwardChar();
            }
            if (current.items.len > 0) {
                try spans.append(alloc, .{ .text = try alloc.dupe(u8, current.items), .flags = current_flags });
            }
            try blocks.append(alloc, .{ .kind = kind, .spans = try spans.toOwnedSlice(alloc) });
        }
        for (self.image_refs.items) |ref| {
            try blocks.append(alloc, .{ .kind = .image, .spans = &.{}, .image_id = ref.id });
        }
        return rich.serialize(alloc, .{ .blocks = try blocks.toOwnedSlice(alloc) });
    }

    fn commitBuffer(self: *Editor) void {
        if (self.destroyed or self.loading) return;
        const current = self.note() orelse return;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const raw = self.serializeCurrent(alloc) catch |err| {
            self.showMessage(errorText(err));
            return;
        };
        const clean = rich.sanitizeBody(alloc, raw) catch |err| {
            self.showMessage(errorText(err));
            return;
        };
        if (std.mem.eql(u8, clean, current.body)) {
            self.clearMessage();
            self.setLastWritten(clean);
            self.updateState();
            return;
        }
        const previous = if (self.last_written) |lw| a.dupe(u8, lw) catch null else null;
        defer if (previous) |p| a.free(p);
        self.setLastWritten(clean);
        self.service.setBody(self.id, clean) catch |err| {
            if (previous) |p| self.setLastWritten(p);
            self.showMessage(errorText(err));
            return;
        };
        self.clearMessage();
        self.updateState();
    }

    /// Add already-encoded bytes (picker, paste or file drop) through the same
    /// bounded decode and metadata-free PNG re-encode path. Decoding and
    /// re-encoding run on a worker thread; only the final bookkeeping returns
    /// to the GTK main loop.
    pub fn addImageBytes(self: *Editor, bytes: []const u8, name: []const u8) void {
        if (self.destroyed) return;
        if (self.image_refs.items.len + self.pending_image_jobs.load(.acquire) >= model.max_images_per_note) {
            self.showMessage(intake.message(error.TooManyImages));
            return;
        }
        const job = a.create(ImageJob) catch {
            self.showMessage(intake.message(error.OutOfMemory));
            return;
        };
        const bytes_copy = a.dupe(u8, bytes) catch {
            a.destroy(job);
            self.showMessage(intake.message(error.OutOfMemory));
            return;
        };
        const name_copy = a.dupe(u8, name) catch {
            a.free(bytes_copy);
            a.destroy(job);
            self.showMessage(intake.message(error.OutOfMemory));
            return;
        };
        job.* = .{ .editor = self, .bytes = bytes_copy, .name = name_copy };
        _ = self.pending_image_jobs.fetchAdd(1, .acq_rel);
        const thread = std.Thread.spawn(.{}, imageWorker, .{job}) catch {
            _ = self.pending_image_jobs.fetchSub(1, .acq_rel);
            a.free(bytes_copy);
            a.free(name_copy);
            a.destroy(job);
            self.showMessage(intake.message(error.DecodeFailed));
            return;
        };
        thread.detach();
    }

    fn applyPrepared(self: *Editor, prepared: intake.Prepared) void {
        if (self.destroyed) return;
        if (self.image_refs.items.len >= model.max_images_per_note) {
            self.showMessage(intake.message(error.TooManyImages));
            return;
        }
        const store_ptr = if (self.service.store_state) |*st| st else {
            self.showMessage(errorText(error.Unavailable));
            return;
        };
        const image_id = store_ptr.putImage(a, prepared.bytes) catch |err| {
            self.showMessage(intake.message(err));
            return;
        };
        const name_copy = a.dupe(u8, prepared.name) catch {
            a.free(image_id);
            self.showMessage(intake.message(error.OutOfMemory));
            return;
        };
        self.image_refs.append(a, .{ .id = image_id, .name = name_copy, .w = prepared.width, .h = prepared.height }) catch {
            a.free(image_id);
            a.free(name_copy);
            self.showMessage(intake.message(error.OutOfMemory));
            return;
        };

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const raw = self.serializeCurrent(alloc) catch |err| {
            self.popRef();
            self.showMessage(errorText(err));
            return;
        };
        const clean = rich.sanitizeBody(alloc, raw) catch |err| {
            self.popRef();
            self.showMessage(errorText(err));
            return;
        };
        self.setLastWritten(clean);
        self.service.setContent(self.id, clean, self.image_refs.items) catch |err| {
            self.popRef();
            self.showMessage(errorText(err));
            return;
        };
        self.rebuildImages();
        self.clearMessage();
        self.updateState();
    }

    fn popRef(self: *Editor) void {
        if (self.image_refs.pop()) |ref| {
            a.free(@constCast(ref.id));
            a.free(@constCast(ref.name));
        }
    }

    fn removeImageAt(self: *Editor, index: usize) void {
        if (index >= self.image_refs.items.len) return;
        const removed = self.image_refs.orderedRemove(index);
        defer {
            a.free(@constCast(removed.id));
            a.free(@constCast(removed.name));
        }
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const raw = self.serializeCurrent(alloc) catch |err| {
            self.restoreRef(index, removed);
            self.showMessage(errorText(err));
            return;
        };
        const clean = rich.sanitizeBody(alloc, raw) catch |err| {
            self.restoreRef(index, removed);
            self.showMessage(errorText(err));
            return;
        };
        self.setLastWritten(clean);
        self.service.setContent(self.id, clean, self.image_refs.items) catch |err| {
            self.restoreRef(index, removed);
            self.showMessage(errorText(err));
            return;
        };
        self.rebuildImages();
        self.clearMessage();
        self.updateState();
    }

    fn restoreRef(self: *Editor, index: usize, ref: model.ImageRef) void {
        const id = a.dupe(u8, ref.id) catch return;
        const name = a.dupe(u8, ref.name) catch {
            a.free(id);
            return;
        };
        const at = @min(index, self.image_refs.items.len);
        self.image_refs.insert(a, at, .{ .id = id, .name = name, .w = ref.w, .h = ref.h }) catch {
            a.free(id);
            a.free(name);
        };
    }

    fn pickImage(self: *Editor) void {
        const dialog = gtk.FileDialog.new();
        dialog.setTitle(tr("Add image"));
        dialog.setAcceptLabel(tr("Add"));
        dialog.open(self.window, null, imagePicked, self);
    }

    fn rebuildImages(self: *Editor) void {
        while (self.images_box.as(gtk.Widget).getFirstChild()) |child| self.images_box.remove(child);
        self.images_box.as(gtk.Widget).setVisible(@intFromBool(self.image_refs.items.len > 0));
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        for (self.image_refs.items, 0..) |ref, i| {
            if (i >= self.image_data.len) break;
            const chip = gtk.Box.new(.horizontal, 4);
            chip.as(gtk.Widget).addCssClass("note-image-chip");
            const bitmap: ?*gdk.Texture = blk: {
                const store_ptr = if (self.service.store_state) |*st| st else break :blk null;
                const bytes = store_ptr.readImage(alloc, ref.id) catch break :blk null;
                const loader = gdkpixbuf.PixbufLoader.new();
                defer loader.as(gobject.Object).unref();
                var err: ?*glib.Error = null;
                defer if (err) |e| e.free();
                if (loader.write(bytes.ptr, bytes.len, &err) == 0) break :blk null;
                if (loader.close(&err) == 0) break :blk null;
                const pixbuf = loader.getPixbuf() orelse break :blk null;
                break :blk gdk.Texture.newForPixbuf(pixbuf);
            };
            if (bitmap) |texture| {
                defer texture.unref();
                const picture = gtk.Picture.newForPaintable(texture.as(gdk.Paintable));
                picture.setContentFit(.cover);
                picture.setCanShrink(1);
                picture.as(gtk.Widget).setSizeRequest(44, 44);
                chip.append(picture.as(gtk.Widget));
            } else {
                const missing = w.label(tr("Image unavailable — remove"), "note-state");
                missing.as(gtk.Widget).setHexpand(0);
                chip.append(missing.as(gtk.Widget));
            }
            const caption = w.label("", "note-state");
            common.setLabel(caption, ref.name);
            caption.as(gtk.Widget).setHexpand(0);
            caption.setWrap(0);
            caption.setEllipsize(.end);
            caption.setMaxWidthChars(12);
            if (ref.name.len > 0) common.setTooltip(caption.as(gtk.Widget), ref.name);
            chip.append(caption.as(gtk.Widget));
            const remove = gtk.Button.newFromIconName("window-close-symbolic");
            remove.as(gtk.Widget).addCssClass("flat");
            common.setTooltip(remove.as(gtk.Widget), tr("Remove image"));
            w.name(remove.as(gtk.Widget), tr("Remove image"));
            self.image_data[i] = .{ .editor = self, .index = i };
            _ = gtk.Button.signals.clicked.connect(remove, *ImageActionData, imageRemoveClicked, &self.image_data[i], .{});
            chip.append(remove.as(gtk.Widget));
            self.images_box.append(chip.as(gtk.Widget));
        }
    }
};

const MenuActionResult = struct { button: *gtk.Button };

fn menuActionButton(label_text: [:0]const u8, _: Action) MenuActionResult {
    const button = gtk.Button.newWithLabel(label_text.ptr);
    button.as(gtk.Widget).addCssClass("flat");
    button.as(gtk.Widget).setHalign(.start);
    return .{ .button = button };
}

fn makeTag(name: [*:0]const u8, property: [*:0]const u8, value: c_int) *gtk.TextTag {
    const tag = gtk.TextTag.new(name);
    @as(*gobject.Object, @ptrCast(tag)).set(property, value, @as(?*anyopaque, null));
    return tag;
}

fn tomorrowMorning() i64 {
    const now = common.now();
    var offset: i64 = 0;
    if (glib.DateTime.newNowLocal()) |dt| {
        defer dt.unref();
        offset = dt.getUtcOffset();
    }
    const local = now + offset;
    const day = @divFloor(local, 86400);
    return (day + 1) * 86400 + 9 * 3600 - offset;
}

fn errorText(err: anyerror) []const u8 {
    return switch (err) {
        error.TooManyNotes => tr("You have reached the note limit"),
        error.BodyTooLong => tr("This note is too long to save"),
        error.TooManyImages => tr("A note can hold up to 8 images"),
        error.ImageTooLarge, error.ImageQuotaExceeded => tr("The image could not be added"),
        error.Unavailable => tr("Notes storage is unavailable"),
        error.NoteNotFound => tr("This note no longer exists"),
        else => tr("The change could not be saved"),
    };
}

fn imageRemoveClicked(_: *gtk.Button, data: *ImageActionData) callconv(.c) void {
    data.editor.removeImageAt(data.index);
}

fn formatToggled(toggle: *gtk.ToggleButton, data: *FormatData) callconv(.c) void {
    const self = data.editor;
    if (self.loading or self.syncing_ui) return;
    const active = toggle.getActive() != 0;
    const tag = self.tags[@backingInt(data.kind)];
    var start: gtk.TextIter = undefined;
    var end: gtk.TextIter = undefined;
    if (self.buffer.getSelectionBounds(&start, &end) == 0) {
        self.syncing_ui = true;
        toggle.setActive(0);
        self.syncing_ui = false;
        return;
    }
    if (active) self.buffer.applyTag(tag, &start, &end) else self.buffer.removeTag(tag, &start, &end);
    self.commitBuffer();
    self.buffer.setModified(1);
}

fn listClicked(_: *gtk.Button, data: *ListData) callconv(.c) void {
    const self = data.editor;
    if (self.destroyed or self.loading) return;
    self.syncLineKinds();
    if (self.line_kinds.items.len == 0) return;
    var start_iter: gtk.TextIter = undefined;
    var end_iter: gtk.TextIter = undefined;
    if (self.buffer.getSelectionBounds(&start_iter, &end_iter) == 0) {
        self.buffer.getIterAtMark(&start_iter, self.buffer.getInsert());
        end_iter = start_iter;
    }
    const first: c_int = start_iter.getLine();
    var last: c_int = end_iter.getLine();
    if (last > first and end_iter.startsLine() != 0) last -= 1;
    if (last < first) last = first;
    const first_u: usize = @intCast(first);
    const last_u: usize = @intCast(@min(last, @as(c_int, @intCast(self.line_kinds.items.len - 1))));
    // Toggle: if every selected line already has this list kind, return to paragraphs.
    var all_target = true;
    var i = first_u;
    while (i <= last_u) : (i += 1) {
        if (self.line_kinds.items[i] != data.kind) {
            all_target = false;
            break;
        }
    }
    const target: rich.BlockKind = if (all_target) .paragraph else data.kind;
    i = first_u;
    while (i <= last_u) : (i += 1) self.line_kinds.items[i] = target;
    self.commitBuffer();
}

fn pinToggled(toggle: *gtk.ToggleButton, self: *Editor) callconv(.c) void {
    if (self.syncing_ui or self.loading) return;
    self.service.setPinned(self.id, toggle.getActive() != 0) catch |err| {
        self.showMessage(errorText(err));
        return;
    };
    self.clearMessage();
    self.updateState();
}

fn syncSwatches(self: *Editor, color: model.Color) void {
    self.syncing_ui = true;
    for (self.swatch_buttons, 0..) |button, i| {
        button.setActive(@intFromBool(model.colors[i] == color));
    }
    self.syncing_ui = false;
}

fn swatchToggled(toggle: *gtk.ToggleButton, data: *ColorData) callconv(.c) void {
    const self = data.editor;
    if (self.destroyed or self.syncing_ui or self.loading) return;
    const current = self.note() orelse return;
    if (toggle.getActive() == 0 or current.color == data.color) {
        syncSwatches(self, current.color);
        if (self.color_button.getPopover()) |pop| pop.popdown();
        return;
    }
    self.service.setColor(self.id, data.color) catch |err| {
        self.showMessage(errorText(err));
        syncSwatches(self, current.color);
        return;
    };
    syncSwatches(self, data.color);
    self.clearMessage();
    self.updateState();
    if (self.color_button.getPopover()) |pop| pop.popdown();
}

fn closeClicked(_: *gtk.Button, self: *Editor) callconv(.c) void {
    self.window.close();
}

fn actionClicked(_: *gtk.Button, data: *ActionData) callconv(.c) void {
    const self = data.editor;
    switch (data.action) {
        .reminder_later => {
            self.service.setReminder(self.id, common.now() + 3 * 3600) catch |err| {
                self.showMessage(errorText(err));
                return;
            };
            self.clearMessage();
            self.updateState();
        },
        .reminder_tomorrow => {
            self.service.setReminder(self.id, tomorrowMorning()) catch |err| {
                self.showMessage(errorText(err));
                return;
            };
            self.clearMessage();
            self.updateState();
        },
        .reminder_week => {
            self.service.setReminder(self.id, common.now() + 7 * 86400) catch |err| {
                self.showMessage(errorText(err));
                return;
            };
            self.clearMessage();
            self.updateState();
        },
        .snooze_short => {
            _ = self.service.reminderAction(.snooze_short, self.id) catch |err| {
                self.showMessage(errorText(err));
                return;
            };
            self.clearMessage();
            self.updateState();
        },
        .snooze_long => {
            _ = self.service.reminderAction(.snooze_long, self.id) catch |err| {
                self.showMessage(errorText(err));
                return;
            };
            self.clearMessage();
            self.updateState();
        },
        .dismiss => {
            _ = self.service.reminderAction(.dismiss, self.id) catch |err| {
                self.showMessage(errorText(err));
                return;
            };
            self.clearMessage();
            self.updateState();
        },
        .remove_reminder => {
            self.service.removeReminder(self.id) catch |err| {
                self.showMessage(errorText(err));
                return;
            };
            self.clearMessage();
            self.updateState();
        },
        .delete => {
            _ = self.service.deleteNote(self.id) catch |err| {
                self.showMessage(errorText(err));
                return;
            };
            return;
        },
        .add_image => {
            self.pickImage();
            return;
        },
        .pin => {},
    }
    if (self.reminder_button.getPopover()) |pop| pop.popdown();
}

fn imageClicked(_: *gtk.Button, self: *Editor) callconv(.c) void {
    self.pickImage();
}

fn reminderSetClicked(_: *gtk.Button, self: *Editor) callconv(.c) void {
    const text = std.mem.span(self.reminder_entry.as(gtk.Editable).getText());
    const due = parseCustomDue(text) orelse {
        self.showMessage(tr("Enter the reminder time as YYYY-MM-DD HH:MM"));
        return;
    };
    if (due <= common.now()) {
        self.showMessage(tr("Choose a time in the future"));
        return;
    }
    self.service.setReminder(self.id, due) catch |err| {
        self.showMessage(errorText(err));
        return;
    };
    self.clearMessage();
    self.updateState();
    self.reminder_entry.as(gtk.Editable).setText("");
    if (self.reminder_button.getPopover()) |pop| pop.popdown();
}

/// Parse local `YYYY-MM-DD HH:MM` (a `T` separator is also accepted).
fn parseCustomDue(text: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len != 16) return null;
    if (trimmed[4] != '-' or trimmed[7] != '-' or (trimmed[10] != ' ' and trimmed[10] != 'T') or trimmed[13] != ':') return null;
    const year = std.fmt.parseInt(i32, trimmed[0..4], 10) catch return null;
    const month = std.fmt.parseInt(i32, trimmed[5..7], 10) catch return null;
    const day = std.fmt.parseInt(i32, trimmed[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i32, trimmed[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(i32, trimmed[14..16], 10) catch return null;
    if (year < 2000 or year > 2200 or month < 1 or month > 12 or day < 1 or day > 31 or hour < 0 or hour > 23 or minute < 0 or minute > 59) return null;
    const dt = glib.DateTime.newLocal(year, month, day, hour, minute, 0.0) orelse return null;
    defer dt.unref();
    if (dt.getYear() != year or dt.getMonth() != month or dt.getDayOfMonth() != day) return null;
    return dt.toUnix();
}

fn keyPressed(controller: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, self: *Editor) callconv(.c) c_int {
    _ = controller;
    if (self.destroyed) return 0;
    if (state.control_mask and (keyval == gdk.KEY_n or keyval == gdk.KEY_N)) {
        if (self.new_note_cb) |cb| {
            const output = if (model.find(self.service.core.doc, self.id)) |index| self.service.core.doc.notes[index].geometry.output else "";
            cb(self.context, output);
        }
        return 1;
    }
    if (state.control_mask and !state.alt_mask) {
        // Formatting shortcuts mirror the toolbar toggles; toggling the button
        // drives the same apply/remove-tag path as a click.
        const format_index: ?usize = switch (keyval) {
            gdk.KEY_b, gdk.KEY_B => 0,
            gdk.KEY_i, gdk.KEY_I => 1,
            gdk.KEY_u, gdk.KEY_U => 2,
            else => null,
        };
        if (format_index) |index| {
            const button = self.format_buttons[index];
            button.setActive(@intFromBool(button.getActive() == 0));
            return 1;
        }
    }
    if ((keyval != gdk.KEY_v and keyval != gdk.KEY_V) or !state.control_mask) return 0;
    if (self.paste_ctx != null) return 1;
    const clip = self.view.as(gtk.Widget).getClipboard();
    const formats = clip.getFormats();
    const has_image = formats.containMimeType("image/png") != 0 or formats.containMimeType("image/jpeg") != 0 or formats.containMimeType("image/webp") != 0 or formats.containMimeType("image/gif") != 0;
    if (!has_image) return 0;
    const ctx = a.create(PasteCtx) catch return 1;
    ctx.* = .{ .editor = self };
    self.paste_ctx = ctx;
    clip.readTextureAsync(null, pasteReady, ctx);
    return 1;
}

/// Worker thread: validate, decode and re-encode without touching GTK state.
fn imageWorker(job: *ImageJob) void {
    job.prepared = intake.prepare(a, job.bytes, job.name) catch |err| blk: {
        job.err = err;
        break :blk null;
    };
    _ = glib.idleAdd(imageJobDone, job);
}

fn imageJobDone(data: ?*anyopaque) callconv(.c) c_int {
    const job: *ImageJob = @ptrCast(@alignCast(data.?));
    const self = job.editor;
    const remaining = self.pending_image_jobs.fetchSub(1, .acq_rel) - 1;
    const free_self = remaining == 0 and self.deferred_free;
    if (job.prepared) |*prepared| {
        self.applyPrepared(prepared.*);
        prepared.deinit(a);
    } else if (!self.destroyed) {
        self.showMessage(intake.message(job.err orelse error.DecodeFailed));
    }
    a.free(job.bytes);
    a.free(job.name);
    a.destroy(job);
    if (free_self) a.destroy(self);
    return 0;
}

fn pasteReady(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const ctx: *PasteCtx = @ptrCast(@alignCast(data.?));
    defer a.destroy(ctx);
    const self = ctx.editor orelse return;
    if (self.paste_ctx == ctx) self.paste_ctx = null;
    if (self.destroyed) return;
    const clip: *gdk.Clipboard = @ptrCast(@alignCast(source.?));
    var err: ?*glib.Error = null;
    defer if (err) |e| e.free();
    const texture = clip.readTextureFinish(result, &err) orelse {
        self.showMessage(intake.message(error.DecodeFailed));
        return;
    };
    defer @as(*gobject.Object, @ptrCast(@alignCast(texture))).unref();
    const bytes = texture.saveToPngBytes();
    defer bytes.unref();
    var size: usize = 0;
    const ptr = bytes.getData(&size);
    if (ptr == null or size == 0) {
        self.showMessage(intake.message(error.EncodeFailed));
        return;
    }
    self.addImageBytes(ptr.?[0..size], "pasted-image.png");
}

fn fileDropped(_: *gtk.DropTarget, value: *gobject.Value, _: f64, _: f64, self: *Editor) callconv(.c) c_int {
    if (self.destroyed) return 0;
    const obj = value.getObject() orelse return 0;
    const file: *gio.File = @ptrCast(@alignCast(obj));
    const path_z = file.getPath() orelse {
        self.showMessage(tr("Drop an image file to add it to this note"));
        return 1;
    };
    const path = std.mem.span(path_z);
    const bytes = std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, path, a, .limited(image.max_source_bytes)) catch {
        self.showMessage(intake.message(error.ImageTooLarge));
        return 1;
    };
    defer a.free(bytes);
    self.addImageBytes(bytes, std.fs.path.basename(path));
    return 1;
}

fn imagePicked(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const self: *Editor = @ptrCast(@alignCast(data.?));
    const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source.?));
    defer @as(*gobject.Object, @ptrCast(@alignCast(dialog))).unref();
    var err: ?*glib.Error = null;
    defer if (err) |e| e.free();
    const file = dialog.openFinish(result, &err) orelse return;
    defer @as(*gobject.Object, @ptrCast(@alignCast(file))).unref();
    const path_z = file.getPath() orelse {
        self.showMessage(tr("That image could not be read"));
        return;
    };
    const path = std.mem.span(path_z);
    const bytes = std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, path, a, .limited(image.max_source_bytes)) catch {
        self.showMessage(intake.message(error.DecodeFailed));
        return;
    };
    defer a.free(bytes);
    self.addImageBytes(bytes, std.fs.path.basename(path));
}

fn bufferChanged(_: *gtk.TextBuffer, self: *Editor) callconv(.c) void {
    if (self.loading or self.destroyed) return;
    self.commitBuffer();
}
