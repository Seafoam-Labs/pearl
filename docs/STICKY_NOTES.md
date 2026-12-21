# Sticky Notes

Sticky Notes is a built-in Pearl feature: quick notes that live on the desktop
and in a searchable board, with colours, simple formatting, images and
reminders. It is native host code under `src/notes/` — not a plugin — so it can
hold focus, draw per-note desktop surfaces, use the notification service and
keep a local store across sessions.

The user-facing design and staged delivery plan live in the parent workspace
at `../PLAN.md`. The surface decision and its fallbacks are recorded in
[notes/ADR-001-surface.md](notes/ADR-001-surface.md).

## Using notes

- **Bar widget (`sticky_notes`).** Add it in Pearl Settings → Bar & dock
  (opt-in; the default bar layout is unchanged). The glyph shows a count badge
  and a recovery dot when the store was recovered from a backup. Hover text
  and the accessible name report the note count and, when one exists, the
  relative time to the next reminder — never note text.
  - Left click toggles the notes board.
  - Middle click creates a new note and opens it.
  - Right click (or the Menu key / Shift+F10) opens **New note** and **Open
    notes board**. The widget has no widget settings of its own.
- **Note window.** A compact card with a header (pin, colour palette,
  reminder, save state, delete), a formatting toolbar (bold, italic,
  underline, strikethrough, bulleted list, numbered list, add image), the
  note body and a footer with the reminder chip and a resize grip. Drag the
  header to move the note and the corner grip to resize it. Geometry is saved
  per note and clamped to the monitor.
  - Keyboard: `Ctrl+B` / `Ctrl+I` / `Ctrl+U` toggle bold, italic and
    underline for the selected text, `Ctrl+N` creates another note on the same
    output, `Ctrl+V` pastes image data when the clipboard holds an image (plain
    text pastes normally), and `Esc` closes the open palette or reminder
    popover.
  - The seven palette colours meet WCAG AA contrast in light and dark
    variants. The palette is a popover on the colour button.
  - Deleting a note from the editor or board keeps a 10-second single-slot
    undo; the board shows the undo bar until it expires or another delete
    replaces it.
  - While autosave is pending the header reads **Saving…**; failures read
    **Not saved** and retry on the next trigger.
- **Board (`org.aqueous.Pearl.StickyNotes`).** A normal window listing notes
  as responsive cards, newest-updated first with pinned notes first. Search
  matches note text; filters are **All**, **Pinned**, **Reminders** and
  **Images**. Cards show a colour strip, plain-text preview, chips for pin,
  reminder state and image count, and Open / Duplicate / Delete actions.
  Duplicate copies body, colour, images and size but drops pin and reminder
  and offsets the copy by 24 px.
  - Empty states distinguish "no notes yet", "no matches" and "nothing in
    this view", each with the matching next action (**Create a note**,
    **Clear search**, **Show all notes**).
  - Keyboard: `Ctrl+F` focuses search, `Esc` clears a non-empty search and
    otherwise closes the board, `Ctrl+N` creates a note and hides the board
    first, `Tab` / `Shift+Tab` cycles the controls and cards, and `Enter` /
    `Space` opens a focused card.
  - A recovered store shows a recovery banner explaining that a backup was
    used.
  - **Export** writes one JSON document (`.pearlnotes.json`); **Import**
    merges one, rejecting malformed files with a specific message.

## Images

The image button opens a file picker. Images are validated before decoding
(source ≤ 64 MiB, PNG/JPEG/WebP/GIF headers, dimensions ≤ 4096 × 4096), decoded
with GdkPixbuf on a worker thread, re-encoded as PNG (dropping EXIF/GPS and
other metadata) and stored content-addressed under the store's `images/`
directory. Each note holds
at most 8 images, and the blob store has a soft quota. A missing or unreadable
blob renders **Image unavailable — remove** with a remove button instead of
breaking the note.

## Reminders

The alarm button opens a reminder popover: **Later today** (+3 h), **Tomorrow
morning** (09:00 local next day), **Next week** (+7 days), a date/time field
(`YYYY-MM-DD HH:MM` local) with **Set**, **Snooze 10 minutes**, **Snooze 1
hour**, **Dismiss reminder** and **Remove reminder**. The footer chip shows
the state and local due time.

- Due reminders raise a Pearl notification with the note's first line (up to
  80 characters) and actions **Open**, **Snooze 10 min**, **Snooze 1 h** and
  **Dismiss** (the standard dismiss button). Snoozing replaces the
  notification once the new due time fires.
- Reminders that came due while the shell was not running, or while the
  session was locked, coalesce into a single "N reminders due" catch-up
  notification on start/unlock. Reminders older than 24 hours are marked
  **missed** and never notify.
- Note windows and the board are hidden while the session is locked; nothing
  is shown on the lock screen.
- Reminder state lives in the document (`scheduled`, `fired`, `snoozed`,
  `missed`) so DND, restart and lock never duplicate notifications.

## Command line: `pearl-notes`

```text
pearl-notes new [TEXT] [--color yellow|pink|green|blue|purple|peach|slate]
pearl-notes list [--json]
pearl-notes open [ID]
pearl-notes --board
pearl-notes export [FILE] [--json]
pearl-notes import FILE
pearl-notes --store DIR <command>    # use a different notes directory
pearl-notes version | help
```

