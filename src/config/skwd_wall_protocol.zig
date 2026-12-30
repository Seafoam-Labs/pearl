//! Pure skwd-wall-v2 JSONL protocol encoding, parsing and validation.
//! Socket I/O lives in skwd_wall_client.zig.
const std = @import("std");
const background = @import("background_policy.zig");

pub const protocol_name = "skwd-wall";
pub const protocol_version: u32 = 1;
pub const component_name = "skwd-walld";

pub const max_line = 8 * 1024 * 1024;
pub const max_request = 64 * 1024;
pub const max_socket_path = 107;
pub const max_outputs = 32;
pub const max_items = 8192;
pub const max_error_message = 1024;

pub const protocol_param = "protocol";
pub const protocol_version_param = "version";

pub const socket_default_dir = "skwd-wall-v2";
pub const socket_default_name = "wall.sock";

pub fn socketPath(alloc: std.mem.Allocator, env_sock: ?[]const u8, runtime_dir: ?[]const u8) ![]u8 {
    const path = if (env_sock) |value| blk: {
        if (value.len == 0) break :blk try fallbackPath(alloc, runtime_dir);
        if (value.len > max_socket_path or std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidSocketPath;
        break :blk try alloc.dupe(u8, value);
    } else try fallbackPath(alloc, runtime_dir);
    if (path.len > max_socket_path) return error.InvalidSocketPath;
    return path;
}

fn fallbackPath(alloc: std.mem.Allocator, runtime_dir: ?[]const u8) ![]u8 {
    const runtime = if (runtime_dir) |value| if (value.len > 0) value else "/tmp" else "/tmp";
    return std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ runtime, socket_default_dir, socket_default_name });
}

pub fn encodeRequest(alloc: std.mem.Allocator, id: u64, method: []const u8, params_json: []const u8) ![]u8 {
    if (!background.safeIdentifier(method, 64)) return error.InvalidMethod;
    if (!std.unicode.utf8ValidateSlice(params_json) or params_json.len == 0 or params_json.len > max_request) return error.InvalidParams;
    return std.fmt.allocPrint(alloc, "{{\"method\":\"{s}\",\"params\":{s},\"id\":{d}}}\n", .{ method, params_json, id });
}

pub const RpcError = struct {
    code: i64 = -1,
    message: []const u8 = "",
};

pub const RequestId = u64;

pub const Response = struct {
    id: RequestId,
    result: std.json.Value = .null,
    err: ?RpcError = null,
};

pub const Event = struct {
    name: []const u8,
    data: std.json.Value = .null,
};

pub const Message = union(enum) {
    response: Response,
    event: Event,
};

fn trimLine(line: []const u8) []const u8 {
    return std.mem.trimEnd(u8, line, "\r\n");
}

pub fn parseMessage(alloc: std.mem.Allocator, line: []const u8) !Message {
    const text = trimLine(line);
    if (text.len == 0) return error.EmptyMessage;
    if (text.len > max_line) return error.MessageTooLarge;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidMessage;
    // Bound nesting before building a DOM.
    @import("preferences.zig").boundedJson(text, max_line, 16) catch return error.InvalidMessage;
    const value = std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{}) catch return error.InvalidMessage;
    if (value != .object) return error.InvalidMessage;
    if (value.object.get("event")) |event_value| {
        if (event_value != .string) return error.InvalidMessage;
        const name = event_value.string;
        if (name.len == 0 or name.len > 128 or !safeEventName(name)) return error.InvalidMessage;
        return .{ .event = .{ .name = name, .data = value.object.get("data") orelse .null } };
    }
    const id_value = value.object.get("id") orelse return error.InvalidMessage;
    if (id_value != .integer or id_value.integer < 0) return error.InvalidMessage;
    const id = std.math.cast(u64, id_value.integer) orelse return error.InvalidMessage;
    if (value.object.get("error")) |err_value| {
        if (err_value != .object) return error.InvalidMessage;
        const code_value = err_value.object.get("code") orelse return error.InvalidMessage;
        if (code_value != .integer) return error.InvalidMessage;
        const message_value = err_value.object.get("message") orelse return error.InvalidMessage;
        if (message_value != .string) return error.InvalidMessage;
        if (message_value.string.len > max_error_message or !validText(message_value.string)) return error.InvalidMessage;
        return .{ .response = .{ .id = id, .err = .{ .code = code_value.integer, .message = message_value.string } } };
    }
    const result = value.object.get("result") orelse .null;
    return .{ .response = .{ .id = id, .result = result } };
}

