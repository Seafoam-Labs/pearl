//! GPU Screen Recorder: a Pearl 0.2.0 process-control plugin. Click starts a
//! recording (a declared gpu-screen-recorder process), click again stops it
//! gracefully (SIGINT + finalize), and a timer polls status. The host owns the
//! executable and argv template; this guest only supplies declared arguments.
//!
//! Builds against the generated pearl:plugin@0.2.0 C SDK (see build.zig). The
//! recorder argv in plugin.json is illustrative and must match the installed
//! gpu-screen-recorder version and its UNPRIVILEGED wlroots/screencopy backend.
const std = @import("std");
const c = @import("plugin_c");

var handle: u32 = 0;
var recording: bool = false;
var last_state: c_int = c.PEARL_PLUGIN_TYPES_PROCESS_STATE_FAILED;
var note: [160]u8 = undefined;
var note_len: usize = 0;

var source: [128]u8 = undefined;
var source_len: usize = 0;
var framerate: [8]u8 = undefined;
var framerate_len: usize = 0;
var codec: [16]u8 = undefined;
var codec_len: usize = 0;
var container: [8]u8 = undefined;
var container_len: usize = 0;
var filename: [128]u8 = undefined;
var filename_len: usize = 0;

pub export fn abort() callconv(.c) noreturn {
    @trap();
}

fn pstr(s: []const u8) c.plugin_string_t {
    return .{ .ptr = @ptrCast(@constCast(s.ptr)), .len = s.len };
}
fn str(s: c.plugin_string_t) []const u8 {
    return s.ptr[0..s.len];
}
fn setBuf(buf: []u8, len: *usize, value: []const u8) void {
    const n = @min(value.len, buf.len);
    @memcpy(buf[0..n], value[0..n]);
    len.* = n;
}
fn setNote(value: []const u8) void {
    setBuf(&note, &note_len, value);
}

fn readSettings(event: *c.exports_pearl_plugin_guest_event_t) void {
    setBuf(&source, &source_len, "DP-1");
    setBuf(&framerate, &framerate_len, "60");
    setBuf(&codec, &codec_len, "h264");
    setBuf(&container, &container_len, "mp4");
    setBuf(&filename, &filename_len, "recording.mp4");
    for (event.settings.ptr[0..event.settings.len]) |s| {
        const key = str(s.key);
        const val = str(s.value);
        if (std.mem.eql(u8, key, "source")) setBuf(&source, &source_len, val) //
        else if (std.mem.eql(u8, key, "framerate")) setBuf(&framerate, &framerate_len, val) //
        else if (std.mem.eql(u8, key, "codec")) setBuf(&codec, &codec_len, val) //
        else if (std.mem.eql(u8, key, "container")) setBuf(&container, &container_len, val) //
        else if (std.mem.eql(u8, key, "filename")) setBuf(&filename, &filename_len, val);
    }
}

fn startRecording(err: *c.plugin_string_t) void {
    var args = [5]c.pearl_plugin_types_process_arg_t{
        .{ .key = pstr("source"), .value = pstr(source[0..source_len]) },
        .{ .key = pstr("framerate"), .value = pstr(framerate[0..framerate_len]) },
        .{ .key = pstr("codec"), .value = pstr(codec[0..codec_len]) },
        .{ .key = pstr("container"), .value = pstr(container[0..container_len]) },
        .{ .key = pstr("output"), .value = pstr(filename[0..filename_len]) },
    };
    var list = c.pearl_plugin_host_list_process_arg_t{ .ptr = @ptrCast(&args), .len = args.len };
    var name = pstr("record");
    var h: u32 = 0;
    if (c.pearl_plugin_host_process_start(&name, &list, &h, err)) {
        handle = h;
        recording = true;
        last_state = c.PEARL_PLUGIN_TYPES_PROCESS_STATE_RUNNING;
        setNote("");
    } else {
        recording = false;
        setNote("Start failed");
    }
}

fn pollRecording(err: *c.plugin_string_t) void {
    var status: c.pearl_plugin_types_process_status_t = undefined;
    if (!c.pearl_plugin_host_process_poll(handle, &status, err)) {
        recording = false;
        handle = 0;
        setNote("Poll failed");
        return;
    }
    last_state = status.state;
    if (status.state == c.PEARL_PLUGIN_TYPES_PROCESS_STATE_EXITED or
        status.state == c.PEARL_PLUGIN_TYPES_PROCESS_STATE_KILLED or
        status.state == c.PEARL_PLUGIN_TYPES_PROCESS_STATE_FAILED)
    {
        recording = false;
        handle = 0;
        const tail = str(status.stderr_);
        if (status.state == c.PEARL_PLUGIN_TYPES_PROCESS_STATE_FAILED and tail.len > 0) {
            setNote(tail[0..@min(tail.len, note.len)]);
        } else if (status.state == c.PEARL_PLUGIN_TYPES_PROCESS_STATE_EXITED) {
            setNote("Saved");
        } else {
            setNote("Stopped");
        }
    }
}

fn render(err: *c.plugin_string_t) bool {
    var buf: [200:0]u8 = undefined;
    const label: [*:0]const u8 = if (recording and last_state == c.PEARL_PLUGIN_TYPES_PROCESS_STATE_STOPPING)
        "Stopping…"
    else if (recording)
        "● Recording"
    else if (note_len > 0)
        (std.fmt.bufPrintSentinel(&buf, "{s}", .{note[0..note_len]}, 0) catch unreachable).ptr
    else
        "● Record";
    var node = std.mem.zeroes(c.pearl_plugin_types_node_t);
    node.id = 1;
    node.kind = c.PEARL_PLUGIN_TYPES_NODE_KIND_BUTTON;
    c.plugin_string_set(&node.text, label);
    var scene = c.pearl_plugin_host_scene_t{ .nodes = .{ .ptr = @ptrCast(&node), .len = 1 } };
    const ok = c.pearl_plugin_host_publish(&scene, err);
    _ = c.pearl_plugin_host_set_timer(if (recording) 500 else 0, err);
    return ok;
}

pub export fn exports_pearl_plugin_guest_handle_event(event: *c.exports_pearl_plugin_guest_event_t, err: *c.plugin_string_t) callconv(.c) bool {
    switch (event.kind) {
        c.PEARL_PLUGIN_TYPES_EVENT_KIND_ACTIVATE, c.PEARL_PLUGIN_TYPES_EVENT_KIND_SETTINGS => {
            readSettings(event);
            return render(err);
        },
        c.PEARL_PLUGIN_TYPES_EVENT_KIND_CLICK => {
            if (recording) {
                _ = c.pearl_plugin_host_process_stop(handle, err);
                last_state = c.PEARL_PLUGIN_TYPES_PROCESS_STATE_STOPPING;
            } else {
                startRecording(err);
            }
            return render(err);
        },
        c.PEARL_PLUGIN_TYPES_EVENT_KIND_TIMER => {
            if (handle != 0) pollRecording(err);
            return render(err);
        },
        c.PEARL_PLUGIN_TYPES_EVENT_KIND_DEACTIVATE => {
            if (recording) _ = c.pearl_plugin_host_process_stop(handle, err);
            _ = c.pearl_plugin_host_set_timer(0, err);
            return true;
        },
        else => return true,
    }
}
