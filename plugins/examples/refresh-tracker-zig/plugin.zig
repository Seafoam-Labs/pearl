//! Refresh Tracker: a Pearl 0.2.0 plugin showing an output's live refresh rate
//! and adaptive-sync state. Click cycles outputs; settings select the output,
//! precision, cadence and whether to show the VRR tag.
//!
//! Builds against the generated pearl:plugin@0.2.0 C SDK (see build.zig). The
//! component is a freestanding reactor: no WASI, one publish per callback, and a
//! re-armed one-shot timer drives the poll cadence.
const std = @import("std");
const c = @import("plugin_c");

var opt_output: [128]u8 = undefined;
var opt_output_len: usize = 0;
var decimals: u32 = 1;
var interval_ms: u32 = 500;
var show_vrr: bool = true;
var cycle: u32 = 0;

pub export fn abort() callconv(.c) noreturn {
    @trap();
}

fn str(s: c.plugin_string_t) []const u8 {
    return s.ptr[0..s.len];
}
fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn readSettings(event: *c.exports_pearl_plugin_guest_event_t) void {
    opt_output_len = 0;
    decimals = 1;
    interval_ms = 500;
    show_vrr = true;
    for (event.settings.ptr[0..event.settings.len]) |s| {
        const key = str(s.key);
        const val = str(s.value);
        if (eql(key, "output")) {
            const n = @min(val.len, opt_output.len);
            @memcpy(opt_output[0..n], val[0..n]);
            opt_output_len = n;
        } else if (eql(key, "decimals")) {
            decimals = std.fmt.parseInt(u32, val, 10) catch 1;
        } else if (eql(key, "interval_ms")) {
            interval_ms = std.fmt.parseInt(u32, val, 10) catch 500;
        } else if (eql(key, "show_vrr")) {
            show_vrr = eql(val, "true");
        }
    }
    decimals = @min(decimals, 2);
    interval_ms = std.math.clamp(interval_ms, 250, 2000);
}

/// Format a mHz figure as Hz with the configured precision.
fn formatHz(buf: [:0]u8, mhz: u32, places: u32) [*:0]const u8 {
    const result = switch (places) {
        1 => std.fmt.bufPrintSentinel(buf, "{d}.{d} Hz", .{ (mhz / 100) / 10, (mhz / 100) % 10 }, 0),
        2 => std.fmt.bufPrintSentinel(buf, "{d}.{d:0>2} Hz", .{ (mhz / 10) / 100, (mhz / 10) % 100 }, 0),
        else => std.fmt.bufPrintSentinel(buf, "{d} Hz", .{mhz / 1000}, 0),
    };
    return if (result) |s| s.ptr else |_| "?";
}

fn render(err: *c.plugin_string_t) bool {
    var snap: c.pearl_plugin_types_display_snapshot_t = undefined;
    c.pearl_plugin_host_display_state(&snap);
    var ratebuf: [32:0]u8 = undefined;
    var textbuf: [96:0]u8 = undefined;
    var text: [*:0]const u8 = "?";
    if (snap.availability == c.PEARL_PLUGIN_TYPES_DISPLAY_AVAILABILITY_PERMISSION_DENIED) {
        text = "Grant display access";
    } else if (snap.outputs.len == 0) {
        text = if (snap.availability == c.PEARL_PLUGIN_TYPES_DISPLAY_AVAILABILITY_SUSPENDED) "Display suspended" else "No display";
    } else {
        var idx: usize = cycle % snap.outputs.len;
        if (opt_output_len > 0) {
            for (snap.outputs.ptr[0..snap.outputs.len], 0..) |o, i| {
                if (eql(str(o.connector), opt_output[0..opt_output_len])) {
                    idx = i;
                    break;
                }
            }
        }
        const o = snap.outputs.ptr[idx];
        // Prefer a fresh measured rate; fall back to the mode rate when idle/stale.
        const mhz = if (o.live_mhz > 0 and o.age_ms <= 1000) o.live_mhz else o.mode_mhz;
        const rate = formatHz(&ratebuf, mhz, decimals);
        const tag: []const u8 = if (!show_vrr) "" else switch (o.vrr) {
            c.PEARL_PLUGIN_TYPES_VRR_STATE_ACTIVE => " · VRR",
            c.PEARL_PLUGIN_TYPES_VRR_STATE_ENABLED => " · VRR on",
            c.PEARL_PLUGIN_TYPES_VRR_STATE_FULLSCREEN_ONLY => " · VRR fs",
            c.PEARL_PLUGIN_TYPES_VRR_STATE_UNSUPPORTED => " · no VRR",
            c.PEARL_PLUGIN_TYPES_VRR_STATE_ERROR => " · VRR err",
            else => "",
        };
        text = (std.fmt.bufPrintSentinel(&textbuf, "{s}{s}", .{ rate, tag }, 0) catch unreachable).ptr;
    }
    var node = std.mem.zeroes(c.pearl_plugin_types_node_t);
    node.id = 1;
    node.kind = c.PEARL_PLUGIN_TYPES_NODE_KIND_BUTTON;
    c.plugin_string_set(&node.text, text);
    var scene = c.pearl_plugin_host_scene_t{ .nodes = .{ .ptr = @ptrCast(&node), .len = 1 } };
    const ok = c.pearl_plugin_host_publish(&scene, err);
    // Re-arm the one-shot timer to keep polling at the configured cadence.
    _ = c.pearl_plugin_host_set_timer(interval_ms, err);
    return ok;
}

pub export fn exports_pearl_plugin_guest_handle_event(event: *c.exports_pearl_plugin_guest_event_t, err: *c.plugin_string_t) callconv(.c) bool {
    switch (event.kind) {
        c.PEARL_PLUGIN_TYPES_EVENT_KIND_ACTIVATE, c.PEARL_PLUGIN_TYPES_EVENT_KIND_SETTINGS => {
            readSettings(event);
            cycle = 0;
            return render(err);
        },
        c.PEARL_PLUGIN_TYPES_EVENT_KIND_CLICK => {
            cycle +%= 1;
            return render(err);
        },
        c.PEARL_PLUGIN_TYPES_EVENT_KIND_TIMER => return render(err),
        c.PEARL_PLUGIN_TYPES_EVENT_KIND_DEACTIVATE => {
            _ = c.pearl_plugin_host_set_timer(0, err);
            return true;
        },
        else => return true,
    }
}
