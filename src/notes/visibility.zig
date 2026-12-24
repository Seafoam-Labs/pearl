//! Pure desired/mapped visibility rules for Sticky Notes windows across
//! lock/unlock. GTK-free so the transitions run in the pure test root.
const std = @import("std");

pub const Action = enum { none, hide, present };

/// `desired` is the user intent (false after close/hide), `mapped` is the
/// window's current visibility, and `locked` temporarily hides every notes
/// surface without discarding the desired state so unlock can restore it.
pub fn action(desired: bool, mapped: bool, locked: bool) Action {
    const wanted = desired and !locked;
    if (wanted and !mapped) return .present;
    if (!wanted and mapped) return .hide;
    return .none;
}

test "lock hides notes surfaces and unlock restores the pre-lock visibility" {
    const t = std.testing;
    // Visible board/note before lock: hide on lock, present again on unlock.
    try t.expectEqual(Action.none, action(true, true, false));
    try t.expectEqual(Action.hide, action(true, true, true));
    try t.expectEqual(Action.none, action(true, false, true));
    try t.expectEqual(Action.present, action(true, false, false));
    // Closed/hidden board stays hidden across lock and unlock.
    try t.expectEqual(Action.none, action(false, false, false));
    try t.expectEqual(Action.none, action(false, false, true));
    try t.expectEqual(Action.none, action(false, false, false));
    // A window that is mapped despite no desired state is hidden.
    try t.expectEqual(Action.hide, action(false, true, false));
    try t.expectEqual(Action.hide, action(false, true, true));
    // Repeated lock cycles do not present an already mapped desired window.
    try t.expectEqual(Action.none, action(true, true, false));
}