fn safeEventName(name: []const u8) bool {
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return false;
    return true;
}

fn validText(text: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |ch| if (ch < 32 and ch != '\n' and ch != '\t' or ch == 127) return false;
    return true;
}

fn boundedString(value: std.json.Value, max: usize) ![]const u8 {
    if (value != .string) return error.InvalidMessage;
    if (value.string.len > max or !validText(value.string)) return error.InvalidMessage;
    return value.string;
}

fn optString(obj: std.json.ObjectMap, key: []const u8, max: usize) ![]const u8 {
    const value = obj.get(key) orelse return "";
    if (value == .null) return "";
    return boundedString(value, max);
}

fn optBool(obj: std.json.ObjectMap, key: []const u8, default: bool) !bool {
    const value = obj.get(key) orelse return default;
    if (value == .bool) return value.bool;
    return error.InvalidMessage;
}

fn optInt(comptime T: type, obj: std.json.ObjectMap, key: []const u8, default: T) !T {
    const value = obj.get(key) orelse return default;
    if (value != .integer) return error.InvalidMessage;
    return std.math.cast(T, value.integer) orelse error.InvalidMessage;
}

pub const Status = struct {
    version: []const u8 = "",
    protocol_name: []const u8 = protocol_name,
    protocol_version: u32 = protocol_version,
    component: []const u8 = component_name,
    capabilities: []const []const u8 = &.{},
};

/// Validates the `status` handshake: protocol `skwd-wall`, version 1 and
/// component `skwd-walld`.
pub fn parseStatus(alloc: std.mem.Allocator, result: std.json.Value) !Status {
    if (result != .object) return error.InvalidHandshake;
    const protocol_value = result.object.get(protocol_param) orelse return error.InvalidHandshake;
    if (protocol_value != .object) return error.InvalidHandshake;
    const name = try boundedString(protocol_value.object.get("name") orelse return error.InvalidHandshake, 64);
    if (!std.mem.eql(u8, name, protocol_name)) return error.UnsupportedProtocol;
    const version = try optInt(u32, protocol_value.object, protocol_version_param, 0);
    if (version != protocol_version) return error.UnsupportedProtocolVersion;
    const service = result.object.get("service");
    if (service) |s| {
        if (s != .object) return error.InvalidHandshake;
        const component = try boundedString(s.object.get("component") orelse return error.InvalidHandshake, 64);
        if (!std.mem.eql(u8, component, component_name)) return error.UnsupportedComponent;
    } else {
        const component = try boundedString(result.object.get("component") orelse return error.InvalidHandshake, 64);
        if (!std.mem.eql(u8, component, component_name)) return error.UnsupportedComponent;
    }
    const version_text = try optString(result.object, "version", 64);
    var caps: std.ArrayList([]const u8) = .empty;
    if (result.object.get("capabilities")) |caps_value| {
        if (caps_value != .array) return error.InvalidHandshake;
        if (caps_value.array.items.len > 64) return error.InvalidHandshake;
        for (caps_value.array.items) |item| try caps.append(alloc, try boundedString(item, 64));
    }
    return .{ .version = version_text, .capabilities = caps.items };
}

