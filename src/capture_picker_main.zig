const std = @import("std");
pub const safe = @import("libpearl").safe_text.safe;
pub fn main(init: std.process.Init) void {
    @import("i18n").init(false);
    @import("capture/picker.zig").run(init) catch |err| {
        std.debug.print("Pearl capture picker: {s}\n", .{@errorName(err)});
        std.process.exit(2);
    };
}
