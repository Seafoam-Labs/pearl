# Dock opening animation — bounce while an app launches

Status: implemented 2026-12-03 (see `PROGRESS.md`); the notes below are the
original plan. Two corrections from implementation: GTK's `translate()` rejects
percentages, so the keyframes use px; and reduced motion needs an explicit
`.pearl-reduced-motion` override of the dock rule, because the generic
`.pearl-reduced-motion *` kill rule is outranked by the dock rule's
specificity. Pearl-only; no Aqueous changes.

Issue: [[FR App Dock] Animations for Apps opening](https://github.com/Seafoam-Labs/pearl/issues/245).
Reporter references the Windows 11 taskbar bounce and the KDE Plasma opening pulse.

## Decision

When a dock click cold-launches an application, its icon bounces in place until the
application's window appears, the launch fails, or a bounded timeout expires. The
animation is pure CSS, so it works on every GSK renderer today, including the Vulkan
backend the issue mentions as a future dependency — it is not one.

This is cosmetic state, not launch attribution. The deferred
[launch attribution plan](AQUEOUS_LAUNCH_ATTRIBUTION_PLAN.md) (compositor-side
`launch.register`, `launch_origin`) stays deferred and is **not** a dependency: a
false positive here costs a bounce that stops after the timeout, which is an
acceptable outcome for feedback, not identity. Do not build on xdg-activation tokens.

Scope for v1 is dock-initiated launches — what the issue asks ("when you click
them"). Launches from the launcher grid, assistant, or `pearlctl apps launch` are a
documented non-goal with an optional follow-up (P3).

## Current behavior and anchors

- `src/desktop/dock.zig` rebuilds every slot from a content hash on each sync
  (`update` → `build`); widgets are ephemeral, so any state that must survive a
  rebuild lives on the `Dock` struct and is re-applied in `build`. The one-shot
  `landed`/`pearl-drop-landed` pattern (set an owned id, re-apply the CSS class when
  the matching slot is rebuilt, clear it) is the precedent to follow.
- Launches funnel through `Dock.act` → `Dock.launchDesktop` (GIO
  `DesktopAppInfo.launch`, desktop actions, and the stale-window `.activate` →
  launch fallbacks). Clicking a running group dispatches `.activate` instead and
  must not bounce; "Open new window" in a context menu dispatches `.launch` and
  should bounce until the new window maps.
- One-shot and looping dock animations already exist in both stylesheets —
  `@keyframes pearl-dock-pickup` / `pearl-dock-landed` (dock drag) and
  `pearl-progress-indeterminate` (infinite loop) in `resources/gtk-theme.css` and
  `resources/style.css` (templated with `$scope`). Both files must stay in sync.
- Reduced motion is handled globally: `.pearl-reduced-motion * { transition: none;
  animation: none; }` in both stylesheets, and the dock's own fade checks the class
  (`Dock.animate`). A looping class needs no new gating beyond this, but see the
  hidden-surface note below.
- Group membership is resolved through `Dock.match`, so completion detection
  automatically honors the preferred-launcher policy
  ([DOCK_LAUNCH_ATTRIBUTION_PLAN.md](DOCK_LAUNCH_ATTRIBUTION_PLAN.md) P1) — if the
  launched custom entry's window matches the pin, that group resolves.

## Design

### 1. Pending state (`src/desktop/dock.zig`)

- New `Dock` field: a small list of pending launches,
  `{ desktop_id: []const u8, deadline: i64 }`, heap-owned via `a`
  (same ownership style as `landed`), freed in `clear`/`destroy`.
- `launchDesktop` marks the id pending on success only (after the GIO launch or
  `launchAction` returns without error, next to `index.remember`). Every launch
  path inside the dock — plain, desktop action, activate fallback, embedded strip —
  inherits it from one place. Errors (`StaleApplication`, `LaunchFailed`, …) never
  mark.
- Re-clicking while pending replaces the deadline (restart, not double-register).
- A single `glib.timeoutAdd` armed at the earliest deadline calls
  `self.changed(self.context)` to resync, mirroring `hideLater`.

### 2. Pure policy (`src/desktop/dock_policy.zig`)

Keep the rules pure and unit-tested like the rest of the file:

- `pub const launch_timeout_ms: i64 = 15_000` — matches the StartupNotify-era
  convention for how long a desktop environment spins before giving up.
- `pub fn launchResolved(pending: []const u8, desktop: ?[]const u8, windows: usize) bool`
  — resolved when the matching group has at least one eligible local window.
- `pub fn launchExpired(now: i64, deadline: i64) bool`.

### 3. Resolution (`Dock.update`)

After grouping windows and before the hash check: resolve every pending entry that
`launchResolved` matches against the fresh groups or that `launchExpired` reports;
if the set changed, free the entries and force a rebuild by setting `self.hash =
null` before the normal update path (the content hash intentionally excludes
transient UI state, so it cannot be relied on to re-run `build`). Rebuild-deferral
while a menu is open or a drag is active already applies and is acceptable: the
bounce class simply survives until the next actual rebuild.

### 4. Rendering (`Dock.build`)

- When a group's `desktop` is pending, add CSS class `pearl-dock-launching` to the
  slot `box` (parallel to `pearl-drop-landed`).
- CSS animates the **icon** (`image` inside the button), not the slot, so the
  running-indicator dot and slot layout stay still.
- Loop only while the dock surface is actually shown: `showState` toggles the
  animation class with `self.shown` so an autohidden dock never burns a frame loop
  invisibly. Embedded strips (taskbar presets) are always visible and unaffected.

### 5. Stylesheets (`resources/gtk-theme.css`, `resources/style.css`)

One looping keyframe, Windows-11-style bounce (translate up-and-back), in place of
the issue's "bounce or inwards animation":

```css
@keyframes pearl-dock-launch {
  0%, 100% { transform: translateY(0); }
  35% { transform: translateY(-22%); }
  70% { transform: translateY(3%); }
}
.pearl-root.$scope .pearl-dock > box.pearl-dock-launching button image {
  animation: pearl-dock-launch 900ms ease-in-out infinite;
}
```

(The `pearl-gtk` file uses the same rule with the `.pearl-gtk` scope.) The global
`.pearl-reduced-motion * { animation: none; }` rule stops the loop under reduced
motion with no extra gating, matching how `pearl-progress-indeterminate` behaves.

### Edge cases

- **Already-running app click** → `.activate`, no pending mark, no bounce.
- **Launch never maps** (app fails post-spawn, D-Bus activation hangs, window
  reports an identity that matches no group) → timeout stops the bounce. Log
  `event=dock-launch-timeout desktop={s}` at debug.
- **Autohide dock**: click hides the dock via `reveal(false)`; the animation pauses
  while hidden (above) and the deadline keeps running, so a fast launch is already
  settled when the user brings the dock back.
- **Multi-output docks**: state is per-`Dock` instance; only the output the user
  clicked bounces. Other outputs show the running dot as usual once the window
  maps. Documented behavior, not a defect.
- **Session lock**: `act` already refuses to launch while locked; nothing to add.
- **Drag/reorder while pending**: class rides on id matching in `build`, so it
  follows the slot like `pearl-drop-landed` does.
- **Up to 32 slots**: at most one looping animation per launching app; GSK handles
  CSS transform animations on the icon cheaply on all renderers.

## Phases

- **P1 — dock click bounce.** Pending state, policy, resolution, class, CSS in
  both stylesheets. Files: `src/desktop/dock.zig`, `src/desktop/dock_policy.zig`,
  `resources/gtk-theme.css`, `resources/style.css`.
- **P2 — tests and gates.** Pure unit tests in `dock_policy.zig`; native coverage
  (below); CSS warning and reduced-motion frame gates.
- **P3 — optional, separate decision:** a shared shell-side launch tracker in
  `src/ui/surfaces/manager.zig` records every Pearl-initiated launch (launcher
  grid, `assistantLaunch`, `apps_launch` control op) so docks on any output pulse
  for their matching pin. Deliberately out of scope here; the issue only asks for
  dock-click animation, and the shared tracker would need its own timeout/identity
  discussion.

## Acceptance

- Unit tests in `dock_policy.zig`: resolution only on a matching group with
  windows; expiry arithmetic; timeout constant; no free of borrowed strings.
- New native suite `tests/integration/test_dock_launch_animation.py`, following
  the `test_dock_islands.py` fixture style (private Aqueous session, fixture apps
  with `StartupWMClass`, `PEARL_TEST_LAUNCH_LOG`):
  - Pin an idle fixture app, click its dock slot, assert the launch is recorded and
    a capture before the window maps differs from the settled frame (bounce
    mid-flight), then assert the slot settles with a running indicator once the
    window maps — no class needed if the capture-diff approach proves flaky; prefer
    frame-diff plus the existing log hooks.
  - A fixture app that exits without ever mapping a window: the dock stops
    animating within the timeout window (bounded capture-diff to a still frame).
  - Reduced motion (`reduced_motion: true` preferences): no pixel change during a
    pending launch.
  - Already-running click activates and never animates.
- Gates: `test_dock_islands`, `test_desktop`, `test_dock_runtime_icons` (no
  regressions in dock rebuild/menu/drag behavior), `test_components`
  (`reduced_motion_no_recurring_frames` must still pass with a pending launch not
  running — the loop only exists while a launch is pending in the test, so also
  confirm the suite's frame counters stay idle at rest), and the Pearl run with
  `G_DEBUG=fatal-warnings` (CSS warnings fail the suites already).
- Translations: no new user-facing strings are planned. `src/desktop/dock.zig` and
  `src/desktop/dock_policy.zig` are scanned sources and line shifts land the
  `#:` references; regenerate before finishing:
  `zig build --build-file translations/build.zig extract` and
  `zig build --build-file translations/build.zig check-templates` must pass.
- Docs: link this plan from `DOCK_ISLANDS.md` if dock behavior is documented there
  at implementation time; note the feature in `docs/PROGRESS.md` per convention.

## Non-goals

- No Aqueous/wlroots changes, no xdg-activation or startup-notification plumbing,
  no revival of `launch_attribution_v1`.
- No new preference or dock setting: the existing global `reduced_motion` is the
  opt-out. (Open question for product if a per-dock toggle is later wanted:
  `dock.opening_animation` in `dock_policy.Config` plus `bar_dock_fields.zig` —
  presets match live fields and would keep working unchanged.)
- No animation for window activation, window switcher, or overview.