pub const Output = struct {
    name: []const u8 = "",
    monitor: []const u8 = "",
    target: []const u8 = "",
    connected: bool = true,
    width: i32 = 0,
    height: i32 = 0,
    logical_width: i32 = 0,
    logical_height: i32 = 0,
    current: []const u8 = "",
    kind: []const u8 = "",
    path: []const u8 = "",
    we_id: []const u8 = "",
    mute: bool = false,
    volume: u32 = 100,
    fill: []const u8 = "",
    paused: bool = false,

    pub fn connector(self: Output) []const u8 {
        return if (self.target.len > 0) self.target else self.name;
    }
};

pub fn parseOutputs(alloc: std.mem.Allocator, result: std.json.Value) ![]Output {
    if (result != .object) return error.InvalidOutputs;
    const list = result.object.get("outputs") orelse return error.InvalidOutputs;
    if (list != .array or list.array.items.len > max_outputs) return error.InvalidOutputs;
    var outputs: std.ArrayList(Output) = .empty;
    for (list.array.items) |item| {
        if (item != .object) return error.InvalidOutputs;
        const obj = item.object;
        const name = try boundedString(obj.get("name") orelse return error.InvalidOutputs, background.max_output);
        if (!background.safeIdentifier(name, background.max_output)) return error.InvalidOutputs;
        const target = try optString(obj, "target", background.max_output);
        if (target.len > 0 and !background.safeIdentifier(target, background.max_output)) return error.InvalidOutputs;
        const path = try optString(obj, "path", 4096);
        if (path.len > 0 and !background.safePath(path)) return error.InvalidOutputs;
        const we_id = try optString(obj, "we_id", background.max_we_id);
        if (we_id.len > 0 and !background.safeIdentifier(we_id, background.max_we_id)) return error.InvalidOutputs;
        try outputs.append(alloc, .{
            .name = name,
            .monitor = try optString(obj, "monitor", 256),
            .target = target,
            .connected = try optBool(obj, "connected", true),
            .width = try optInt(i32, obj, "width", 0),
            .height = try optInt(i32, obj, "height", 0),
            .logical_width = try optInt(i32, obj, "logical_width", 0),
            .logical_height = try optInt(i32, obj, "logical_height", 0),
            .current = try optString(obj, "current", 2048),
            .kind = try optString(obj, "type", 32),
            .path = path,
            .we_id = we_id,
            .mute = try optBool(obj, "mute", false),
            .volume = try optInt(u32, obj, "volume", 100),
            .fill = try optString(obj, "fill", 32),
            .paused = try optBool(obj, "paused", false),
        });
    }
    return outputs.items;
}

pub const WallItem = struct {
    key: []const u8 = "",
    name: []const u8 = "",
    kind: []const u8 = "",
    path: []const u8 = "",
    preview: []const u8 = "",
    thumb: []const u8 = "",
    thumb_sm: []const u8 = "",
    video_file: []const u8 = "",
    we_id: []const u8 = "",
};

pub fn parseWallList(alloc: std.mem.Allocator, result: std.json.Value) ![]WallItem {
    if (result != .object) return error.InvalidWallList;
    const list = result.object.get("wallpapers") orelse return error.InvalidWallList;
    if (list != .array or list.array.items.len > max_items) return error.InvalidWallList;
    var items: std.ArrayList(WallItem) = .empty;
    for (list.array.items) |value| {
        if (value != .object) return error.InvalidWallList;
        const obj = value.object;
        const path = try optString(obj, "path", 4096);
        if (path.len > 0 and !background.safePath(path)) return error.InvalidWallList;
        const video_file = try optString(obj, "video_file", 4096);
        if (video_file.len > 0 and !background.safePath(video_file)) return error.InvalidWallList;
        for ([_][]const u8{ "preview", "thumb", "thumb_sm" }) |key| {
            const still = try optString(obj, key, 4096);
            if (still.len > 0 and !background.safePath(still)) return error.InvalidWallList;
        }
        const we_id = try optString(obj, "we_id", background.max_we_id);
        if (we_id.len > 0 and !background.safeIdentifier(we_id, background.max_we_id)) return error.InvalidWallList;
        try items.append(alloc, .{
            .key = try optString(obj, "key", 256),
            .name = try optString(obj, "name", 512),
            .kind = try optString(obj, "type", 32),
            .path = path,
            .preview = try optString(obj, "preview", 4096),
            .thumb = try optString(obj, "thumb", 4096),
            .thumb_sm = try optString(obj, "thumb_sm", 4096),
            .video_file = video_file,
            .we_id = we_id,
        });
    }
    return items.items;
}

