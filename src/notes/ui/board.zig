//! Notes board window: search, filters, responsive cards, recovery banner,
//! undo bar, export/import and new-note action. Used both by the shell (owned
//! by the notes desktop layer) and by the standalone `pearlctl notes board`
//! board host (`pearl-notes --board`).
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
const host_args = @import("../host_args.zig");
const paths = @import("../paths.zig");
const model = @import("../model.zig");
const rich = @import("../rich.zig");
const service_mod = @import("../service.zig");
const service_core = @import("../service_core.zig");
const common = @import("common.zig");
const a = std.heap.c_allocator;

const Service = service_mod.Service;
/// Below this width the header sheds its branding chip and footer hint and
/// tightens row spacing so the 480px minimum view keeps full labels readable.
const narrow_window_width: c_int = 640;

const FilterData = struct {
    board: *Board,
    filter: service_core.Filter,
};

const EmptyMode = enum { create, clear_search, show_all };

const CardAction = enum { open, duplicate, delete };

const CardActionData = struct {
    board: *Board,
    data: *CardData,
    action: CardAction,
};

const CardData = struct {
    board: *Board,
    id: []u8,
    actions: [3]CardActionData = undefined,
};

fn makeCardData(board: *Board, id: []const u8) *CardData {
    const data = a.create(CardData) catch return undefined;
    const id_copy = a.dupe(u8, id) catch {
        a.destroy(data);
        return undefined;
    };
    data.* = .{ .board = board, .id = id_copy };
    data.actions = .{
        .{ .board = board, .data = data, .action = .open },
        .{ .board = board, .data = data, .action = .duplicate },
        .{ .board = board, .data = data, .action = .delete },
    };
    return data;
}

