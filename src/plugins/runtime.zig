//! Wasmtime owns its values; none of these handles leave the helper process.
const std = @import("std");
const c = @import("wasmtime");
const m = @import("model.zig");
const display_policy = @import("display_policy.zig");
const wire = @import("protocol.zig");
const a = std.heap.c_allocator;
const V = c.wasmtime_component_val_t;
/// Result of a synchronous supervisor host call (process control). Output slices
/// borrow the helper's per-callback arena and are consumed before it is freed.
pub const CallResult = struct { ok: bool, handle: u32 = 0, status: ?m.ProcessStatus = null, error_code: ?[]const u8 = null };
pub const HostCallFn = *const fn (?*anyopaque, wire.Op, []const u8, u32, []const m.Setting) CallResult;
comptime {
    if (c.WASMTIME_VERSION_MAJOR != 48 or c.WASMTIME_VERSION_MINOR != 0 or c.WASMTIME_VERSION_PATCH != 2) @compileError("Wasmtime 48.0.2 is required");
}
fn check(err: ?*c.wasmtime_error_t) !void {
    if (err) |e| {
        defer c.wasmtime_error_delete(e);
        return error.PluginRuntime;
    }
}
fn str(v: V) ![]const u8 {
    const s = switch (v.kind) {
        c.WASMTIME_COMPONENT_STRING => v.of.string,
        c.WASMTIME_COMPONENT_ENUM => v.of.enumeration,
        else => return error.PluginType,
    };
    if (s.size > 4096) return error.PluginValueLimit;
    return s.data[0..s.size];
}
fn field(v: V, key: []const u8) !V {
    if (v.kind != c.WASMTIME_COMPONENT_RECORD or v.of.record.size > 16) return error.PluginType;
    for (v.of.record.data[0..v.of.record.size]) |f| if (std.mem.eql(u8, f.name.data[0..f.name.size], key)) return f.val;
    return error.PluginField;
}
fn string(value: []const u8, kind: u8) V {
    var result = std.mem.zeroes(V);
    result.kind = kind;
    c.wasm_byte_vec_new(&result.of.string, value.len, value.ptr);
    return result;
}
fn record(names: []const []const u8, values: []const V) V {
    var result = std.mem.zeroes(V);
    result.kind = c.WASMTIME_COMPONENT_RECORD;
    c.wasmtime_component_valrecord_new_uninit(&result.of.record, names.len);
    for (names, values, 0..) |name, v, i| {
        c.wasm_byte_vec_new(&result.of.record.data[i].name, name.len, name.ptr);
        result.of.record.data[i].val = v;
    }
    return result;
}
fn eventValue(event: m.Event) V {
    var settings = std.mem.zeroes(V);
    settings.kind = c.WASMTIME_COMPONENT_LIST;
    c.wasmtime_component_vallist_new_uninit(&settings.of.list, event.settings.len);
    for (event.settings, 0..) |s, i| settings.of.list.data[i] = record(&.{ "key", "value" }, &.{ string(s.key, c.WASMTIME_COMPONENT_STRING), string(s.value, c.WASMTIME_COMPONENT_STRING) });
    return record(&.{ "kind", "node", "count", "settings", "reduced-motion" }, &.{ string(@tagName(event.kind), c.WASMTIME_COMPONENT_ENUM), .{ .kind = c.WASMTIME_COMPONENT_U32, .of = .{ .u32 = event.node } }, .{ .kind = c.WASMTIME_COMPONENT_U32, .of = .{ .u32 = event.count } }, settings, .{ .kind = c.WASMTIME_COMPONENT_BOOL, .of = .{ .boolean = event.reduced_motion } } });
}
pub const Runtime = struct {
    engine: *c.wasm_engine_t,
    store: *c.wasmtime_store_t,
    linker: *c.wasmtime_component_linker_t,
    component: *c.wasmtime_component_t,
    function: c.wasmtime_component_func_t,
    manifest: m.Manifest,
    pending: ?[]u8 = null,
    timer_ms: u32 = 0,
    next_timer: u32 = 0,
    timer_changed: bool = false,
    published: bool = false,
    calls: usize = 0,
    grants: m.Grants,
    activity_state: @import("activity_policy.zig").HostState = .{},
    activity_requested: bool = false,
    next_activity: bool = false,
    display_state: display_policy.HostState = .{},
    display: display_policy.Snapshot = .{},
    display_requested: bool = false,
    next_display: bool = false,
    host_call: ?HostCallFn = null,
    host_call_ctx: ?*anyopaque = null,
    pub fn create(wasm: []const u8, manifest: m.Manifest, grants: m.Grants, host_call: ?HostCallFn, host_call_ctx: ?*anyopaque) !*Runtime {
        const self = try a.create(Runtime);
        errdefer a.destroy(self);
        const cfg = c.wasm_config_new();
        c.wasmtime_config_parallel_compilation_set(cfg, false);
        c.wasmtime_config_wasm_component_model_set(cfg, true);
        c.wasmtime_config_memory_reservation_set(cfg, 32 * 1024 * 1024);
        c.wasmtime_config_memory_guard_size_set(cfg, 65536);
        c.wasmtime_config_memory_reservation_for_growth_set(cfg, 0);
        c.wasmtime_config_consume_fuel_set(cfg, true);
        c.wasmtime_config_max_wasm_stack_set(cfg, 512 * 1024);
        const engine = c.wasm_engine_new_with_config(cfg) orelse return error.PluginEngine;
        errdefer c.wasm_engine_delete(engine);
        const store = c.wasmtime_store_new(engine, null, null) orelse return error.PluginStore;
        errdefer c.wasmtime_store_delete(store);
        c.wasmtime_store_limiter(store, 32 * 1024 * 1024, 4096, 32, 8, 2);
        try check(c.wasmtime_context_set_fuel(c.wasmtime_store_context(store), 1_000_000));
        // WASI is deliberately not linked. SDK guests are freestanding reactors.
        const linker = c.wasmtime_component_linker_new(engine) orelse return error.PluginLinker;
        errdefer c.wasmtime_component_linker_delete(linker);
        {
            const root = c.wasmtime_component_linker_root(linker);
            defer c.wasmtime_component_linker_instance_delete(root);
            const names = [_][]const u8{ "publish", "log", "set-timer", "input-activity" };
            const callbacks = [_]c.wasmtime_component_func_callback_t{ publish, log, timer, activity };
            // Link both interface versions so existing 0.1.0 packages keep working
            // while 0.2.0 packages may additionally import `display-state`.
            const name1 = "pearl:plugin/host@0.1.0";
            var host1: ?*c.wasmtime_component_linker_instance_t = null;
            try check(c.wasmtime_component_linker_instance_add_instance(root, name1, name1.len, &host1));
            defer c.wasmtime_component_linker_instance_delete(host1);
            for (names, callbacks) |name_, callback| try check(c.wasmtime_component_linker_instance_add_func(host1, name_.ptr, name_.len, callback, self, null));
            const name2 = "pearl:plugin/host@0.2.0";
            var host2: ?*c.wasmtime_component_linker_instance_t = null;
            try check(c.wasmtime_component_linker_instance_add_instance(root, name2, name2.len, &host2));
            defer c.wasmtime_component_linker_instance_delete(host2);
            for (names, callbacks) |name_, callback| try check(c.wasmtime_component_linker_instance_add_func(host2, name_.ptr, name_.len, callback, self, null));
            const display_name = "display-state";
            try check(c.wasmtime_component_linker_instance_add_func(host2, display_name.ptr, display_name.len, displayState, self, null));
            for ([_][]const u8{ "process-start", "process-stop", "process-poll" }, [_]c.wasmtime_component_func_callback_t{ processStart, processStop, processPoll }) |name_, callback| try check(c.wasmtime_component_linker_instance_add_func(host2, name_.ptr, name_.len, callback, self, null));
        }
        var component: ?*c.wasmtime_component_t = null;
        try check(c.wasmtime_component_new(engine, wasm.ptr, wasm.len, &component));
        errdefer c.wasmtime_component_delete(component);
        self.* = .{ .engine = engine, .store = store, .linker = linker, .component = component.?, .function = undefined, .manifest = manifest, .grants = grants, .host_call = host_call, .host_call_ctx = host_call_ctx };
        errdefer if (self.pending) |v| a.free(v);
        var instance: c.wasmtime_component_instance_t = undefined;
        try check(c.wasmtime_component_linker_instantiate(linker, c.wasmtime_store_context(store), component, &instance));
        const parent = c.wasmtime_component_get_export_index(component, null, manifest.interface.ptr, manifest.interface.len) orelse return error.PluginExport;
        defer c.wasmtime_component_export_index_delete(parent);
        const index = c.wasmtime_component_get_export_index(component, parent, "handle-event", 12) orelse return error.PluginExport;
        defer c.wasmtime_component_export_index_delete(index);
        if (!c.wasmtime_component_instance_get_func(&instance, c.wasmtime_store_context(store), index, &self.function)) return error.PluginExport;
        // Reject host effects from component initialization.
        if (self.pending != null or self.calls != 0) return error.PluginInitializationEffect;
        return self;
    }
    pub fn destroy(self: *Runtime) void {
        if (self.pending) |v| a.free(v);
        c.wasmtime_component_delete(self.component);
        c.wasmtime_component_linker_delete(self.linker);
        c.wasmtime_store_delete(self.store);
        c.wasm_engine_delete(self.engine);
        a.destroy(self);
    }
    pub fn handle(self: *Runtime, event: m.Event) !?[]u8 {
        if (self.pending) |v| a.free(v);
        self.pending = null;
        self.calls = 0;
        self.published = false;
        self.next_timer = self.timer_ms;
        self.timer_changed = false;
        self.next_activity = self.activity_requested;
        self.next_display = self.display_requested;
        var arg = eventValue(event);
        defer c.wasmtime_component_val_delete(&arg);
        var result = std.mem.zeroes(V);
        defer c.wasmtime_component_val_delete(&result);
        const ctx = c.wasmtime_store_context(self.store);
        try check(c.wasmtime_context_set_fuel(ctx, 1_000_000));
        try check(c.wasmtime_component_func_call(&self.function, ctx, &arg, 1, &result, 1));
        if (result.kind != c.WASMTIME_COMPONENT_RESULT or !result.of.result.is_ok or result.of.result.val != null) return error.PluginCallback;
        self.timer_ms = self.next_timer;
        self.activity_requested = self.next_activity;
        self.display_requested = self.next_display;
        const pending = self.pending;
        self.pending = null;
        return pending;
    }
    fn admit(self: *Runtime) bool {
        self.calls += 1;
        return self.calls <= 64;
    }
    fn failure() ?*c.wasmtime_error_t {
        return c.wasmtime_error_new("invalid or excessive Pearl host call");
    }
    fn success(result: [*c]V) void {
        result[0] = .{ .kind = c.WASMTIME_COMPONENT_RESULT, .of = .{ .result = .{ .is_ok = true, .val = null } } };
    }
    fn publish(data: ?*anyopaque, _: ?*c.wasmtime_context_t, _: ?*const c.wasmtime_component_func_type_t, args: [*c]V, argc: usize, out: [*c]V, outc: usize) callconv(.c) ?*c.wasmtime_error_t {
        const self: *Runtime = @ptrCast(@alignCast(data.?));
        if (!self.admit() or self.published or argc != 1 or outc != 1) return failure();
        self.publishValue(args[0]) catch return failure();
        self.published = true;
        success(out);
        return null;
    }
    fn publishValue(self: *Runtime, value: V) !void {
        const list = try field(value, "nodes");
        if (list.kind != c.WASMTIME_COMPONENT_LIST or list.of.list.size > m.Limits.nodes) return error.PluginType;
        var nodes: [m.Limits.nodes]m.Node = undefined;
        for (list.of.list.data[0..list.of.list.size], 0..) |v, i| {
            const id = try field(v, "id");
            if (id.kind != c.WASMTIME_COMPONENT_U32) return error.PluginType;
            nodes[i] = .{ .id = id.of.u32, .kind = std.meta.stringToEnum(@FieldType(m.Node, "kind"), try str(try field(v, "kind"))) orelse return error.PluginType, .text = try str(try field(v, "text")), .asset = try str(try field(v, "asset")), .clip = try str(try field(v, "clip")) };
        }
        const scene: m.Scene = .{ .nodes = nodes[0..list.of.list.size] };
        try scene.validate(self.manifest);
        const bytes = try std.json.Stringify.valueAlloc(a, scene, .{});
        errdefer a.free(bytes);
        if (bytes.len > 60000) return error.PluginFrameLimit;
        self.pending = bytes;
    }
    fn log(data: ?*anyopaque, _: ?*c.wasmtime_context_t, _: ?*const c.wasmtime_component_func_type_t, args: [*c]V, argc: usize, _: [*c]V, outc: usize) callconv(.c) ?*c.wasmtime_error_t {
        const self: *Runtime = @ptrCast(@alignCast(data.?));
        if (!self.admit() or argc != 1 or outc != 0) return failure();
        const value = str(args[0]) catch return failure();
        m.text(value, 4096) catch return failure();
        // No guest text is written to the shell log by default.
        return null;
    }
    fn timer(data: ?*anyopaque, _: ?*c.wasmtime_context_t, _: ?*const c.wasmtime_component_func_type_t, args: [*c]V, argc: usize, out: [*c]V, outc: usize) callconv(.c) ?*c.wasmtime_error_t {
        const self: *Runtime = @ptrCast(@alignCast(data.?));
        if (!self.admit() or argc != 1 or outc != 1 or args[0].kind != c.WASMTIME_COMPONENT_U32) return failure();
        const ms = args[0].of.u32;
        if (ms != 0 and (ms < 100 or ms > 86400000)) return failure();
        self.next_timer = ms;
        self.timer_changed = true;
        success(out);
        return null;
    }
    fn activity(data: ?*anyopaque, _: ?*c.wasmtime_context_t, _: ?*const c.wasmtime_component_func_type_t, args: [*c]V, argc: usize, out: [*c]V, outc: usize) callconv(.c) ?*c.wasmtime_error_t {
        const self: *Runtime = @ptrCast(@alignCast(data.?));
        if (!self.admit() or argc != 1 or outc != 1 or args[0].kind != c.WASMTIME_COMPONENT_BOOL) return failure();
        const allowed = self.grants.input_activity and self.manifest.capabilities.input_activity;
        self.next_activity = allowed and args[0].of.boolean;
        out[0] = string(if (allowed) @tagName(self.activity_state.availability) else "permission-denied", c.WASMTIME_COMPONENT_ENUM);
        return null;
    }
    /// WIT case names use hyphens while the Zig enums use underscores; wasmtime
    /// lifts ENUM vals by case name, so map explicitly at the component boundary.
    fn vrrCase(v: m.VrrState) []const u8 {
        return switch (v) {
            .off => "off",
            .enabled => "enabled",
            .active => "active",
            .fullscreen_only => "fullscreen-only",
            .unsupported => "unsupported",
            .@"error" => "error",
        };
    }
    fn sourceCase(s: m.RefreshSource) []const u8 {
        return switch (s) {
            .mode => "mode",
            .present_refresh => "present-refresh",
            .present_delta => "present-delta",
        };
    }
    /// Gated display facts. Returns the bounded output snapshot (first entry is
    /// the primary/first output) plus availability. Subscription intent is
    /// committed only after a successful callback, mirroring `input-activity`.
    fn displayState(data: ?*anyopaque, _: ?*c.wasmtime_context_t, _: ?*const c.wasmtime_component_func_type_t, _: [*c]V, argc: usize, out: [*c]V, outc: usize) callconv(.c) ?*c.wasmtime_error_t {
        const self: *Runtime = @ptrCast(@alignCast(data.?));
        if (!self.admit() or argc != 0 or outc != 1) return failure();
        const allowed = self.grants.display_info and self.manifest.capabilities.display_info;
        self.next_display = allowed;
        const availability: display_policy.Availability = if (allowed) self.display_state.availability else .@"permission-denied";
        const list = if (allowed) self.display.slice() else &.{};
        var outputs = std.mem.zeroes(V);
        outputs.kind = c.WASMTIME_COMPONENT_LIST;
        c.wasmtime_component_vallist_new_uninit(&outputs.of.list, list.len);
        for (list, 0..) |fact, i| {
            outputs.of.list.data[i] = record(
                &.{ "connector", "mode-mhz", "live-mhz", "vrr", "source", "age-ms" },
                &.{
                    string(fact.connector, c.WASMTIME_COMPONENT_STRING),
                    .{ .kind = c.WASMTIME_COMPONENT_U32, .of = .{ .u32 = fact.mode_mhz } },
                    .{ .kind = c.WASMTIME_COMPONENT_U32, .of = .{ .u32 = fact.live_mhz } },
                    string(vrrCase(fact.vrr), c.WASMTIME_COMPONENT_ENUM),
                    string(sourceCase(fact.source), c.WASMTIME_COMPONENT_ENUM),
                    .{ .kind = c.WASMTIME_COMPONENT_U32, .of = .{ .u32 = fact.age_ms } },
                },
            );
        }
        out[0] = record(&.{ "availability", "outputs" }, &.{ string(@tagName(availability), c.WASMTIME_COMPONENT_ENUM), outputs });
        return null;
    }
    fn processAllowed(self: *const Runtime) bool {
        return self.grants.process_control and self.manifest.capabilities.process_control;
    }
    fn processStart(data: ?*anyopaque, _: ?*c.wasmtime_context_t, _: ?*const c.wasmtime_component_func_type_t, args: [*c]V, argc: usize, out: [*c]V, outc: usize) callconv(.c) ?*c.wasmtime_error_t {
        const self: *Runtime = @ptrCast(@alignCast(data.?));
        if (!self.admit() or argc != 2 or outc != 1) return failure();
        const name = str(args[0]) catch return failure();
        if (name.len > 64) return failure();
        if (!self.processAllowed()) {
            out[0] = errResult("permission-denied");
            return null;
        }
        if (args[1].kind != c.WASMTIME_COMPONENT_LIST or args[1].of.list.size > m.Limits.arg_values) return failure();
        var settings: [m.Limits.arg_values]m.Setting = undefined;
        for (args[1].of.list.data[0..args[1].of.list.size], 0..) |v, i| {
            const key = str(field(v, "key") catch return failure()) catch return failure();
            const value = str(field(v, "value") catch return failure()) catch return failure();
            settings[i] = .{ .key = key, .value = value };
        }
        const seam = self.host_call orelse {
            out[0] = errResult("unsupported");
            return null;
        };
        const res = seam(self.host_call_ctx, .start, name, 0, settings[0..args[1].of.list.size]);
        out[0] = if (res.ok) okU32(res.handle) else errResult(res.error_code orelse "spawn-failed");
        return null;
    }
    fn processStop(data: ?*anyopaque, _: ?*c.wasmtime_context_t, _: ?*const c.wasmtime_component_func_type_t, args: [*c]V, argc: usize, out: [*c]V, outc: usize) callconv(.c) ?*c.wasmtime_error_t {
        const self: *Runtime = @ptrCast(@alignCast(data.?));
        if (!self.admit() or argc != 1 or outc != 1 or args[0].kind != c.WASMTIME_COMPONENT_U32) return failure();
        if (!self.processAllowed()) {
            out[0] = errResult("permission-denied");
            return null;
        }
        const seam = self.host_call orelse {
            out[0] = errResult("unsupported");
            return null;
        };
        const res = seam(self.host_call_ctx, .stop, "", args[0].of.u32, &.{});
        out[0] = if (res.ok) okVoid() else errResult(res.error_code orelse "invalid-handle");
        return null;
    }
    fn processPoll(data: ?*anyopaque, _: ?*c.wasmtime_context_t, _: ?*const c.wasmtime_component_func_type_t, args: [*c]V, argc: usize, out: [*c]V, outc: usize) callconv(.c) ?*c.wasmtime_error_t {
        const self: *Runtime = @ptrCast(@alignCast(data.?));
        if (!self.admit() or argc != 1 or outc != 1 or args[0].kind != c.WASMTIME_COMPONENT_U32) return failure();
        if (!self.processAllowed()) {
            out[0] = errResult("permission-denied");
            return null;
        }
        const seam = self.host_call orelse {
            out[0] = errResult("unsupported");
            return null;
        };
        const res = seam(self.host_call_ctx, .poll, "", args[0].of.u32, &.{});
        out[0] = if (res.ok) okStatus(res.status orelse .{}) else errResult(res.error_code orelse "invalid-handle");
        return null;
    }
    fn okU32(value: u32) V {
        const payload = a.create(V) catch unreachable;
        payload.* = .{ .kind = c.WASMTIME_COMPONENT_U32, .of = .{ .u32 = value } };
        return .{ .kind = c.WASMTIME_COMPONENT_RESULT, .of = .{ .result = .{ .is_ok = true, .val = payload } } };
    }
    fn okVoid() V {
        return .{ .kind = c.WASMTIME_COMPONENT_RESULT, .of = .{ .result = .{ .is_ok = true, .val = null } } };
    }
    fn okStatus(status: m.ProcessStatus) V {
        const payload = a.create(V) catch unreachable;
        payload.* = record(
            &.{ "state", "exit-code", "stdout", "stderr" },
            &.{
                string(@tagName(status.state), c.WASMTIME_COMPONENT_ENUM),
                .{ .kind = c.WASMTIME_COMPONENT_S32, .of = .{ .s32 = status.exit_code } },
                string(status.stdout, c.WASMTIME_COMPONENT_STRING),
                string(status.stderr, c.WASMTIME_COMPONENT_STRING),
            },
        );
        return .{ .kind = c.WASMTIME_COMPONENT_RESULT, .of = .{ .result = .{ .is_ok = true, .val = payload } } };
    }
    fn errResult(msg: []const u8) V {
        const payload = a.create(V) catch unreachable;
        payload.* = string(msg, c.WASMTIME_COMPONENT_STRING);
        return .{ .kind = c.WASMTIME_COMPONENT_RESULT, .of = .{ .result = .{ .is_ok = false, .val = payload } } };
    }
};
