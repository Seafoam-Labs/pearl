# ADR-002: Sticky Notes CLI in `pearlctl`

- Status: accepted and implemented
- Date: 2026-12-22
- Base: Pearl `ee3dec608a80b3d44dfa09e1dea0278149cfb47e` + `sticky-notes`
- Supersedes: the `pearl-notes` CLI and `notes.sock` RPC parts of
  [ADR-001-surface.md](ADR-001-surface.md)

## Context

Sticky Notes originally shipped its own `pearl-notes` CLI, a second
session-scoped socket (`notes.sock`), a second RPC parser and a separate
frame/transfer path. That duplicated `pearlctl`'s session contract and forced
scripts to learn two command syntaxes and two output formats. The feature is
still unreleased, so there is no installed base to keep compatible.

## Decision

### Command surface

`pearlctl notes` is the only user-facing Sticky Notes CLI:

```text
pearlctl notes [--store DIR] list
pearlctl notes [--store DIR] new [TEXT] [--color COLOR] [--output OUTPUT]
pearlctl notes [--store DIR] open [ID]
pearlctl notes [--store DIR] board
pearlctl notes [--store DIR] export [FILE]
pearlctl notes [--store DIR] import FILE
pearlctl notes --help
```

`--store` is accepted in any position within the notes command. The colours
remain `yellow`, `pink`, `green`, `blue`, `purple`, `peach` and `slate`.
Old forms (`--json`, `--file`, `--board`, `version`) are removed rather than
wrapped; `pearl-notes` now rejects them with a hint pointing to `pearlctl
notes`.

Store resolution is shared by `pearlctl`, the shell service and the standalone
board host: `--store` overrides `PEARL_NOTES_DIR`, then
`$XDG_DATA_HOME/pearl/notes`, then `$HOME/.local/share/pearl/notes`. Explicit
and environment paths must be absolute.

### Output and exit codes

Every non-streaming command prints one Pearl control v1 JSON envelope on
stdout, with the same shape and error codes whether the shell or the offline
store handled it:

```json
{"pearl":1,"id":"1","ok":true,"result":{}}
{"pearl":1,"id":"1","ok":false,"err":{"code":"Locked"}}
```

The stable result shapes are:

- `list`: `{ "schema": 1, "notes": [...], "summary": {...} }`
- `new`: `{ "id": "...", "summary": {...} }`
- `open`: `{ "opened": "note" | "board", "id": ... }`
- `board`: `{ "opened": true }`
- `import`: `{ "added": N, "total": N, "written_images": N }`
- `export FILE`: `{ "path": "...", "notes": N }`

`export` without `FILE` is the single streaming exception: the raw
`pearlnotes` export document is written to stdout. Failures still print a
control-v1 error envelope.

Exit codes are `pearlctl`'s existing codes: `0` success, `2` usage, `3`
required session/display environment unavailable, and `4` operational or
service error. The envelope's `err.code` carries the stable reason
(`NotesBusy`, `Locked`, `BodyTooLong`, `NoteNotFound`, `InvalidExport`,
spool codes, etc.).

Intentional changes from the old `pearl-notes` behavior are recorded here:
old text output/`--json` modes and `pearl-notes: ...` stderr errors become
control-v1 envelopes, `list` is always the envelope, operational failures
exit `4` instead of `1`, and `export` remains raw only on stdout while writing
a file returns the envelope.

### Routing and consistency

| Command | Reachable shell, matching store | No shell, or `--store DIR` |
| --- | --- | --- |
| `list`, `export` | Local snapshot of the store document | Same local snapshot |
| `new`, `import` | Shell notes service over `control.sock` | Running standalone host for the same canonical store via GApplication command line; otherwise store lock, mutate, save atomically |
| `open`, `board` | Ask the shell to show its board/note | Exec the standalone board host |

- `notes_status` checks availability, session lock and the resolved store path.
  The client compares canonical paths; a mismatch belongs to another store and
  routes to the offline/standalone path for the selected directory.
- If the Aqueous hello or the `control.sock` connection fails because the
  runtime socket is absent or refused, the shell is treated as not running.
- Once a shell answers with an error (`Locked`, `Unavailable`, `StaleSession`,
  `DisplayMismatch`, notes/store/spool errors), the client reports that error
  and never falls back to an offline write.
- `list` and `export` intentionally stay local snapshots so up to 2,000 notes
  or a 512 MiB export never cross the 8 KiB control channel. A future strict
  read rule can add a small flush op rather than moving payloads over control.
- `--store` always bypasses the shell, because a running shell is bound to its
  own store. When no shell routes the command, `new`/`import` still try the
  running standalone host with the selected store; the host's canonical store
  identity check rejects another store with `StoreMismatch`, which routes the
  mutation back to the offline locked store path.

### Control protocol and bounded spool

The notes operations are ordinary control v1 ops on `control.sock`:

| Op | Request fields (besides envelope) | Result |
| --- | --- | --- |
| `notes_status` | none | `{available, locked, store?, summary?}` |
| `notes_new` | optional `text` **or** `blob`; optional `color`, `output` | `{id, summary}` |
| `notes_open` | optional `note_id` | `{}` |
| `notes_board` | none | `{}` |
| `notes_import` | required `blob` | `{added, total, written_images}` |

