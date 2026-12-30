# Sticky Notes

Sticky Notes is a built-in Pearl feature: quick notes that live on the desktop
and in a searchable board, with colours, simple formatting, images and
reminders. It is native host code under `src/notes/` — not a plugin — so it can
hold focus, draw per-note desktop surfaces, use the notification service and
keep a local store across sessions.

The surface decision and its fallbacks are recorded in
[notes/ADR-001-surface.md](notes/ADR-001-surface.md); the CLI, control
protocol and standalone-helper decisions are in
[notes/ADR-002-pearlctl-cli.md](notes/ADR-002-pearlctl-cli.md).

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
  per note and clamped to the monitor. A note opened from the board, CLI or a
  notification is raised above app windows while focused, then returns to the
  desktop layer when focus leaves. Pinned notes sort first in the board; the
  desktop notes layer does not restack pinned notes above unpinned ones.
  - The header **Delete** action removes the note; the separate **Close**
    button hides the note window without deleting it, returning it to the
    board.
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
    otherwise closes the board, `Ctrl+N` creates a note above the board,
    `Tab` / `Shift+Tab` cycles the controls and cards, and `Enter` / `Space`
    opens a focused card.
  - A recovered store shows a recovery banner explaining that a backup was
    used.
  - **Export** writes one JSON document (`.pearlnotes.json`); **Import**
    merges one, rejecting malformed files with a specific message. A duplicate
    note ID in the export reports **A note with this ID already exists**
    instead of the generic save error.
  - While the session is locked the board and note windows are hidden; a
    board that was visible before locking is presented again after unlock,
    while a board that was already hidden stays hidden.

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
  **Dismiss** (the standard dismiss button). Activating the notification body
  opens the note. Handling an action closes the notification and releases the
  service notification slot for every note it tracked; the next due time
  posts a fresh notification.
- Reminders that came due while the shell was not running, or while the
  session was locked, coalesce into a single "N reminders due" catch-up
  notification on start/unlock. Activating it opens the board when more than
  one note is due; Snooze and Dismiss apply to every note tracked by the
  notification. Reminders older than 24 hours are marked **missed** and never
  notify.
- Reminder reconciliation waits until the shell's notification service can
  actually deliver. While it is unavailable or still starting, due reminders
  stay scheduled and are delivered once notifications become usable; they are
  never marked fired without a notification.
- The standalone `pearl-notes` board host has no session notification service,
  so due reminders stay pending there and no notification is raised.
- Note windows and the board are hidden while the session is locked; nothing
  is shown on the lock screen.
- Reminder state lives in the document (`scheduled`, `fired`, `snoozed`,
  `missed`) so DND, restart and lock never duplicate notifications.

## Command line: `pearlctl notes`

```text
pearlctl notes [--store DIR] list
pearlctl notes [--store DIR] new [TEXT] [--color yellow|pink|green|blue|purple|peach|slate] [--output OUTPUT]
pearlctl notes [--store DIR] open [ID]
pearlctl notes [--store DIR] board
pearlctl notes [--store DIR] export [FILE]
pearlctl notes [--store DIR] import FILE
pearlctl notes --help
```

`--store` may appear in any position within the notes command and overrides
`PEARL_NOTES_DIR`, then `$XDG_DATA_HOME/pearl/notes`, then
`$HOME/.local/share/pearl/notes`. The store directory may be a temporary path
for manual tests so the real notes store stays untouched.

All non-streaming commands print a Pearl control v1 JSON envelope on stdout,
whether the shell or the offline store handled the request:

```json
{"pearl":1,"id":"1","ok":true,"result":{"schema":1,"notes":[],"summary":{}}}
{"pearl":1,"id":"1","ok":false,"err":{"code":"NotesBusy"}}
```

`export` without `FILE` is the single streaming exception and writes the raw
`pearlnotes` export document to stdout; errors are still envelopes. Result
shapes are: `list` `{schema, notes, summary}`, `new` `{id, summary}`, `open`
`{opened, id}` (`opened` is `"note"` or `"board"`), `board` `{opened:true}`,
`import` `{added, total, written_images}` and `export FILE` `{path, notes}`.
Exit codes are `0` success, `2` usage, `3` required session/display environment
unavailable and `4` operational or service error; `err.code` carries the
stable reason (`NotesBusy`, `Locked`, `BodyTooLong`, `NoteNotFound`,
`InvalidExport`, spool codes, etc.).

Routing and consistency:

- `list` and `export` are read-only snapshots of the saved store document, so
  large lists/exports never cross the bounded control channel and do not take
  the writer lock.
- `new` and `import` are forwarded to the running shell's notes service over
  `control.sock` so the board and bar update immediately. With no reachable
  shell but a running standalone board bound to the same canonical store they
  are forwarded to that board host through its GApplication command-line
  signal; otherwise they take the store lock, mutate and save atomically.
- `open` and `board` ask the running shell to show its board/note; with no
  shell they exec the internal `pearl-notes --board [--open ID] [--store DIR]`
  standalone board host (looked up beside `pearlctl` first, then `PATH`).
- `--store DIR` always bypasses the shell because a running shell is bound to
  its own store. The client also compares the canonical store path reported by
  the shell's `notes_status`; a mismatch uses the selected directory offline
  instead of writing elsewhere.
