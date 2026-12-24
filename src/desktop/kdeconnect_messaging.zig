//! Per-device SMS/MMS window backed by the shell KDE Connect service.
//! Message bodies stay in the bounded in-memory cache and are never logged.
const std = @import("std");
const glib = @import("glib2");
const gtk = @import("gtk4");
const object = @import("gobject2");
const w = @import("libpearl").widgets;
const service_mod = @import("../services/kdeconnect.zig");
const sms_model = @import("../kdeconnect/sms_model.zig");
const a = std.heap.c_allocator;

const Connection = struct { obj: *object.Object, id: c_ulong };
const ThreadAction = struct { view: *View, thread_id: i64, address: []u8, sub_id: ?i64 };
const SimAction = struct { view: *View, sub_id: ?i64 };
const AttachmentAction = struct { view: *View, part_id: i64, unique_identifier: []u8 };
const max_thread_buttons = 32;
const max_attachment_bytes = 128 * 1024;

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
    owner: ?service_mod.Owner = null,
    device_id: [38]u8 = @splat(0),
    device_id_len: usize = 0,
    window: ?*gtk.Window = null,
    root: *gtk.Box,
    status: *gtk.Label,
    threads: *gtk.Box,
    history: *gtk.Box,
    sim_row: *gtk.Box,
    recipient: *gtk.Entry,
    composer: *gtk.Entry,
    send_button: *gtk.Button,
    refresh_button: *gtk.Button,
    attach_button: *gtk.Button,
    load_older_button: *gtk.Button,
    attachment_label: *gtk.Label,
    selected_thread: ?i64 = null,
    selected_sub_id: ?i64 = null,
    timer: c_uint = 0,
    status_text: [1024]u8 = @splat(0),
    thread_arena: std.heap.ArenaAllocator,
    history_arena: std.heap.ArenaAllocator,
    sim_arena: std.heap.ArenaAllocator,
    thread_connections: std.ArrayList(Connection) = .empty,
    history_connections: std.ArrayList(Connection) = .empty,
    sim_connections: std.ArrayList(Connection) = .empty,
    last_generation: u64 = std.math.maxInt(u64),
    built: bool = false,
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
    }

    fn clearThreads(self: *View) void {
        for (self.thread_connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        self.thread_connections.clearRetainingCapacity();
        while (self.threads.as(gtk.Widget).getFirstChild()) |child| self.threads.remove(child);
        self.thread_arena.deinit();
        self.thread_arena = .init(a);
    }

    fn clearSims(self: *View) void {
        for (self.sim_connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        self.sim_connections.clearRetainingCapacity();
        while (self.sim_row.as(gtk.Widget).getFirstChild()) |child| self.sim_row.remove(child);
        self.sim_arena.deinit();
        self.sim_arena = .init(a);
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
            self.setStatus(@errorName(err));
        };
    }

    fn selectThread(_: *gtk.Button, action: *ThreadAction) callconv(.c) void {
        const self = action.view;
        if (self.validOwner() == null) return;
        self.selected_thread = action.thread_id;
        self.selected_sub_id = action.sub_id;
        const address_z = a.dupeSentinel(u8, action.address, 0) catch return;
        defer a.free(address_z);
        self.recipient.as(gtk.Editable).setText(address_z.ptr);
        self.requestHistory(false);
        self.updateHistory();
    }

    fn selectSim(_: *gtk.Button, action: *SimAction) callconv(.c) void {
        const self = action.view;
        if (self.validOwner() == null) return;
        self.selected_sub_id = action.sub_id;
        if (action.sub_id) |id| {
            var buffer: [64]u8 = undefined;
            self.setStatus(std.fmt.bufPrint(&buffer, "Sending with SIM {d}", .{id}) catch "SIM selected");
        } else self.setStatus("Sending with the default SIM");
    }

    fn requestAttachmentClicked(_: *gtk.Button, action: *AttachmentAction) callconv(.c) void {
        const self = action.view;
        if (self.validOwner() == null) return;
        self.service.requestAttachment(self.deviceId(), action.part_id, action.unique_identifier) catch |err| {
            self.setStatus(@errorName(err));
            return;
        };
        self.setStatus("Requested attachment from phone");
    }

    fn sendClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        const owner = self.validOwner() orelse {
            self.setStatus("Session is locked");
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
            self.setStatus("Enter a recipient and message");
            return;
        }
        const request = sms_model.SendRequest{
            .addresses = &.{address},
            .message_body = body,
            .attachments = attachments,
            .sub_id = self.selected_sub_id,
        };
        self.service.sendSms(owner, self.service.generation, self.deviceId(), request) catch |err| {
            self.setStatus(@errorName(err));
            return;
        };
        self.composer.as(gtk.Editable).setText("");
        self.clearPendingAttachment();
        self.setStatus("Queued for the phone");
        self.updateHistory();
    }

    fn refreshClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.service.requestConversations(self.deviceId()) catch |err| {
            self.setStatus(@errorName(err));
            return;
        };
        self.requestHistory(false);
        self.setStatus("Refreshing conversations");
        _ = self.update();
    }

    fn loadOlderClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        if (self.validOwner() == null) return;
        if (self.selected_thread == null) {
            self.setStatus("Select a conversation first");
            return;
        }
        self.requestHistory(true);
        self.setStatus("Requested older messages");
    }

    fn attachClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        if (self.validOwner() == null or self.picker != null) return;
        const root_widget = self.root.as(gtk.Widget).getRoot() orelse return;
        const parent = object.ext.cast(gtk.Window, root_widget) orelse return;
        const picker = gtk.FileChooserNative.new(@import("i18n").dtr("pearl", "Choose an attachment"), parent, .open, @import("i18n").dtr("pearl", "Attach"), @import("i18n").dtr("pearl", "Cancel"));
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
            self.setStatus("Cannot open attachment");
            return;
        }
        defer _ = std.c.close(fd);
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(a);
        var buffer: [4096]u8 = undefined;
        while (true) {
            const count = std.c.read(fd, &buffer, buffer.len);
            if (count < 0) {
                self.setStatus("Cannot read attachment");
                return;
            }
            if (count == 0) break;
            if (data.items.len + @as(usize, @intCast(count)) > max_attachment_bytes) {
                self.setStatus("Attachment exceeds the 128 KiB limit");
                return;
            }
            data.appendSlice(a, buffer[0..@intCast(count)]) catch {
                self.setStatus("Attachment too large");
                return;
            };
        }
        if (data.items.len == 0) {
            self.setStatus("Attachment is empty");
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
        const label_z = std.fmt.allocPrintSentinel(a, "Attached: {s} ({d} bytes)", .{ name, data.items.len }, 0) catch null;
        if (label_z) |text| {
            defer a.free(text);
            self.attachment_label.setText(text);
        }
        self.setStatus("Attachment selected");
    }

    fn updateHistory(self: *View) void {
        self.clearHistory();
        const thread = self.service.smsThread(self.deviceId()) orelse {
            self.history.append(w.label("No messages", "pearl-secondary").as(gtk.Widget));
            self.load_older_button.as(gtk.Widget).setSensitive(0);
            return;
        };
        var count: usize = 0;
        var has_message = false;
        for (thread.messages.items) |message| {
            if (self.selected_thread) |selected| if (message.thread_id != selected) continue;
            has_message = true;
            if (count >= 128) continue;
            count += 1;
            var body_buffer: [1024]u8 = undefined;
            const body = clipInto(&body_buffer, message.body);
            const address = if (message.addresses.len != 0) message.addresses[0].address else "";
            const name = self.resolveName(address);
            var line_buffer: [1400]u8 = undefined;
            const direction = if (message.message_type == 2) "Sent" else if (message.message_type == 1) "Received" else "Message";
            const line = std.fmt.bufPrint(&line_buffer, "{s} · {s}: {s}{s}{s}", .{
                direction,
                name,
                body,
                if (message.attachments.len != 0) "  [attachment]" else "",
                if (message.read) "" else "  (unread)",
            }) catch continue;
            const copy = self.history_arena.allocator().dupeSentinel(u8, line, 0) catch continue;
            self.history.append(w.label(copy, "pearl-secondary").as(gtk.Widget));
            for (message.attachments) |attachment| {
                if (attachment.mime_type.len == 0) continue;
                var label_buffer: [320]u8 = undefined;
                const label_text = std.fmt.bufPrint(&label_buffer, "Download {s}", .{clipInto(&body_buffer, attachment.mime_type)}) catch "Download attachment";
                const label_z = self.history_arena.allocator().dupeSentinel(u8, label_text, 0) catch continue;
                const button = gtk.Button.newWithLabel(label_z);
                w.name(button.as(gtk.Widget), label_z);
                const action = self.history_arena.allocator().create(AttachmentAction) catch continue;
                action.* = .{
                    .view = self,
                    .part_id = attachment.part_id,
                    .unique_identifier = self.history_arena.allocator().dupe(u8, attachment.unique_identifier) catch continue,
                };
                const connection = gtk.Button.signals.clicked.connect(button, *AttachmentAction, requestAttachmentClicked, action, .{});
                self.history_connections.append(a, .{ .obj = button.as(object.Object), .id = connection }) catch continue;
                self.history.append(button.as(gtk.Widget));
            }
        }
        if (!has_message) self.history.append(w.label("No messages", "pearl-secondary").as(gtk.Widget));
        for (self.service.attachmentsFor(self.deviceId())) |attachment| {
            var label_buffer: [512]u8 = undefined;
            var name_buffer: [256]u8 = undefined;
            const label_text = std.fmt.bufPrint(&label_buffer, "Received attachment: {s} ({d} bytes)", .{ clipInto(&name_buffer, attachment.file_name), attachment.bytes.len }) catch "Received attachment";
            const copy = self.history_arena.allocator().dupeSentinel(u8, label_text, 0) catch continue;
            self.history.append(w.label(copy, "pearl-secondary").as(gtk.Widget));
        }
        self.load_older_button.as(gtk.Widget).setSensitive(if (self.selected_thread != null and has_message) 1 else 0);
    }

    pub fn update(self: *View) bool {
        if (self.validOwner() == null) {
            self.setStatus("Session is locked");
            self.send_button.as(gtk.Widget).setSensitive(0);
            self.attach_button.as(gtk.Widget).setSensitive(0);
            self.refresh_button.as(gtk.Widget).setSensitive(0);
            self.load_older_button.as(gtk.Widget).setSensitive(0);
            self.recipient.as(gtk.Widget).setSensitive(0);
            self.composer.as(gtk.Widget).setSensitive(0);
            self.built = false;
            return false;
        }
        self.send_button.as(gtk.Widget).setSensitive(1);
        self.attach_button.as(gtk.Widget).setSensitive(1);
        self.refresh_button.as(gtk.Widget).setSensitive(1);
        self.recipient.as(gtk.Widget).setSensitive(1);
        self.composer.as(gtk.Widget).setSensitive(1);
        if (self.built and self.last_generation == self.service.generation) return true;
        self.last_generation = self.service.generation;
        self.built = true;
        const thread = self.service.smsThread(self.deviceId());
        self.clearSims();
        self.clearThreads();
        if (thread) |messages| {
            self.sim_row.append(w.label("SIM:", "pearl-secondary").as(gtk.Widget));
            const default_label = @import("i18n").dtr("pearl", "Default SIM");
            const default_button = gtk.Button.newWithLabel(default_label);
            if (self.sim_arena.allocator().create(SimAction)) |action| {
                action.* = .{ .view = self, .sub_id = null };
                const connection = gtk.Button.signals.clicked.connect(default_button, *SimAction, selectSim, action, .{});
                self.sim_connections.append(a, .{ .obj = default_button.as(object.Object), .id = connection }) catch {};
            } else |_| {}
            self.sim_row.append(default_button.as(gtk.Widget));
            var seen_sims: [16]i64 = undefined;
            var seen_sim_count: usize = 0;
            for (messages.messages.items) |message| {
                const sub_id = message.sub_id orelse continue;
                var known = false;
                for (seen_sims[0..seen_sim_count]) |value| if (value == sub_id) {
                    known = true;
                    break;
                };
                if (known or seen_sim_count >= seen_sims.len) continue;
                seen_sims[seen_sim_count] = sub_id;
                seen_sim_count += 1;
                var label_buffer: [64]u8 = undefined;
                const label_text = std.fmt.bufPrint(&label_buffer, "SIM {d}", .{sub_id}) catch "SIM";
                const label_z = self.sim_arena.allocator().dupeSentinel(u8, label_text, 0) catch continue;
                const button = gtk.Button.newWithLabel(label_z);
                w.name(button.as(gtk.Widget), label_z);
                const action = self.sim_arena.allocator().create(SimAction) catch continue;
                action.* = .{ .view = self, .sub_id = sub_id };
                const connection = gtk.Button.signals.clicked.connect(button, *SimAction, selectSim, action, .{});
                self.sim_connections.append(a, .{ .obj = button.as(object.Object), .id = connection }) catch continue;
                self.sim_row.append(button.as(gtk.Widget));
            }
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
                var last: ?sms_model.Message = null;
                var unread: usize = 0;
                for (messages.messages.items) |candidate| {
                    if (candidate.thread_id != message.thread_id) continue;
                    if (last == null or candidate.date >= last.?.date) last = candidate;
                    if (!candidate.read and candidate.message_type != 2) unread += 1;
                }
                const latest = last orelse continue;
                const address = if (latest.addresses.len != 0) latest.addresses[0].address else "";
                const name = self.resolveName(address);
                var label_buffer: [620]u8 = undefined;
                var body_buffer: [256]u8 = undefined;
                const body = clipInto(&body_buffer, latest.body);
                const label = if (unread != 0)
                    std.fmt.bufPrint(&label_buffer, "{s}: {s} · {d} unread", .{ name, body, unread }) catch "Thread"
                else
                    std.fmt.bufPrint(&label_buffer, "{s}: {s}", .{ name, body }) catch "Thread";
                const label_z = self.thread_arena.allocator().dupeSentinel(u8, label, 0) catch continue;
                const button = gtk.Button.newWithLabel(label_z);
                w.name(button.as(gtk.Widget), label_z);
                const action = self.thread_arena.allocator().create(ThreadAction) catch continue;
                action.* = .{
                    .view = self,
                    .thread_id = message.thread_id,
                    .address = self.thread_arena.allocator().dupe(u8, address) catch continue,
                    .sub_id = latest.sub_id,
                };
                const connection = gtk.Button.signals.clicked.connect(button, *ThreadAction, selectThread, action, .{});
                self.thread_connections.append(a, .{ .obj = button.as(object.Object), .id = connection }) catch continue;
                self.threads.append(button.as(gtk.Widget));
            }
        }
        if (self.threads.as(gtk.Widget).getFirstChild() == null) {
            self.threads.append(w.label("No conversations", "pearl-secondary").as(gtk.Widget));
            self.sim_row.append(w.label("Connect to load SIM choices", "pearl-secondary").as(gtk.Widget));
        }
        self.updateHistory();
        return true;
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

    pub fn open(service: *service_mod.KdeConnect, device_id: []const u8, device_name: []const u8) !*View {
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
        const root = w.column(12);
        const status = w.label("", "pearl-secondary");
        const threads = w.column(6);
        const history = w.column(6);
        const sim_row = w.row(6);
        const recipient = gtk.Entry.new();
        const composer = gtk.Entry.new();
        const send_button = gtk.Button.newWithLabel(@import("i18n").dtr("pearl", "Send"));
        const refresh_button = gtk.Button.newWithLabel(@import("i18n").dtr("pearl", "Refresh"));
        const attach_button = gtk.Button.newWithLabel(@import("i18n").dtr("pearl", "Attach"));
        const load_older_button = gtk.Button.newWithLabel(@import("i18n").dtr("pearl", "Load older"));
        const attachment_label = w.label("", "pearl-secondary");
        self.* = .{
            .service = service,
            .owner = owner,
            .window = window,
            .root = root,
            .status = status,
            .threads = threads,
            .history = history,
            .sim_row = sim_row,
            .recipient = recipient,
            .composer = composer,
            .send_button = send_button,
            .refresh_button = refresh_button,
            .attach_button = attach_button,
            .load_older_button = load_older_button,
            .attachment_label = attachment_label,
            .thread_arena = .init(a),
            .history_arena = .init(a),
            .sim_arena = .init(a),
        };
        @memcpy(self.device_id[0..device_id.len], device_id);
        self.device_id_len = device_id.len;
        root.append(status.as(gtk.Widget));
        root.append(sim_row.as(gtk.Widget));
        const scroll_threads = gtk.ScrolledWindow.new();
        scroll_threads.setChild(threads.as(gtk.Widget));
        scroll_threads.setMinContentHeight(90);
        root.append(scroll_threads.as(gtk.Widget));
        const scroll_history = gtk.ScrolledWindow.new();
        scroll_history.setChild(history.as(gtk.Widget));
        scroll_history.as(gtk.Widget).setVexpand(1);
        root.append(scroll_history.as(gtk.Widget));
        const compose = w.row(8);
        compose.append(recipient.as(gtk.Widget));
        compose.append(composer.as(gtk.Widget));
        compose.append(attach_button.as(gtk.Widget));
        compose.append(send_button.as(gtk.Widget));
        root.append(compose.as(gtk.Widget));
        const actions = w.row(8);
        actions.append(refresh_button.as(gtk.Widget));
        actions.append(load_older_button.as(gtk.Widget));
        actions.append(attachment_label.as(gtk.Widget));
        root.append(actions.as(gtk.Widget));
        w.name(recipient.as(gtk.Widget), @import("i18n").dtr("pearl", "Recipient number"));
        w.name(composer.as(gtk.Widget), @import("i18n").dtr("pearl", "Message"));
        w.name(send_button.as(gtk.Widget), @import("i18n").dtr("pearl", "Send message"));
        w.name(attach_button.as(gtk.Widget), @import("i18n").dtr("pearl", "Attach a file"));
        w.name(load_older_button.as(gtk.Widget), @import("i18n").dtr("pearl", "Load older messages"));
        _ = gtk.Button.signals.clicked.connect(send_button, *View, sendClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(refresh_button, *View, refreshClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(attach_button, *View, attachClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(load_older_button, *View, loadOlderClicked, self, .{});
        _ = gtk.Window.signals.close_request.connect(window, *View, closeRequested, self, .{});
        load_older_button.as(gtk.Widget).setSensitive(0);
        const name_z = try a.dupeSentinel(u8, device_name, 0);
        defer a.free(name_z);
        const title = try std.fmt.allocPrintSentinel(a, "Messages · {s}", .{name_z}, 0);
        defer a.free(title);
        window.setTitle(title.ptr);
        window.setDefaultSize(680, 560);
        window.setChild(root.as(gtk.Widget));
        window.present();
        service.requestConversations(device_id) catch {};
        _ = self.update();
        self.timer = glib.timeoutAddSeconds(1, timerTick, self);
        return self;
    }

    pub fn close(self: *View) void {
        if (self.timer != 0) {
            _ = glib.Source.remove(self.timer);
            self.timer = 0;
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
        for (self.thread_connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        for (self.history_connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        for (self.sim_connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        self.thread_connections.deinit(a);
        self.history_connections.deinit(a);
        self.sim_connections.deinit(a);
        self.thread_arena.deinit();
        self.history_arena.deinit();
        self.sim_arena.deinit();
        if (self.owner) |owner| self.service.releaseView(owner);
        self.owner = null;
        window.destroy();
        window.unref();
        a.destroy(self);
    }
};