pub const Board = struct {
    service: *Service,
    window: *gtk.Window,
    root: *gtk.Box,
    title_row: *gtk.Box,
    built_in: *gtk.Label,
    toolbar: *gtk.Box,
    search: *gtk.SearchEntry,
    flow: *gtk.FlowBox,
    /// What the cards show. Rebuilding them drops the keyboard focus.
    cards: ?u64 = null,
    count: *gtk.Label,
    hint: *gtk.Label,
    warning: *gtk.Label,
    message: *gtk.Label,
    empty_box: *gtk.Box,
    empty_label: *gtk.Label,
    empty_action: *gtk.Button,
    empty_mode: EmptyMode = .create,
    undo_bar: *gtk.Box,
    filter_buttons: [4]*gtk.ToggleButton,
    filter_data: [4]FilterData,
    filter: service_core.Filter = .all,
    query: [256]u8 = @splat(0),
    query_len: usize = 0,
    syncing: bool = false,
    standalone: bool,
    destroyed: bool = false,
    /// Desired visibility while unlocked; lock hiding keeps this state so
    /// unlock can re-present a board that was open before locking.
    shown: bool = false,
    narrow: bool = false,
    width_check: c_uint = 0,
    hidden_cb: ?*const fn (ctx: *anyopaque) void = null,
    hidden_ctx: ?*anyopaque = null,

    pub fn create(service: *Service, standalone: bool, app: ?*gtk.Application) !*Board {
        const self = try a.create(Board);
        errdefer a.destroy(self);

        const window: *gtk.Window = if (app) |ap|
            gtk.ApplicationWindow.new(ap).as(gtk.Window)
        else
            gtk.Window.new();
        window.setTitle(tr("Sticky Notes"));
        window.setDefaultSize(900, 620);
        window.as(gtk.Widget).setSizeRequest(480, 420);
        window.setHideOnClose(@intFromBool(!standalone));

        // Keep client-side decorations: the custom board header is the only
        // titlebar and close control on both shell and standalone surfaces.
        const titlebar = gtk.Box.new(.horizontal, 0);
        titlebar.as(gtk.Widget).setVisible(0);
        window.setTitlebar(titlebar.as(gtk.Widget));

        const root = gtk.Box.new(.vertical, 0);
        root.as(gtk.Widget).setHexpand(1);
        root.as(gtk.Widget).setVexpand(1);
        // Scope the board at the window so the shell can swap pearl-dark for
        // pearl-light/pearl-custom on the same element the CSS matches.
        window.as(gtk.Widget).addCssClass("notes-root");
        common.scopeRoot(window.as(gtk.Widget));

        // Header.
        const header = gtk.Box.new(.vertical, 8);
        header.as(gtk.Widget).addCssClass("notes-header");

        const title_row = gtk.Box.new(.horizontal, 8);
        const app_icon = gtk.Image.newFromIconName("pearl-sticky-notes-symbolic");
        app_icon.setPixelSize(24);
        title_row.append(app_icon.as(gtk.Widget));
        const title_box = gtk.Box.new(.vertical, 0);
        title_box.as(gtk.Widget).setHexpand(0);
        const title = w.label(tr("Sticky Notes"), "notes-title");
        title.as(gtk.Widget).setHexpand(0);
        title.setWrap(0);
        title.setEllipsize(.end);
        title_box.append(title.as(gtk.Widget));
        const subtitle = w.label(tr("Local · saved automatically"), "notes-subtitle");
        subtitle.as(gtk.Widget).setHexpand(0);
        subtitle.setWrap(0);
        subtitle.setEllipsize(.end);
        title_box.append(subtitle.as(gtk.Widget));
        title_row.append(title_box.as(gtk.Widget));
        const spacer = gtk.Box.new(.horizontal, 0);
        spacer.as(gtk.Widget).setHexpand(1);
        title_row.append(spacer.as(gtk.Widget));

        const built_in = w.label(tr("Built into Pearl"), "notes-chip");
        built_in.as(gtk.Widget).addCssClass("notes-built-in");
        built_in.setWrap(0);
        built_in.as(gtk.Widget).setHexpand(0);
        built_in.as(gtk.Widget).setValign(.center);
        title_row.append(built_in.as(gtk.Widget));

        const export_button = gtk.Button.newWithLabel(tr("Export").ptr);
        export_button.as(gtk.Widget).addCssClass("flat");
        common.setTooltip(export_button.as(gtk.Widget), tr("Export notes to a file"));
        title_row.append(export_button.as(gtk.Widget));
        const import_button = gtk.Button.newWithLabel(tr("Import").ptr);
        import_button.as(gtk.Widget).addCssClass("flat");
        common.setTooltip(import_button.as(gtk.Widget), tr("Import notes from a file"));
        title_row.append(import_button.as(gtk.Widget));
        const new_button = gtk.Button.newFromIconName("list-add-symbolic");
        new_button.as(gtk.Widget).addCssClass("suggested-action");
        new_button.as(gtk.Widget).addCssClass("notes-new");
        new_button.as(gtk.Widget).setValign(.center);
        new_button.as(gtk.Widget).setTooltipText(tr("New note"));
        w.name(new_button.as(gtk.Widget), tr("New note"));
        title_row.append(new_button.as(gtk.Widget));
        const close_button = gtk.Button.newFromIconName("window-close-symbolic");
        close_button.as(gtk.Widget).addCssClass("flat");
        close_button.as(gtk.Widget).addCssClass("notes-close");
        close_button.as(gtk.Widget).setTooltipText(tr("Close notes board"));
        w.name(close_button.as(gtk.Widget), tr("Close notes board"));
        title_row.append(close_button.as(gtk.Widget));
        const title_handle = gtk.WindowHandle.new();
        title_handle.setChild(title_row.as(gtk.Widget));
        header.append(title_handle.as(gtk.Widget));

        // Toolbar: search + filters.
        const toolbar = gtk.Box.new(.horizontal, 6);
        toolbar.as(gtk.Widget).addCssClass("notes-toolbar");
        const search = gtk.SearchEntry.new();
        search.as(gtk.Widget).addCssClass("notes-search");
        search.setPlaceholderText(tr("Search notes"));
        w.name(search.as(gtk.Widget), tr("Search notes"));
        search.as(gtk.Widget).setHexpand(1);
        toolbar.append(search.as(gtk.Widget));

        var filter_buttons: [4]*gtk.ToggleButton = undefined;
        const filter_labels = [_][:0]const u8{ tr("All"), tr("Pinned"), tr("Reminders"), tr("Images") };
        const filters = [_]service_core.Filter{ .all, .pinned, .reminders, .images };
        for (filters, 0..) |filter, i| {
            const button = gtk.ToggleButton.newWithLabel(filter_labels[i].ptr);
            button.as(gtk.Widget).addCssClass("notes-filter");
            button.as(gtk.Widget).setTooltipText(filter_labels[i]);
            w.name(button.as(gtk.Widget), filter_labels[i]);
            if (filter == .all) button.setActive(1);
            toolbar.append(button.as(gtk.Widget));
            filter_buttons[i] = button;
        }
        header.append(toolbar.as(gtk.Widget));

        // Undo bar.
        const undo_bar = gtk.Box.new(.horizontal, 8);
        undo_bar.as(gtk.Widget).addCssClass("notes-undo");
        const undo_label = w.label(tr("Note deleted"), "notes-meta");
        undo_label.as(gtk.Widget).setHexpand(0);
        undo_bar.append(undo_label.as(gtk.Widget));
        const undo_spacer = gtk.Box.new(.horizontal, 0);
        undo_spacer.as(gtk.Widget).setHexpand(1);
        undo_bar.append(undo_spacer.as(gtk.Widget));
        const undo_button = gtk.Button.newWithLabel(tr("Undo").ptr);
        undo_button.as(gtk.Widget).addCssClass("flat");
        undo_bar.append(undo_button.as(gtk.Widget));
        undo_bar.as(gtk.Widget).setVisible(0);
        header.append(undo_bar.as(gtk.Widget));
        root.append(header.as(gtk.Widget));

        // Recovery warning and transient message.
        const warning = w.label("", "notes-warning");
        warning.setWrap(1);
        warning.as(gtk.Widget).setVisible(0);
        warning.as(gtk.Widget).setMarginStart(16);
        warning.as(gtk.Widget).setMarginEnd(16);
        warning.as(gtk.Widget).setMarginBottom(8);
        root.append(warning.as(gtk.Widget));

        const message = w.label("", "notes-meta");
        message.setWrap(1);
        message.as(gtk.Widget).setVisible(0);
        message.as(gtk.Widget).setMarginStart(16);
        message.as(gtk.Widget).setMarginEnd(16);
        message.as(gtk.Widget).setMarginBottom(6);
        root.append(message.as(gtk.Widget));

        // Scrollable responsive card flow.
        const scroller = gtk.ScrolledWindow.new();
        scroller.setPolicy(.never, .automatic);
        scroller.as(gtk.Widget).setVexpand(1);
        scroller.as(gtk.Widget).setHexpand(1);
        const content = gtk.Box.new(.vertical, 12);
        // Keep rows at their natural heights instead of stretching to the
        // scroller's viewport when card children request vertical expansion.
        content.as(gtk.Widget).setValign(.start);
        content.as(gtk.Widget).setMarginTop(12);
        content.as(gtk.Widget).setMarginBottom(16);
        content.as(gtk.Widget).setMarginStart(16);
        content.as(gtk.Widget).setMarginEnd(16);
        const flow = w.flow(3);
        flow.setHomogeneous(0);
        flow.as(gtk.Widget).addCssClass("notes-flow");
        content.append(flow.as(gtk.Widget));
        const empty_box = gtk.Box.new(.vertical, 10);
        empty_box.as(gtk.Widget).addCssClass("notes-empty-box");
        empty_box.as(gtk.Widget).setHalign(.center);
        empty_box.as(gtk.Widget).setMarginTop(32);
        empty_box.as(gtk.Widget).setVisible(0);
        const empty = w.label("", "notes-empty");
        empty.as(gtk.Widget).setHalign(.center);
        empty_box.append(empty.as(gtk.Widget));
        const empty_action = gtk.Button.newWithLabel(tr("Create a note").ptr);
        empty_action.as(gtk.Widget).addCssClass("notes-empty-action");
        empty_action.as(gtk.Widget).setHalign(.center);
        empty_box.append(empty_action.as(gtk.Widget));
        content.append(empty_box.as(gtk.Widget));
        scroller.setChild(content.as(gtk.Widget));
        root.append(scroller.as(gtk.Widget));

        // Footer summary.
        const footer = gtk.Box.new(.horizontal, 8);
        footer.as(gtk.Widget).setMarginTop(6);
        footer.as(gtk.Widget).setMarginBottom(10);
        footer.as(gtk.Widget).setMarginStart(16);
        footer.as(gtk.Widget).setMarginEnd(16);
        const count = w.label("", "notes-meta");
        count.as(gtk.Widget).setHexpand(0);
        footer.append(count.as(gtk.Widget));
        const footer_spacer = gtk.Box.new(.horizontal, 0);
        footer_spacer.as(gtk.Widget).setHexpand(1);
        footer.append(footer_spacer.as(gtk.Widget));
        const hint = w.label(tr("Images and reminders stay on this device"), "notes-meta");
        hint.as(gtk.Widget).setHexpand(0);
        footer.append(hint.as(gtk.Widget));
        root.append(footer.as(gtk.Widget));

        window.setChild(root.as(gtk.Widget));

        self.* = .{
            .service = service,
            .window = window,
            .root = root,
            .title_row = title_row,
            .built_in = built_in,
            .toolbar = toolbar,
            .search = search,
            .flow = flow,
            .count = count,
            .hint = hint,
            .warning = warning,
            .message = message,
            .empty_box = empty_box,
            .empty_label = empty,
            .empty_action = empty_action,
            .undo_bar = undo_bar,
            .filter_buttons = filter_buttons,
            .filter_data = undefined,
            .standalone = standalone,
        };
        for (filters, 0..) |filter, i| {
            self.filter_data[i] = .{ .board = self, .filter = filter };
            _ = gtk.ToggleButton.signals.toggled.connect(filter_buttons[i], *FilterData, filterToggled, &self.filter_data[i], .{});
        }
        _ = gtk.SearchEntry.signals.search_changed.connect(search, *Board, searchChanged, self, .{});
        _ = gtk.Button.signals.clicked.connect(new_button, *Board, newClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(close_button, *Board, closeClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(export_button, *Board, exportClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(import_button, *Board, importClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(undo_button, *Board, undoClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(empty_action, *Board, emptyActionClicked, self, .{});
        _ = gtk.Window.signals.close_request.connect(window, *Board, closeRequest, self, .{});
        // Board shortcuts: Ctrl+F focuses search, Ctrl+N creates a note,
        // Esc clears a non-empty search and otherwise closes the board.
        const key_ctl = gtk.EventControllerKey.new();
        key_ctl.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(key_ctl, *Board, keyPressed, self, .{});
        window.as(gtk.Widget).addController(key_ctl.as(gtk.EventController));
        self.refresh();
        // Wayland configure/fullscreen changes do not notify a GTK width
        // property, so poll the allocation for the narrow breakpoint.
        self.width_check = glib.timeoutAdd(200, boardWidthTick, self);
        return self;
    }

    pub fn destroy(self: *Board) void {
        if (self.destroyed) return;
        self.destroyed = true;
        if (self.width_check != 0) {
            _ = glib.Source.remove(self.width_check);
            self.width_check = 0;
        }
        self.window.destroy();
        a.destroy(self);
    }

    fn updateNarrow(self: *Board) void {
        if (self.destroyed) return;
        const width = self.window.as(gtk.Widget).getWidth();
        if (width <= 0) return;
        const narrow = width < narrow_window_width;
        if (narrow == self.narrow) return;
        self.narrow = narrow;
        self.built_in.as(gtk.Widget).setVisible(@intFromBool(!narrow));
        self.hint.as(gtk.Widget).setVisible(@intFromBool(!narrow));
        self.title_row.setSpacing(if (narrow) 4 else 8);
        self.toolbar.setSpacing(if (narrow) 4 else 6);
    }

    pub fn hide(self: *Board) void {
        if (self.destroyed) return;
        self.shown = false;
        self.window.as(gtk.Widget).setVisible(0);
        self.notifyHidden();
    }

    pub fn present(self: *Board) void {
        if (self.destroyed) return;
        self.shown = true;
        self.refresh();
        self.window.present();
    }

    fn notifyHidden(self: *Board) void {
        if (self.hidden_cb) |cb| if (self.hidden_ctx) |ctx| cb(ctx);
    }

    pub fn toggle(self: *Board) void {
        if (self.destroyed) return;
        if (self.window.as(gtk.Widget).getVisible() != 0) self.hide() else self.present();
    }

    pub fn showMessage(self: *Board, text: []const u8) void {
        if (self.destroyed) return;
        if (text.len == 0) {
            self.message.as(gtk.Widget).setVisible(0);
            return;
        }
        common.setLabel(self.message, text);
        self.message.as(gtk.Widget).setVisible(1);
    }

    pub fn refresh(self: *Board) void {
        if (self.destroyed) return;
        const summary = self.service.core.summary();
        var count_buf: [160]u8 = undefined;
        const count_text = i18n.fmt(&count_buf, "{d} notes · {d} pinned · {d} reminders", .{ summary.total, summary.pinned, summary.reminders });
        common.setLabel(self.count, count_text);

        if (self.service.core.recovered) {
            common.setLabel(self.warning, tr("Notes were recovered from a backup. Check recent notes for anything missing."));
            self.warning.as(gtk.Widget).setVisible(1);
        } else {
            self.warning.as(gtk.Widget).setVisible(0);
        }
        self.undo_bar.as(gtk.Widget).setVisible(@intFromBool(self.service.core.undo != null));

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const query = self.query[0..self.query_len];
        const ordered = service_core.boardOrder(alloc, self.service.core.doc, self.filter, query) catch &[_]model.Note{};

        const cards = cardsSignature(self, ordered);
        if (self.cards != cards) {
            self.cards = cards;
            self.flow.removeAll();
            for (ordered) |note| {
                self.flow.insert(buildCard(self, note), -1);
            }
        }
        self.flow.as(gtk.Widget).setVisible(@intFromBool(ordered.len > 0));
        if (ordered.len == 0) {
            if (self.service.core.doc.notes.len == 0) {
                self.empty_mode = .create;
                common.setLabel(self.empty_label, tr("No notes yet. Create one to get started."));
                self.empty_action.setLabel(tr("Create a note").ptr);
            } else if (query.len > 0) {
                self.empty_mode = .clear_search;
                common.setLabel(self.empty_label, tr("No notes match your search."));
                self.empty_action.setLabel(tr("Clear search").ptr);
            } else {
                self.empty_mode = .show_all;
                common.setLabel(self.empty_label, tr("No notes in this view."));
                self.empty_action.setLabel(tr("Show all notes").ptr);
            }
            self.empty_box.as(gtk.Widget).setVisible(1);
        } else {
            self.empty_box.as(gtk.Widget).setVisible(0);
        }
    }
};

fn boardWidthTick(data: ?*anyopaque) callconv(.c) c_int {
    const board: *Board = @ptrCast(@alignCast(data.?));
    if (board.destroyed) return 0;
    board.updateNarrow();
    return 1;
}

fn cardsSignature(board: *const Board, notes: []const model.Note) u64 {
    var hash = std.hash.Wyhash.init(@intFromBool(board.service.store_state != null));
    for (notes) |note| {
        var shown = note;
        shown.geometry = .{};
        shown.created_at = 0;
        shown.updated_at = 0;
        std.hash.autoHashStrat(&hash, shown, .DeepRecursive);
        // The due time is shown in local time, which can change on its own.
        var due_buf: [64]u8 = undefined;
        if (note.reminder) |reminder| hash.update(common.formatDue(&due_buf, reminder.due_at));
    }
    return hash.final();
}

fn buildCard(board: *Board, note: model.Note) *gtk.Widget {
    const card = gtk.Box.new(.vertical, 6);
    card.as(gtk.Widget).addCssClass("notes-card");
    card.as(gtk.Widget).setHexpand(1);
    card.as(gtk.Widget).setSizeRequest(250, -1);
    card.as(gtk.Widget).setHalign(.fill);

    const strip = gtk.Box.new(.horizontal, 0);
    strip.as(gtk.Widget).addCssClass("notes-card-strip");
    strip.as(gtk.Widget).addCssClass(common.colorClass(note.color));
    strip.as(gtk.Widget).setSizeRequest(-1, 6);
    strip.as(gtk.Widget).setMarginBottom(4);
    card.append(strip.as(gtk.Widget));

    // Up to three thumbnails from the note's content-addressed blobs.
    if (note.images.len > 0) {
        const thumbs = gtk.Box.new(.horizontal, 4);
        thumbs.as(gtk.Widget).addCssClass("notes-card-images");
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        for (note.images[0..@min(note.images.len, 3)]) |img| {
            const texture = cardThumbnail(board, alloc, img.id) orelse continue;
            defer texture.unref();
            const picture = gtk.Picture.newForPaintable(texture.as(gdk.Paintable));
            picture.setContentFit(.cover);
            picture.setCanShrink(1);
            picture.as(gtk.Widget).setSizeRequest(56, 56);
            picture.as(gtk.Widget).addCssClass("notes-card-thumb");
            common.setTooltip(picture.as(gtk.Widget), if (img.name.len > 0) img.name else tr("Note image"));
            thumbs.append(picture.as(gtk.Widget));
        }
        if (thumbs.as(gtk.Widget).getFirstChild() != null) card.append(thumbs.as(gtk.Widget));
    }

    var preview_buf: [256]u8 = undefined;
    var preview_len: usize = 0;
    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const text = rich.plainPreview(arena.allocator(), note.body, 240) catch "";
        preview_len = @min(text.len, preview_buf.len);
        @memcpy(preview_buf[0..preview_len], text[0..preview_len]);
    }
    const data = makeCardData(board, note.id);
    const open = gtk.Button.new();
    open.as(gtk.Widget).addCssClass("notes-card-open");
    open.as(gtk.Widget).setHexpand(1);
    open.as(gtk.Widget).setHalign(.fill);
    const body = gtk.Box.new(.vertical, 4);
    if (preview_len > 0) {
        const label = w.label("", "notes-preview");
        common.setLabel(label, preview_buf[0..preview_len]);
        label.setWrap(1);
        label.setMaxWidthChars(36);
        label.setXalign(0.0);
        body.append(label.as(gtk.Widget));
    } else {
        const empty_label = w.label(tr("Empty note"), "notes-preview");
        empty_label.as(gtk.Widget).addCssClass("notes-empty");
        empty_label.setMaxWidthChars(36);
        empty_label.setXalign(0.0);
        body.append(empty_label.as(gtk.Widget));
    }
    // Flow rows equalise card heights; let the preview button absorb the
    // slack so meta chips and footer actions sit on the same lines across
    // the row while the preview stays top-aligned.
    body.as(gtk.Widget).setValign(.start);
    open.as(gtk.Widget).setVexpand(1);
    open.setChild(body.as(gtk.Widget));
    common.setTooltip(open.as(gtk.Widget), tr("Open note"));
    _ = gtk.Button.signals.clicked.connect(open, *CardData, cardClicked, data, .{});
    card.append(open.as(gtk.Widget));
    attachCardData(card, data);

    // Meta chips: pinned, reminder, images.
    const meta = gtk.Box.new(.horizontal, 4);
    if (note.pinned) {
        const chip = w.label(tr("Pinned"), "notes-chip");
        chip.as(gtk.Widget).setHexpand(0);
        chip.setWrap(0);
        meta.append(chip.as(gtk.Widget));
    }
    if (note.reminder) |reminder| {
        var due_buf: [64]u8 = undefined;
        var text_buf: [128]u8 = undefined;
        const chip_text = switch (reminder.state) {
            .fired => tr("Reminder due"),
            .missed => tr("Missed reminder"),
            .scheduled, .snoozed => i18n.fmt(&text_buf, "{s} {s}", .{ tr("Reminder"), common.formatDue(&due_buf, reminder.due_at) }),
        };
        const chip = w.label("", "notes-chip");
        common.setLabel(chip, chip_text);
        chip.as(gtk.Widget).setHexpand(0);
        chip.setWrap(0);
        meta.append(chip.as(gtk.Widget));
    }
    if (note.images.len > 0) {
        var text_buf: [48]u8 = undefined;
        const text = i18n.fmt(&text_buf, "{d} {s}", .{ note.images.len, if (note.images.len == 1) tr("image") else tr("images") });
        const chip = w.label("", "notes-chip");
        common.setLabel(chip, text);
        chip.as(gtk.Widget).setHexpand(0);
        chip.setWrap(0);
        meta.append(chip.as(gtk.Widget));
    }
    if (meta.as(gtk.Widget).getFirstChild() != null) card.append(meta.as(gtk.Widget));

    // Footer actions.
    const actions = gtk.Box.new(.horizontal, 4);
    const open_btn = gtk.Button.newWithLabel(tr("Open").ptr);
    open_btn.as(gtk.Widget).addCssClass("flat");
    open_btn.as(gtk.Widget).setHexpand(1);
    open_btn.as(gtk.Widget).setHalign(.start);
    _ = gtk.Button.signals.clicked.connect(open_btn, *CardData, cardClicked, data, .{});
    actions.append(open_btn.as(gtk.Widget));
    const dup_btn = gtk.Button.newWithLabel(tr("Duplicate").ptr);
    dup_btn.as(gtk.Widget).addCssClass("flat");
    _ = gtk.Button.signals.clicked.connect(dup_btn, *CardActionData, cardActionClicked, &data.actions[1], .{});
    actions.append(dup_btn.as(gtk.Widget));
    const del_btn = gtk.Button.newFromIconName("user-trash-symbolic");
    del_btn.as(gtk.Widget).addCssClass("flat");
    del_btn.as(gtk.Widget).setTooltipText(tr("Delete note"));
    w.name(del_btn.as(gtk.Widget), tr("Delete note"));
    _ = gtk.Button.signals.clicked.connect(del_btn, *CardActionData, cardActionClicked, &data.actions[2], .{});
    actions.append(del_btn.as(gtk.Widget));
    card.append(actions.as(gtk.Widget));
    return card.as(gtk.Widget);
}

fn cardThumbnail(board: *Board, alloc: std.mem.Allocator, id: []const u8) ?*gdk.Texture {
    const store_ptr = if (board.service.store_state) |*st| st else return null;
    const bytes = store_ptr.readImage(alloc, id) catch return null;
    const loader = gdkpixbuf.PixbufLoader.new();
    defer loader.as(gobject.Object).unref();
    var err: ?*glib.Error = null;
    defer if (err) |e| e.free();
    if (loader.write(bytes.ptr, bytes.len, &err) == 0) return null;
    if (loader.close(&err) == 0) return null;
    const pixbuf = loader.getPixbuf() orelse return null;
    return gdk.Texture.newForPixbuf(pixbuf);
}

fn attachCardData(card: *gtk.Box, data: *CardData) void {
    @as(*gobject.Object, @ptrCast(card)).setDataFull("pearl-notes-card", data, destroyCardData);
}

fn destroyCardData(raw: ?*anyopaque) callconv(.c) void {
    const data: *CardData = @ptrCast(@alignCast(raw orelse return));
    a.free(data.id);
    a.destroy(data);
}

fn closeRequest(window: *gtk.Window, self: *Board) callconv(.c) c_int {
    if (self.destroyed) return 0;
    self.shown = false;
    window.as(gtk.Widget).setVisible(0);
    self.notifyHidden();
    return 1;
}

fn selectFilter(board: *Board, filter: service_core.Filter) void {
    board.syncing = true;
    board.filter = filter;
    for (board.filter_buttons, 0..) |other, i| {
        other.setActive(@intFromBool(board.filter_data[i].filter == filter));
    }
    board.syncing = false;
    board.refresh();
}

fn filterToggled(button: *gtk.ToggleButton, data: *FilterData) callconv(.c) void {
    const board = data.board;
    if (board.syncing or board.destroyed) return;
    if (button.getActive() == 0) {
        // One filter is always active: clicking the active chip keeps it on.
        if (board.filter == data.filter) {
            board.syncing = true;
            button.setActive(1);
            board.syncing = false;
        }
        return;
    }
    selectFilter(board, data.filter);
}

fn keyPressed(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, board: *Board) callconv(.c) c_int {
    if (board.destroyed) return 0;
    if (state.control_mask and (keyval == gdk.KEY_f or keyval == gdk.KEY_F)) {
        _ = board.search.as(gtk.Widget).grabFocus();
        return 1;
    }
    if (state.control_mask and (keyval == gdk.KEY_n or keyval == gdk.KEY_N)) {
        createNoteFromBoard(board);
        return 1;
    }
    if (keyval == gdk.KEY_Escape and !state.control_mask and !state.alt_mask) {
        if (board.query_len > 0) {
            const editable: *gtk.Editable = @ptrCast(board.search);
            editable.setText("");
            return 1;
        }
        board.window.close();
        return 1;
    }
    return 0;
}

fn emptyActionClicked(_: *gtk.Button, board: *Board) callconv(.c) void {
    if (board.destroyed) return;
    switch (board.empty_mode) {
        .create => createNoteFromBoard(board),
        .clear_search => {
            const editable: *gtk.Editable = @ptrCast(board.search);
            editable.setText("");
        },
        .show_all => selectFilter(board, .all),
    }
}

fn searchChanged(search: *gtk.SearchEntry, board: *Board) callconv(.c) void {
    if (board.destroyed) return;
    const editable: *gtk.Editable = @ptrCast(search);
    const raw = std.mem.span(editable.getText());
    const n = @min(raw.len, board.query.len);
    @memcpy(board.query[0..n], raw[0..n]);
    board.query_len = n;
    board.refresh();
}

fn createNoteFromBoard(board: *Board) void {
    if (board.destroyed) return;
    const id = board.service.createNote(.yellow, "", null) catch |err| {
        board.showMessage(errorText(err));
        return;
    };
    defer a.free(id);
    if (board.service.present) |present| {
        if (board.service.context) |ctx| present(ctx, id);
    }
}

fn newClicked(_: *gtk.Button, board: *Board) callconv(.c) void {
    createNoteFromBoard(board);
}

fn closeClicked(_: *gtk.Button, board: *Board) callconv(.c) void {
    if (board.destroyed) return;
    board.window.close();
}

fn undoClicked(_: *gtk.Button, board: *Board) callconv(.c) void {
    if (board.destroyed) return;
    _ = board.service.undoDelete() catch |err| {
        board.showMessage(errorText(err));
        return;
    };
}

fn cardClicked(_: *gtk.Button, data: *CardData) callconv(.c) void {
    const board = data.board;
    if (board.destroyed) return;
    // Opening a card raises its note above the board; the board stays open so
    // the app remains reachable from the task switcher and running-apps list.
    if (board.service.present) |present| {
        if (board.service.context) |ctx| present(ctx, data.id);
    }
}

fn cardActionClicked(_: *gtk.Button, data: *CardActionData) callconv(.c) void {
    const board = data.board;
    if (board.destroyed) return;
    switch (data.action) {
        .open => {
            if (board.service.present) |present| {
                if (board.service.context) |ctx| present(ctx, data.data.id);
            }
        },
        .delete => {
            _ = board.service.deleteNote(data.data.id) catch |err| board.showMessage(errorText(err));
        },
        .duplicate => {
            const new_id = board.service.duplicateNote(data.data.id) catch |err| {
                board.showMessage(errorText(err));
                return;
            };
            if (new_id) |id| a.free(id);
        },
    }
}

fn exportClicked(_: *gtk.Button, board: *Board) callconv(.c) void {
    if (board.destroyed) return;
    const dialog = gtk.FileDialog.new();
    dialog.setTitle(tr("Export notes"));
    dialog.setInitialName("sticky-notes.pearlnotes.json");
    dialog.save(board.window, null, exportPicked, board);
}

fn exportPicked(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const board: *Board = @ptrCast(@alignCast(data.?));
    const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source.?));
    defer @as(*gobject.Object, @ptrCast(@alignCast(dialog))).unref();
    var err: ?*glib.Error = null;
    defer if (err) |e| e.free();
    const file = dialog.saveFinish(result, &err) orelse return;
    defer @as(*gobject.Object, @ptrCast(@alignCast(file))).unref();
    const path_z = file.getPath() orelse {
        board.showMessage(tr("That file could not be written"));
        return;
    };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const bytes = board.service.exportJson(alloc) catch |e| {
        board.showMessage(errorText(e));
        return;
    };
    const path = std.mem.span(path_z);
    var out = std.Io.Dir.cwd().createFile(std.Options.debug_io, path, .{ .permissions = .fromMode(0o600) }) catch {
        board.showMessage(tr("That file could not be written"));
        return;
    };
    defer out.close(std.Options.debug_io);
    out.writeStreamingAll(std.Options.debug_io, bytes) catch {
        board.showMessage(tr("That file could not be written"));
        return;
    };
    const n = board.service.core.doc.notes.len;
    var msg_buf: [128]u8 = undefined;
    const msg = i18n.fmt(&msg_buf, "Exported {d} notes", .{n});
    board.showMessage(msg);
}

fn importClicked(_: *gtk.Button, board: *Board) callconv(.c) void {
    if (board.destroyed) return;
    const dialog = gtk.FileDialog.new();
    dialog.setTitle(tr("Import notes"));
    dialog.open(board.window, null, importPicked, board);
}

fn importPicked(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const board: *Board = @ptrCast(@alignCast(data.?));
    const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source.?));
    defer @as(*gobject.Object, @ptrCast(@alignCast(dialog))).unref();
    var err: ?*glib.Error = null;
    defer if (err) |e| e.free();
    const file = dialog.openFinish(result, &err) orelse return;
    defer @as(*gobject.Object, @ptrCast(@alignCast(file))).unref();
    const path_z = file.getPath() orelse {
        board.showMessage(tr("That file could not be read"));
        return;
    };
    const path = std.mem.span(path_z);
    const bytes = std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, path, a, .limited(model.max_export_bytes)) catch {
        board.showMessage(tr("That file could not be read"));
        return;
    };
    defer a.free(bytes);
    const info = board.service.importBytes(bytes) catch |e| {
        board.showMessage(errorText(e));
        return;
    };
    var buf: [128]u8 = undefined;
    const msg = i18n.fmt(&buf, "Imported {d} notes ({d} total)", .{ info.added, info.total });
    board.showMessage(msg);
    board.refresh();
}

