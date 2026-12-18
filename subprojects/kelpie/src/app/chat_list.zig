//! Sidebar chat list: custom GtkListBox rows with subject, status pill and
//! short-code/activity line. Rebuilds only when the projected chat set changes.

const std = @import("std");
const gtk = @import("gtk4");
const wire = @import("wire");
const w = @import("libpearl").widgets;
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");

pub const SelectCallback = struct {
    context: ?*anyopaque = null,
    select: *const fn (?*anyopaque, []const u8) void,
};

pub const ChatList = struct {
    root: *gtk.Box,
    list: *gtk.ListBox,
    scroll: *gtk.ScrolledWindow,
    empty: *gtk.Box,
    empty_title: *gtk.Label,
    empty_detail: *gtk.Label,
    on_select: SelectCallback,
    ids: std.ArrayList([]u8) = .empty,
    digest: u64 = 0,
    filling: bool = false,

    pub fn create(on_select: SelectCallback) *ChatList {
        const self = ui.allocator.create(ChatList) catch @panic("out of memory");
        const root = w.card();
        root.as(gtk.Widget).setSizeRequest(280, -1);
        root.as(gtk.Widget).setHexpand(0);
        // w.card() is content-sized (valign start); the sidebar must fill the
        // pane height so the scrolled chat list gets the remaining space.
        root.as(gtk.Widget).setValign(.fill);
        root.as(gtk.Widget).setVexpand(1);
        root.setSpacing(12);

        const heading = ui.label(i18n.tr("Conversations"), "pearl-section-title");
        root.append(heading.as(gtk.Widget));

        const list = gtk.ListBox.new();
        list.setSelectionMode(.single);
        list.setActivateOnSingleClick(0);
        list.as(gtk.Widget).addCssClass("pearl-launcher-choices");

        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.as(gtk.Widget).setVexpand(1);
        scroll.setChild(list.as(gtk.Widget));
        root.append(scroll.as(gtk.Widget));

        const empty_title = ui.label(i18n.tr("No support chats"), "pearl-card-title");
        const empty_detail = ui.label(i18n.tr("Chats you open with the community appear here."), "pearl-secondary");
        const empty = w.status(.empty, empty_title, empty_detail);
        root.append(empty.as(gtk.Widget));

        self.* = .{
            .root = root,
            .list = list,
            .scroll = scroll,
            .empty = empty,
            .empty_title = empty_title,
            .empty_detail = empty_detail,
            .on_select = on_select,
        };

        _ = gtk.ListBox.signals.row_selected.connect(list, *ChatList, rowSelected, self, .{});
        self.render(&.{}, null);
        return self;
    }

    pub fn destroy(self: *ChatList) void {
        self.freeIds();
        self.ids.deinit(ui.allocator);
        ui.allocator.destroy(self);
    }

    fn freeIds(self: *ChatList) void {
        for (self.ids.items) |id| ui.allocator.free(id);
        self.ids.clearRetainingCapacity();
    }

    pub fn render(self: *ChatList, chats: []const wire.Chat, selected_id: ?[]const u8) void {
        var hash = std.hash.Wyhash.init(0x6b65_6c70_6965_6c69);
        for (chats) |chat| {
            hash.update(chat.chat_id);
            hash.update(chat.subject);
            hash.update(chat.status.text());
            hash.update(chat.short_code);
            hash.update(chat.last_activity);
        }
        const digest = hash.final();
        if (digest != self.digest or chats.len != self.ids.items.len) {
            self.digest = digest;
            self.rebuild(chats);
        }
        self.renderSelection(selected_id);
        const has_chats = chats.len != 0;
        self.empty.as(gtk.Widget).setVisible(@intFromBool(!has_chats));
        self.scroll.as(gtk.Widget).setVisible(@intFromBool(has_chats));
    }

    fn rebuild(self: *ChatList, chats: []const wire.Chat) void {
        self.filling = true;
        defer self.filling = false;
        self.list.removeAll();
        self.freeIds();

        for (chats) |chat| {
            const id_copy = ui.allocator.dupe(u8, chat.chat_id) catch continue;
            self.ids.append(ui.allocator, id_copy) catch {
                ui.allocator.free(id_copy);
                continue;
            };
            const row = w.column(2);
            row.as(gtk.Widget).setHexpand(1);

            const top = w.row(8);
            const subject = ui.label(chat.subject, "pearl-card-title");
            subject.setWrap(0);
            subject.setEllipsize(.end);
            subject.as(gtk.Widget).setHexpand(1);
            if (ui.zstr(chat.subject)) |z| {
                defer ui.allocator.free(z);
                subject.as(gtk.Widget).setTooltipText(z.ptr);
            }
            top.append(subject.as(gtk.Widget));
            const open = chat.status == .open;
            const status = subject_status: {
                const text = if (open) i18n.tr("Open") else i18n.tr("Closed");
                const label = ui.label(text, if (open) "pearl-badge" else "pearl-secondary");
                label.setWrap(0);
                label.as(gtk.Widget).setValign(.center);
                break :subject_status label.as(gtk.Widget);
            };
            top.append(status);
            row.append(top.as(gtk.Widget));

            var time_buf: [64]u8 = undefined;
            const time_text = ui.formatTimestamp(&time_buf, chat.last_activity);
            var line_buf: [128]u8 = undefined;
            const line = std.fmt.bufPrint(&line_buf, "{s} · {s}", .{ chat.short_code, time_text }) catch chat.short_code;
            row.append(ui.label(line, "pearl-secondary").as(gtk.Widget));

            self.list.append(row.as(gtk.Widget));
            if (self.list.getRowAtIndex(@intCast(self.ids.items.len - 1))) |list_row| {
                var label_buf: [256]u8 = undefined;
                const row_label = std.fmt.bufPrint(&label_buf, "{s} · {s}", .{ chat.subject, line }) catch chat.subject;
                ui.name(list_row.as(gtk.Widget), row_label);
            }
        }
    }

    fn renderSelection(self: *ChatList, selected_id: ?[]const u8) void {
        self.filling = true;
        defer self.filling = false;
        if (selected_id) |wanted| {
            for (self.ids.items, 0..) |id, index| {
                if (std.mem.eql(u8, id, wanted)) {
                    if (self.list.getRowAtIndex(@intCast(index))) |row| {
                        self.list.selectRow(row);
                    }
                    return;
                }
            }
        }
        self.list.unselectAll();
    }

    fn rowSelected(_: *gtk.ListBox, row: ?*gtk.ListBoxRow, self: *ChatList) callconv(.c) void {
        if (self.filling) return;
        const selected = row orelse return;
        const index: usize = @intCast(selected.getIndex());
        if (index >= self.ids.items.len) return;
        const id = self.ids.items[index];
        if (id.len == 0) return;
        self.on_select.select(self.on_select.context, id);
    }
};
