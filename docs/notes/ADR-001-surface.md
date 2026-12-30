# ADR-001: Notes surfaces, board identity and fork packaging

- Status: accepted for implementation; Stage 0 evidence recorded from private
  Aqueous sessions (remaining open items are listed below)
- Date: 2026-12-20
- Base: Pearl `ee3dec608a80b3d44dfa09e1dea0278149cfb47e`

## Context

Microsoft Sticky Notes floats notes above the desktop. Pearl's existing
windowing surfaces are the bar, dock, notification/toast popups, managed
plugin overlays and a desktop-icons surface, all owned by
`src/ui/surfaces/manager.zig`. Plugin overlays are output-sized scene surfaces
with no guaranteed keyboard focus and are tied to the `pearl:plugin@0.2.0`
guest contract, which this fork does not change. Sticky Notes therefore uses
host-owned GTK4 + `gtk4-layer-shell` surfaces under `src/notes/ui/`, not the
plugin overlay path.

Pearl's shell already links `gtk4-layer-shell-0` (see `build.zig`), and desktop
icon views use layer surfaces managed by the shell. The notes layer reuses that
binding but owns its surfaces and geometry in `src/notes/`.

## Decision

### 1. Desktop notes layer: one layer-shell surface per note (preferred)

- Each visible note is its own `gtk4-layer-shell` `GtkWindow` with:
  - layer `bottom` (above the wallpaper/desktop icons, below ordinary
    application windows),
  - namespace `pearl:notes`,
  - keyboard mode `on-demand` (a note only takes focus when clicked or
    focused programmatically),
  - exclusive zone `0`, anchored top/left with margins from the note's stored
    `(x, y)` geometry on its saved output.
- Note rectangles are bounded to `250–540 × 196–520` logical pixels and clamped
  into the output's work area on restore. An output that disappears restores
  its notes on the primary output, clamped, and marks them dirty.
- Pinned notes sort first in the notes board. The desktop notes layer does
  not restack pinned surfaces above unpinned ones: layer-shell has no standard
  restack request, so this remains a known limitation. Pinned notes do not
  float above ordinary application windows in v1.
- A note explicitly opened from the board, CLI or notification is raised to
  the `overlay` layer while it has focus so it is reachable when tiled or
  fullscreen apps cover the desktop, then returns to `bottom` when focus
  leaves. Notes shown at rest remain desktop cards below ordinary windows.
- All note surfaces and a visible notes board are hidden before
  lock/authentication and while the session is inactive using the same
  session/lock state the shell already observes; surfaces that were visible
  before locking are restored on unlock while hidden ones stay hidden. A
  reminder that comes due while locked idles until unlock and then follows
  the normal catch-up notification policy.
- Empty desktop space is never covered because no full-screen input surface is
  created.

### 2. Fallbacks, in order

If the Stage 0 spike shows that per-note surfaces misbehave (IME candidate
placement, focus retention, stacking or alt-tab), switch in this order without
changing the model, store, board or bar widget:

1. One work-area-sized layer surface on `bottom` with the input region limited
   to note rectangles.
2. Ordinary undecorated GTK windows registered with Pearl's window layer,
   accepting normal stacking and alt-tab.
3. Board-only notes: the board window is the only notes surface; the desktop
   layer is omitted.

The notes layer takes fallback 2 automatically when the GDK display is not
Wayland or when `gtk-layer-shell` reports the protocol unavailable. It probes
the display type before querying `gtk4-layer-shell`, because the library
asserts on non-Wayland displays. The undecorated GTK-window path was exercised
with the standalone board host on Xwayland (no layer-shell) in a private
session: the board is a plain `GtkApplicationWindow`, opened notes are
undecorated, non-resizable `GtkWindow`s, and no GTK warnings occur.

### 3. Notes board window

- Normal host-owned GTK window, title **Sticky Notes**, application id
  `org.aqueous.Pearl.StickyNotes` (`.desktop` file
  `org.aqueous.Pearl.StickyNotes.desktop`).
- Default 900 × 620, minimum 480 × 420, centred on the active output.
- Single instance: `pearlctl notes board` (and `open`) asks the already-running
  notes service over the session's `control.sock` (`notes_board` / `notes_open`)
  to show the shell-owned board. With no shell, it execs the internal board
  host `pearl-notes --board [--open ID] [--store DIR]`. Its GApplication id
  activates the existing standalone instance instead of creating a second
  one; later launches for the same canonical store forward `--open ID` through
  the command-line signal, and a launch for a different store is rejected
  (`StoreMismatch`, exit `4`) without mixing note stores.
- The board is a normal window, not a layer surface, because it needs ordinary
  focus for search, pointer navigation and window management.

### 4. `pearlctl notes` CLI, board host and desktop entry

See [ADR-002-pearlctl-cli.md](ADR-002-pearlctl-cli.md) for the full CLI,
output, routing, control-op and spool contract.

- Launcher entry: `packaging/applications/org.aqueous.Pearl.StickyNotes.desktop`,
  `Exec=pearlctl notes board`, `Icon=org.aqueous.Pearl.StickyNotes`,
  `StartupWMClass=org.aqueous.Pearl.StickyNotes`.
- The dock matches the board's running state through the normal app-id /
  desktop-entry matching path used by other Pearl applications.