fn errorText(err: anyerror) []const u8 {
    return @import("../error_text.zig").board(err);
}

pub const StandaloneResult = struct {
    code: u8 = 0,
    error_code: ?[]const u8 = null,
    message: []const u8 = "",
};

pub fn runStandalone(store_path: ?[]const u8, env: *const std.process.Environ.Map, args: []const []const u8, io: std.Io) StandaloneResult {
    const mode: host_args.Mode = blk: {
        const raw = if (args.len > 1) args[1..] else &[_][]const u8{};
        const parsed = host_args.parse(raw) catch break :blk host_args.Mode.board;
        break :blk parsed.mode;
    };
    if (mode == .board) {
        if (gtk.initCheck() == 0) {
            return .{ .code = 3, .error_code = "DisplayUnavailable", .message = tr("the notes board requires a graphical display") };
        }
        if (gdk.Display.getDefault() == null) {
            return .{ .code = 3, .error_code = "DisplayUnavailable", .message = tr("the notes board requires a graphical display") };
        }
    }
    var argv_arena = std.heap.ArenaAllocator.init(a);
    defer argv_arena.deinit();
    const argv_alloc = argv_arena.allocator();
    const argv = argv_alloc.alloc([*:0]u8, @max(args.len, 1)) catch return .{ .code = 4, .error_code = "OutOfMemory", .message = tr("out of memory") };
    for (args, 0..) |arg, index| {
        const z = argv_alloc.dupeSentinel(u8, arg, 0) catch return .{ .code = 4, .error_code = "OutOfMemory", .message = tr("out of memory") };
        argv[index] = z.ptr;
    }
    if (args.len == 0) {
        const z = argv_alloc.dupeSentinel(u8, "pearl-notes", 0) catch return .{ .code = 4, .error_code = "OutOfMemory", .message = tr("out of memory") };
        argv[0] = z.ptr;
    }
    const st = a.create(Standalone) catch return .{ .code = 4, .error_code = "OutOfMemory", .message = tr("out of memory") };
    defer a.destroy(st);
    st.* = .{
        .service = .{ .store_override = store_path },
        .store_path = store_path orelse "",
        .env = env,
        .io = io,
    };
    const app: *gio.Application = if (mode == .board) blk: {
        const gtk_app = gtk.Application.new("org.aqueous.Pearl.StickyNotes", .{ .handles_command_line = true });
        break :blk gtk_app.as(gio.Application);
    } else gio.Application.new("org.aqueous.Pearl.StickyNotes", .{ .handles_command_line = true });
    defer @as(*gobject.Object, @ptrCast(app)).unref();
    _ = gio.Application.signals.activate.connect(app, *Standalone, standaloneActivate, st, .{});
    _ = gio.Application.signals.command_line.connect(app, *Standalone, standaloneCommandLine, st, .{});
    const status = app.run(@intCast(@max(args.len, 1)), argv.ptr);
    const result: StandaloneResult = if (st.startup_error) |msg|
        .{ .code = 4, .error_code = "Unavailable", .message = msg }
    else if (status != 0)
        // A remote invocation's command-line handler already wrote its
        // diagnostics back through GApplicationCommandLine. Propagate the
        // status without adding a second envelope.
        (if (!st.started) .{ .code = @intCast(@min(status, 255)) } else .{ .code = 4, .error_code = "Unavailable", .message = tr("the notes board could not be opened") })
    else
        .{};
    if (st.empty_check != 0) _ = glib.Source.remove(st.empty_check);
    st.empty_check = 0;
    if (st.desktop) |desk| {
        desk.destroy();
        st.desktop = null;
    }
    st.service.stop();
    return result;
}

