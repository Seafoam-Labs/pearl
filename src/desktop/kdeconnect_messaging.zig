//! Per-device SMS/MMS window backed by the shell KDE Connect service.
//! Message bodies stay in the bounded in-memory cache and are never logged.
const std = @import("std");
const glib = @import("glib2");
const gio = @import("gio2");
const gtk = @import("gtk4");
const object = @import("gobject2");
const w = @import("libpearl").widgets;
const i18n = @import("i18n");
const service_mod = @import("../services/kdeconnect.zig");
const sms_model = @import("../kdeconnect/sms_model.zig");
const Service = @import("../config/service.zig").Service;
const kc = @import("../ui/components/kdeconnect.zig");
const a = std.heap.c_allocator;

const Connection = struct { obj: *object.Object, id: c_ulong };
const ThreadAction = struct { view: *View, thread_id: i64, address: []u8, sub_id: ?i64 };
const AttachmentAction = struct { view: *View, part_id: i64, unique_identifier: []u8 };
const Page = enum { conversations, thread };
const ThreadSummary = struct { thread_id: i64, latest: sms_model.Message, unread: usize };
const max_thread_buttons = 32;
const max_attachment_bytes = 128 * 1024;
const max_sim_choices = 17;

fn newerMessage(candidate: sms_model.Message, current: sms_model.Message) bool {
    if (candidate.date != current.date) return candidate.date > current.date;
    return std.mem.order(u8, candidate.id orelse "", current.id orelse "") == .gt;
}

fn compareMessageAsc(_: void, left: sms_model.Message, right: sms_model.Message) bool {
    if (left.date != right.date) return left.date < right.date;
    const order = std.mem.order(u8, left.id orelse "", right.id orelse "");
    if (order != .eq) return order == .lt;
    return left.thread_id < right.thread_id;
}

fn compareThreadNewer(_: void, left: ThreadSummary, right: ThreadSummary) bool {
    if (left.latest.date != right.latest.date) return left.latest.date > right.latest.date;
    const order = std.mem.order(u8, left.latest.id orelse "", right.latest.id orelse "");
    if (order != .eq) return order == .gt;
    return left.thread_id > right.thread_id;
}