`note_id` is used instead of `id` because `id` is already the control envelope
correlation field. Per-op field allowlists stay strict. `notes_new` accepts
exclusive `text`/`blob` (neither creates an empty note), validates `color` and
`output`, and keeps the 8 KiB wire limit. `notes_status` remains answerable
while the session is locked so it can report `locked: true`; the other notes
ops run after the normal session/display checks and lock guard. Notes domain
errors pass through `src/cli/server.zig` with their specific codes instead of
becoming `Internal`.

Payloads that do not fit are staged in a private session spool next to
`control.sock`:

```text
$XDG_RUNTIME_DIR/pearl/<session>/notes-spool/<token>
```

- The client writes the blob under a 32-lowercase-hex token with exclusive
  create, mode `0600`, in a `0700` directory; control requests carry only the
  token, never a filesystem path.
- The server derives the directory from its own runtime/session, verifies
  ownership, directory/file modes, no symlinks and regular-file kind, checks
  the operation's size limit (64 KiB for `notes_new`, `max_export_bytes` for
  `notes_import`) before reading, and unlinks the file on every outcome after
  locating it.
- Tokens are one-shot. Stale files are swept when the notes service starts and
  files older than one hour are removed during periodic checkpoints; the
  client removes its staged file on failure/timeout as best effort.
- Oversized `new` blobs report `BodyTooLong`; oversized imports report
  `ExportTooLarge`.

This replaces `import_begin`/`import_chunk`/`import_commit` and keeps the
control frame limit at 8192 bytes.

### Standalone board host

`pearl-notes` is an internal GTK helper, not a user-facing CLI:

```text
pearl-notes --board [--open ID] [--store DIR]
pearl-notes --new [--text TEXT] [--color COLOR] [--output OUTPUT] [--store DIR]
pearl-notes --import --file PATH [--store DIR]
```

`pearlctl notes board|open` uses the shell when reachable; otherwise it checks
`open ID` against the local snapshot, locates `pearl-notes` beside `pearlctl`
(falling back to `PATH`), execs it with the target and selected store, and
preserves the helper's exit status. A missing display exits `3`
(`DisplayUnavailable`); startup failures exit `4` with an error envelope. The
helper keeps GApplication id `org.aqueous.Pearl.StickyNotes` for
single-instance activation and dock matching. With `handles_command_line` set,
a second launch for the same canonical store (compared after realpath
canonicalization) forwards `--board`/`--open` to the existing primary instance
through the GApplication command-line signal, which opens the board or note
there and returns its status to the caller. The same channel carries the
internal `--new`/`--import` forms when `pearlctl notes new|import` detects a
running standalone host for the same store; mutations run on the live service
and print the usual control-v1 result envelope, while a headless primary
handles the race when no UI instance exists. A second launch resolving to a
different store is rejected by the primary without touching either store,
printing a control-v1 `StoreMismatch` envelope and exiting `4`; the second
process propagates that status without printing a duplicate envelope. The
desktop entry uses `Exec=pearlctl notes board`.

The standalone host owns the store `.lock` for its lifetime. Closing the board
or note windows hides them; when no visible notes surface remains the host
quits, flushes and releases the lock. A hidden board can be reopened through
the command-line signal while another note window is still visible.

The standalone host has no session notification service; its notes service
leaves `notifications_usable` false, so due reminders stay pending instead of
being marked fired without delivery. In the shell, reminders reconcile and fire
only after the notification service becomes usable and are deferred while it is
unavailable.

### Removed code

`notes.sock`, `src/notes/rpc.zig`, its test roots/target (`test-notes-rpc`),
`Service.server`/`startServer`/`rpcHandle`/`import_buf`, the manager's notes
socket startup and the old `src/notes/cli.zig` are removed. The pure parser and
offline executor live in `src/cli/notes.zig`; path resolution and spool
helpers live in `src/notes/paths.zig` and `src/notes/spool.zig`. No
WIT/plugin contract, schema, export format or generated `.pot` changed.

## Verification

Automated checks:

- `zig build test -Doptimize=safe` — parser, protocol validation, offline
  executors, store path resolution, spool, board-host argument parsing and
  error mapping, including the control loopback target.
- `zig build test-notes-ctl -Doptimize=safe` — session/display mismatch,
  locked status, notes ops, request validation, 8 KiB reply bound, spool
  consumption/cleanup, error passthrough, and reminder notification readiness,
  deferral and coalesced-note tracking.
- `zig build build-ctl -Doptimize=safe`, `zig build build-notes
  -Doptimize=safe` and `zig build -Doptimize=safe`; `zig fmt --check`.

`src/cli/notes.zig` imports only GTK-free notes modules and std. `pearlctl`'s
existing dependency closure still links `libpearl`/GTK transitively as before;
this change adds no GTK imports or new linkage to `pearlctl`.

Manual shell checks (live board/bar refresh, lock screen, notifications,
standalone board single-instance and desktop-entry launch) require a running
Aqueous session and are recorded as unrun in this workspace; see
[../STICKY_NOTES.md](../STICKY_NOTES.md) and `FORK.md`.