const Standalone = struct {
    service: Service = .{},
    desktop: ?*@import("desktop.zig").Desktop = null,
    app: ?*gio.Application = null,
    store_path: []const u8 = "",
    env: *const std.process.Environ.Map = undefined,
    io: std.Io = undefined,
    started: bool = false,
    empty_check: c_uint = 0,
    startup_error: ?[]const u8 = null,
};

fn standaloneActivate(app: *gio.Application, st: *Standalone) callconv(.c) void {
    if (st.started) {
        standaloneShow(st, null);
        return;
    }
    standaloneStart(app, st, null);
}

fn standaloneStart(app: *gio.Application, st: *Standalone, target: ?[]const u8) void {
    if (st.started) return;
    st.started = true;
    st.app = app;
    const display = gdk.Display.getDefault() orelse return;
    common.installStandaloneStyle(display);
    const gtk_app: *gtk.Application = @ptrCast(@alignCast(app));
    st.service.context = st;
    st.service.present = standalonePresent;
    const desk = @import("desktop.zig").Desktop.create(&st.service, true, gtk_app) catch {
        st.startup_error = tr("could not create the notes board");
        app.quit();
        return;
    };
    st.desktop = desk;
    desk.visibility_changed = standaloneVisibilityChanged;
    desk.visibility_ctx = st;
    st.service.changed = standaloneChanged;
    st.service.document_changed = null;
    st.service.start();
    standaloneShow(st, target);
}