- `pearlctl notes` is the only user-facing notes CLI. `new`/`open`/`board`/
  `import` are forwarded to the running shell through `control.sock` notes ops
  (with one-shot spool tokens for payloads over 8 KiB) when the shell is
  reachable and bound to the same canonical store; shell errors never fall
  back to offline writes. Offline mutations take `<store>/.lock`, load, mutate,
  save and release it; `list` and `export` are local read-only snapshots.
- `pearl-notes` is only the internal standalone GTK board host
  (`--board [--open ID] [--store DIR]`); the separate `notes.sock` RPC and old
  CLI parser are removed. In the shell, reminders only reconcile and notify
  when the notification service is usable; while it is unavailable they stay
  pending. The standalone host has no session notification service, so its
  due reminders stay pending rather than being consumed without delivery.

### 5. Packaging

- The fork builds upstream Pearl's existing artifacts (including `pearlctl`
  with `notes` subcommands) plus the `pearl-notes` board host and the
  `resources/notes` icon/stylesheet bundle. Icons are embedded in the
  binary gresource under `/org/libpearl/icons` so the fork does not need to
  modify `libpearl`.
- **Fork identity is not yet finalized**. Until it is chosen, the fork
  installs under the upstream binary names in its own prefix; release
  packaging must use a distinct package name and must never overwrite an
  upstream Pearl installation silently. Recommended release identity: package
  `pearl-sticky-notes`, binary prefix unchanged, board app id as above.

## Stage 0 spike plan and evidence

The spike must run on the nested dev backend and on real Aqueous on a throwaway
branch (`notes/stage-0-spike`, never merged) and record pass/fail for:

| Criterion | Evidence | Status in this workspace |
| --- | --- | --- |
| Typing and IME candidate placement in a focused note without disturbing other windows | private Aqueous + gtk-mcp widget captures and virtual-keyboard typing; compose test with a dead-key IM and a CJK IM | Partial: a focused layer-shell note accepted virtual-keyboard text and saved it; an explicitly reopened note remapped to `overlay`, grabbed keyboard focus and focused its text view, then returned to `bottom` on focus loss; note surfaces stayed out of the normal window list. Dead-key/CJK IME candidate placement and screen recording were not run because no IM framework is installed in this environment; the nested dev backend was not re-run. |
| Click-through over empty desktop to icons and wallpaper | pointer test over gaps between notes in a two-output private Aqueous session | Pass: clicking a desktop icon covered by a note focused the note and left the icon unselected; clicking an uncovered icon selected it; right-clicking an empty wallpaper gap opened the desktop context menu. |
| Drag, resize and output hot-unplug restore | geometry before/after + store snapshot; integration `test-sticky-notes` | Partial: output hot-unplug re-homed the note geometry to the primary output and persisted it (`manager-output-hot-unplug-rehomes-and-persists-note-geometry`); pure clamping is covered by `model.zig`/fuzz tests. Live pointer drag/resize was not re-run in this pass. |
| Stacking against desktop icons, bar, dock, alt-tab and overview | private Aqueous pointer checks, scene graph and gtk-mcp captures | Pass for desktop icons, bar/dock and normal window list: notes rendered above desktop icons when clicked, desktop input passed through gaps, note layer surfaces are absent from the normal window list (alt-tab), bar/dock stay in higher layers, and an opened note raised to `overlay` above tiled/float/fullscreen windows. Overview and mixed-scale overview captures were not run. |
| Hide before lock/authentication and restore after unlock | integration `test-sticky-notes` lock/unlock cycle plus gtk-mcp before/after captures | Pass: while locked, all `pearl:notes` layer surfaces disappeared (scene count 0), the board and note windows were unmapped/hidden and mutations were rejected; unlock restored only previously visible surfaces, and a due reminder deferred while locked and fired after unlock. |
| Behaviour across session restart | store restart round-trip tests; integration standalone/shell launch and recovered-store startup | Partial: recovered-store startup and standalone launch/reopen pass; the store/reminder state round-trips through `store.zig` tests. A full live shell restart with geometry/reminder recordings was not separately captured. |
| Bar widget smoke check (picker, placement, persistence) | private Aqueous runtime smoke on both outputs via gtk-mcp + Preferences API | Pass for runtime smoke: both outputs showed the badge (`2`), next-reminder/recovery tooltip and recovery dot; left click toggled the board, middle click created and opened a note, right click opened the New note/Open notes board popup and its Open action presented the board, and the badge/tooltip updated to 3 notes. The widget was added through preferences and persisted; the Settings → Bar & dock picker page was not opened in this pass. |

This ADR is accepted for implementation, and Stages 1–5 are implemented behind
it: core/store/CLI, editor/layer surfaces, board, bar widget, images/reminders,
fuzz/property, `pearlctl notes` and control v1 loopback tests all build and
pass their autotest checks. Stage 0 evidence was collected on private Aqueous
headless sessions (installed `/usr/bin/aqueous`) with the production shell and
standalone board host: focus/typing, click-through, desktop-icon stacking, lock
hide/restore, image paste/picker validation and bar-widget actions are recorded
above, and `test-sticky-notes` covers manager/session wiring, reminders,
lock/unlock, spool, hot-unplug, notifications and standalone forwarding.
Private headless GTK sessions also emitted `Gdk-WARNING`
presentation-feedback diagnostics around a bar-popover open and a GVFS
volume-monitor warning from the native file chooser; no notes-widget warnings
or criticals remained. Remaining open items are dead-key/CJK IME candidate
placement, a nested-backend pass, live drag/resize, and overview stacking; if
IME placement or focus retention fails in a real desktop session, apply the
fallback order above and update this ADR.
