//! GVariant parsing helper for the app's D-Bus glue. GTK-free so the parsing
//! rule stays unit-testable (see app_aux_tests.zig).
const std = @import("std");
const glib = @import("glib2");

/// Read a u32 out of a possibly nested variant. Some portal backends wrap
/// `Settings.Read` replies twice (`(v(v(u)))`), so unwrap a bounded number of
/// variant layers instead of assuming exactly one. Other payloads yield null.
pub fn uint32(wrapped: *glib.Variant) ?u32 {
    var current = wrapped;
    var owned: ?*glib.Variant = null;
    defer if (owned) |value| value.unref();
    for (0..4) |_| {
        const type_name = std.mem.span(current.getTypeString());
        if (std.mem.eql(u8, type_name, "u")) return current.getUint32();
        if (!std.mem.eql(u8, type_name, "v")) return null;
        const inner = current.getVariant();
        if (owned) |value| value.unref();
        owned = inner;
        current = inner;
    }
    return null;
}

test "variant uint32 unwraps nested portal variants and rejects other payloads" {
    const base = glib.Variant.newUint32(1);
    _ = base.refSink();
    defer base.unref();
    try std.testing.expectEqual(@as(?u32, 1), uint32(base));

    const one = glib.Variant.newVariant(base);
    _ = one.refSink();
    defer one.unref();
    try std.testing.expectEqual(@as(?u32, 1), uint32(one));

    // The double-wrapped shape returned by the aqueous portal backend.
    const two = glib.Variant.newVariant(one);
    _ = two.refSink();
    defer two.unref();
    try std.testing.expectEqual(@as(?u32, 1), uint32(two));

    const three = glib.Variant.newVariant(two);
    _ = three.refSink();
    defer three.unref();
    try std.testing.expectEqual(@as(?u32, 1), uint32(three));

    // Beyond the unwrap bound the value is rejected, not chased forever.
    const four = glib.Variant.newVariant(three);
    _ = four.refSink();
    defer four.unref();
    try std.testing.expectEqual(@as(?u32, null), uint32(four));

    const text = glib.Variant.newString("dark");
    _ = text.refSink();
    defer text.unref();
    const wrapped_text = glib.Variant.newVariant(text);
    _ = wrapped_text.refSink();
    defer wrapped_text.unref();
    try std.testing.expectEqual(@as(?u32, null), uint32(wrapped_text));
}