fn mimeForPath(path: []const u8) []const u8 {
    const extension = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(extension, ".jpg") or std.ascii.eqlIgnoreCase(extension, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(extension, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(extension, ".gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(extension, ".webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(extension, ".pdf")) return "application/pdf";
    if (std.ascii.eqlIgnoreCase(extension, ".txt")) return "text/plain";
    return "application/octet-stream";
}

pub const View = struct {
    service: *service_mod.KdeConnect,
    preferences: ?*Service = null,
    owner: ?service_mod.Owner = null,
    device_id: [38]u8 = @splat(0),
    device_id_len: usize = 0,
    window: ?*gtk.Window = null,
    root: *gtk.Box,
    heading_title: *gtk.Label,
    heading_subtitle: *gtk.Label,
    back_button: *gtk.Button,
    stack: *gtk.Stack,
    conversations_scroll: *gtk.ScrolledWindow,
    thread_scroll: *gtk.ScrolledWindow,
    status: *gtk.Label,
    threads: *gtk.Box,
    history: *gtk.Box,
    sim_selector: *gtk.DropDown,
    sim_names: *gtk.StringList,
    sim_ids: [max_sim_choices]?i64 = @splat(null),
    sim_count: usize = 0,
    recipient: *gtk.Entry,
    composer: *gtk.Entry,
    send_button: *gtk.Button,
    refresh_button: *gtk.Button,
    attach_button: *gtk.Button,
    load_older_button: *gtk.Button,
    attachment_row: *gtk.Box,
    attachment_label: *gtk.Label,
    page: Page = .conversations,
    selected_thread: ?i64 = null,
    selected_sub_id: ?i64 = null,
    device_name: [256]u8 = @splat(0),
    device_name_len: usize = 0,
    selected_address: [256]u8 = @splat(0),
    selected_address_len: usize = 0,
    loading_thread: bool = false,
    preserve_scroll: bool = false,
    last_history_thread: ?i64 = null,
    last_history_count: usize = 0,
    scroll_source: c_uint = 0,
    scroll_bottom: bool = false,
    scroll_restore: ?f64 = null,
    timer: c_uint = 0,
    status_text: [1024]u8 = @splat(0),
    thread_arena: std.heap.ArenaAllocator,
    history_arena: std.heap.ArenaAllocator,
    thread_connections: std.ArrayList(Connection) = .empty,
    history_connections: std.ArrayList(Connection) = .empty,
    sim_signal: c_ulong = 0,
    last_generation: u64 = std.math.maxInt(u64),
    built: bool = false,
    filling: bool = false,
    attachment_base64: ?[]u8 = null,
    attachment_name: ?[]u8 = null,
    attachment_mime: []const u8 = "application/octet-stream",
    attachment_size: usize = 0,
    picker: ?*gtk.FileChooserNative = null,

    fn setStatus(self: *View, message: []const u8) void {
        const length = @min(message.len, self.status_text.len - 1);
        @memcpy(self.status_text[0..length], message[0..length]);
        self.status_text[length] = 0;
        const z: [*:0]const u8 = @ptrCast(&self.status_text);
        self.status.setText(z);
    }

    fn deviceId(self: *const View) []const u8 {
        return self.device_id[0..self.device_id_len];
    }

    fn deviceName(self: *const View) []const u8 {
        return self.device_name[0..self.device_name_len];
    }

    fn selectedAddress(self: *const View) []const u8 {
        return self.selected_address[0..self.selected_address_len];
    }

    fn setSelectedAddress(self: *View, address: []const u8) void {
        const length = @min(address.len, self.selected_address.len);
        @memcpy(self.selected_address[0..length], address[0..length]);
        self.selected_address_len = length;
    }

    fn setLabelText(_: *View, label: *gtk.Label, text: []const u8) void {
        var buffer: [1024]u8 = undefined;
        const clipped = clipInto(buffer[0 .. buffer.len - 1], text);
        buffer[clipped.len] = 0;
        const z: [*:0]const u8 = @ptrCast(&buffer);
        label.setText(z);
    }

    fn updateHeader(self: *View) void {
        if (self.page == .thread) {
            const address = self.selectedAddress();
            const resolved = self.resolveName(address);
            const title = if (resolved.len != 0) resolved else if (address.len != 0) address else i18n.dtr("pearl", "Conversation");
            self.setLabelText(self.heading_title, title);
            const subtitle = if (resolved.len != 0 and address.len != 0 and !std.mem.eql(u8, resolved, address)) address else self.deviceName();
            self.setLabelText(self.heading_subtitle, subtitle);
        } else {
            self.heading_title.setText(i18n.dtr("pearl", "Messages"));
            self.setLabelText(self.heading_subtitle, self.deviceName());
        }
    }

    fn showPage(self: *View, page: Page) void {
        self.page = page;
        self.stack.setVisibleChildName(if (page == .thread) "thread" else "conversations");
        self.back_button.as(gtk.Widget).setVisible(@intFromBool(page == .thread));
        self.load_older_button.as(gtk.Widget).setVisible(@intFromBool(page == .thread));
        self.updateHeader();
    }

    fn validOwner(self: *View) ?service_mod.Owner {
        if (self.service.locked) return null;
        const owner = self.owner orelse return null;
        if (!self.service.interest.contains(owner)) return null;
        return owner;
    }

    fn resolveName(self: *View, address: []const u8) []const u8 {
        if (self.service.contactsFor(self.deviceId())) |cache| {
            if (cache.find(address)) |contact| {
                if (contact.nameSlice().len != 0) return contact.nameSlice();
            }
        }
        return address;
    }

    fn clipInto(buffer: []u8, input: []const u8) []const u8 {
        if (input.len <= buffer.len) {
            @memcpy(buffer[0..input.len], input);
            return buffer[0..input.len];
        }
        var end = buffer.len;
        while (end > 0 and (input[end] & 0xc0) == 0x80) end -= 1;
        @memcpy(buffer[0..end], input[0..end]);
        return buffer[0..end];
    }

    fn clearPendingAttachment(self: *View) void {
        if (self.attachment_base64) |bytes| a.free(bytes);
        if (self.attachment_name) |name| a.free(name);
        self.attachment_base64 = null;
        self.attachment_name = null;
        self.attachment_mime = "application/octet-stream";
        self.attachment_size = 0;
        self.attachment_label.setText("");
        self.attachment_row.as(gtk.Widget).setVisible(0);
    }

    fn clearThreads(self: *View) void {
        for (self.thread_connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        self.thread_connections.clearRetainingCapacity();
        while (self.threads.as(gtk.Widget).getFirstChild()) |child| self.threads.remove(child);
        self.thread_arena.deinit();
        self.thread_arena = .init(a);
    }

    fn clearHistory(self: *View) void {
        for (self.history_connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        self.history_connections.clearRetainingCapacity();
        while (self.history.as(gtk.Widget).getFirstChild()) |child| self.history.remove(child);
        self.history_arena.deinit();
        self.history_arena = .init(a);
    }

    fn requestHistory(self: *View, older: bool) void {
        const thread_id = self.selected_thread orelse return;
        var range_start: ?i64 = null;
        if (older) {
            if (self.service.smsThread(self.deviceId())) |thread| {
                var oldest: ?i64 = null;
                for (thread.messages.items) |message| {
                    if (message.thread_id != thread_id) continue;
                    if (oldest == null or message.date < oldest.?) oldest = message.date;
                }
                range_start = oldest;
            }
        }
        self.service.requestConversation(self.deviceId(), thread_id, range_start, 64) catch |err| {
            self.loading_thread = false;
            self.setStatus(kc.errorText(err));
        };
    }

    fn applySimSelection(self: *View) void {
        if (self.selected_sub_id) |selected| {
            var selected_index: ?usize = null;
            for (self.sim_ids[0..self.sim_count], 0..) |maybe, index| {
                if (maybe) |id| if (id == selected) {
                    selected_index = index;
                    break;
                };
            }
            if (selected_index) |index| {
                self.sim_selector.setSelected(@intCast(index));
            } else {
                self.selected_sub_id = null;
                self.sim_selector.setSelected(0);
            }
        } else self.sim_selector.setSelected(0);
    }

    fn selectThread(_: *gtk.Button, action: *ThreadAction) callconv(.c) void {
        const self = action.view;
        if (self.validOwner() == null) return;
        self.selected_thread = action.thread_id;
        self.selected_sub_id = action.sub_id;
        self.setSelectedAddress(action.address);
        self.loading_thread = true;
        const address_z = a.dupeSentinel(u8, action.address, 0) catch return;
        defer a.free(address_z);
        self.recipient.as(gtk.Editable).setText(address_z.ptr);
        self.filling = true;
        self.applySimSelection();
        self.filling = false;
        self.showPage(.thread);
        self.setStatus(i18n.dtr("pearl", "Loading messages"));
        self.requestHistory(false);
        self.updateHistory(true);
    }

    fn backClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        if (self.validOwner() == null) return;
        self.selected_thread = null;
        self.loading_thread = false;
        self.last_history_thread = null;
        self.last_history_count = 0;
        self.showPage(.conversations);
        self.clearHistory();
        self.service.requestConversations(self.deviceId()) catch |err| {
            self.setStatus(kc.errorText(err));
            return;
        };
        self.setStatus(i18n.dtr("pearl", "Refreshing conversations"));
    }

    fn simChanged(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (self.filling) return;
        if (self.validOwner() == null) return;
        const index: usize = @intCast(self.sim_selector.getSelected());
        if (index >= self.sim_count) return;
        self.selected_sub_id = self.sim_ids[index];
        if (self.selected_sub_id) |id| {
            var buffer: [64]u8 = undefined;
            self.setStatus(i18n.fmt(&buffer, "Sending with SIM {d}", .{id}));
        } else self.setStatus(i18n.dtr("pearl", "Sending with the default SIM"));
    }

    fn requestAttachmentClicked(_: *gtk.Button, action: *AttachmentAction) callconv(.c) void {
        const self = action.view;
        if (self.validOwner() == null) return;
        self.service.requestAttachment(self.deviceId(), action.part_id, action.unique_identifier) catch |err| {
            self.setStatus(kc.errorText(err));
            return;
        };
        self.setStatus(i18n.dtr("pearl", "Requested attachment from phone"));
    }

    fn sendClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        const owner = self.validOwner() orelse {
            self.setStatus(i18n.dtr("pearl", "Session is locked"));
            return;
        };
        const address = std.mem.span(self.recipient.as(gtk.Editable).getText());
        const body = std.mem.span(self.composer.as(gtk.Editable).getText());
        var outgoing: [1]sms_model.OutgoingAttachment = undefined;
        var attachments: []const sms_model.OutgoingAttachment = &.{};
        if (self.attachment_base64) |encoded| {
            outgoing[0] = .{
                .file_name = self.attachment_name orelse "attachment",
                .base64_encoded_file = encoded,
                .mime_type = self.attachment_mime,
            };
            attachments = outgoing[0..1];
        }
        if (address.len == 0 or (body.len == 0 and attachments.len == 0)) {
            self.setStatus(i18n.dtr("pearl", "Enter a recipient and message"));
            return;
        }
        const request = sms_model.SendRequest{
            .addresses = &.{address},
            .message_body = body,
            .attachments = attachments,
            .sub_id = self.selected_sub_id,
        };
        self.service.sendSms(owner, self.service.generation, self.deviceId(), request) catch |err| {
            self.setStatus(kc.errorText(err));
            return;
        };
        self.composer.as(gtk.Editable).setText("");
        self.clearPendingAttachment();
        self.setStatus(i18n.dtr("pearl", "Queued for the phone"));
        self.updateHistory(true);
    }

    fn refreshClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.service.requestConversations(self.deviceId()) catch |err| {
            self.setStatus(kc.errorText(err));
            return;
        };
        if (self.page == .thread and self.selected_thread != null) {
            self.loading_thread = true;
            self.setStatus(i18n.dtr("pearl", "Refreshing messages"));
            self.requestHistory(false);
            self.updateHistory(false);
        } else {
            self.setStatus(i18n.dtr("pearl", "Refreshing conversations"));
            _ = self.update();
        }
    }

    fn loadOlderClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        if (self.validOwner() == null) return;
        if (self.selected_thread == null) {
            self.setStatus(i18n.dtr("pearl", "Select a conversation first"));
            return;
        }
        self.preserve_scroll = true;
        self.requestHistory(true);
        self.setStatus(i18n.dtr("pearl", "Requested older messages"));
    }

    fn attachClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        if (self.validOwner() == null or self.picker != null) return;
        const root_widget = self.root.as(gtk.Widget).getRoot() orelse return;
        const parent = object.ext.cast(gtk.Window, root_widget) orelse return;
        const picker = gtk.FileChooserNative.new(i18n.dtr("pearl", "Choose an attachment"), parent, .open, i18n.dtr("pearl", "Attach"), i18n.dtr("pearl", "Cancel"));
        self.picker = picker;
        _ = gtk.NativeDialog.signals.response.connect(picker.as(gtk.NativeDialog), *View, picked, self, .{});
        picker.as(gtk.NativeDialog).show();
    }

    fn picked(_: *gtk.NativeDialog, response: c_int, self: *View) callconv(.c) void {
        const picker = self.picker orelse return;
        self.picker = null;
        defer {
            picker.as(gtk.NativeDialog).destroy();
            picker.unref();
        }
        if (response != @backingInt(gtk.ResponseType.accept) or self.validOwner() == null) return;
        const file = picker.as(gtk.FileChooser).getFile() orelse return;
        defer file.unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        const path_slice = std.mem.span(path);
        const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0));
        if (fd < 0) {
            self.setStatus(i18n.dtr("pearl", "Cannot open attachment"));
            return;
        }
        defer _ = std.c.close(fd);
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(a);
        var buffer: [4096]u8 = undefined;
        while (true) {
            const count = std.c.read(fd, &buffer, buffer.len);
            if (count < 0) {
                self.setStatus(i18n.dtr("pearl", "Cannot read attachment"));
                return;
            }
            if (count == 0) break;
            if (data.items.len + @as(usize, @intCast(count)) > max_attachment_bytes) {
                self.setStatus(i18n.dtr("pearl", "Attachment exceeds the 128 KiB limit"));
                return;
            }
            data.appendSlice(a, buffer[0..@intCast(count)]) catch {
                self.setStatus(i18n.dtr("pearl", "Attachment too large"));
                return;
            };
        }
        if (data.items.len == 0) {
            self.setStatus(i18n.dtr("pearl", "Attachment is empty"));
            return;
        }
        const encoded_len = std.base64.standard.Encoder.calcSize(data.items.len);
        const encoded = a.alloc(u8, encoded_len) catch return;
        _ = std.base64.standard.Encoder.encode(encoded, data.items);
        const name = a.dupe(u8, std.fs.path.basename(path_slice)) catch {
            a.free(encoded);
            return;
        };
        self.clearPendingAttachment();
        self.attachment_base64 = encoded;
        self.attachment_name = name;
        self.attachment_mime = mimeForPath(path_slice);
        self.attachment_size = data.items.len;
        var label_buffer: [320]u8 = undefined;
        const label_text = i18n.fmt(&label_buffer, "Attached: {s} ({d} bytes)", .{ clipInto(&buffer, name), data.items.len });
        self.attachment_label.setText(label_text);
        self.attachment_row.as(gtk.Widget).setVisible(1);
        self.setStatus(i18n.dtr("pearl", "Attachment selected"));
    }

    fn updateHistory(self: *View, force_bottom: bool) void {
        const preserve = self.preserve_scroll;
        self.preserve_scroll = false;
        const previous_scroll = if (preserve) self.thread_scroll.getVadjustment().getValue() else 0;
        self.clearHistory();
        const selected = self.selected_thread orelse {
            self.history.append(w.label(i18n.dtr("pearl", "Select a conversation"), "pearl-secondary").as(gtk.Widget));
            self.load_older_button.as(gtk.Widget).setSensitive(0);
            self.last_history_thread = null;
            self.last_history_count = 0;
            return;
        };
        var ordered: std.ArrayList(sms_model.Message) = .empty;
        defer ordered.deinit(a);
        if (self.service.smsThread(self.deviceId())) |thread| {
            for (thread.messages.items) |message| {
                if (message.thread_id != selected) continue;
                ordered.append(a, message) catch continue;
            }
        }
        std.mem.sort(sms_model.Message, ordered.items, {}, compareMessageAsc);
        const total = ordered.items.len;
        const start = if (total > 128) total - 128 else 0;
        for (ordered.items[start..]) |message| {
            var body_buffer: [1024]u8 = undefined;
            const body = clipInto(&body_buffer, message.body);
            const address = if (message.addresses.len != 0) message.addresses[0].address else "";
            const resolved = self.resolveName(address);
            const name = if (resolved.len != 0) resolved else i18n.dtr("pearl", "Unknown");
            const direction = if (message.message_type == 2) i18n.dtr("pearl", "Sent") else if (message.message_type == 1) i18n.dtr("pearl", "Received") else i18n.dtr("pearl", "Message");
            const row = w.column(4);
            row.as(gtk.Widget).addCssClass("settings-form-row");
            const header = w.row(8);
            var header_buffer: [1400]u8 = undefined;
            const header_text = i18n.fmt(&header_buffer, "{s} · {s}", .{ direction, name });
            const title = w.label(header_text, "settings-row-title");
            title.as(gtk.Widget).setHexpand(1);
            header.append(title.as(gtk.Widget));
            if (!message.read and message.message_type != 2) header.append(w.label(i18n.dtr("pearl", "Unread"), "pearl-badge").as(gtk.Widget));
            row.append(header.as(gtk.Widget));
            if (body.len != 0) {
                const body_copy = self.history_arena.allocator().dupeSentinel(u8, body, 0) catch continue;
                row.append(w.label(body_copy, null).as(gtk.Widget));
            }
            if (message.attachments.len != 0) {
                const actions = w.actionFlow(3);
                for (message.attachments) |attachment| {
                    if (attachment.mime_type.len == 0) continue;
                    var mime_buffer: [128]u8 = undefined;
                    var label_buffer: [320]u8 = undefined;
                    const label_text = i18n.fmt(&label_buffer, "Download {s}", .{clipInto(&mime_buffer, attachment.mime_type)});
                    const label_z = self.history_arena.allocator().dupeSentinel(u8, label_text, 0) catch continue;
                    const button = w.wrappingButton(label_z);
                    w.name(button.as(gtk.Widget), label_z);
                    const action = self.history_arena.allocator().create(AttachmentAction) catch continue;
                    action.* = .{
                        .view = self,
                        .part_id = attachment.part_id,
                        .unique_identifier = self.history_arena.allocator().dupe(u8, attachment.unique_identifier) catch continue,
                    };
                    const connection = gtk.Button.signals.clicked.connect(button, *AttachmentAction, requestAttachmentClicked, action, .{});
                    self.history_connections.append(a, .{ .obj = button.as(object.Object), .id = connection }) catch continue;
                    actions.insert(button.as(gtk.Widget), -1);
                }
                row.append(actions.as(gtk.Widget));
            }
            self.history.append(row.as(gtk.Widget));
        }
        if (total == 0) {
            const empty = if (self.loading_thread)
                i18n.dtr("pearl", "Loading messages…")
            else if (self.service.smsRejected(self.deviceId()) != 0)
                i18n.dtr("pearl", "Some messages could not be read")
            else
                i18n.dtr("pearl", "No messages");
            self.history.append(w.label(empty, "pearl-secondary").as(gtk.Widget));
        }
        for (self.service.attachmentsFor(self.deviceId())) |attachment| {
            var name_buffer: [256]u8 = undefined;
            const file_name = clipInto(&name_buffer, attachment.file_name);
            var detail_buffer: [512]u8 = undefined;
            const detail = i18n.fmt(&detail_buffer, "{s} ({d} bytes)", .{ file_name, attachment.bytes.len });
            const detail_z = self.history_arena.allocator().dupeSentinel(u8, detail, 0) catch continue;
            const row = w.column(2);
            row.as(gtk.Widget).addCssClass("settings-form-row");
            row.append(w.label(i18n.dtr("pearl", "Received attachment"), "settings-row-title").as(gtk.Widget));
            row.append(w.label(detail_z, "pearl-secondary").as(gtk.Widget));
            self.history.append(row.as(gtk.Widget));
        }
        self.load_older_button.as(gtk.Widget).setSensitive(if (self.page == .thread and total != 0) 1 else 0);
        const count_changed = self.last_history_thread != selected or self.last_history_count != total;
        self.last_history_thread = selected;
        self.last_history_count = total;
        if (self.page == .thread) {
            if (preserve) self.requestScrollRestore(previous_scroll) else if (force_bottom or count_changed) self.requestScrollBottom();
        }
    }

    pub fn update(self: *View) bool {
        if (self.validOwner() == null) {
            self.setStatus(i18n.dtr("pearl", "Session is locked"));
            self.send_button.as(gtk.Widget).setSensitive(0);
            self.attach_button.as(gtk.Widget).setSensitive(0);
            self.refresh_button.as(gtk.Widget).setSensitive(0);
            self.load_older_button.as(gtk.Widget).setSensitive(0);
            self.recipient.as(gtk.Widget).setSensitive(0);
            self.composer.as(gtk.Widget).setSensitive(0);
            self.sim_selector.as(gtk.Widget).setSensitive(0);
            self.built = false;
            return false;
        }
        self.send_button.as(gtk.Widget).setSensitive(1);
        self.attach_button.as(gtk.Widget).setSensitive(1);
        self.refresh_button.as(gtk.Widget).setSensitive(1);
        self.recipient.as(gtk.Widget).setSensitive(1);
        self.composer.as(gtk.Widget).setSensitive(1);
        self.sim_selector.as(gtk.Widget).setSensitive(1);
        if (self.built and self.last_generation == self.service.generation) return true;
        const generation_changed = self.built;
        self.last_generation = self.service.generation;
        self.built = true;
        if (generation_changed) self.loading_thread = false;
        self.filling = true;
        defer self.filling = false;
        const thread = self.service.smsThread(self.deviceId());
        self.clearThreads();
        self.sim_names.splice(0, self.sim_names.as(gio.ListModel).getNItems(), null);
        self.sim_ids[0] = null;
        self.sim_count = 1;
        self.sim_names.append(i18n.dtr("pearl", "Default SIM"));
        if (thread) |messages| {
            var seen_sims: [16]i64 = undefined;
            var seen_sim_count: usize = 0;
            for (messages.messages.items) |message| {
                const sub_id = message.sub_id orelse continue;
                var known = false;
                for (seen_sims[0..seen_sim_count]) |value| if (value == sub_id) {
                    known = true;
                    break;
                };
                if (known or seen_sim_count >= seen_sims.len or self.sim_count >= self.sim_ids.len) continue;
                seen_sims[seen_sim_count] = sub_id;
                seen_sim_count += 1;
                self.sim_ids[self.sim_count] = sub_id;
                self.sim_count += 1;
                var label_buffer: [64]u8 = undefined;
                self.sim_names.append(i18n.fmt(&label_buffer, "SIM {d}", .{sub_id}));
            }
            self.applySimSelection();
            var seen: [max_thread_buttons]i64 = undefined;
            var seen_count: usize = 0;
            for (messages.messages.items) |message| {
                var known = false;
                for (seen[0..seen_count]) |value| if (value == message.thread_id) {
                    known = true;
                    break;
                };
                if (known or seen_count >= seen.len) continue;
                seen[seen_count] = message.thread_id;
                seen_count += 1;
            }
            var summaries: [max_thread_buttons]ThreadSummary = undefined;
            var summary_count: usize = 0;
            for (seen[0..seen_count]) |thread_id| {
                var latest: ?sms_model.Message = null;
                var unread: usize = 0;
                for (messages.messages.items) |candidate| {
                    if (candidate.thread_id != thread_id) continue;
                    if (latest == null or newerMessage(candidate, latest.?)) latest = candidate;
                    if (!candidate.read and candidate.message_type != 2) unread += 1;
                }
                const last = latest orelse continue;
                summaries[summary_count] = .{ .thread_id = thread_id, .latest = last, .unread = unread };
                summary_count += 1;
            }
            std.mem.sort(ThreadSummary, summaries[0..summary_count], {}, compareThreadNewer);
            for (summaries[0..summary_count]) |summary| {
                const latest = summary.latest;
                const address = if (latest.addresses.len != 0) latest.addresses[0].address else "";
                const resolved = self.resolveName(address);
                const display_name = if (resolved.len != 0) resolved else i18n.dtr("pearl", "Unknown");
                var body_buffer: [256]u8 = undefined;
                const body = clipInto(&body_buffer, latest.body);
                var preview_buffer: [400]u8 = undefined;
                const preview = if (summary.unread != 0)
                    i18n.fmt(&preview_buffer, "{d} unread · {s}", .{ summary.unread, body })
                else if (body.len != 0)
                    i18n.fmt(&preview_buffer, "{s}", .{body})
                else
                    i18n.dtr("pearl", "No messages");
                const title_z = self.thread_arena.allocator().dupeSentinel(u8, display_name, 0) catch continue;
                const preview_z = self.thread_arena.allocator().dupeSentinel(u8, preview, 0) catch continue;
                const button = gtk.Button.new();
                const content = w.row(12);
                const glyph = w.icon("pearl-link-chat-symbolic");
                glyph.setPixelSize(18);
                glyph.as(gtk.Widget).setValign(.center);
                content.append(glyph.as(gtk.Widget));
                const labels = w.column(2);
                labels.as(gtk.Widget).setHexpand(1);
                const title_label = w.label(title_z, "settings-row-title");
                title_label.setWrap(0);
                title_label.setEllipsize(.end);
                labels.append(title_label.as(gtk.Widget));
                const preview_label = w.label(preview_z, "pearl-secondary");
                preview_label.setWrap(0);
                preview_label.setEllipsize(.end);
                labels.append(preview_label.as(gtk.Widget));
                content.append(labels.as(gtk.Widget));
                button.setChild(content.as(gtk.Widget));
                button.as(gtk.Widget).addCssClass("pearl-menu-item");
                button.as(gtk.Widget).setHexpand(1);
                var accessible_buffer: [640]u8 = undefined;
                w.name(button.as(gtk.Widget), i18n.fmt(&accessible_buffer, "{s}: {s}", .{ title_z, preview_z }));
                const holder = w.row(0);
                holder.as(gtk.Widget).addCssClass("settings-form-row");
                holder.append(button.as(gtk.Widget));
                const action = self.thread_arena.allocator().create(ThreadAction) catch continue;
                action.* = .{
                    .view = self,
                    .thread_id = summary.thread_id,
                    .address = self.thread_arena.allocator().dupe(u8, address) catch continue,
                    .sub_id = latest.sub_id,
                };
                const connection = gtk.Button.signals.clicked.connect(button, *ThreadAction, selectThread, action, .{});
                self.thread_connections.append(a, .{ .obj = button.as(object.Object), .id = connection }) catch continue;
                self.threads.append(holder.as(gtk.Widget));
            }
        } else {
            self.selected_sub_id = null;
            self.applySimSelection();
        }
        if (self.threads.as(gtk.Widget).getFirstChild() == null) {
            self.threads.append(w.label(i18n.dtr("pearl", "No conversations"), "pearl-secondary").as(gtk.Widget));
            if (self.service.smsRejected(self.deviceId()) != 0) {
                self.threads.append(w.label(i18n.dtr("pearl", "Some messages could not be read"), "pearl-secondary").as(gtk.Widget));
            }
        }
        self.updateHeader();
        self.updateHistory(false);
        return true;
    }

    fn requestScrollBottom(self: *View) void {
        self.scroll_bottom = true;
        self.scroll_restore = null;
        if (self.scroll_source == 0) self.scroll_source = glib.idleAdd(scrollIdle, self);
    }

    fn requestScrollRestore(self: *View, value: f64) void {
        self.scroll_restore = value;
        self.scroll_bottom = false;
        if (self.scroll_source == 0) self.scroll_source = glib.idleAdd(scrollIdle, self);
    }

    fn scrollIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *View = @ptrCast(@alignCast(data.?));
        self.scroll_source = 0;
        if (self.window == null) return 0;
        const adjustment = self.thread_scroll.getVadjustment();
        if (self.scroll_restore) |value| {
            self.scroll_restore = null;
            adjustment.setValue(@max(0, value));
        } else if (self.scroll_bottom) {
            self.scroll_bottom = false;
            adjustment.setValue(@max(0, adjustment.getUpper() - adjustment.getPageSize()));
        }
        return 0;
    }

    fn closeRequested(_: *gtk.Window, self: *View) callconv(.c) c_int {
        self.close();
        return 1;
    }

    fn timerTick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *View = @ptrCast(@alignCast(data.?));
        if (self.update()) return 1;
        self.close();
        return 0;
    }

    pub fn open(service: *service_mod.KdeConnect, preferences: ?*Service, device_id: []const u8, device_name: []const u8) !*View {
        if (device_id.len == 0 or device_id.len > 38) return error.InvalidDevice;
        const owner = try service.acquireView();
        const self = try a.create(View);
        errdefer a.destroy(self);
        const window = gtk.Window.new();
        errdefer {
            window.destroy();
            window.unref();
            service.releaseView(owner);
        }

        const root = w.column(0);
        @import("libpearl").scope(window.as(gtk.Widget), &.{ "pearl-dark", "settings-window" });
        if (preferences) |prefs| prefs.style(window.as(gtk.Widget), root.as(gtk.Widget));

        const header = w.row(16);
        header.as(gtk.Widget).addCssClass("settings-page-header");
        const back_button = w.iconButton(w.backIcon(i18n.rtl()), i18n.dtr("pearl", "Back"));
        back_button.as(gtk.Widget).setValign(.center);
        back_button.as(gtk.Widget).setVisible(0);
        header.append(back_button.as(gtk.Widget));
        const heading = w.column(4);
        heading.as(gtk.Widget).setHexpand(1);
        heading.as(gtk.Widget).setValign(.center);
        const title = w.label(i18n.dtr("pearl", "Messages"), "settings-heading");
        title.as(object.Object).set("accessible-role", @backingInt(gtk.AccessibleRole.heading), @as(?[*:0]const u8, null));
        title.as(gtk.Accessible).updateProperty(.level, @as(c_int, 1), @as(c_int, -1));
        heading.append(title.as(gtk.Widget));
        const device_label = if (device_name.len != 0) device_name else i18n.dtr("pearl", "Device");
        var subtitle_buffer: [320]u8 = undefined;
        const subtitle = std.mem.printSentinel(&subtitle_buffer, "{s}", .{device_label}, 0) catch i18n.dtr("pearl", "Device");
        const subtitle_label = w.label(subtitle, "pearl-secondary");
        heading.append(subtitle_label.as(gtk.Widget));
        header.append(heading.as(gtk.Widget));
        const refresh_button = w.iconButton("pearl-view-refresh-symbolic", i18n.dtr("pearl", "Refresh conversations"));
        refresh_button.as(gtk.Widget).setValign(.center);
        header.append(refresh_button.as(gtk.Widget));
        root.append(header.as(gtk.Widget));

        const stack = gtk.Stack.new();
        stack.setHhomogeneous(0);
        stack.setVhomogeneous(0);
        stack.as(gtk.Widget).setVexpand(1);
        stack.as(gtk.Widget).setHexpand(1);

        const conversations_scroll = gtk.ScrolledWindow.new();
        conversations_scroll.setPolicy(.never, .automatic);
        conversations_scroll.as(gtk.Widget).setVexpand(1);
        conversations_scroll.as(gtk.Widget).setHexpand(1);
        const conversations_body = w.column(16);
        conversations_body.as(gtk.Widget).addCssClass("settings-body");
        const threads = kc.group(conversations_body, i18n.dtr("pearl", "Conversations"));
        conversations_scroll.setChild(conversations_body.as(gtk.Widget));
        _ = stack.addNamed(conversations_scroll.as(gtk.Widget), "conversations");

        const thread_scroll = gtk.ScrolledWindow.new();
        thread_scroll.setPolicy(.never, .automatic);
        thread_scroll.as(gtk.Widget).setVexpand(1);
        thread_scroll.as(gtk.Widget).setHexpand(1);
        const thread_body = w.column(16);
        thread_body.as(gtk.Widget).addCssClass("settings-body");
        const history = kc.group(thread_body, i18n.dtr("pearl", "Messages"));
        thread_scroll.setChild(thread_body.as(gtk.Widget));
        _ = stack.addNamed(thread_scroll.as(gtk.Widget), "thread");
        root.append(stack.as(gtk.Widget));

        const composer_host = w.column(0);
        composer_host.as(gtk.Widget).setMarginStart(30);
        composer_host.as(gtk.Widget).setMarginEnd(30);
        composer_host.as(gtk.Widget).setMarginBottom(8);
        const composer_card = kc.group(composer_host, i18n.dtr("pearl", "New message"));
        const names = gtk.StringList.new(null);
        const sim_selector = gtk.DropDown.new(names.as(gio.ListModel), null);
        _ = kc.formRow(composer_card, i18n.dtr("pearl", "SIM"), null, sim_selector.as(gtk.Widget));
        const recipient = gtk.Entry.new();
        recipient.setPlaceholderText(i18n.dtr("pearl", "Phone number or contact"));
        recipient.as(gtk.Widget).setHexpand(1);
        _ = kc.fieldRow(composer_card, i18n.dtr("pearl", "Recipient"), null, recipient.as(gtk.Widget));
        const composer = gtk.Entry.new();
        composer.setPlaceholderText(i18n.dtr("pearl", "Message"));
        composer.as(gtk.Widget).setHexpand(1);
        _ = kc.fieldRow(composer_card, i18n.dtr("pearl", "Message"), null, composer.as(gtk.Widget));
        const attachment_row = w.row(12);
        attachment_row.as(gtk.Widget).addCssClass("settings-form-row");
        attachment_row.as(gtk.Widget).setVisible(0);
        const attachment_label = w.label("", "pearl-secondary");
        attachment_label.as(gtk.Widget).setHexpand(1);
        attachment_row.append(attachment_label.as(gtk.Widget));
        composer_card.append(attachment_row.as(gtk.Widget));
        root.append(composer_host.as(gtk.Widget));

        const footer = w.column(8);
        footer.as(gtk.Widget).addCssClass("settings-footer");
        const footer_line = w.row(16);
        footer_line.as(gtk.Widget).addCssClass("settings-footer-line");
        const status = w.label("", "pearl-secondary");
        status.setWrap(1);
        status.as(gtk.Widget).setHexpand(1);
        status.as(gtk.Widget).setValign(.center);
        footer_line.append(status.as(gtk.Widget));
        const actions = w.row(8);
        actions.as(gtk.Widget).setValign(.center);
        actions.as(gtk.Widget).setHalign(.end);
        const load_older_button = w.wrappingButton(i18n.dtr("pearl", "Load older"));
        const attach_button = w.wrappingButton(i18n.dtr("pearl", "Attach"));
        const send_button = w.wrappingButton(i18n.dtr("pearl", "Send"));
        send_button.as(gtk.Widget).addCssClass("pearl-primary");
        for ([_]*gtk.Button{ load_older_button, attach_button, send_button }) |button| button.as(gtk.Widget).setValign(.center);
        actions.append(load_older_button.as(gtk.Widget));
        actions.append(attach_button.as(gtk.Widget));
        actions.append(send_button.as(gtk.Widget));
        footer_line.append(actions.as(gtk.Widget));
        footer.append(footer_line.as(gtk.Widget));
        root.append(footer.as(gtk.Widget));

        self.* = .{
            .service = service,
            .preferences = preferences,
            .owner = owner,
            .window = window,
            .root = root,
            .heading_title = title,
            .heading_subtitle = subtitle_label,
            .back_button = back_button,
            .stack = stack,
            .conversations_scroll = conversations_scroll,
            .thread_scroll = thread_scroll,
            .status = status,
            .threads = threads,
            .history = history,
            .sim_selector = sim_selector,
            .sim_names = names,
            .recipient = recipient,
            .composer = composer,
            .send_button = send_button,
            .refresh_button = refresh_button,
            .attach_button = attach_button,
            .load_older_button = load_older_button,
            .attachment_row = attachment_row,
            .attachment_label = attachment_label,
            .thread_arena = .init(a),
            .history_arena = .init(a),
        };
        @memcpy(self.device_id[0..device_id.len], device_id);
        self.device_id_len = device_id.len;
        const stored_name_len = @min(device_label.len, self.device_name.len);
        @memcpy(self.device_name[0..stored_name_len], device_label[0..stored_name_len]);
        self.device_name_len = stored_name_len;
        self.sim_signal = object.Object.signals.notify.connect(sim_selector.as(object.Object), *View, simChanged, self, .{ .detail = "selected" });
        w.name(recipient.as(gtk.Widget), i18n.dtr("pearl", "Recipient number"));
        w.name(composer.as(gtk.Widget), i18n.dtr("pearl", "Message"));
        w.name(send_button.as(gtk.Widget), i18n.dtr("pearl", "Send message"));
        w.name(attach_button.as(gtk.Widget), i18n.dtr("pearl", "Attach a file"));
        w.name(load_older_button.as(gtk.Widget), i18n.dtr("pearl", "Load older messages"));
        _ = gtk.Button.signals.clicked.connect(send_button, *View, sendClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(refresh_button, *View, refreshClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(back_button, *View, backClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(attach_button, *View, attachClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(load_older_button, *View, loadOlderClicked, self, .{});
        _ = gtk.Window.signals.close_request.connect(window, *View, closeRequested, self, .{});
        load_older_button.as(gtk.Widget).setSensitive(0);
        self.showPage(.conversations);
        var title_buffer: [320]u8 = undefined;
        window.setTitle(i18n.fmt(&title_buffer, "Messages · {s}", .{if (device_name.len != 0) device_name else i18n.dtr("pearl", "Device")}));
        window.setDefaultSize(720, 640);
        window.setChild(root.as(gtk.Widget));
        window.present();
        service.requestConversations(device_id) catch |err| self.setStatus(kc.errorText(err));
        _ = self.update();
        self.timer = glib.timeoutAddSeconds(1, timerTick, self);
        return self;
    }

    pub fn close(self: *View) void {
        if (self.timer != 0) {
            _ = glib.Source.remove(self.timer);
            self.timer = 0;
        }
        if (self.scroll_source != 0) {
            _ = glib.Source.remove(self.scroll_source);
            self.scroll_source = 0;
        }
        if (self.picker) |picker| {
            self.picker = null;
            picker.as(gtk.NativeDialog).destroy();
            picker.unref();
        }
        self.composer.as(gtk.Editable).setText("");
        self.clearPendingAttachment();
        const window = self.window orelse return;
        self.window = null;
        if (self.sim_signal != 0) object.signalHandlerDisconnect(self.sim_selector.as(object.Object), self.sim_signal);
        for (self.thread_connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        for (self.history_connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        self.thread_connections.deinit(a);
        self.history_connections.deinit(a);
        self.thread_arena.deinit();
        self.history_arena.deinit();
        if (self.owner) |owner| self.service.releaseView(owner);
        self.owner = null;
        window.destroy();
        window.unref();
        a.destroy(self);
    }
};