fn standaloneShow(st: *Standalone, target: ?[]const u8) void {
    const desk = st.desktop orelse return;
    if (!st.service.available) {
        desk.present(null);
        if (desk.boardWindow()) |board| board.showMessage(tr("Notes storage is unavailable"));
        return;
    }
    if (target) |id| {
        if (st.service.noteExists(id)) {
            desk.present(id);
        } else {
            desk.present(null);
            if (desk.boardWindow()) |board| board.showMessage(tr("Note not found"));
        }
    } else {
        desk.present(null);
    }
}

/// Forward `--board`/`--open`/`--store` to the primary instance through the
/// GApplication command-line signal. A second launch for a different store is
/// rejected rather than silently mixing note stores.
fn standaloneCommandLine(app: *gio.Application, cmdline: *gio.ApplicationCommandLine, st: *Standalone) callconv(.c) c_int {
    // GApplication's default command-line class closure would activate the
    // application and clobber `--open ID`. We handle the whole line ourselves.
    gobject.signalStopEmissionByName(app.as(gobject.Object), "command-line");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();

    var argc: c_int = 0;
    const argv = cmdline.getArguments(&argc);
    defer glib.strfreev(@ptrCast(argv));
    var args: [16][]const u8 = undefined;
    var len: usize = 0;
    var index: c_int = 1;
    while (index < argc) : (index += 1) {
        if (len >= args.len) {
            commandLineErr(cmdline, alloc, host_args.usageHint());
            return commandLineFail(app, cmdline, 2);
        }
        args[len] = std.mem.span(argv[@intCast(index)]);
        len += 1;
    }
    const parsed = host_args.parse(args[0..len]) catch {
        commandLineErr(cmdline, alloc, host_args.usageHint());
        return commandLineFail(app, cmdline, 2);
    };
    const wanted_resolved = paths.resolve(alloc, st.env, parsed.store) catch |err| {
        if (std.fmt.allocPrint(alloc, "pearl-notes: {s}\n", .{tr("the notes store path is invalid")})) |msg| {
            commandLineErr(cmdline, alloc, msg);
        } else |_| {}
        if (host_args.errorEnvelope(alloc, @errorName(err))) |envelope| {
            commandLinePrint(cmdline, alloc, envelope);
        } else |_| {}
        return commandLineFail(app, cmdline, 4);
    };
    const wanted = paths.canonical(alloc, st.io, wanted_resolved) catch wanted_resolved;
    const current = paths.canonical(alloc, st.io, st.store_path) catch st.store_path;
    if (!std.mem.eql(u8, wanted, current)) {
        const message = std.fmt.allocPrint(alloc, "pearl-notes: {s}\n", .{tr("the notes board is already open for a different store")}) catch "pearl-notes: StoreMismatch\n";
        commandLineErr(cmdline, alloc, message);
        if (host_args.errorEnvelope(alloc, "StoreMismatch")) |envelope| {
            commandLinePrint(cmdline, alloc, envelope);
        } else |_| {}
        return commandLineFail(app, cmdline, 4);
    }
    if (parsed.mode != .board) return standaloneMutation(cmdline, st, parsed, alloc);
    if (!st.started) {
        standaloneStart(app, st, parsed.target);
        return 0;
    }
    standaloneShow(st, parsed.target);
    return 0;
}

