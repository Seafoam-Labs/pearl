//! Headless driver for the shared D-Bus client activation path. Test-only:
//! never installed. Queues a StartServiceByName request immediately after the
//! asynchronous connection starts, waits for both the activation reply and the
//! service name owner, and reports a single JSON line.

const std = @import("std");
const glib = @import("glib2");
const dbus_client = @import("dbus_client");

const allocator = std.heap.c_allocator;
const timeout_ms: u32 = 10_000;

const State = struct {
    loop: *glib.MainLoop,
    client: dbus_client.Client = undefined,
    queued: bool = false,
    timed_out: bool = false,
    activation_seen: bool = false,
    activation_ok: bool = false,
    available: bool = false,
};

fn maybeQuit(state: *State) void {
    if (!state.activation_seen or !state.available) return;
    glib.MainLoop.quit(state.loop);
}

fn onAvailability(context: ?*anyopaque, available: bool) void {
    const state: *State = @ptrCast(@alignCast(context.?));
    if (available) state.available = true;
    maybeQuit(state);
}

fn onActivationFinished(context: ?*anyopaque, ok: bool) void {
    const state: *State = @ptrCast(@alignCast(context.?));
    state.activation_seen = true;
    state.activation_ok = ok;
    maybeQuit(state);
}

fn onTimeout(context: ?*anyopaque) callconv(.c) c_int {
    const state: *State = @ptrCast(@alignCast(context.?));
    state.timed_out = true;
    glib.MainLoop.quit(state.loop);
    return 0;
}

pub fn main(_: std.process.Init) void {
    const loop = glib.MainLoop.new(null, 0);
    defer loop.unref();
    var state = State{ .loop = loop };
    state.client = dbus_client.Client.init(allocator, .{
        .context = &state,
        .availability_changed = onAvailability,
        .activation_finished = onActivationFinished,
    });
    state.client.start();
    state.queued = state.client.requestActivation();
    const timer = glib.timeoutAdd(timeout_ms, onTimeout, &state);
    loop.run();
    if (!state.timed_out) _ = glib.Source.remove(timer);
    state.client.stop();

    var buffer: [512]u8 = undefined;
    const line = std.fmt.bufPrintSentinel(
        &buffer,
        "{{\"queued\":{},\"timed_out\":{},\"activation_seen\":{},\"activation_ok\":{},\"available\":{}}}\n",
        .{
            state.queued,
            state.timed_out,
            state.activation_seen,
            state.activation_ok,
            state.available,
        },
        0,
    ) catch std.process.exit(2);
    glib.print("%s", line.ptr);
    if (!state.queued or state.timed_out or !state.activation_seen or
        !state.activation_ok or !state.available)
    {
        std.process.exit(1);
    }
}
