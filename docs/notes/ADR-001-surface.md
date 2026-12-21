# ADR-001: Notes surfaces, board identity and fork packaging

- Status: accepted for implementation; **Stage 0 compositor spike not yet
  executed** (this environment has no running Wayland/Aqueous session)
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
- Pinned notes sort above unpinned notes within the notes layer. They do not
  float above ordinary application windows in v1.
- All note surfaces are hidden before lock/authentication and while the
  session is inactive using the same session/lock state the shell already
  observes; they are restored on unlock. A reminder that comes due while
  locked follows the normal notification policy (§8.2 of `PLAN.md`).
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

### 3. Notes board window

- Normal host-owned GTK window, title **Sticky Notes**, application id
  `org.aqueous.Pearl.StickyNotes` (`.desktop` file
  `org.aqueous.Pearl.StickyNotes.desktop`).
- Default 900 × 620, minimum 480 × 420, centred on the active output.
- Single instance: `pearl-notes --board` talks to the already-running notes
  service through the session-scoped notes socket at
  `$XDG_RUNTIME_DIR/pearl/<session>/notes.sock` (discovered from the Aqueous
  `hello` reply) or focuses the existing board when the shell owns it. A
  second launch activates the existing window instead of creating a second
  one. The socket lives next to `control.sock`, is created in a 0700 runtime
  directory, and checks same-UID peer credentials.
- The board is a normal window, not a layer surface, because it needs ordinary
  focus for search, pointer navigation and window management.

### 4. `pearl-notes` single-instance and desktop entry

- Launcher entry: `packaging/applications/org.aqueous.Pearl.StickyNotes.desktop`,
  `Exec=pearl-notes --board`, `Icon=org.aqueous.Pearl.StickyNotes`,
  `StartupWMClass=org.aqueous.Pearl.StickyNotes`.
- The dock matches the board's running state through the normal app-id /
  desktop-entry matching path used by other Pearl applications.
- CLI mutations (`new`, `open`, `board`, `import`) are forwarded to the
  running shell's notes service through the session-scoped `notes.sock`
  endpoint beside `control.sock` when a shell is reachable; otherwise the CLI
  takes `<store>/.lock`, loads, mutates, saves and releases it. `list` and
  `export` are read-only snapshots.

### 5. Packaging

- The fork builds upstream Pearl's existing artifacts plus `pearl-notes` and
  the `resources/notes` icon/stylesheet bundle. Icons are embedded in the
  binary gresource under `/org/libpearl/icons` so the fork does not need to
  modify `libpearl`.
- **Fork identity is not yet finalized** (open question 3 in `PLAN.md`). Until
  it is chosen, the fork installs under the upstream binary names in its own
  prefix; release packaging must use a distinct package name and must never
  overwrite an upstream Pearl installation silently. Recommended release
  identity: package `pearl-sticky-notes`, binary prefix unchanged, board app id
  as above.

## Stage 0 spike plan and evidence

The spike must run on the nested dev backend and on real Aqueous on a throwaway
branch (`notes/stage-0-spike`, never merged) and record pass/fail for:

| Criterion | Evidence | Status in this workspace |
| --- | --- | --- |
| Typing and IME candidate placement in a focused note without disturbing other windows | screen recording + compose test with a dead-key IM and a CJK IM | not run — no compositor session available |
| Click-through over empty desktop to icons and wallpaper | pointer test over a gap between notes | not run |
| Drag, resize and output hot-unplug restore | geometry before/after + store snapshot | pure clamping covered in `model.zig` tests; UI not run |
| Stacking against desktop icons, bar, dock, alt-tab and overview | screenshots per state | not run |
| Hide before lock/authentication and restore after unlock | lock/unlock recording | not run |
| Behaviour across session restart | restart recording + `notes.json` state | store restart round-trip covered by `store.zig` tests; UI not run |
| Bar widget smoke check (picker, placement, persistence) | Settings → Bar & dock screenshots | unit-level policy/model coverage only; UI not run |

This ADR is accepted provisionally so core/store/board/bar work can proceed
(the plan keeps these independent of the surface choice), and Stages 1–5 are
implemented behind it: core/store/CLI, editor/layer surfaces, board, bar
widget, images/reminders, fuzz/property and socket loopback tests all build
and pass their pure checks. The Stage 0 exit criterion "every spike criterion
has recorded pass/fail evidence" remains open until the spike runs on a
compositor-capable machine; manual UI, focus/IME, lock screen and notification
behaviour are likewise unverified without a Pearl session. If the spike fails,
apply the fallback order above and update this ADR.