/// Mutations forwarded to a running standalone board run on its live service
/// so the UI and store stay in sync. When no primary UI exists (a race after
/// the standalone process exits), the same service starts headlessly, mutates
/// and releases the lock before returning.
fn standaloneMutation(cmdline: *gio.ApplicationCommandLine, st: *Standalone, parsed: host_args.Parsed, alloc: std.mem.Allocator) c_int {
    var headless = false;
    if (!st.started and !st.service.started) {
        if (st.store_path.len > 0) st.service.store_override = st.store_path;
        st.service.start();
        headless = true;
    }
    defer if (headless) st.service.stop();
    const result = mutationResult(st, parsed, alloc) catch |err| {
        if (host_args.errorEnvelope(alloc, mutationErrorCode(err))) |envelope| {
            commandLinePrint(cmdline, alloc, envelope);
        } else |_| {}
        return 4;
    };
    const envelope = host_args.okEnvelope(alloc, result) catch return 4;
    commandLinePrint(cmdline, alloc, envelope);
    return 0;
}

fn mutationResult(st: *Standalone, parsed: host_args.Parsed, alloc: std.mem.Allocator) ![]const u8 {
    if (!st.service.available) return error.Unavailable;
    switch (parsed.mode) {
        .new => {
            const color = if (parsed.color) |raw| try model.parseColor(raw) else model.Color.yellow;
            if (parsed.text) |text| if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidRequest;
            return st.service.createNoteJson(alloc, color, parsed.output orelse "", parsed.text);
        },
        .import_ => {
            const file = parsed.file orelse return error.InvalidRequest;
            const bytes = std.Io.Dir.cwd().readFileAlloc(st.io, file, alloc, .limited(model.max_export_bytes)) catch |err| switch (err) {
                error.FileTooBig => return error.ExportTooLarge,
                else => return err,
            };
            return st.service.importBytesJson(alloc, bytes);
        },
        .board => unreachable,
    }
}

