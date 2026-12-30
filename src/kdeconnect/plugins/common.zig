const std = @import("std");

pub fn integer(value: std.json.Value) !i64 {
    return switch (value) {
        .integer => |number| number,
        .string => |text_value| std.fmt.parseInt(i64, text_value, 10) catch return error.InvalidNumber,
        else => error.InvalidNumber,
    };
}

pub fn boolean(value: std.json.Value) !bool {
    return switch (value) {
        .bool => |value_bool| value_bool,
        .integer => |number| if (number == 0) false else if (number == 1) true else error.InvalidBoolean,
        else => error.InvalidBoolean,
    };
}

pub fn text(value: std.json.Value, maximum: usize) ![]const u8 {
    if (value != .string or value.string.len > maximum or !std.unicode.utf8ValidateSlice(value.string)) return error.InvalidText;
    return value.string;
}

pub fn required(map: std.json.ObjectMap, names: []const []const u8) !std.json.Value {
    for (names) |name| if (map.get(name)) |value| return value;
    return error.MissingField;
}

pub fn optional(map: std.json.ObjectMap, names: []const []const u8) ?std.json.Value {
    for (names) |name| if (map.get(name)) |value| return value;
    return null;
}

pub fn asObject(value: std.json.Value) !std.json.ObjectMap {
    if (value != .object) return error.ExpectedObject;
    return value.object;
}

pub fn optionalInteger(map: std.json.ObjectMap, names: []const []const u8) !?i64 {
    const value = optional(map, names) orelse return null;
    if (value == .null) return null;
    return try integer(value);
}

pub fn optionalText(map: std.json.ObjectMap, names: []const []const u8, maximum: usize) !?[]const u8 {
    const value = optional(map, names) orelse return null;
    if (value == .null) return null;
    return try text(value, maximum);
}
