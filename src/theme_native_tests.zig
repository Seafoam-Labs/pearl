const std = @import("std");

test {
    _ = @import("theme/application_profiles.zig");
    _ = @import("theme/discovery.zig");
    _ = @import("theme/render_data.zig");
    _ = @import("theme/asset_store.zig");
}

fn ruleColor(sheet: []const u8, marker: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, sheet, marker) orelse return null;
    const open = std.mem.indexOfScalarPos(u8, sheet, start, '{') orelse return null;
    const close = std.mem.indexOfScalarPos(u8, sheet, open, '}') orelse return null;
    const decl = std.mem.trim(u8, sheet[open + 1 .. close], " ");
    if (!std.mem.startsWith(u8, decl, "color:")) return null;
    const value = std.mem.trim(u8, decl["color:".len..], " ;");
    if (!std.mem.startsWith(u8, value, "var(") or !std.mem.endsWith(u8, value, ")")) return value;
    var key: [64]u8 = undefined;
    const binding = std.fmt.bufPrint(&key, "{s}:", .{value["var(".len .. value.len - 1]}) catch return null;
    const at = std.mem.indexOf(u8, sheet, binding) orelse return null;
    const end = std.mem.indexOfScalarPos(u8, sheet, at, ';') orelse return null;
    return std.mem.trim(u8, sheet[at + binding.len .. end], " ");
}

test "checked button fills keep secondary text on the on-primary contrast role" {
    const theme = @import("theme/theme.zig");
    const template = @embedFile("settings_base_style");
    inline for (.{ .{ "pearl-dark", theme.dark }, .{ "pearl-light", theme.light } }) |pair| {
        const sheet = try theme.scopedCss(std.testing.allocator, template, pair[0], pair[1]);
        defer std.testing.allocator.free(sheet);
        try std.testing.expect(std.mem.indexOf(u8, sheet, "button:checked:not(:disabled) .pearl-subtitle") != null);
        const color = ruleColor(sheet, "button:checked:not(:disabled) .pearl-secondary") orelse return error.MissingCheckedSecondaryRule;
        try std.testing.expectEqualStrings(pair[1].on_primary, color);
    }
}

test "container-filled checked mode tiles keep text on container contrast roles" {
    const theme = @import("theme/theme.zig");
    const template = @embedFile("settings_colors");
    inline for (.{ .{ "pearl-dark", theme.dark }, .{ "pearl-light", theme.light } }) |pair| {
        const sheet = try theme.scopedCss(std.testing.allocator, template, pair[0], pair[1]);
        defer std.testing.allocator.free(sheet);
        inline for (.{ "appearance-mode", "assistant-mode" }) |mode| {
            const title = ruleColor(sheet, "button." ++ mode ++ ":checked:not(:disabled)") orelse return error.MissingModeForegroundRule;
            try std.testing.expectEqualStrings(pair[1].on_container, title);
            const secondary = ruleColor(sheet, "button." ++ mode ++ ":checked:not(:disabled) .pearl-secondary") orelse return error.MissingModeSecondaryRule;
            try std.testing.expectEqualStrings(pair[1].primary, secondary);
        }
    }
}