`list` and `export` are read-only snapshots taken directly from the store
(under the store lock). Mutations (`new`, `open`, `--board`, `import`) are
forwarded to the running shell over the session notes socket
(`$XDG_RUNTIME_DIR/pearl/<session>/notes.sock`) so the board and bar update
without a restart; if no session service answers, the command falls back to
the offline store. `--board` and `open` start the standalone board when no
shell is running. `PEARL_NOTES_DIR` overrides the store path; otherwise it is
`$XDG_DATA_HOME/pearl/notes` (default `~/.local/share/pearl/notes`).

Exit codes: `0` success, `1` operational error (busy, corrupt import, I/O),
`2` usage error. Errors go to stderr as `pearl-notes: <message>`.

## Storage and safety

| Path | Purpose |
| --- | --- |
| `notes.json` | Canonical document (schema 1): notes, colours, geometry, reminders, images, body HTML subset |
| `notes.json.bak` | Previous good document, rotated on every successful save |
| `images/<sha256>` | Content-addressed metadata-free PNG images |
| `.lock` | Advisory single-writer lock; one service owns writes per store |
| `notes.corrupt-<time>.json` | Quarantined unreadable document copy (never deleted automatically) |

- Every load, save and import sanitizes the allowlisted rich-text subset
  (`<p>`, `<b>`, `<i>`, `<u>`, `<s>`, `<ul>`, `<ol>`, `<li>`, `<br>` and
  `<figure data-image-id="…">`); anything else is dropped.
- Saves are atomic (temp file, fsync, rename). A corrupt document is
  quarantined and the store falls back to `.bak`; the board reports recovery.
- Limits: 2,000 notes, 8 images per note, 64 MiB source image input, 10 MiB
  re-encoded PNG, 4096 px maximum dimension, 1 GiB blob quota. Exceeding a
  limit returns a specific error; the existing document is left untouched.
- Export format: `{ "format": "pearlnotes", "schema": 1, "exported_at": …,
  "notes": […], "images": [{ "id": …, "data": <base64> }] }`. Imports validate
  the envelope, limits, note fields, image references and PNG bytes; missing
  or invalid blobs reject the file. Notes receive new ids when they collide.

## Architecture

| Module | Responsibility |
| --- | --- |
| `src/notes/model.zig` | Records, palette, limits, id validation, geometry clamping, summaries |
| `src/notes/rich.zig` | Parser, serializer, sanitizer, image-reference filter, plain preview |
| `src/notes/store.zig` | Atomic document store, `.bak`, quarantine, lock, blobs, export/import |
| `src/notes/image.zig` | Header-only pre-decode bounds for PNG/JPEG/WebP/GIF |
| `src/notes/scheduler.zig` | Reminder due-time math, catch-up, snooze/dismiss/due state machine |
| `src/notes/service_core.zig` | Pure mutations, undo slot, dirty revisions, board ordering/search |
| `src/notes/service.zig` | GLib-main-context service: sole in-session writer, debounced autosave, checkpoints, reminders, RPC handler |
| `src/notes/rpc.zig` | Session-scoped `notes.sock` protocol and forwarding client |
| `src/notes/cli.zig`, `app.zig` | GTK-free CLI parsing/offline commands and the `pearl-notes` entry point |
| `src/notes/ui/common.zig` | Shared CSS/label/time helpers and standalone style install |
| `src/notes/ui/image_intake.zig` | Bounded decode and metadata-free PNG re-encode |
| `src/notes/ui/editor.zig` | Note card content: tags, toolbar, palette, reminders, images |
| `src/notes/ui/desktop.zig` | Note windows (layer-shell bottom surfaces or GTK fallback), move/resize, lock hiding, board ownership |
| `src/notes/ui/board.zig` | Board window and standalone runner |
| `src/notes/ui/bar_widget.zig` | Built-in bar button: badge, dot, tooltip, click/middle/right-click actions |

Shell integration points are intentionally small: one `policy.Item` variant and
metadata arm, one bar build arm and events, the manager's service ownership
and callbacks, the stylesheet template and resource manifest, build wiring and
docs. `src/plugins/**` and the plugin WIT contract are unchanged.

## Testing

```sh
zig build test -Doptimize=safe          # pure notes modules, fuzz/property tests + policy/bar model tests
zig build test-notes-rpc -Doptimize=safe # notes socket loopback tests
zig build build-shell -Doptimize=safe   # shell with notes wired
zig build build-notes -Doptimize=safe   # pearl-notes CLI + standalone board
```

Offline CLI smoke check:

```sh
store=$(mktemp -d)
zig-out/bin/pearl-notes --store "$store" new "hello" --color blue
zig-out/bin/pearl-notes --store "$store" list --json
zig-out/bin/pearl-notes --store "$store" export --file "$store/out.pearlnotes.json"
```

The store lock means one process writes a store at a time; point
`PEARL_NOTES_DIR` at a temporary directory for manual tests so the real notes
store stays untouched.

## Known limitations

- No sync, accounts, ink or multi-user sharing; export/import is the only
  transfer mechanism.
- Geometry is stored per output, not per workspace.
- Arrow-key moving and resizing is not implemented (the plan's Stage 2
  stretch goal); move by dragging the header and resize with the corner grip.
- Pinned notes sort first on the board; raising pinned notes above unpinned
  ones inside the layer-shell notes layer is not implemented or verified.
- Images can be added with the image button, by pasting image data with
  Ctrl+V, or by dropping an image file on a note; all three paths share the
  same bounded decode and metadata-free PNG re-encode.
- Layer-shell surfaces, focus/IME behaviour, lock screen and notifications
  could not be exercised inside this workspace (no compositor or Pearl session
  available); the compile, unit and offline CLI checks are the recorded
  evidence. See `../FORK.md` status and `notes/ADR-001-surface.md`.
