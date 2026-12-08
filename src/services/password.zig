//! Session-owned own-password change. PAM chauthtok runs in an unprivileged
//! subprocess (pearl-passwd); this service presents the conversation as a
//! layer-shell overlay behind the input privacy gate, exactly like the polkit
//! agent. Password text never leaves this process: the Settings frontend only
//! requests, cancels and observes a result code.
const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const object = @import("gobject2");
const layer = @import("gtk4layershell1");
const w = @import("../ui/components/widgets.zig");
const wire = @import("../lock/conversation.zig");
const activity = @import("../platform/wayland/input_activity.zig");
const log = std.log.scoped(.services);
const a = std.heap.c_allocator;
const max_answer = 256;
const request_timeout_seconds = 120;

pub const State = enum { idle, running, success, failed, cancelled };

pub const Service = struct {
    app: *gio.Application,
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
    activity_broker: ?*activity.Broker = null,
    activity_token: activity.Token = .{},
    state: State = .idle,
    err: ?[:0]const u8 = null,
    window: ?*gtk.Window = null,
    panel: ?*gtk.Box = null,
    status_label: ?*gtk.Label = null,
    entries: [3]?*gtk.Entry = @splat(null),
    answers: [3][max_answer:0]u8 = @splat(@splat(0)),
    answer_len: [3]usize = @splat(0),
    answers_ready: bool = false,
    prompt_pending: bool = false,
    prompt_index: usize = 0,
    process: ?*gio.Subprocess = null,
    stdin: ?*gio.OutputStream = null,
    stdout: ?*gio.InputStream = null,
    io_cancel: ?*gio.Cancellable = null,
    timeout: c_uint = 0,
    generation: u64 = 0,
    running: bool = false,

    pub fn start(self: *Service) !void {
        if (self.state == .running) return error.Busy;
        self.stopProcess();
        self.state = .running;
        self.err = null;
        self.prompt_index = 0;
        self.prompt_pending = false;
        self.answers_ready = false;
        for (&self.answers, &self.answer_len) |*answer, *len| {
            std.crypto.secureZero(u8, answer);
            len.* = 0;
        }
        self.running = true;
        self.activity_token.begin(self.activity_broker, self, activityReady);
        self.changed(self.context);
    }

    pub fn cancel(self: *Service) void {
        self.activity_token.cancel();
        if (self.state != .running) return;
        self.finish(.cancelled, null);
    }

    pub fn stop(self: *Service) void {
        self.running = false;
        self.activity_token.cancel();
        self.finish(.idle, null);
    }

    pub fn statusSnapshot(self: *const Service) struct { state: []const u8, error_code: ?[]const u8 } {
        return .{
            .state = @tagName(self.state),
            .error_code = if (self.state == .failed) (self.err orelse "PasswordChangeFailed") else null,
        };
    }

    fn finish(self: *Service, state: State, err: ?[:0]const u8) void {
        self.activity_token.cancel();
        if (self.timeout != 0) _ = glib.Source.remove(self.timeout);
        self.timeout = 0;
        self.stopProcess();
        self.closeWindow();
        for (&self.answers, &self.answer_len) |*answer, *len| {
            std.crypto.secureZero(u8, answer);
            len.* = 0;
        }
        self.answers_ready = false;
        self.prompt_pending = false;
        self.state = state;
        self.err = err;
        self.changed(self.context);
    }

    fn activityReady(context: *anyopaque) void {
        const self: *Service = @ptrCast(@alignCast(context));
        if (self.state != .running or self.window != null) return;
        self.present();
        self.spawn();
        self.timeout = glib.timeoutAddSeconds(request_timeout_seconds, expired, self);
    }

    fn expired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Service = @ptrCast(@alignCast(data.?));
        self.timeout = 0;
        if (self.state == .running) self.finish(.failed, "The password change timed out.");
        return 0;
    }

    fn present(self: *Service) void {
        const window = gtk.Window.new();
        _ = window.ref();
        self.window = window;
        window.setTitle(@import("i18n").dtr("pearl", "Pearl · Change password"));
        for ([_][*:0]const u8{ "pearl-root", "pearl-shell", "pearl-dark" }) |c| window.as(gtk.Widget).addCssClass(c);
        const panel = w.card();
        self.panel = panel;
        panel.as(gtk.Widget).setSizeRequest(400, -1);
        window.setChild(panel.as(gtk.Widget));
        panel.append(w.label(@import("i18n").dtr("pearl", "Change your password"), "pearl-title").as(gtk.Widget));
        const summary = w.label(@import("i18n").dtr("pearl", "Your session verifies the current password and sets the new one through PAM. Settings never sees the password text."), "pearl-secondary");
        summary.setWrap(1);
        summary.setMaxWidthChars(44);
        panel.append(summary.as(gtk.Widget));
        const labels = [_][:0]const u8{
            @import("i18n").dtr("pearl", "Current password"),
            @import("i18n").dtr("pearl", "New password"),
            @import("i18n").dtr("pearl", "Confirm new password"),
        };
        for (labels, 0..) |text, i| {
            const field = w.column(4);
            field.append(w.label(text, "settings-row-title").as(gtk.Widget));
            const entry = gtk.Entry.new();
            entry.setVisibility(0);
            w.name(entry.as(gtk.Widget), text);
            field.append(entry.as(gtk.Widget));
            panel.append(field.as(gtk.Widget));
            self.entries[i] = entry;
        }
        const status = w.label("", "pearl-secondary");
        status.setWrap(1);
        self.status_label = status;
        panel.append(status.as(gtk.Widget));
        const actions = w.row(8);
        actions.as(gtk.Widget).setHalign(.end);
        const cancel_button = w.wrappingButton(@import("i18n").dtr("pearl", "Cancel"));
        _ = gtk.Button.signals.clicked.connect(cancel_button, *Service, cancelClicked, self, .{});
        actions.append(cancel_button.as(gtk.Widget));
        const accept = w.wrappingButton(@import("i18n").dtr("pearl", "Change password"));
        accept.as(gtk.Widget).addCssClass("suggested-action");
        _ = gtk.Button.signals.clicked.connect(accept, *Service, acceptClicked, self, .{});
        actions.append(accept.as(gtk.Widget));
        panel.append(actions.as(gtk.Widget));
        _ = gtk.Window.signals.close_request.connect(window, *Service, closeRequested, self, .{});
        window.present();
        if (self.entries[0]) |entry| _ = entry.as(gtk.Widget).grabFocus();
    }

    fn closeWindow(self: *Service) void {
        const window = self.window orelse return;
        self.window = null;
        self.panel = null;
        self.status_label = null;
        self.entries = @splat(null);
        window.destroy();
        window.unref();
    }

    fn closeRequested(_: *gtk.Window, self: *Service) callconv(.c) c_int {
        if (self.state == .running) self.finish(.cancelled, null);
        return 1;
    }

    fn cancelClicked(_: *gtk.Button, self: *Service) callconv(.c) void {
        if (self.state == .running) self.finish(.cancelled, null);
    }

    fn acceptClicked(_: *gtk.Button, self: *Service) callconv(.c) void {
        if (self.state != .running or self.answers_ready) return;
        var lens: [3]usize = undefined;
        var values: [3][]const u8 = undefined;
        for (self.entries, 0..) |entry, i| {
            const widget = entry orelse return;
            const text = std.mem.span(widget.as(gtk.Editable).getText());
            if (text.len >= max_answer) {
                self.setStatus(@import("i18n").dtr("pearl", "Use a password shorter than 256 characters."));
                return;
            }
            values[i] = text;
            lens[i] = text.len;
        }
        if (lens[1] < 8) {
            self.setStatus(@import("i18n").dtr("pearl", "Use a new password of at least 8 characters."));
            return;
        }
        if (!std.mem.eql(u8, values[1], values[2])) {
            self.setStatus(@import("i18n").dtr("pearl", "The new passwords do not match."));
            return;
        }
        for (values, lens, 0..) |text, len, i| {
            @memcpy(self.answers[i][0..len], text);
            self.answers[i][len] = 0;
            self.answer_len[i] = len;
        }
        self.answers_ready = true;
        for (self.entries) |entry| {
            if (entry) |widget| {
                widget.getBuffer().setText("", 0);
                widget.as(gtk.Widget).setSensitive(0);
            }
        }
        self.setStatus(@import("i18n").dtr("pearl", "Changing password…"));
        if (self.prompt_pending) {
            self.prompt_pending = false;
            self.sendAnswer();
        }
    }

    fn setStatus(self: *Service, text: [:0]const u8) void {
        if (self.status_label) |label| label.setText(text);
    }

    fn helper() ?[:0]const u8 {
        if (@import("build_options").test_hooks) if (glib.getenv("PEARL_TEST_PASSWD")) |value| return std.mem.span(value);
        var buffer: [4096]u8 = undefined;
        const n = std.c.readlink("/proc/self/exe", &buffer, buffer.len);
        if (n > 0) {
            if (std.fs.path.dirname(buffer[0..@intCast(n)])) |dir| {
                const candidate = std.fmt.allocPrintSentinel(a, "{s}/pearl-passwd", .{dir}, 0) catch return null;
                if (std.c.access(candidate, std.c.X_OK) == 0) return candidate;
                a.free(candidate);
            }
        }
        const found = glib.findProgramInPath("pearl-passwd") orelse return null;
        defer glib.free(found);
        return a.dupeSentinel(u8, std.mem.span(found), 0) catch null;
    }

    fn spawn(self: *Service) void {
        const path = helper() orelse {
            self.finish(.failed, "The password helper is unavailable.");
            return;
        };
        defer a.free(path);
        const argv = [_:null]?[*:0]const u8{path};
        const process = gio.Subprocess.newv(@ptrCast(&argv), .{ .stdin_pipe = true, .stdout_pipe = true, .stderr_silence = !@import("build_options").test_hooks }, null) orelse {
            self.finish(.failed, "The password helper is unavailable.");
            return;
        };
        self.process = process;
        self.stdin = process.getStdinPipe();
        self.stdout = process.getStdoutPipe();
        self.io_cancel = gio.Cancellable.new();
        self.generation += 1;
        self.readPacket();
    }

    fn stopProcess(self: *Service) void {
        if (self.io_cancel) |cancellable| {
            cancellable.cancel();
            cancellable.unref();
        }
        self.io_cancel = null;
        // The pipes are owned by the subprocess (transfer-none); do not unref.
        self.stdin = null;
        self.stdout = null;
        if (self.process) |process| {
            process.forceExit();
            process.unref();
        }
        self.process = null;
    }

    const ReadJob = struct { service: *Service, generation: u64, packet: wire.Packet };

    fn readPacket(self: *Service) void {
        const stream = self.stdout orelse return;
        const cancellable = self.io_cancel orelse return;
        const job = a.create(ReadJob) catch return;
        job.* = .{ .service = self, .generation = self.generation, .packet = .{} };
        const bytes = std.mem.asBytes(&job.packet);
        stream.readAllAsync(bytes.ptr, bytes.len, glib.PRIORITY_DEFAULT, cancellable, readDone, job);
    }

    fn readDone(source: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const job: *ReadJob = @ptrCast(@alignCast(data.?));
        const self = job.service;
        defer a.destroy(job);
        var err: ?*glib.Error = null;
        var read: usize = 0;
        const stream = object.ext.cast(gio.InputStream, source.?).?;
        const ok = stream.readAllFinish(result, &read, &err);
        if (err) |e| e.free();
        if (!self.running or job.generation != self.generation or self.state != .running) return;
        if (ok == 0 or read != @sizeOf(wire.Packet) or !job.packet.valid()) {
            self.finish(.failed, "The password helper ended unexpectedly.");
            return;
        }
        const packet = job.packet;
        switch (packet.kind) {
            1, 2 => {
                if (self.answers_ready and self.prompt_index < 3) {
                    self.sendAnswer();
                } else if (self.prompt_index >= 3) {
                    self.finish(.failed, "The password helper asked for unexpected input.");
                } else {
                    self.prompt_pending = true;
                }
            },
            3, 4 => {
                // Informational and error messages never carry a secret.
                self.setStatus(@import("i18n").dtr("pearl", "The password stack reported a problem. Check the current password and try again."));
                self.readPacket();
            },
            100 => {
                if (packet.value == 0) {
                    self.finish(.success, null);
                } else {
                    self.finish(.failed, "The password was not changed. Check the current password and the system password policy.");
                }
            },
            102 => self.finish(.failed, "The system password stack is unavailable."),
            else => self.finish(.failed, "The password helper ended unexpectedly."),
        }
    }

    fn sendAnswer(self: *Service) void {
        const stream = self.stdin orelse return;
        const cancellable = self.io_cancel orelse return;
        const index = self.prompt_index;
        if (index >= 3) {
            self.finish(.failed, "The password helper asked for unexpected input.");
            return;
        }
        const job = a.create(WriteJob) catch return;
        job.* = .{ .service = self, .generation = self.generation, .packet = .{ .kind = 101 } };
        if (!job.packet.set(self.answers[index][0..self.answer_len[index]])) {
            a.destroy(job);
            self.finish(.failed, "The password is too long for the helper.");
            return;
        }
        self.prompt_index += 1;
        const bytes = std.mem.asBytes(&job.packet);
        stream.writeAllAsync(bytes.ptr, bytes.len, glib.PRIORITY_DEFAULT, cancellable, writeDone, job);
    }

    const WriteJob = struct { service: *Service, generation: u64, packet: wire.Packet };

    fn writeDone(source: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const job: *WriteJob = @ptrCast(@alignCast(data.?));
        const self = job.service;
        job.packet.wipe();
        defer a.destroy(job);
        var err: ?*glib.Error = null;
        var written: usize = 0;
        const stream = object.ext.cast(gio.OutputStream, source.?).?;
        const ok = stream.writeAllFinish(result, &written, &err);
        if (err) |e| e.free();
        if (!self.running or job.generation != self.generation or self.state != .running) return;
        if (ok == 0 or written != @sizeOf(wire.Packet)) {
            self.finish(.failed, "The password helper ended unexpectedly.");
            return;
        }
        self.readPacket();
    }
};