pub fn eventTriggersRefresh(name: []const u8) bool {
    for ([_][]const u8{
        "skwd.wall.applied",
        "skwd.wall.apply_result",
        "skwd.wall.outputs_changed",
        "skwd.wall.config_changed",
        "skwd.wall.thumbnail_updated",
        "skwd.wall.preview_ready",
        "skwd.wall.removed",
        "skwd.wall.file_removed",
        "skwd.wall.folder_removed",
    }) |trigger| if (std.mem.eql(u8, name, trigger)) return true;
    return false;
}

/// Find the next complete newline-delimited frame in `bytes`, without the
/// terminator. Returns null while a frame is incomplete.
pub fn nextLineEnd(bytes: []const u8) ?usize {
    return std.mem.indexOfScalar(u8, bytes, '\n');
}

test "socket path resolution prefers SKWD_WALL_V2_SOCK and bounds lengths" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("/run/user/1000/skwd-wall-v2/wall.sock", try socketPath(a, null, "/run/user/1000"));
    try t.expectEqualStrings("/tmp/skwd-wall-v2/wall.sock", try socketPath(a, null, null));
    try t.expectEqualStrings("/run/user/1/skwd-wall-v2/wall.sock", try socketPath(a, "", "/run/user/1"));
    try t.expectEqualStrings("/custom/wall.sock", try socketPath(a, "/custom/wall.sock", "/run/user/1"));
    const too_long = try a.alloc(u8, 108);
    @memset(too_long, 'x');
    try t.expectError(error.InvalidSocketPath, socketPath(a, too_long, null));
}

test "request encoding and response/error/event parsing" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("{\"method\":\"wall.apply\",\"params\":{\"type\":\"static\"},\"id\":7}\n", try encodeRequest(a, 7, "wall.apply", "{\"type\":\"static\"}"));
    try t.expectError(error.InvalidMethod, encodeRequest(a, 1, "bad method", "{}"));

    const ok = try parseMessage(a, "{\"id\":7,\"result\":{\"ok\":true}}\r\n");
    try t.expectEqual(@as(u64, 7), ok.response.id);
    try t.expect(ok.response.err == null);
    try t.expect(ok.response.result.object.get("ok").?.bool);

    const fail = try parseMessage(a, "{\"id\":3,\"error\":{\"code\":-32602,\"message\":\"missing path\"}}");
    try t.expectEqual(@as(i64, -32602), fail.response.err.?.code);
    try t.expectEqualStrings("missing path", fail.response.err.?.message);

    const event = try parseMessage(a, "{\"event\":\"skwd.wall.applied\",\"data\":{\"output\":\"*\"}}");
    try t.expectEqualStrings("skwd.wall.applied", event.event.name);
    try t.expectEqualStrings("*", event.event.data.object.get("output").?.string);

    for ([_][]const u8{ "", "[]", "{\"id\":-1}", "{\"event\":\"bad event\"}", "{\"oops\":1}", "{\"id\":1,\"error\":{\"code\":\"x\",\"message\":\"m\"}}" }) |bad|
        if (parseMessage(a, bad)) |_| return error.InvalidMessageAccepted else |_| {};
}

