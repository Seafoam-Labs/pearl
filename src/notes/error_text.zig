//! User-facing error text for the notes surfaces. Kept pure so mappings such
//! as duplicate note IDs stay covered without a display.
const std = @import("std");
const tr = @import("../desktop/text.zig").tr;

pub fn board(err: anyerror) []const u8 {
    return switch (err) {
        error.NotesBusy => tr("Notes are busy in another session"),
        error.TooManyNotes => tr("You have reached the note limit"),
        error.BodyTooLong => tr("This note is too long to save"),
        error.TooManyImages => tr("A note can hold up to 8 images"),
        error.ImageTooLarge => tr("The image could not be added"),
        error.InvalidExportFormat, error.CorruptExport, error.InvalidExport, error.UnsupportedSchema => tr("That is not a valid Sticky Notes export"),
        error.ExportTooLarge => tr("That export is too large to import"),
        error.MissingImageBlob, error.InvalidImageData => tr("That export has a missing or invalid image"),
        error.DuplicateNoteId => tr("A note with this ID already exists"),
        error.Unavailable => tr("Notes storage is unavailable"),
        error.NoteNotFound => tr("This note no longer exists"),
        else => tr("The change could not be saved"),
    };
}

test "board errors keep specific duplicate and transfer messages" {
    const t = std.testing;
    try t.expectEqualStrings("A note with this ID already exists", board(error.DuplicateNoteId));
    try t.expectEqualStrings("That is not a valid Sticky Notes export", board(error.InvalidExport));
    try t.expectEqualStrings("That export has a missing or invalid image", board(error.MissingImageBlob));
    try t.expectEqualStrings("The change could not be saved", board(error.Unexpected));
}