- Shell errors (`Locked`, `Unavailable`, `StaleSession`, `DisplayMismatch`,
  store/spool errors) are reported and never fall back to an offline write. A
  missing/refused runtime socket means the shell is not running.

Control protocol additions (`src/cli/protocol.zig`) are `notes_status`,
`notes_new`, `notes_open` (with `note_id`), `notes_board` and `notes_import`.
`notes_status` remains answerable while locked so it can report
`locked:true`; the mutations run after the normal session/display checks and
lock guard. The control frame limit stays 8192 bytes. Larger `new` text or
import payloads are staged as one-shot 32-hex tokens in
`$XDG_RUNTIME_DIR/pearl/<session>/notes-spool/<token>` (0700 directory, 0600
exclusive files, same-UID/no-symlink/mode/size validation); requests carry only
the token, the shell unlinks the file on every outcome, and stale files are
swept at service start and after one hour during checkpoints. No filesystem
paths travel in control requests.

The internal board host keeps the GApplication id
`org.aqueous.Pearl.StickyNotes`, and the desktop entry launches
`Exec=pearlctl notes board`. Old `pearl-notes` CLI invocations fail with a
short usage hint pointing to `pearlctl notes`. A second launch for the same
canonical store forwards `--board`/`--open` (and internal `--new`/`--import`
mutations from `pearlctl`) to the already-running standalone instance through
the GApplication command-line signal, reopening its board or note instead of
creating a second instance. Store identity compares canonical paths so symlink
aliases of the same directory match. A launch for a different store is
rejected without touching either store: exit `4` with a control-v1
`StoreMismatch` error envelope.

The standalone host holds the store's `.lock` while it runs. Closing the board
or every note window leaves no visible notes surface and quits the host,
releasing the lock and flushing pending saves; while another note window is
still visible, a closed board stays resident and can be reopened with
`pearlctl notes board` or `pearlctl notes open ID`.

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
  or invalid blobs reject the file. Duplicate or colliding note ids in the
  export or against existing notes reject the whole import with
  `DuplicateNoteId`; ids are never reassigned and a failed import leaves the
  store untouched.

## Architecture

| Module | Responsibility |
| --- | --- |
| `src/notes/model.zig` | Records, palette, limits, id validation, geometry clamping, summaries |
| `src/notes/rich.zig` | Parser, serializer, sanitizer, image-reference filter, plain preview |
| `src/notes/store.zig` | Atomic document store, `.bak`, quarantine, lock, blobs, export/import |
| `src/notes/image.zig` | Header-only pre-decode bounds for PNG/JPEG/WebP/GIF |
| `src/notes/scheduler.zig` | Reminder due-time math, catch-up, snooze/dismiss/due state machine |
| `src/notes/service_core.zig` | Pure mutations, undo slot, dirty revisions, board ordering/search |
| `src/notes/service.zig` | GLib-main-context service: sole in-session writer, debounced autosave, checkpoints, reminders, control-op helpers and spool consumption |
| `src/notes/paths.zig`, `spool.zig` | Shared store-path resolution and bounded one-shot session spool |
| `src/cli/notes.zig` | GTK-free `pearlctl notes` parser, offline executor and control-reply/request helpers |
| `src/notes/app.zig` | Internal `pearl-notes --board [--open ID] [--store DIR]` standalone board host |
| `src/notes/ui/common.zig` | Shared CSS/label/time helpers and standalone style install |
| `src/notes/ui/image_intake.zig` | Bounded decode and metadata-free PNG re-encode |
| `src/notes/ui/editor.zig` | Note card content: tags, toolbar, palette, reminders, images |
| `src/notes/ui/desktop.zig` | Note windows (layer-shell bottom surfaces or GTK fallback), move/resize, lock hiding, board ownership |
| `src/notes/ui/board.zig` | Board window and standalone runner (single-instance command-line forwarding, store-path validation) |
| `src/notes/ui/bar_widget.zig` | Built-in bar button: badge, dot, tooltip, click/middle/right-click actions |

Shell integration points are intentionally small: one `policy.Item` variant and
metadata arm, one bar build arm and events, the manager's service ownership
and callbacks, the stylesheet template and resource manifest, build wiring and
docs. `src/plugins/**` and the plugin WIT contract are unchanged.

## Testing

```sh
zig build test -Doptimize=safe           # pure notes modules, parser/offline/control checks + policy/bar model tests
zig build test-notes-ctl -Doptimize=safe  # control v1 loopback tests (needs GLib main loop)
zig build build-shell -Doptimize=safe    # shell with notes wired
zig build build-notes -Doptimize=safe    # internal pearl-notes board host + desktop/icon assets
zig build build-ctl -Doptimize=safe      # pearlctl with `notes` subcommands
```

Offline CLI smoke check:

```sh
store=$(mktemp -d)
zig-out/bin/pearlctl notes --store "$store" new "hello" --color blue
zig-out/bin/pearlctl notes --store "$store" list
zig-out/bin/pearlctl notes --store "$store" export "$store/out.pearlnotes.json"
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
- Layer-shell surfaces, focus/IME behaviour, lock screen, notifications, live
  shell bar/board refresh and standalone board single-instance activation
  could not be exercised inside this workspace (no compositor or Pearl session
  available); the compile, pure/control-loopback tests and offline CLI checks
  are the recorded evidence. See `FORK.md` status, `notes/ADR-001-surface.md`
  and `notes/ADR-002-pearlctl-cli.md`.