fn mutationErrorCode(err: anyerror) []const u8 {
    return switch (err) {
        error.FileTooBig, error.TransferTooLarge => "ExportTooLarge",
        error.UnknownColor => "InvalidColor",
        error.UnexpectedArgument, error.MissingValue => "InvalidRequest",
        error.NoSpaceLeft => "NoSpaceLeft",
        error.NotesBusy => "NotesBusy",
        error.NoteNotFound => "NoteNotFound",
        error.FileNotFound => "FileNotFound",
        else => @errorName(err),
    };
}

fn commandLineFail(app: *gio.Application, cmdline: *gio.ApplicationCommandLine, status: c_int) c_int {
    if (cmdline.getIsRemote() == 0) app.quit();
    return status;
}

fn commandLinePrint(cmdline: *gio.ApplicationCommandLine, alloc: std.mem.Allocator, bytes: []const u8) void {
    const z = alloc.dupeSentinel(u8, bytes, 0) catch return;
    cmdline.printLiteral(z.ptr);
}

fn commandLineErr(cmdline: *gio.ApplicationCommandLine, alloc: std.mem.Allocator, bytes: []const u8) void {
    const z = alloc.dupeSentinel(u8, bytes, 0) catch return;
    cmdline.printerrLiteral(z.ptr);
}

fn standalonePresent(context: *anyopaque, note_id: ?[]const u8) void {
    const st: *Standalone = @ptrCast(@alignCast(context));
    if (st.desktop) |desk| desk.present(note_id);
}

fn standaloneChanged(context: *anyopaque) void {
    const st: *Standalone = @ptrCast(@alignCast(context));
    if (st.desktop) |desk| desk.sync();
}

fn standaloneVisibilityChanged(context: *anyopaque) void {
    const st: *Standalone = @ptrCast(@alignCast(context));
    if (!st.started or st.empty_check != 0) return;
    st.empty_check = glib.idleAdd(standaloneEmptyCheck, st);
}

fn standaloneEmptyCheck(data: ?*anyopaque) callconv(.c) c_int {
    const st: *Standalone = @ptrCast(@alignCast(data.?));
    st.empty_check = 0;
    if (!st.started) return 0;
    const desk = st.desktop orelse return 0;
    if (desk.hasVisibleWindow()) return 0;
    if (st.app) |app| app.quit();
    return 0;
}