test "handshake requires skwd-wall protocol version 1 and skwd-walld" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"ok":true,"version":"1.4.2","service":{"name":"skwd-deck","component":"skwd-walld"},"protocol":{"name":"skwd-wall","version":1},"capabilities":["wallpapers"]}
    , .{});
    const status = try parseStatus(a, good);
    try t.expectEqualStrings("1.4.2", status.version);
    try t.expectEqual(@as(usize, 1), status.capabilities.len);

    const wrong_name = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"service\":{\"component\":\"skwd-walld\"},\"protocol\":{\"name\":\"other\",\"version\":1}}", .{});
    try t.expectError(error.UnsupportedProtocol, parseStatus(a, wrong_name));
    const wrong_version = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"service\":{\"component\":\"skwd-walld\"},\"protocol\":{\"name\":\"skwd-wall\",\"version\":2}}", .{});
    try t.expectError(error.UnsupportedProtocolVersion, parseStatus(a, wrong_version));
    const wrong_component = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"service\":{\"component\":\"other\"},\"protocol\":{\"name\":\"skwd-wall\",\"version\":1}}", .{});
    try t.expectError(error.UnsupportedComponent, parseStatus(a, wrong_component));
    const malformed = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"protocol\":{\"name\":\"skwd-wall\"}}", .{});
    try t.expectError(error.UnsupportedProtocolVersion, parseStatus(a, malformed));
}

test "outputs and wall list parse bounded fields and reject unsafe paths" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const outputs_value = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"outputs":[{"name":"DP-1","target":"DP-1","connected":true,"width":2560,"height":1440,"current":"static:/p/a.png","type":"static","path":"/p/a.png","we_id":"","fill":"fit","mute":false,"volume":50,"paused":false}]}
    , .{});
    const outputs = try parseOutputs(a, outputs_value);
    try t.expectEqual(@as(usize, 1), outputs.len);
    try t.expectEqualStrings("DP-1", outputs[0].connector());
    try t.expectEqualStrings("/p/a.png", outputs[0].path);
    try t.expectEqualStrings("fit", outputs[0].fill);

    const bad_output = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"outputs\":[{\"name\":\"DP-1\",\"path\":\"relative.png\"}]}", .{});
    try t.expectError(error.InvalidOutputs, parseOutputs(a, bad_output));
    const bad_target = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"outputs\":[{\"name\":\"DP-1\",\"target\":\"../x\"}]}", .{});
    try t.expectError(error.InvalidOutputs, parseOutputs(a, bad_target));

    const list_value = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"count":2,"wallpapers":[{"key":"video:a.mp4","name":"A","type":"video","video_file":"/p/a.mp4","preview":"/cache/a.webp","thumb":"/cache/a.t.webp"},{"key":"we:42","type":"we","we_id":"42","thumb":"/cache/we.webp"}]}
    , .{});
    const items = try parseWallList(a, list_value);
    try t.expectEqual(@as(usize, 2), items.len);
    try t.expectEqualStrings("/p/a.mp4", items[0].video_file);
    try t.expectEqualStrings("/cache/a.webp", items[0].preview);
    try t.expectEqualStrings("42", items[1].we_id);
    const bad_list = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"wallpapers\":[{\"thumb\":\"relative.webp\"}]}", .{});
    try t.expectError(error.InvalidWallList, parseWallList(a, bad_list));
}

test "refresh events and line framing are bounded" {
    const t = std.testing;
    for ([_][]const u8{ "skwd.wall.applied", "skwd.wall.apply_result", "skwd.wall.outputs_changed", "skwd.wall.config_changed" }) |name| try t.expect(eventTriggersRefresh(name));
    try t.expect(!eventTriggersRefresh("skwd.wall.playback"));
    try t.expectEqual(@as(?usize, null), nextLineEnd("{\"id\":1}"));
    try t.expectEqual(@as(?usize, 8), nextLineEnd("{\"id\":1}\n{}"));
}
