# Pearl implementation progress

## The dock bounces a slot while its app cold-launches, December 3, 2026

Clicking a dock slot for an app that is not running gave no feedback for the
seconds before its window appeared, so the click read as a failure and invited a
second one. The dock now records the slot as launching when `launchDesktop()`
dispatches through GIO, and while the record is pending `build()` adds
`pearl-dock-launching` to that slot's box (`src/desktop/dock.zig`); CSS bounces
the icon in place through the `pearl-dock-launch` keyframes in
`resources/gtk-theme.css` and `resources/style.css` (GTK's `translate()`
rejects percentages, so the bounce uses pixel offsets).

The record resolves in `update()`, where the window groups are already
recomputed: `dock_policy.launchResolved()` compares the slot group's local
window count against the count taken at click time, and the bounce stops when
the group grows. A launch that never maps a window, because its Exec fails or
the app exits immediately, is dropped after `launch_timeout_ms` (15 seconds)
by a GLib timeout that logs `event=dock-launch-timeout`. The animation is gated
to the icon node rather than the slot box so the dock row never moves, and
while the dock is autohidden the panel keeps `pearl-dock-hidden`, which the CSS
uses to stop the animation: a live clock there would keep waking the panel once
a frame behind the screen edge. Under reduced motion the icon stays still.
The generic `.pearl-reduced-motion` stop rule is outranked by the dock-scoped
animation's specificity, so the still state is an explicit override.

`tests/integration/test_dock_launch_animation.py`
(`zig build test-dock-launch-animation`) drives the real Aqueous session: a
fixture that sleeps 2.5 seconds before mapping its window is cold-launched from
a pin, and capture diffs show the icon bouncing, settling when the window
maps, staying still under reduced motion, ignoring a running slot's click, and
stopping after the timeout.

## Wi-Fi profiles created from the panel now persist, October 9, 2026

Connecting a new access point asked NetworkManager for a volatile profile with
autoconnect disabled and `psk-flags=NOT_SAVED`, so the password was dropped on
disconnect: the network could not come back after a reboot and could not be
reached from the greeter, which has no network code and no secret agent. The
`AddAndActivateConnection2` payload in `src/services/network.zig` now enables
autoconnect and omits both the `persist` option and the secret flags, for open
and secured networks alike.

What the omission means was measured against the pinned NetworkManager 1.58.1
checkout in `.cache/NetworkManager`, not assumed:

- `src/core/nm-manager.c:6843` initialises `persist_mode` to
  `PERSIST_MODE_TO_DISK`; only a `"volatile"` option selects in-memory.
- `src/core/settings/nm-settings-connection.c:782` gates storage on
  `secret_is_system_owned()`, which is true when the agent's reply carries
  neither `AGENT_OWNED` nor `NOT_SAVED`. Pearl's reply carries no flags, so
  NetworkManager stores the password itself; `:1041` then keeps a disk profile on
  disk for a system-owned secret.
- `connection.permissions` stays unset, so the profile is system scope, the only
  scope that can be active before login.
- Adding and deleting a permission-less profile both authorize as
  `settings.modify.system` (`nm-settings.c:2718` and
  `get_modify_permission_basic`, `nm-settings-connection.c:1932`), so one polkit
  decision covers the create and its cleanup, and `auth_admin_keep` caching means
  no second dialog.

An abandoned attempt is removed rather than left behind, because NetworkManager
stores the secret when the agent replies, before wpa_supplicant confirms it: a
wrong password followed by a cancel would otherwise leave an autoconnecting
profile holding that wrong secret. `activated()` keeps the profile path from the
create reply's first out-arg (previously discarded) and `deleteCreated()` issues
`Settings.Connection.Delete` for it when the operation is cancelled
(`cancelledDone`), when a cancelled activation is deactivated (`cleanupDone`), or
when the device reports a failed activation (state 120 in `read()`). A confirmed
activation clears the handle instead, and the profile then appears as a saved
row. `begin()` clears a stale handle so a new operation never inherits one.

Known gaps, also stated in `docs/CONNECTIVITY.md`: if the create reply never
arrives because the 90-second deadline fired first, or the daemon's bus owner is
replaced mid-attempt, there is no handle to delete and the entry stays. It is
then an ordinary saved row that the network editor removes.

The fake daemon stopped pretending the profile is temporary. It registers each
created profile as a real `Settings.Connection` exposing `GetSettings` and
`Delete`, names it after the SSID because Pearl sends no `connection.id`, lists
it in `Device.AvailableConnections` so it maps to the adapter, and names the live
conversation's profile in `CancelGetSecrets` instead of a fixed path. A
`fail_device` command drives device state 120 for the rejected-credentials path.
New checks: the created profile becomes a saved row with its label, security and
device, and each of the three abandonment paths deletes exactly the profile that
attempt created.

Checks actually run:

- `zig build -Doptimize=ReleaseSafe`: pass.
- `zig build test -Doptimize=ReleaseSafe`: 278 of 278, but only after a separate
  commit added `greeter-form` and `greeter-selection` to the
  `src/core/log_events.zig` catalog. Both were emitted by `41b4a17` without
  catalog entries, so the pure suite was already red before this change.
- `zig build test-connectivity -Doptimize=ReleaseSafe`: all 31 checks pass,
  recorded in `artifacts/t08/latest/`. Its action log shows seven created
  profiles and four deletions: the retry-until-right connect and the WPA3 connect
  keep theirs, the cancelled prompt, the deactivated late activation and the
  rejected credentials each delete theirs, the profile created before the daemon
  owner was replaced is not deleted, which is the documented gap, and the profile
  created after the bus restart is deleted while shutdown drains pending calls.
- `zig build test-settings-pages -Doptimize=ReleaseSafe`: pass; it shares the
  fixture and cancels a connect by leaving the page. Its regenerated evidence
  under `artifacts/settings-navigation/` was reverted, since it is not this
  change's record.
- `zig build test-settings-lifecycle -Doptimize=ReleaseSafe`: fails on this
  machine at the output-removal step, `eventually_status(... popup is None)`
  after `wlr-randr --output ... --off`, reproduced identically from stashed HEAD
  sources, so it is not caused by this change. The committed evidence for that
  suite was recorded on the reference machine.

Not verified here, needing a real radio on an image whose polkit grants
`settings.modify.system`: the keyfile's `0600` mode and root ownership under
`/etc/NetworkManager/system-connections/`, `autoconnect=yes` with a non-empty
`psk` in `nmcli --show-secrets connection show <SSID>`, re-activation after a
NetworkManager restart and after a radio cycle, that a wrong password followed by
a cancel leaves no keyfile, and whether repeated autoconnect failures make
NetworkManager block that SSID.

## Clipboard & capture as a launcher-style centered panel, October 8, 2026

The clipboard & capture pane now opens the way the launcher does: screen-centered
regardless of `popup.placement`, focus in a history filter on open, and a
`pearlctl clipboard toggle` operation that closes it on the second press, so an
Aqueous keybind can drive it. Pearl still installs no keybindings of its own;
the binding lives in Aqueous configuration and spawns `pearlctl`.

The pane is not a new surface. It remains a pane of the shared popup layer
surface, so the work was per-pane placement, focus and toggle plus a view
rewrite:

- `clipboard_toggle` joins the existing pane-toggle dispatch arm and the wire
  schema's clipboard family (optional `output`); `clipboard show` and
  `capture show` are unchanged, and `capture show` still ends with focus in the
  region entry because it moves focus after the pane opens.
- `positionPopup` centers `.clipboard_capture` the way it centers the launcher,
  keeping the 600x560 size and the `popup.max_width/max_height` clamps.
- The history view replaces its box of button cards with the launcher's list
  shape: `StringList` + `SingleSelection` + `ListView` with a signal factory, a
  `setSearchDelay(0)` filter entry named `clipboard-search`, capture-phase
  Up/Down/Delete handling on the entry, and Enter through the entry's activate.
  Enter or a single click on a row publishes through `Clipboard.select` and
  dismisses; Delete removes without publishing. Rows keep their preview label,
  160x96 PNG thumbnail and Copy/Delete buttons, so the pointer path survives.
- Recycling: a row resolves its entry from the list item's current position,
  because ListView reuses row widgets. `GtkSignalListItemFactory::teardown`
  fires after GTK has disposed the row's children, so it only frees the
  bookkeeping record; the button handlers are disconnected in `View.destroy`,
  which runs before the surface's widget tree goes. Disconnecting them in
  teardown aborted under `G_DEBUG=fatal-warnings` with `instance with invalid
  (NULL) class pointer`, measured with a gdb run of the suite.
- Filtering is a case-insensitive substring match over casefolded previews,
  folded once per entry per model change and once per query edit.

Docs: `docs/CLIPBOARD_CAPTURE.md` leads with the centered panel, a key contract
table, the recommended Aqueous keybind and the reopen routes after a capture;
`docs/DESKTOP.md` gains `clipboard_toggle` in the Control v1 operation list and
a pointer from the launcher paragraph.

Checks actually run:

- `zig build -Doptimize=ReleaseSafe` and `zig build test -Doptimize=ReleaseSafe`:
  pass, including `clipboard toggle` parse and usage cases.
- `zig build test-clipboard-capture -Doptimize=ReleaseSafe`, unqualified against
  the cached composite Aqueous prefix: all 18 checks pass, recorded in
  `artifacts/t14/latest/`. New: toggle opens centered (the rect is asserted
  against the output usable area from `status.popup`), a second toggle closes
  it, typing filters, Down then Enter publishes through `wl-paste`, Delete
  decrements history, Escape dismisses, a no-match filter keeps history and
  shows a hint, and row Copy/Delete buttons under `wlrctl` pointer clicks
  publish-and-close and remove-without-publishing respectively. The existing
  capture keyboard, transform, privacy, lifetime and theme checks are unchanged
  and pass.
- `zig build test-surfaces -Doptimize=ReleaseSafe`, unqualified: pass, recorded
  in `artifacts/t05/latest/`; the popup clamping, Escape and arbitration
  assertions cover the shared placement change.
- `test-dock-islands` and `test-launcher-calculator` fail on this machine for
  reasons unrelated to this change, reproduced identically on a clean tree: the
  dock suite's pearl aborts on a `gdk_frame_timings_throttling_hint`
  Gdk-WARNING at the fullscreen step under `G_DEBUG=fatal-warnings` with the
  off-pin composite compositor, and the calculator suite reads a protocol XML
  from the reference machine's checkout path. The dock suite's font-20
  clipboard re-shoot therefore did not regenerate on this machine.

## Brightness OSD, October 4, 2026

The themed OSD card now appears for external brightness changes, the same way
the volume card already appears for external `wpctl`/`pactl` writes, and
Pearl's own confirmed writes switched from the generic text popup to the same
card. `src/services/brightness_feedback.zig` mirrors the audio observer: every
scan diffs a complete snapshot of the selected backlight (device name plus
displayed percent) and emits `.brightness`, or suppresses the event as a first
snapshot, a repeat, a device rename, or a removal.

External writes were invisible because the only scan triggers were the
directory monitor on the backlight root (device add/remove), the panel-open
two-second poll, and Pearl's own SetBrightness confirmation. A `brightnessctl`
run writes `<root>/<device>/brightness`, one level below the monitored
directory. Measured with a Gio probe on this machine: the directory monitor
emits nothing for the nested write while a single-file monitor emits
CREATED/CHANGED/CHANGES_DONE. All writer paths (root, unprivileged via logind,
brightness daemons) converge on that one sysfs write, so one file monitor on
the selected device covers them. The pinned gobject package already exports
`gio.File.monitor`; no binding regeneration was needed.

Policy decisions:

- Change detection compares the displayed percent, not the raw sysfs value:
  it matches the card's unit and avoids card churn from firmware micro-steps.
- Only the selected backlight is monitored; external writes to non-selected
  devices stay quiet, the same policy as non-default sinks.
- The volume card's widgets and `pearl-volume-osd` CSS are reused; the
  brightness variant swaps in the display-brightness icon, the localized
  caption and the percent, and the meter's accessible label follows the
  content. No long-label bound applies: the caption is fixed and the device
  name is not rendered on the card.
- Generic-text suppression is keyed to the same ownership rule as volume: an
  `.applied` event queues no text while the snapshot observer owns brightness
  feedback. A failed write changes no sysfs file, so the observer emits
  nothing and the error text stays the only feedback; there is no path from a
  denial to a success card.
- Card invalidation mirrors volume: displayed or pending brightness content
  drops when the backlight becomes unavailable or the selected device
  changes. A percent difference alone does not drop the card, because the
  next observed delta replaces it on the same surface; the drop path destroys
  the layer surface and the suite counts surface creations.

Rejected:

- Periodic polling: forever wakeups, misses fast bursts, and more machinery
  than reusing the existing FileMonitor path.
- Monitoring every backlight device's `brightness` file: per-device arrays
  and cleanup for a case that is deliberately quiet.
- Regenerating bindings for `g_file_monitor`: already in the pinned package.

The panel-open two-second refresh stays as a safety net for kernel drivers
that change the attribute without an inotify event. The docs previously
claimed sysfs brightness attributes do not reliably emit file-monitor events;
the single-file monitor measurement disproved that for the selected device,
and `docs/SERVICES.md` is reworded accordingly. `osd_detail.kind` gains
`brightness`, reusing `name` (backlight device) and `percent`; text and
volume payloads are unchanged.

Checks actually run:

- `zig build test -Doptimize=ReleaseSafe`: pass, including the new
  `brightness_feedback` policy tests (silent startup, repeat unchanged,
  external delta, rename and removal resets, suppressed observations advance
  the baseline without replay).
- `zig build test-services -Doptimize=ReleaseSafe`, unqualified: all 26
  checks pass, recorded in `artifacts/t07/latest/`. New: an external sysfs
  write pops the card (`osd_detail.kind == 'brightness'` with device name and
  percent), refreshes reuse one layer surface and expire 1,800 ms after the
  last write, a local confirmed write shows the card and never the generic
  text, and backlight removal dismisses a visible card. A new
  `brightness_osd.py` module records dark, light and 1.5-scale captures.
  Locked-session display suppression has no integration step here; it shares
  the volume card's lock dismissal and the pure-policy no-replay test.
- Feature evidence: dedicated `test-services` and `test-surfaces` runs under
  `artifacts/brightness-osd/`.
- The suite ran against the cached composite Aqueous prefix
  (`PEARL_TEST_AQUEOUS_PREFIX`/`PEARL_TEST_AQUEOUS_SOURCE`), because the
  older `.cache/aqueous` T00 binary predates the upstream output-disable fix
  and panics at the volume suite's `wlr-randr --off` step.

## Notification default action activation, October 4, 2026

Pressing a notification is the activation route for the reserved `default`
action key. Notification specification 1.3 says the default action is "usually
invoked by clicking the notification" and that implementations are free not to
display its name. kitty 0.49.2 sends exactly that, `actions = {'default': ' '}`
at `notifications.py:797` with its own comment "dbus requires string to not be
empty", and reads the reply back as a focus request: `button = 0 if extra ==
'default'` at `:765`, handled at `:925` by `self.channel.focus(...)`. The click
is the sender's focus mechanism, not a Pearl convenience. Dropping pairs whose
caption sanitizes to blank removed the captionless pill and the key with it, so
clicking a kitty notification did nothing where KDE Plasma focuses the
terminal. ghostty 1.3.1 was not verified: `strings` found no
`org.freedesktop.Notifications` match in it, and Pearl cannot tell which
terminal sent a notification, so kitty's payload shape covers the same path.

The caption rule is a classification now, not a drop.
`notification_policy.pairAction` returns `render`, `register_only` or `skip`
for a raw key and a sanitized caption, and the reserved key is stored in a new
`Record.default_key` outside `actions[]`. Keeping it out of the shared list is
what makes the toast card, the notification centre, the standalone Settings
page and the `session status` action count agree by construction: all four
count `actions[]`, so none renders a blank pill and none reports a phantom
button. `invoke()` matches the stored key after the rendered list and emits it
verbatim, so `ActionInvoked` still carries the exact registered key, and
resident and non-resident closing is untouched. Both non-skip classes finish in
one registration step, so `['default',' ','default','Go']` is rejected as a
duplicate instead of holding the key twice. The specification carries no
action-key uniqueness rule ("unique" there covers notification ids only), so
the basis is Pearl's own existing duplicate rejection, extended to the reserved
registration.

Activation is a `GtkGestureClick` on the shared card box: button 1, `released`,
`n_press == 1`, one attach point covering both surfaces. Measured rather than
assumed: a `GtkButton` child claims the sequence, so a Dismiss press closes with
reason 2 and emits no `ActionInvoked`, and no `pick`/`isAncestor` guard was
needed. An activatable card also gets a `pointer` cursor while its record is
active, because the affordance has no caption to advertise it; `cursor` is not a
GTK 4 CSS property on 4.22.5, so it is the widget API.

Rejected:

- Reverting the blank-caption drop: restores the captionless pill next to
  Dismiss, which is the defect that drop fixed.
- A `renderable` flag on `policy.Action` with skip logic in each consumer: one
  source of truth, but the invariant lands in four loops including the toast's
  two-button limit, and forgetting one reproduces the original bug.
- Synthesizing a caption for `default`: no new input handling, but it renders
  invented text where the sender deliberately sent none.
- Registering `default_key` only when the caption is blank: smallest diff, but
  then activation depends on the sender's labelling habit, an incoherent rule.

Deliberately not done. Keyboard activation of a captionless `default`: the toast
layer surface has keyboard mode `none`, and making a card body focusable would
change tab order and the `session-focus` vocabulary the accessibility driver
asserts. A keyboard route already exists wherever the caption rendered, because
the pill is focusable. Pressing a card in the centre does not close the popup,
mirroring an action button there. The standalone Settings notifications page
stays button-only: it is a management list, not a notification presentation. A
press on the button row's empty area does activate the notification; the
specification says "somewhere on the notification itself".

Pointer delivery to the `.notification` layer surface had never been measured,
because the suite drove every notification action with `wtype` Tab plus space.
It is measured through a `test-notifications:{toast,centre}` hook reporting
allocated card rects, following `test-bar-layout` and `test-running-apps`. The
toast variant folds the window origin in from the live layer-shell anchors and
margins, so the driver adds only the output usable origin for either surface
even though a toast hugs an edge and moves to the left while the popup is open.

Checks actually run:

- `zig build test -Doptimize=ReleaseSafe`: pass, including the new `pairAction`
  classification table in `src/services/notification_policy.zig`.
- `zig build test-session-services -Doptimize=ReleaseSafe`: 34 groups pass,
  recorded in `artifacts/t09/latest/`. Four are new: the reserved key
  registering with no caption and invoking over `session action`, a captionless
  toast activating on a real `wlrctl` press, a Dismiss press emitting no
  `ActionInvoked`, and a centre card activating only when its sender registered
  the key while the popup stays open. The pre-existing `actions == 1` assertion
  for `['default',' ','open','Open']` is the guard that the count did not move.
- `zig build -Doptimize=ReleaseSafe` and `zig build build-integration`.
- Not re-run: `test-notification-filter-settings`. Its only `default` assertion
  (`test_notification_filters.py:173`) invokes a labelled key through
  `session action`, a path this change does not alter, and its pointer clicks
  all target the standalone Settings filters UI, never a notification card.

## Notification action captions, September 30, 2026

kitty 0.49.1 puts `actions = {'default': ' '}` on every notification it
forwards for another program, ahead of and independently of any buttons that
program asked for; its own comment is "dbus requires string to not be empty".
Qwen Code 0.24.7 asks kitty for `a=focus` and sends no captions of its own, so
the injected pair is the only one on the wire. Pearl turned every pair into a
button, which is how a captionless pill appeared beside Dismiss. The pill
measured 114 px wide against Dismiss's 112 px in the reported capture because
the button row is a homogeneous `GtkFlowBox` (`w.flow`), so the blank button
borrowed the widest sibling's width; no CSS rule targets those buttons.

The pair is now dropped in the pure model. `notification_policy.usableAction`
reports a sanitized caption as blank when trimming ASCII space, tab, line feed
and carriage return leaves nothing, and the Notify parse loop skips such a pair
before the key bounds. The model is the only place that fixes the toast card,
the notification centre, the standalone Settings page and the `session status`
action count together; a view-side filter would have needed two edits and still
reported a phantom count. Skipping before the key bounds is what lets `['','']`
and an over-long key carried by a blank caption deliver instead of costing the
whole notification, and before the duplicate scan so `['a','','a','A']` does not
raise a false uniqueness error. The sanitized caption is computed once and
stored, so a kept pair is not sanitized twice.

Rejected:

- Dropping the reserved `default` key regardless of caption: Pearl's own
  fixture and two drivers use `['default','Open']`, a labelled button that must
  keep rendering, and the specification only says implementations are free not
  to display the name.
- Removing `actions` from `GetCapabilities`: kitty builds the pair outside the
  capability check, so it would not stop the payload, and it would make the
  advertised list untruthful about a button Pearl does render.
- A fallback caption derived from the key: cosmetic, keeps a button the sender
  never labelled and adds a string to translate.
- Rejecting the whole Notify: the same over-rejection the oversized-icon change
  removed.

Deliberately not done. Blankness is ASCII only: `std.unicode` has no whitespace
predicate, so a Unicode-aware check means a hand-rolled codepoint table in a
pure module for a caption no measured sender produces; a U+00A0-only caption is
asserted as kept in the pure test so widening the rule later is a named change.
An empty action key with a readable caption still rejects the notification as
before: unlike the blank caption it has no measured sender behind it, and an
unaddressable action whose caption promises a control is a different trade from
a caption nobody can read.

Checks actually run:

- `zig build test -Doptimize=ReleaseSafe`: 251/251 pass, including the new
  caption test in `src/services/notification_policy.zig`.
- `zig build test-session-services -Doptimize=ReleaseSafe` on the unmodified
  tree carrying only the new nonresident-action probe: 21 groups pass, so the
  close-with-reason-2 branch of `invoke`, previously uncovered, is measured
  before the rule lands.
- The same suite after the change: 22 groups pass, recorded in
  `artifacts/t09/latest/`. The new group asserts that the reported kitty
  payload keeps its message and loses only the phantom pair, that a blank
  caption hides a repeated key instead of rejecting the notification, that
  `['','']` and a 97-byte key with a blank caption deliver with zero actions,
  and that `['','Open']`, an odd child count and 18 children still return
  InvalidArgs. `protocols/notification-center-actions.png` shows the surviving
  cards with labelled buttons and Dismiss only.

## Support report journal resolution, September 30, 2026

`pearlctl report` no longer assumes the unit name. On this machine the shell runs in
Aqueous's integration unit (`aqueous-git-pearl.service`, `ExecStart` wrapped by
`aqueous-activity-launch`), which sets no `SyslogIdentifier`, so the fixed
`journalctl --user -u pearl.service` returned `-- No entries --` in every report and
`-t pearl` misses for the same reason. The bundle is assembled inside the shell, so
`src/cli/server.zig` now resolves the stream from its own `/proc/self/cgroup`: the
innermost `.service` leaf, the unit journald stamps as `_SYSTEMD_USER_UNIT` for a
process in a unit's own cgroup. `.scope` leaves are rejected deliberately; a
terminal or login scope would put other programs' output into a file the docs tell
users to attach to a public issue. When no service is found, or the unit query
matches nothing, a second query filters `_EXE=` from `/proc/self/exe`. Candidate
names (`pearl.service`, `pearl-git.service`, `aqueous-*-pearl.service`) were rejected:
Aqueous owns that naming and the cgroup is authoritative. `report.unitFromCgroup` is
pure and charset-validated, so the unit name can neither break out of the header nor
reach a subprocess argument. `report.Journal` carries the query, making the section
header the command that reproduces the excerpt instead of a fixed string, and
`journal=no-entries` is now distinguishable from
`journal=unavailable reason=<journalctl's own line>`; the sentinel is no longer echoed
as if it were an entry. Both queries share one 2 s budget so the report stays inside
`pearlctl`'s 5 s client deadline. The system journal is still never read, so a
greeter-launched session's stream stays outside the report.

Checks actually run:

- `zig build test -Doptimize=ReleaseSafe` and `zig build -Doptimize=ReleaseSafe`:
  pass, including the parser cases for the live cgroup text, the scope/slice/delegated
  rejections and the new marker and header assertions.
- Both branches observed end to end, samples in
  `artifacts/aqueous-082/functional/report-journal-resolution/`. `report-scope-session.log`:
  a private headless session started from a terminal scope, so the header is
  `=== journalctl --user _EXE=<worktree>/zig-out/bin/pearl -n 500 --no-pager ===` with
  `journal=no-entries`. `report-unit-service.log`: the same private session hosted by a
  transient unit (`systemd-run --user --wait --collect
  --unit=pearl-report-journal-probe-2.service`), header
  `=== journalctl --user --unit=pearl-report-journal-probe-2.service -n 500 --no-pager ===`
  over a 16-line excerpt, 14 lines carrying the shell's `ts=<UTC> pid=<n>` envelope and
  the rest the unit's own `systemd` start line. Both bundles: state dir `0700`, file
  `0600`, status section carrying the session fingerprint rather than the token, clean
  `quit`, and no `warning(`, `error(` or `critical(` line in either session's
  `pearl.log`. Each probe unit was collected on exit; its journal entries stay under
  those two names, the only residue on the live session.
- The `tests/integration/test_surfaces.py` report assertions (resolved-query header,
  non-empty section) were replayed against both samples outside the suite: pass. The
  suite cannot carry them here yet: `zig build test-surfaces` stops before any check
  because its `--effects-aqueous` default, `.cache/aqueous-effects/bin/aqueous`, is
  absent on this machine, and with `--effects-aqueous .cache/aqueous/bin/aqueous` it
  reaches `basic()` and aborts at the recorded local-compositor output-off limitation,
  which is earlier than the report block.
- Resolved commands run read-only against the host journal, the live Aqueous layout:
  `journalctl --user --unit=aqueous-git-pearl.service -n 500 --no-pager` returns 501
  lines including Pearl's envelope,
  `journalctl --user _EXE=/usr/bin/pearl-git -n 500 --no-pager` returns 310.
- `python3 -m py_compile tests/integration/test_surfaces.py`: pass.

## Notification icons: measured evidence and rejected alternatives, September 29, 2026

Firefox web notifications that carry a site icon were dropped outright while
Chromium's identical notifications arrived. The diagnosis and the fix live in
the two commits that remove the whole-message Notify bound and add bounded
icon decoding; `docs/SESSION_SERVICES.md` carries the resulting behavior and
limits. This section keeps only what the untracked working notes recorded and
the tree cannot recover.

Wire capture, Firefox (`firefox-developer-edition` 157.0b5), five notifications
from one page load of the bennish probe, sender `:1.378`, against `pearl-git`
1459 owning `org.freedesktop.Notifications`:

| summary | hints | pixel bytes | reply |
| --- | --- | --- | --- |
| probe plain | desktop-entry, sender-pid, suppress-sound | 0 | id 79 |
| probe bennish 160x160 | plus image-data | 102400 | LimitsExceeded |
| probe icon32 | plus image-data | 4096 | id 80 |
| probe icon256 | plus image-data | 262144 | LimitsExceeded |
| probe interaction | desktop-entry, sender-pid, suppress-sound | 0 | id 81 |

Chromium 153.0.8010.52, same five notifications, sender `:1.376`: all five
accepted, no error replies, `byte_payload` of 1 for every call including the
256x256 icon. Chromium writes the icon to a temp file and sends the path both
as `app_icon` and as `image-path`/`image_path`, so its message stays in the
hundreds of bytes regardless of icon size; Firefox converts the icon to a
pixbuf and sends raw RGBA in `image-data`, so size scales with
width x height x 4.

Why Firefox stays completely silent: `nsAlertsIconListener::ShowAlert` treats a
failed show as terminal and the native-versus-XUL choice is made earlier in
`InitAlert`, so a `LimitsExceeded` reply yields neither a toast nor an
in-browser popup; Firefox neither retries nor falls back. The portal route was
ruled out: `ShouldUsePortal(PortalKind::Notification)` forces
`autoBehavior = false`, so unsandboxed Firefox always takes libnotify, and the
capture confirms the Notify calls come from the Firefox process. Separate and
unrelated to delivery, both browsers fail portal host-app registration
(`Could not register app ID: App info not found for 'org.mozilla.firefox'` and
the same for `'org.chromium.Chromium'`) because the app ID does not match the
installed desktop file name; upstream Bugzilla 1945770.

libnotify sends the pixbuf verbatim with no downscaling and picks the hint name
from the server's reported spec version: `image-data` at >= 1.2, `image_data`
at 1.1, `icon_data` below. Pearl reports 1.2, so Firefox sends `image-data`;
the legacy names only matter for hand-rolled clients.

Measured transport ceiling on a private `dbus-daemon` with a GLib server and
client, host session bus untouched. By the time the handler runs GLib has
already deserialized the message, so a message bound measures memory that is
allocated regardless:

| payload | wire bytes | result |
| --- | --- | --- |
| 1 to 32 MiB | up to 33554552 | accepted, handler ran |
| 63 MiB | 66060408 | accepted, handler ran, `get_size()` = 66060408 |
| 64 MiB | 67108984 | connection torn down |

`/usr/share/dbus-1/session.conf` sets this machine's daemon limits to 1 GB, so
the 64 MiB ceiling is GLib's, not the daemon's. A hostile page could already
hand Pearl a 63 MiB `image-data` array; the old bound stopped none of it and
only converted a paid-for payload into a lost notification.

Reference implementations, none of which bounds the message: mako
(`dbus/xdg.c handle_notify`) has no bound, `calloc`s the full payload and
always renders, falling through to `resolve_icon` when the raw image is
absent; dunst (`src/dbus.c`) has no bound, reads `image-data` then
`image_data` then `icon_data`, defers the decode until rules supply the icon
size and rejects only on a length mismatch; GNOME Shell
(`js/ui/notificationDaemon.js`) has no bound and uses
`Shell.util_create_pixbuf_from_data`, splitting `file://` / leading `/` /
themed name; SwayNotificationCenter (GTK4, closest analogue) has no bound, wraps
the raw bytes in a `Gdk.Pixbuf`, `scale_simple`s to the widget's preferred
size and `set_from_paintable`s it. The working note's claim that dropping the
image "matches dunst and mako" was wrong: neither degrades. The ecosystem
answer is accept the notification always and bound plus downscale the image.

Reproduction, for re-running the browser check on a private nested Aqueous
session. Throwaway profiles, no changes to the real ones; serve a page that
fires notifications on load (`new Notification("probe bennish 160x160",
{ body: "...", icon: "sexy_ben.jpeg" })`). Firefox grants notification
permission for every origin through a temp profile `user.js`:
`user_pref("permissions.default.desktop-notification", 1);`. Chromium grants it
per origin through `Default/Preferences` in a temp `--user-data-dir`, written
before first launch:
`{"profile":{"content_settings":{"exceptions":{"notifications":{"http://127.0.0.1:8765,*":{"setting":1}}}}}}`.
Capture with `busctl --user monitor org.freedesktop.Notifications` (systemd 262
accepts service names only, not match rules). Launch with
`firefox-developer-edition -no-remote -new-instance -profile <tmp> http://127.0.0.1:8765/probe.html`
and `chromium --user-data-dir=<tmp> --no-first-run http://127.0.0.1:8765/probe.html`.
A 160x160 icon makes the monitor log grow by megabytes because every pixel
byte is printed; extract summaries rather than reading it.

Rejected alternatives, so nobody re-litigates them:

- Raising the message bound to a larger finite value. Still loses
  notifications over a large icon while buying no wire protection, since GLib
  has already allocated the payload before the handler runs.
- Keeping any message bound at all, for the same reason.
- Storing pixels inline in `policy.Record`. Record grows from about 5.6 KB to
  about 22 KB and Model from about 358 KB to about 1.4 MB permanently resident,
  plus a 22 KB stack frame for `var r: policy.Record` in the handler.
- An opaque pointer on `Record`. `Model.add`'s `slot.?.* = input` and
  `Model.close`'s `r.* = .{}` would drop it without release, and adding a
  release hook to the pure model is more machinery than keeping pixels outside
  it.
- Reading image files at paint time as SwayNotificationCenter does. Chromium's
  temp file is deleted on exit and Pearl retains 64 records of history for the
  whole session, so the path would dangle.
- Widening `icon` to `Text(512)`. Unnecessary once `icon` only ever holds a
  themed name.

## Bar layout stability and the service suite, September 29, 2026

`zig build test-services` was red at three moving sites. The bar's keyboard
indicator was the driver: a driver's `wtype` creates a virtual keyboard, Aqueous
makes it the seat's active keyboard, it publishes an empty layout name, and the
resulting 66 px width swing flipped the workspace wrap, the painted panel height
and the exclusive zone on every keystroke. The button measured a natural width of
108 px against 42 px with a blank label, and its minimum stayed 42 px both ways,
so with siblings budgeted at natural width a bar of length 853 had 274 px
available against 208 px: `per_line` 5 against 4, the grid one row against two,
the painted panel 70 px against 102 px, and `set_exclusive_zone` rewritten on
each pass, measured at 232 flips per bar surface over 8 s. At scale 1 the same
swing does not cross the row threshold, which is why that case churned with zero
zone changes and looked unrelated.

The earlier reading, that `fitTasks` and `layoutWorkspaces` were measuring each
other's output, was wrong for every capture taken: `fitTasks` returns at its
first line unless the bar has a task strip, and neither the reproduction fixture
nor the default group spec has one.

The bar now budgets ellipsizing live text at its minimum in both layout passes,
renders an empty layout name as the missing-keyboard placeholder, and reserves the
workspaces grid's unwrapped width in the task-strip budget, so neither pass
measures the other's output. Three `test_services.py` expectations were also
wrong and were corrected against measurements, not guesses: the flyout is
dismissed by the suite's own session-inactive, logind-preparing and bus-restart
steps and has to be reopened; the audio reconnect budget was tighter than the
backoff `docs/SERVICES.md` documents; and the log capture froze before the OSD
surface-reuse assertion that counts across the whole log.

Verified green: `test-services`, `test-bar-layout`, `test-running-apps`,
`test-bar-autohide`, `test-desktop`, `test-settings-appearance`, `zig build test`.
A full matrix re-record is still owed, and `test-settings-integration` now fails
later, in the arch-git staging step, because `package()` stages
`pearl-plugin-host` and the `coral-git` and `dome-git` variants, which that
target does not build.

## Logging and support diagnostics workstream: rejected alternatives and open items, September 29, 2026

The workstream ran from a logging census plus a survey of two reference
implementations (upstream Aqueous, Shelly), held as untracked working notes beside
`plan.md`. All eight phases landed, `docs/LOGGING.md` carries the user-facing
result, and the notes are deleted. What only they recorded:

Rejected alternatives, so nobody re-litigates them:

- No general in-process log file. Pearl runs as a systemd user service, so journald
  owns indexing, access control, rate limiting and retention. A second copy doubles
  flood exposure and makes Pearl reimplement retention worse. The bounded
  `pearlctl report` bundle is the only diagnostic file Pearl writes.
- No SIGSEGV handler, no backtrace or breakpad. ReleaseSafe keeps Zig's default
  handler, so a panic already prints a stack trace to stderr, which now lands under
  the unit's journal identity and inside a report. Both references rely on the same.
- No `event=` format migration and no cosmetic renames (the four `*-focus` names for
  one concept, the byte-identical duplicate message groups). The format is the
  tree's most-scraped asset; renaming churns text tests depend on for no user gain.
- No build-time `-D` verbosity flag. Runtime filtering makes it redundant and a build
  flag cannot be handed to a user as a support step.
- No logrotate, tmpfiles age rules or journald quota: retention stays documented, not
  owned.
- No greeter wrapper redirect. The greeter unit and the session it launches keep the
  journal, since nothing in the spawn chain touches fd 1 or 2, so there is no
  per-login tmpfs log as in Aqueous's launcher.

Open, deliberately out of this workstream's scope:

- Per-subsystem disposition review of the silent `catch {}` sites outside
  `src/services`, which now has none. Which become `err`, which `debug`, which stay
  silent is a review of intent, not logging infrastructure.
- Crash culture: `catch unreachable` on attacker-reachable or OOM paths, most
  prominently the greeter session-environment build in `src/greeter/screen.zig`; the
  `catch @panic` allocation paths; asserts left on release paths; and the two
  inverted gates that check an invariant only in test builds
  (`src/core/application.zig:450`, `src/main.zig:90`).
- Two ideas worth taking from the references that are not logging: a
  recoverable-versus-failed field convention the UI can branch on, and surfacing a
  child process's stderr as the user-visible error text. Pearl does the opposite on
  compositor disconnect (`src/core/application.zig:230` logs `warn` and shows
  nothing).
- Unit-launched executables (greeter, lock, settings, themes, plugin host) take no
  verbosity flags; their limitation is stated in `docs/LOGGING.md`.

## Harness truncation and final verification, September 29, 2026

The private-session harness now makes log truncation loud: when a child hits
its `log_limit`, the collector writes one final line
`TRUNCATED at log_limit=<N>; raise log_limit for this suite` to that child's
`.log` and keeps draining stdout without recording it, so a flooding child
never blocks on a full pipe. `Child.lines` still stops at the limit; only the
retained file carries the marker. No suite in the verification run hit its
limit, so the change was behavior-neutral for the matrix.

The Phase 8 envelope assertion (an `event=ready` line matching
`^ts=<iso8601>Z pid=<n> level(scope): `) and the event-catalog walk already
landed with earlier phases; both were reexercised and pass.

Checks actually run:

- `zig build -Doptimize=ReleaseSafe`: pass.
- `zig build test -Doptimize=ReleaseSafe`: pass, 248 tests.
- `zig build test-bindings -Doptimize=ReleaseSafe`: pass.
- `zig build integration -Doptimize=ReleaseSafe`: pass; the envelope and
  level/scope filter checks are recorded in
  `artifacts/t01/latest/results.json`.
- Truncation demonstration (`Child` with `log_limit=10` against a 100-line
  child, marker written, exit status still 0):
  `artifacts/aqueous-082/functional/harness-truncation/`.
- `python3 scripts/release-validate.py` (full matrix, `-Drelease=true`): 13 of
  24 targets pass, 11 fail, source fingerprint unchanged; run with the
  established local override pointing the drivers' hardcoded reference Aqueous
  source paths at `.cache/aqueous-activity-production/source`, restored
  afterwards.

The full matrix is not green on this machine, and the failures predate the
workstream: five targets die in the pinned compositor's known output-off abort
(`OutputManager.zig:621 validateConfigCoordinates`), three assert expectations
that went stale against source changes from September 18-27 (all ancestors of
the workstream base `ba72a98`), two fail identically when rebuilt and rerun
from a scratch worktree at that base (connectivity: the control-center popup
closes by itself right after opening; settings-services: validation outcome
timeout), and one passes standalone at both base and HEAD and only flaked
under matrix load. `artifacts/aqueous-082/functional/matrix-triage.md`
classifies each failure with its evidence and reproduction; none is
attributable to the logging changes, which the four passing gates and the 13
passing matrix targets cover.

## Subproject logging, September 29, 2026

Coral, Dome and Phyto now share the shell's log handler and redactor instead of
writing bare `g_printerr`/`printerr` text. Each subproject `build.zig` wires
`src/core/logging.zig` and `src/diagnostics/safe_text.zig` as modules by
relative path into both the production and the instrumented executable module,
and each root declares `pub const std_options`, so all three render the same
`ts=<UTC> pid=<n> level(scope):` envelope with every level compiled in. Two
Zig constraints shaped the wiring: a module cannot import outside its own
directory, so `logging.zig` stays std-only and a rejecting flag's value is
redacted by the caller; and a file may belong to only one module, so the
redactor is wired as its own module rather than re-exported through the
handler.

All three accept `--log-level error|warning|info|debug` and `--log-scopes LIST`
through the new `logging.verbosity` / `logging.report` pair, which keeps the
parse and its rejection text in one tested place while each app keeps its own
exit-2 usage contract. Usage errors now log through the handler with the
offending argument redacted. Product output is untouched: `--help`,
`--version`, `dome --dump`, `phyto --preview-capabilities` and the
`CORAL_PROBE`/`DOME_*`/`PHYTO_*` test contracts still write the same bytes to
stdout.

New log sites, all declared in the event catalog: `preferences-save-failed`
(Dome, `config`), `preview-decode-failed` and `preview-cache-failed` (Phyto's
converter, `platform`), and `preview-failed status=<reason>` at Phyto's
supervisor boundary. The boundary line is the one that reaches users: the
converter is a sandboxed child whose stderr the supervisor pipes and drains, so
in a production build its own lines go nowhere (instrumented builds echo them
when a conversion fails). `preview-failed` logs the first occurrence of each
reason at `warning` and repeats at `debug`, so a directory of unpreviewable
files stays one line. The catalog test now walks the three subproject source
trees as well as `src`.

Where subproject logs go is answered with evidence rather than assumption: a
`gio.AppInfo`-launched child inherits the launcher's fd 1 and fd 2 (only stdin
becomes `/dev/null`), verified by probing a launched child's descriptors, so an
application started from the dock or launcher writes into the shell's stream.
In production that is `journalctl --user -u pearl.service` under
`SyslogIdentifier=pearl`, told apart from the shell's own lines by `pid=`, and
`pearlctl report` therefore already contains it. The session launcher suite now
asserts this at runtime: the fixture application writes a stderr marker and the
suite requires it to arrive in the shell's captured stream.

Observation surfaced by the new logging, not caused by it: the previews suite
records one `preview-cache-failed error=IO error: Resource temporarily
unavailable (os error 11)` while the 10,000-file grid tears down, i.e. the PNG
encoder loses its sandboxed backend during shutdown. The same text previously
went into a drained pipe. Left alone here; it is a preview-cache defect, not a
logging one.

Checks actually run:

- `zig build test -Doptimize=ReleaseSafe`: pass, 235 tests, including the new
  verbosity recognition/application/rejection cases and the catalog walk over
  all four roots. A planted `event=` literal under `subprojects/dome/src` fails
  the catalog test with the file and name (verified, then removed).
- `zig build -Doptimize=ReleaseSafe`: pass. `pearl --log-level bogus` and
  `pearlctl --log-level bogus status` still exit 2.
- `zig build` and `zig build test` in each of `subprojects/{coral,dome,phyto}`:
  pass.
- Headless CLI matrix for all three apps (help, version, unknown option,
  missing value, bad level, bad scope list, level applied, scope filter
  suppressing and admitting the `cli` scope, `dome --dump`): evidence in
  `artifacts/aqueous-082/functional/subproject-logging/cli-flags.txt`.
- Converter run on a corrupt PNG: both new Phyto events on one line each, with
  the decoder message's embedded newlines and the sandbox notice replaced by
  `?`, while stdout keeps the `PHT2` header
  (`artifacts/aqueous-082/functional/subproject-logging/preview-decode-failed.txt`).
- `zig build test-preview-providers` in Phyto: pass, including the
  missing-tool, crash, output/stderr-flood, deadline, confinement and
  descendant-cancellation checks.
- Private sessions: `zig build test-dock-islands` (17 checks, including the new
  stderr-attribution assertion; run with the established local Aqueous source
  override, restored afterwards), `zig build integration` in each subproject
  (Dome 8 groups, Coral 18, Phyto 13) and `zig build test-previews` in Phyto
  (8 groups). Launch-attribution excerpt in
  `artifacts/aqueous-082/functional/subproject-logging/launch-attribution.txt`.
- `python3 scripts/release-source.py`, then Coral and Dome built and run from
  the extracted archive: pass, so the relative module wiring survives
  packaging. Phyto's wiring is identical; its build needs the pinned `gobject`
  dependency fetch.

Not run: the full release matrix, which is the final gate for this workstream.

## Support report and logging doc, September 29, 2026

`pearlctl report` now writes the user-facing support artifact: a bounded text
file at `$XDG_STATE_HOME/pearl/report-<UTC timestamp>.log` (directory `0700`,
file `0600`, last 3 kept) carrying the shell's launch argv and version, the
`--check-environment` verdict, the live `pearlctl status` JSON and the last
500 lines of `journalctl --user -u pearl.service --no-pager`. The op is
handled by the control server ahead of the desktop dispatch, so it also works
while the session is locked. Every source is best effort: a missing journal
degrades to `journal=unavailable`, a failing status to `{"unavailable":true}`,
and only the file write itself can fail the op (`SaveFailed`). The system
journal is never read. The status section replaces the live IPC session token
with its fingerprint before it reaches the file, and journal lines pass
through the log redactor, so the report can be attached to a public issue.
The check-environment section re-runs the same `startup.validate` in process
rather than spawning the binary: identical contract, and it keeps the handler
down to a single subprocess.

`docs/LOGGING.md` is the single support doc: destination table (including the
journal-attribution answer that greeter-launched sessions log under the
system unit), runtime verbosity flags with a systemd drop-in recipe and the
unit-launched executables' limitation, seven failure runbooks keyed to real
`event=` names, the bug-reporting promise, and the developer convention
paragraph. README, GREETER.md and DEVELOPMENT.md now link to it instead of
carrying their own partial logging text, and the Settings metainfo gained the
`bugtracker` URL.

Checks actually run:

- `zig build test -Doptimize=ReleaseSafe`: pass, including the new pure
  report tests (fixed-width sortable naming, retention selection, session
  token redaction, marker/sanitization assembly) and the event catalog with
  `report-written` / `report-failed`.
- `zig build -Doptimize=ReleaseSafe`: pass. `pearl --help` and
  `pearlctl --help` work headless; `pearlctl --log-level bogus report`
  exits 2.
- `tests/integration/test_surfaces.py` carries the report assertions
  (bundle modes, markers, redaction, retention across two runs) for full
  matrix runs. On this machine `basic()` still aborts early at the known
  local-compositor panic (`OutputManager.zig:621` on output-off, the same
  limitation recorded for `test_security.py`), so the identical assertions
  were verified with a standalone private headless session driver instead:
  file exists under the private `XDG_STATE_HOME`, dir `0700`, file `0600`,
  header/footer markers, `check-environment exit=0`, status JSON with the
  live token absent, three planted stale reports evicted across two runs,
  journal section bounded (`-- No entries --` here: journalctl read the host
  user journal, which has no `pearl.service` entries), clean `quit`
  afterwards with no WARNING/CRITICAL lines. Evidence in
  `artifacts/aqueous-082/functional/report-cli/`.
- `python3 tests/test_release_tools.py`: pass. `appstreamcli validate` on
  the metainfo: pass, with the same 2 pedantic notes as before the change.

## Journal attribution, September 29, 2026

Both packaged units now name their journal identity: `SyslogIdentifier=pearl` in
`packaging/systemd/pearl.service` (user unit) and `SyslogIdentifier=pearl-greeter`
in `packaging/greeter/pearl-greeter.service` (system unit). Users can filter with
`journalctl --user -t pearl` / `-u pearl.service` and
`journalctl -b -u pearl-greeter.service`; previously every entry was attributed
per executable name. The staged-unit field tuple in
`tests/integration/test_release.py` and the payload assertion in
`tests/test_greeter_install.py` now require the keys, so neither unit can lose
them silently.

The greeter attribution question (does the authenticated session's stderr reach
the system unit or the user journal?) is answered: the system unit. The chain
never redirects fd 1/2: greetd's unit journal connection is inherited by
`pearl-greeter-host`, the supervised compositor spawn only manipulates the fd 3
lifecycle pipe (`src/greeter/host.zig`), and `pearl-greeter-session` `execve`s
the desktop with fds untouched. The session launcher suite now records this at
runtime: the fixture session's `Exec` writes a stderr marker and the suite
asserts it arrives on the launcher's inherited fd 2. The journald half (messages
on that fd are attributed to the unit and identifier captured when systemd
created it) is documented systemd behavior, not observable in a private session
without a real system unit; per the greeter decision it stays on the journal and
the answer carries into the logging doc.

Checks actually run:

- `python3 tests/test_greeter_install.py`: pass, including the new
  `SyslogIdentifier=pearl-greeter` payload assertion.
- `zig build test-greeter-session -Doptimize=ReleaseSafe`: pass with the stderr
  marker assertion.
- `python3 scripts/release-validate.py --resume --targets test-release`:
  `unit` and `test-release` exit 0, status `passed`; evidence in
  `artifacts/aqueous-082/functional/`. `test_release.py` hardcodes the
  reference-machine Aqueous source for the input fixture, so the run used the
  established local override (`.cache/aqueous-activity-production/source`),
  restored afterwards; the committed tree keeps the reference path.

## Silent subsystem logging, September 29, 2026

The four quietest subsystems get their first structured log lines and the
worst-case silent discards named in the survey now report. Three bounded
changes, all logging-only: no control flow, return value or state mutation
changed (129 insertions, 26 deletions; every removed line is a `catch {}`
widened to `catch |err| log(...)` or a `try` rewritten to an identical `catch`
that re-returns).

`src/aqueous/client.zig` logs the IPC lifecycle under the `.aqueous` scope:
`ipc-connect-failed` (path via `safe()`), `ipc-disconnected` (reason),
`ipc-request-failed` (the reject code, never the message payload),
`ipc-sequence-gap` (expected/got), plus debug `ipc-request`/`ipc-response`
round-trips compiled in but off by default. Reject codes pass through a closed
`codec.FailureCode` enum whose nine members were re-derived from the pinned
compositor source; anything unrecognized collapses to `other`, so a wire string
never reaches the journal raw and a renamed code fails the pure vocabulary test.

Theme, plugin and CLI failures log for the first time. Theme commands fail
through one boundary in `theme/commands.zig` (`theme-command-failed` with action,
redacted target, error name) and `repository.refresh` warns `theme-index-offline`
when it serves a cached index. Plugin slot failures log at the `manager.zig`
`fail()` funnel, with a warn carrying the guest's specific code before it
collapses to `PluginCallbackFailed`; guest log text stays discarded. `pearlctl`
logs `pearlctl-failed` on transport errors only, keeping `glib.print` for product
output.

The named worst-case discards now report: `settings-show-failed` before both
silent Settings quits, `desktop-action-dropped` on a failed compositor enqueue,
and all 22 services `catch {}` sites dispositioned (err for broken user intent
like `Lock` and the suspend/lock queries; debug for optional-service degradation
like tray, MPRIS and agent registration). Zero silent `catch {}` remain in
`src/services`.

One plan citation did not survive checking the tree: `application_profiles.zig:578,659`
were listed as failure-path `std.debug.print` calls, but both sit inside `test`
blocks (and did at the census commit too), so they are test-failure diagnostics,
not production paths. Per the plan's own rule for test-block diagnostics they are
left alone, and theme failure logging lands at the command boundary instead.

Checks actually run:

- `zig build -Doptimize=ReleaseSafe`, `zig build test -Doptimize=ReleaseSafe` and
  `zig fmt --check` on every touched file: pass. The catalog test accepts the 22
  new event names; the pure aqueous suite covers the `FailureCode` vocabulary.
- Passing private-session suites: `integration` (t01), `test-desktop` (t06),
  `test-session-services`, `test-settings-app`, `test-custom-themes`,
  `test-theme-github`, `test-plugin-unit`, `test-bindings`. `artifacts/t01/latest`
  and `artifacts/t06/latest` refreshed. The t06 debug-level session log carries
  `event=ipc-request-failed op=command code=unavailable` (a real compositor
  rejection mapped through the enum) and 193 debug `ipc-request op=ack`
  round-trips, none of which appear at the default level.
- `test-services` and `test-connectivity` fail, but reproduce identically in a
  baseline worktree at the pre-phase parent commit `147c485` (same volume-OSD
  `TimeoutError`; same `aqueous status` returning `code=Unavailable` on the
  network page). They are pre-existing environmental failures on this machine,
  whose locally built compositor aborts on output configuration, not regressions
  from this phase; their artifacts are left at HEAD.
- `test-plugins` has no build step without `-Dwasm-plugins=true`; the shell-side
  supervisor change compiles in every config (proven by `zig build`) and
  `test-plugin-unit` passes.

## Log redaction at the call site, September 28, 2026

`src/diagnostics/safe_text.zig` makes redaction a type instead of a
convention. A field reaches the journal only if its call site wraps it in
`safe()`, which replaces control bytes with `?` so peer text cannot split a
line or fake an `event=` entry, cuts at 512 bytes on a character boundary and
appends `…[truncated]`, and replaces `scheme://user:pass@` userinfo with
`[redacted]@`. Sanitizing runs before the cut and userinfo bytes are never
written, so truncating inside a URL cannot expose part of a password.
`fingerprint()` renders an FNV-1a digest as 16 hex characters for values that
must stay correlatable across processes without becoming quotable.

Six named leak fields now go through it: `event=css-error message=` and both
`event=resource-error message=` sites in `src/core/application.zig`,
`event=desktop-action detail=` in `src/ui/surfaces/manager.zig` (verbatim
compositor text) and `event=settings-stale-response received=` in
`src/settings/client.zig`. The IPC session token, previously logged verbatim by
`event=settings-backend-ready`, `event=control-ready` and
`event=settings-instance-ready`, becomes `session_hash=<16 hex>`. Event names
are unchanged and no driver matched the old `session=` field.

Two claims in the survey this step was written from did not survive checking
the tree:

- `received=` was already bounded. `entities.decimal(id)` runs before the log
  line and rejects anything but 1 to 20 ASCII digits, so that field could carry
  neither control bytes nor length. It is wrapped anyway, so the guarantee no
  longer depends on a validation two lines above it.
- The `message=` fields do not quote user theme text. `theme.css` only
  transforms the embedded `/org/aqueous/Pearl/style.css`, and user theme CSS is
  validated silently in `src/config/service.zig` (its `cssError` sets a flag and
  logs nothing). The wrap bounds a pathological multi-line GTK or gio message
  rather than closing a user-controlled leak.

Upstream, not changed here: Aqueous logs
`info(ipc): protocol=1 listening on <runtime>/aqueous/<token>/ipc.sock`, and
that path component is the same 32-hex token Pearl authorizes control requests
with (`IpcServer.zig:57,68,82,313`). Pearl's logs are no longer a second copy
of it, but the compositor's journal still is.

Checks actually run:

- `zig build -Doptimize=ReleaseSafe`, `zig build test -Doptimize=ReleaseSafe`
  and `zig build test-bindings -Doptimize=ReleaseSafe`: pass; `zig fmt --check`
  clean on every touched file. Seven pure tests cover the redaction rules, the
  boundary-safe cut and the digest rendering.
- `zig build integration -Doptimize=ReleaseSafe`: pass, `artifacts/t01/latest`
  refreshed. Its session logs carry `session_hash=729f5ef72578b9f0`, and no
  Pearl log in the tree contains a 32-hex token; the only 32-hex strings in
  those artifacts are the compositor's own socket paths.
- `zig build test-settings-app -Doptimize=ReleaseSafe`: pass. Two settings
  processes in one session log the same digest (`8cbd12bf443a1a69`) while the
  isolated nested session logs a different one, which is the correlation the
  digest exists for. Its artifacts are left at HEAD because the run also
  rewrites host-specific audio probe data.
- `zig build test-security -Doptimize=ReleaseSafe`: the new check
  `ipc-session-token-reaches-logs-only-as-a-digest` passes (27 checks, report
  `passed`), but only with two local edits that are not in the tree: the
  hardcoded reference Aqueous source pointed at this machine's cached composite
  source, and the `output-removal-return-remains-locked` step bypassed. Without
  the bypass the suite dies before its end-of-suite scan because this machine's
  Aqueous build aborts in `OutputManager.zig:621 validateConfigCoordinates`
  when `wlr-randr --off` is applied. That abort predates this change and is in
  the compositor, not in Pearl; `artifacts/t12` is left at HEAD rather than
  committing a report whose bypassed check would read as verified.

## Scoped logs, level hygiene and the event catalog, September 28, 2026

All 68 remaining unscoped `std.log` call sites in 26 files now go through
per-file `std.log.scoped` aliases matching their subsystem (`desktop`, `ui`,
`settings`, `greeter`, `lock`, `services`, `platform`, `config`); the handler
in `src/core/logging.zig` is the only place that still calls `std.log`
directly, and the acceptance grep finds zero unscoped sites elsewhere.
Message text is unchanged; every integration driver matches log lines by
substring and none anchors on the `level(scope):` prefix, so the new labels
are additive.

Level hygiene quiets the shipped binary: `launcher-painted`, `surface-error`
and `wallpaper-changed` (per-event floods) drop to `debug`; `dock-action` and
`launcher-error` (failures previously at `info`) become `err`; `logout-result`
splits into `err` unless the compositor accepted or applied the request.
The desktop suite runs its latency-scrape shell with `--log-level debug` and
asserts a default-level session log stays free of `launcher-painted` after a
search; its main session log is 553 lines, far below the 20000 harness cap.

`src/core/log_events.zig` catalogs all 78 literal `event=` names with their
scopes. A pure test walks `src/**/*.zig` from the repository root and fails
on an uncataloged literal, on a dynamic `event=` form, and on a catalog entry
nothing emits anymore.

Checks actually run:

- `zig build -Doptimize=ReleaseSafe`, `zig build test -Doptimize=ReleaseSafe`:
  pass; `zig fmt --check` clean on all touched files.
- Catalog test negative check: a probe file with an undeclared event name
  fails the pure tests with the offending file and name; probe removed.
- `zig build test-desktop -Doptimize=ReleaseSafe`: pass, 15/15 checks, 162
  launcher latency samples scraped at debug level, zero `launcher-painted`
  lines in the default-level German session
  (`artifacts/t06/latest/desktop/`). As before, the run needed
  `test_desktop.py`'s hardcoded reference Aqueous source pointed at this
  machine's cached composite source; that line is unchanged in the tree.
- `zig build integration -Doptimize=ReleaseSafe`: pass (T01 lifecycle,
  `artifacts/t01/latest/`).

## Logging control plane: runtime level and scope filters, September 28, 2026

`src/core/logging.zig` is now the single `std.log` handler for every Pearl
executable root, instrumented rebuilds included. All levels compile in and
filter at runtime, so a support session can raise verbosity without a rebuild.
Each line gains a `ts=<iso8601 utc> pid=<n>` envelope written under the same
stderr lock as the message body. Message text is unchanged and no driver in
`tests/` matched the old `level:` prefix. A declared `Scope` enum gates the
filter, so a `std.log.scoped` label missing from it fails to compile at its call
site; unscoped `.default` lines are exempt and can never be filtered away.
`pearl` and `pearlctl` accept `--log-level error|warning|info|debug` and
`--log-scopes all|a,b,~c`, both documented in their usage output, with unknown
values on the existing exit-2 path. Developer probes whose stdout is a test
contract (`pearl-material-test`, `pearl-qt-test`, `pearl-adapter-probe`, the
clipboard fixture) stay unwired.

Open by design for later work: unit-launched executables (greeter, lock,
settings, themes, plugin host) take no flags, and the tree has no `debug` level
call sites yet, so `--log-level debug` currently changes no output.

Checks actually run:

- `zig build -Doptimize=ReleaseSafe`, `zig build test -Doptimize=ReleaseSafe`
  and `zig build test-bindings -Doptimize=ReleaseSafe`: pass.
- `zig build integration -Doptimize=ReleaseSafe`: pass. New private-session
  checks assert the envelope on a known line, a silent exit-0 gallery run at
  `--log-level error` and at `--log-scopes all,~pearl`, unchanged output at
  `--log-level debug`, and exit 2 for bad flag values headless. In
  `artifacts/t01/latest/outer/`, `quiet-error-level.log` is empty and
  `quiet-scope-filter.log` keeps only `gallery` lines.
- `zig build test-desktop -Doptimize=ReleaseSafe`: pass, with 167 launcher
  latency samples still scraped from the enveloped log
  (`artifacts/t06/latest`). The run needed `test_desktop.py`'s hardcoded
  reference Aqueous source pointed at this machine's cached composite source;
  that line is unchanged in the tree.
- `zig build test-greeter-unit -Doptimize=ReleaseSafe` and
  `zig build test-greeter-host -Doptimize=ReleaseSafe`: pass, so the greeter
  roots keep priming stderr before GLib sanitizes their environment.
- Manual, headless: `pearl --help` lists both flags; `pearl --log-level bogus`
  and `pearlctl --log-level bogus status` exit 2.

## Night Light — native integration verified, physical acceptance pending, September 19, 2026

Added disabled-by-default preferences, local-time scheduling, temporary-off policy,
Appearance controls, compact status and CLI/Settings actions. Runtime actions use
session/lock gates and Settings generations/operation receipts. Aqueous master
now provides output-warming-v1; Pearl uses native leases and per-output commit
status. Private headless Vulkan checks verify warming and restoration. Physical
output qualification remains empty and the release still pins the older Aqueous.
See [master verification](../artifacts/night-light/master-verification.md),
[Night Light](NIGHT_LIGHT.md) and [the remaining plan](NIGHT_MODE_IMPLEMENTATION_PLAN.md).

## QtEngine + Darkly application style — September 16, 2026

Replaced qtct activation with QtEngine's shared Qt 5/6 JSON configuration and KDE
color scheme. Per-leaf JSON ownership preserves unrelated settings and supports
conditional restore, interrupted writes and reviewed repair. Legacy qtct records
are restored after successful migration. Runtime switches now select compatibility
checks for the shared configuration; QtEngine's integer point-font limit is explicit.

The optional `pearl-darkly-style` package builds both application styles from a
pinned source, excludes KWin decorations/KCM applications/Plasma assets, and avoids
obsolete Qt 5 Kirigami hooks. The Shelly setup script builds this package, backs up
unowned plugins before replacement, installs QtEngine and verifies both runtimes.
Private native and Settings session evidence is in [artifacts/qtengine](../artifacts/qtengine/README.md).
The earlier qtct evidence below remains historical. Physical login and broader
application acceptance remain open; see [Qt theming](QT_THEMING.md).


## Qt/Darkly — Native integration implemented, September 16, 2026

Added default-off Qt 5/6 management to Appearance and the shared preferences
workflow. Separate probes verify actual Darkly/qtct loading; committed worker
reconciliation publishes complete palettes and selected font, icon, density,
animation and KDE focus settings. Per-key write-ahead ledgers, a writer lease,
conditional restore and digest-bound review/reapply protect shared configuration.
Direct-login and UWSM hooks establish the next session's environment.

Real Qt consumers pass palette/font/live-update and scaled geometry checks;
private Aqueous Settings passes opt-in, dynamic seed/wallpaper, GTK fallback,
reviewed repair and disable/restore. Existing preference, Appearance, backend
boundary, staged Settings and release checks also pass. Qt Quick/Kirigami inherit
the platform palette in tested fixtures and are classified partial. Dolphin/Kate,
KDE-runtime Flatpak, fresh physical login and screen-reader acceptance remain
unverified. [Usage](QT_THEMING.md), [milestones](QT_DARKLY_IMPLEMENTATION_PLAN.md)
and [evidence](../artifacts/qt-darkly/README.md) record the precise scope.

Current master integration: [migration and capability gates](AQUEOUS_MASTER_MIGRATION.md).
New candidate evidence is separate in `artifacts/aqueous-master`.


## T16 — Tooling implemented; release acceptance pending, September 14, 2026

Added the 1.0.0-rc.1 stripped ReleaseSafe build, deterministic source archive and
Arch package workflow, staged-install verification, session-scoped startup
preflight/unit, offline DMS appearance/bar/dock import and revision-safe file apply.
Migration defaults to a dry run, reports unsupported fields, preserves DMS inputs,
and optionally publishes a private candidate/previous/report bundle. An installed
production build passes apply, stale-revision rejection, restore and restart tests.

The release runner consolidates the T01–T15 private regression matrix and new T16
checks with retained commands, logs, failures and retry history. Four Python release
tool checks supplement **101 Zig core/adapter/binding tests**. Two fresh source roots
produce identical hashes for all three stripped production binaries. Source and
package manifests, build info and payload lists are retained under `artifacts/t16`.

The strengthened production measurement waits for the compositor's bar reservation:
**52.2 ms warm ready p95, 0.017% of one core over 60 seconds, 33.7 MiB idle PSS** on
two headless outputs (Ryzen 9 9950X3D, Aqueous pixman, GTK cairo). **1,000 popup
cycles**, ten virtual output reconnects and repeated private MPRIS/tray-owner
replacement complete without warning or crash; retained PSS growth after the
100-cycle warmup is **1.73 MiB**. These are automated state/acknowledgement timings,
not real presentation latency. Raw samples and exact binaries are in
`artifacts/t16/performance/metadata.json`.

Release validation corrected a stale 48-pixel test assumption for wrapping
workspaces: reservations must follow measured bar height on narrow/mixed-scale
outputs. The service suite's bounded diagnostic capture was expanded to retain
its late keyboard assertions during full Wayland tracing. No host shell, service,
PAM configuration, physical output or power state was changed.

[RELEASE.md](RELEASE.md) records dependency floors, direct/UWSM contracts, PAM and
license audit, idle/cache bounds and a concrete physical/visual/AT-SPI checklist.
[MIGRATION.md](MIGRATION.md) documents review, apply, rollback and return to DMS.
The machine release gate deliberately remains false until actual login, physical
hardware/security, visual/presentation and screen-reader evidence is signed off,
and the project owner selects a license. No public-release acceptance is claimed.

## T15 — Implemented, September 14, 2026

Replaced the planned connected desktop frame with detached rounded bar islands,
per the user's revision. The three populated sections share one measured edge
reservation; their native input and Aqueous blur regions exclude the gaps and
rounded corners. A continuous bar remains configurable, and the old frame CLI
is retained only for compatibility.

Added a per-output floating dock with persistent global pins, running-app
matching through GIO IDs/StartupWMClass, focused/running/minimized indicators,
window and desktop actions, keyboard navigation, right-click action menus,
intelligent geometry-based hiding and a bounded edge reveal strip. It follows
Aqueous taskbar flags independently of switcher flags, retains minimized/hidden
windows, resolves bar/dock edge conflicts, and releases surfaces and keyboard
input during output/session/privacy lifecycle changes. Settings expose islands,
dock edge, size, margin and hiding, with per-connector JSON overrides. Native GTK
themes remain supported.

Validation: **99 core/adapter/binding tests**, **16 T15 scenarios**, **17 surface
checks**, **21 preference scenarios**, the existing desktop suite and **20
security scenarios** pass. Private captures cover dark/light, arbitrary GTK
themes, mixed scale, vertical layouts, enlarged ordinary panels and 16-pin
keyboard scrolling. An independent bottom-layer application receives clicks
through the visible islands' gaps. Native blur, reservations, hotplug, GIO
activation and private lock/PAM regressions also pass.

[Dock/island documentation](DOCK_ISLANDS.md), [evidence and coverage](../artifacts/t15/README.md)
and the [DMS comparison page](../artifacts/t15/comparison.html) record behavior,
limits, captures and exact test binaries. Earlier populated service-state and
large-lock evidence is explicitly linked rather than presented as new T15
captures. Hardware presentation, full AT-SPI speech validation and soak remain
T16 release gates. T16 is recorded above.

## T14 — Implemented, September 13, 2026

Added native ext-data-control clipboard history and wlr-screencopy screenshots
through pinned XML and generated Zig bindings, using the existing Ghostty GTK
module graph. Clipboard history stores bounded UTF-8 text and sanitized PNGs in
memory, with thumbnails, clear/delete/reselect controls, nonblocking transfers,
timeouts, MIME filtering, entry identities, and explicit selection ownership.

The new Clipboard & capture panel has separate tabs, keyboard navigation and
Material/native GTK styling. Output screenshots normalize all eight transforms;
region screenshots are explicitly output crops with outward pixel rounding at
fractional scales. One cancellable worker converts/encodes the screenshot,
output changes invalidate the target, and save/copy actions use the retained
screenshot generation. Save publishes a private PNG without overwriting an
existing destination. UI capture hides the panel before the frame and provides
completion feedback; failures retain the previous result for retry.

Lock requests, sleep preparation, session inactivity/loss and Pearl authentication
prompts cancel work and clear retained clipboard/screenshot content. Collection
restarts without importing the selection that existed while paused. Source
payloads and service-owned image buffers are explicitly zeroed before release.

Checks: **96 pure/adapter/binding tests**, **15 T14 scenario groups**, the existing
**20 session-security groups**, and **17 surface regression checks**. The native
screenshots match the independent reference for all eight output transforms;
fractional-scale crops, disappearing/stalled owners, invalid/oversized payloads,
metadata removal, history byte/count caps, broken readers, native locking,
authentication privacy, output removal and GTK themes pass on private sessions.

[Clipboard/capture documentation](CLIPBOARD_CAPTURE.md) records commands,
ownership, limits, crop math and remaining boundaries. [T14 evidence](../artifacts/t14/README.md)
records exact test binaries and screenshots. Production build, binding
reproduction, staging, formatting and syntax checks are recorded there.
No host clipboard, display, PAM policy or portal ownership was changed.

The validated capture path is SDR output/region capture. Isolated-window capture
is not exposed; pointer-drag region selection and physical HDR/color acceptance
are outside this slice. Existing portal screensharing remains in place. T15 is next.

## T13 — Implemented, September 13, 2026

Completed the native lock interface and lifecycle work built on T12. The locker
now scales with Pearl’s text setting, scrolls on small outputs, prioritizes the
account card on short displays, labels each PAM prompt for accessibility,
announces status/Caps Lock changes and supports keyboard cancellation/retry.
It uses GTK’s secure entry buffer and rejects oversized UTF-8 or ASCII responses
instead of authenticating a truncated prefix.

Queued, coalesced monitor assignment avoids the reentrant mapping sequence found
in the pinned GTK session-lock library during burst hotplug. Removed views clear
their response and release their references; returned outputs focus the current
prompt. Readiness descriptors are validated before GTK can reuse their number
for a display socket. Helper failure, timeout, cancellation and malformed frames
remain locked. The clock updates independently at minute boundaries, with a
one-shot retry cooldown instead of full UI updates every second.

Checks: 92 pure/adapter/binding tests; 15 dedicated native-lock scenario groups;
20 session-security regression groups, including SIGKILL of Pearl while its
locker remains usable. The dedicated suite records 100 settled reconnects,
12 burst reconnects, all-output removal/return, mixed-scale/rotated and sole
small-display input, GTK accessible-label and secure-buffer checks, PAM helper
failure recovery, and a 65-second idle CPU/memory/descriptor sample.

[T13 evidence](../artifacts/t13/README.md) records binaries, sources, screenshots,
resource measurements and validation logs. [LOCK_SCREEN.md](LOCK_SCREEN.md)
describes implementation details and the pinned library mitigation. Production
build/staging, test-hook exclusion, formatting and syntax checks pass. No host
PAM policy or service was changed.

Implementation is complete with physical acceptance pending: real hardware
DPMS/lid/suspend/resume, mixed-DPI hotplug timing, screen-reader speech/AT-SPI,
and installed distribution PAM/fingerprint/smart-card policy. The recorded
bounded soak is not a claim about an indefinite run.

## T12 — Implemented, September 13, 2026

Implemented Aqueous session actions, AC/battery idle policy, logind inhibitor and
resume coordination, and a session-scoped polkit authentication agent. The user’s
Noctalia clarification brings the native `pearl-lock` foundation forward from
T13: a separate Zig/GTK process owns real session-lock surfaces, with clock/date,
account card, shared Material or GTK theme, and a separate Linux-PAM conversation
helper. There is no swaylock or other external-locker production path.

Pearl requires both the native protocol acknowledgement and current Aqueous
locked state before requesting sleep. Failure, cancellation and false readiness
remain locked or prevent Pearl-initiated sleep. Confirmed logout drains GTK and
services before closing Wayland and requesting exit over verified Aqueous IPC.
The polkit panel checks the authority sender, supports multiple Unix identities,
and cancels on authority/session loss, lock, Escape or timeout.

Full Polkit/PolkitAgent namespaces share Ghostty GTK/GIO types; idle protocol
bindings and pinned PAM header translation extend the existing generated stack.
The staged package includes the native locker, user unit and Arch-style PAM
policy; no host unit or PAM configuration was changed.

Verification: 91 unit/adapter/binding tests; 19 private security scenarios;
21 preferences, 15 audio/power and 12 application-lifecycle regression groups.
Builds use Zig 0.16.0 ReleaseSafe. GIR, Wayland and PAM regeneration checks,
production test-hook exclusion, staging, formatting and whitespace checks pass.
Material dark/light and GTK lock captures were inspected. Evidence and exact
limits: [T12 verification](../artifacts/t12/README.md).

[SESSION_SECURITY.md](SESSION_SECURITY.md) documents controls, policy, packaging,
recovery and physical acceptance. Actual hardware suspend/lid/resume, mixed-DPI
hotplug, distribution PAM policies and real system polkit authorization still
need installation-specific validation. This completes T12 implementation; T13’s
remaining hardware, accessibility and long-run acceptance is explicitly pending.

## T11 — Implemented, September 13, 2026

Replaced the old Aqueous settings frontend directly with Pearl GTK pages over
`aqueous-config --shell none`, using Zig 0.16.0 and the pinned Ghostty bindings.
All 221 helper fields are mapped; the six raw files and collection requests are
available in Advanced. Dedicated visual rule/custom-binding/snap editors and
unsupported display properties are explicitly deferred in the
[field inventory](AQUEOUS_FIELD_INVENTORY.md).

One worker owns immutable request/snapshot copies. Helper calls have bounded
stdin/stdout/stderr, process-group cleanup and deadlines. Validation retains the
original generation; drafts survive popup destruction, invalid input, external
changes and edits during active jobs. Conservative rebasing preserves conflicts.
Uncertain saves trigger read-back without replay. Canonical save, acknowledged
reload and toolkit target synchronization have separate outcomes. Reload can be
retried independently of saving. Raw display changes cannot bypass protection.

The separate display guardian uses generated output-management v4 bindings. It
tests before applying, holds a 15-second Keep/Revert lease, and persists only after
Keep revalidates the helper generation and live state. Parent death and timeout
revert only unchanged candidate heads. Competing edits and output removal preserve
unrelated live state. Mirror/HDR/profile/enable-disable/custom-mode and raw display
policy edits remain gated where the helper/protocol cannot prove safe preview.
Physical monitor validation is not claimed by virtual-output tests.

Shortcut recording waits for acknowledged GDK inhibition and releases it on
cleanup/revocation/deadline. Private tests verify a compositor binding is
suppressed while recording and restored afterward. All GTK signal handlers are
disconnected before releasing their callback data, including notebook/focus
objects retained during teardown.

Verification: **87 unit/binding tests and 74 integration checks/groups** covering
T11 (24), T10 preferences/themes (21), surfaces/blur/control (17), and lifecycle
(12). See [the evidence report](../artifacts/t11/verification/README.md) and
[actual dark/light/native GTK captures](../artifacts/t11/comparison.html).

## T10 — Complete, September 13, 2026

Implemented versioned Pearl preferences, settings pages, wallpaper, dynamic
Material palettes and the additional native GTK theme mode in Zig 0.16.0.
Static Material remains usable without matugen. GTK mode follows normal GTK
settings or an installed GTK4 theme, including its controls and surface styles;
Material overrides are removed from those roots. Native Aqueous blur remains
supported, with opacity supplied by the selected theme.

One bounded GTask worker validates and prepares configuration, wallpaper and
palette changes. A main-thread CSS check precedes atomic persistence and a shared
provider/texture swap across output surfaces. Matugen receives a private empty
configuration, dry-run argv, bounded pipes and a deadline; obsolete loads are
cancelled and processes are reaped. Eight cache slots use validated role colors
and input/mode/generator identity. There is no recurring theme work at idle.

Typed validation and migration, etag/content conflict checks, atomic first
creation/replacement, directory monitoring and a last-good snapshot preserve
working settings. Settings drafts remain in memory through popup close, output
changes and external edits. Three-way merging combines disjoint fields and keeps
overlapping conflicts for review. Bar groups/edge/size can differ by connector;
fonts, density, popup placement/limits/dismissal and wallpaper fit are live.
Opt-in text exports require ownership hashes and keep a first-replacement backup.

Verification: **74 unit/binding tests and 125 integration checks/groups pass**,
including 21 T10 groups. The T10 suite uses real GTK keyboard editing, draft
close/reopen/merge/apply, real matugen output, custom GTK theme pixel checks,
corrupt/large/legacy files, CSS rejection, missing fonts/images/themes, failed
saves, reservation conflicts, cross-output OSD styling, export ownership, cache,
idle behavior, generator failure/deadline/cancellation, concurrent edits and
restart recovery without matugen. Desktop, notifications/tray/media, audio/power,
connectivity, surfaces/native blur, and lifecycle/isolation regressions pass.
All suites match the final production/instrumented binaries; see
[T10 verification](../artifacts/t10/verification/README.md) and
[unedited captures beside DMS](../artifacts/t10/comparison.html).

[PREFERENCES.md](PREFERENCES.md) documents the schema and limits. GTK themes must
support GTK4; wallpaper currently accepts bounded local regular PNG/JPEG files.
One wallpaper is shared across output surfaces, and drafts survive popup closure
but not process exit. Exports are generated in Pearl's owned export directory
for consumers to include/link explicitly. The settings UI uses tabbed pages and
an Advanced editor; it does not yet provide the full future sidebar/search UI.
Aqueous's settings helper/frontend belongs to **T11, the next numbered task**.
No host theme, wallpaper, radio, daemon ownership or Aqueous configuration was
changed. T08's physical scan acceptance remains pending.

## T09 — Complete, September 13, 2026

Implemented notification, StatusNotifier/DBusMenu and MPRIS services in Zig 0.16.0
using the pinned Ghostty GIO/GTK bindings. Notification replacement, exact action
keys, resident/transient behavior and closure reasons are verified by real
private protocol clients. A bounded, grouped in-memory history and DND accompany
independent non-keyboard toast surfaces. Actual Aqueous lock/unlock suppresses
content and actions without replaying locked deliveries.

The bar renders tray pixmaps/icons and exposes overflow. A watcher/host follows
registration and unique owners, cooperates with an existing watcher, and renders
nested DBusMenu entries with toggle, visibility and sensitivity state. Media
cards offer player selection, capability-aware controls and track-bound seeking.
Progress timers belong to open playing views. One cancellable artwork worker
accepts bounded local PNG/JPEG files; remote URLs intentionally use a fallback.

Existing notification/tray service names are never replaced. A private session
bus restart exposed GApplication retaining a closed shared GIO connection; the
service transport now creates an independent connection for reconnects. Owners,
menu revisions and transport epochs reject stale replies and user actions.
A blur regression also exposed actual Aqueous configuration-reload notifications;
that pixel experiment now enables DND to isolate its blur variable.

Verification: 70 tests across the pure, adapter and binding test binaries;
18 private T09 groups including real GTK keyboard actions, seek edits surviving
progress ticks, nested menu navigation, real lock/unlock, owner churn, limits,
production ownership conflicts and session-bus restart. Existing connectivity,
audio/power, desktop, surface/blur and lifecycle suites pass. Exact counts,
binary/source hashes and logs are recorded in [T09 verification](../artifacts/t09/verification/README.md).
[Actual captures beside DMS](../artifacts/t09/comparison.html) cover history/toasts,
media and nested tray menus. The protocol/CLI contract and supported limits are
in [SESSION_SERVICES.md](SESSION_SERVICES.md).

T10 was next at this milestone; see its completed entry above. T08's physical scan acceptance remains pending;
no host Wi-Fi/Bluetooth state was changed for T09.

## T08 — Implemented; physical scan acceptance pending, September 13, 2026

Implemented NetworkManager and BlueZ through the pinned Ghostty GIO bindings in
Zig 0.16.0. The control center now has adapter, network, saved-profile and Bluetooth
device lists, masked authentication prompts, pending/cancel/error states and a
GIO handoff to the network editor. The default bar includes live network state;
Bluetooth is an optional configurable group.

NetworkManager supports open/WPA-personal/WPA3-SAE activation, saved Wi-Fi/wired
profiles, disconnection, radio state and bounded explicit scans. A registered
SecretAgent answers only matching user-initiated requests from the daemon's unique
owner. A newly created profile persists with autoconnect enabled and
NetworkManager stores its secret; Pearl removes that profile when the attempt is
abandoned. Pearl holds no credential store of its own, keeps nothing in its
preferences and never accepts a password through a CLI argument. Existing saved
profiles retain NetworkManager's storage policy.

BlueZ has a client-local KeyboardDisplay Agent1 with PIN/passkey entry, passkey
confirmation/display, authorization, cancellation and release. Pairing, trust and
connection are separate actions. Discovery has a 30-second lease, including cleanup
when its start reply arrives after the panel closes. Owner/bus changes cancel old
calls and rebuild agents; oversized snapshots fail closed. Authentication widgets
clear sensitive contents and reveal their full action row after allocation.

A keyboard regression exposed GTK traversing the detached ScrolledWindow child
of a collapsed expander. Explicit child visibility now follows expansion, and
real GTK navigation through closed/open lists and the existing power controls is
covered. [Implementation contract](CONNECTIVITY.md) documents API ownership,
limits, unsupported authentication, cancellation and the status/action CLI.

Verification: 58 pure/adapter/binding tests; private connectivity conversations
and existing audio/power, desktop, surface/blur and lifecycle suites. Final exact
counts, source/binary hashes and logs are in [verification](../artifacts/t08/verification/README.md).
[Actual captures beside DMS](../artifacts/t08/comparison.html) show the network
list, credential rejection and Bluetooth pairing UI.

Physical read-only validation found the real Wi-Fi adapter (radio off), registered
both agents and observed the connected Bluetooth headset without changing its
connection or the Wi-Fi radio. A concrete opt-in scan script is ready at
`scripts/check-connectivity-hardware.py --scan`; it temporarily enables Wi-Fi,
scans, briefly discovers Bluetooth and restores Wi-Fi. Enabling Wi-Fi can cause
NetworkManager to autoconnect a saved profile. User approval for this host state
change is pending, so **T08's physical scan acceptance is not marked complete**.
Actual physical secure association/pairing has not been claimed from fake tests.

T09 proceeded on its T06 dependency; the separate T08 physical scan gate remains pending.

## T07 — Complete, September 13, 2026

Implemented libpulse audio through generated Zig declarations and the GLib main
loop: devices, playback/recording streams, defaults, channel-preserving volume,
mute and routing. Bounded queues coalesce rapid changes while preserving writes
received during an in-flight operation. Default changes retain captured target
identity; server loss drops old mutations and reconnects with a new generation.

UPower supplies battery state; logind supplies active-session and power-action
availability plus validated brightness writes. Modern and legacy power-profile
services expose only advertised profiles. D-Bus requests target unique owners,
validate reply types and drain safely through service/bus restart and shutdown.
Backlight discovery runs in a worker; permission denial and missing readback stay
visible without claiming success. Physical brightness/power tests remain explicit
release checks. Suspend/lock/inhibitor orchestration remains T12.

The control center now contains these live services, with audio/battery bar
groups. Power off and restart require two deliberate activations of the same
button within ten seconds; cancellation, expiry and owner changes invalidate
confirmation. OSD coalesces service feedback and reuses one non-focusable,
click-through surface, label and expiry timer. Sliders retain displayed intent
until authoritative readback arrives.

Validation and evidence:

- **54/54 unit and binding tests** pass on exact Zig 0.16.0, ReleaseSafe:
  46 pure tests, seven adapter tests and one generated binding API test.
- **15 service acceptance groups** pass with separate private buses, synthetic
  PipeWire/Pulse devices, real playback/recording clients and a delayed/denied
  UPower/logind/profile peer. Coverage includes in-flight final-value retention,
  balance, defaults, device removal, daemon/bus recovery, legacy profiles, real
  GTK keyboard confirmation, denial/acceptance, OSD reuse and pending shutdown.
- Desktop (**15 groups**), surfaces/native blur (**17 checks**) and lifecycle
  (**12 checks**) regressions pass. No host audio, physical brightness or physical
  power operation was used by these tests.
- Fresh-cache libpulse generation matches SHA-256
  `14ceb08f4aa8e64533eaef3e748ccd4b1ce74c969912723641049cc2e28c2a74`.
  Pinned public headers and the opaque GLib type shim contain declarations only;
  no C bridge was introduced.

[SERVICES.md](SERVICES.md) documents APIs, bounds, permissions and physical
release checks. [Visual evidence](../artifacts/t07/comparison.html),
[service results](../artifacts/t07/latest/results.json) and
[verification records](../artifacts/t07/verification/README.md) retain actual
captures, fixture behavior, commands and binary identities.
**T08 was next at this milestone; see the implementation entry above.**

## T06 — Complete, September 13, 2026

Session mode now has configurable bar groups, live per-output workspaces and
focused titles, effective keyboard layout, clock/calendar, a real application
and running-window launcher, overview and control-center composition. Workspace
and window actions use authoritative runtime IDs, including duplicate labels
across outputs. Overflowing workspace strips reveal the newly active workspace.

GIO owns desktop discovery and launch semantics, including localized metadata,
visibility, desktop actions, field codes, working directories, terminal and
D-Bus activation. A monitored immutable catalog feeds bounded asynchronous
Unicode search and a virtualized result list. Session/generation validation,
stable selection identity and cancellation/drain protect refresh and teardown.

Generated native Aqueous bindings query and set runtime workspace layout on
GTK's verified Wayland connection. The control center exposes these real layout
controls; future audio, network, brightness and media services show unavailable.
External layout changes on the same workspace require Refresh because Aqueous
does not continuously publish them. Bar preferences and recent applications are
currently in memory; persistent settings remain T13 work.

Validation and evidence:

- **49/49 unit and binding tests** pass on exact Zig 0.16.0, ReleaseSafe
  (41 pure, seven adapter and one generated API test).
- **15 desktop acceptance groups** pass in
  [desktop results](../artifacts/t06/latest/results.json): real GIO launches,
  duplicate identities, keyboard/workspace/window actions, native layout,
  install/removal, empty catalogs, German labels, long text, mixed scale and
  pending-search teardown.
- With **2,000 applications**, 132 search-to-paint measurements have median
  **12.8 ms** and p95 **28.3 ms**. Eight warm launcher openings have median
  **37.6 ms**, maximum **49.9 ms**, including CLI/status observation overhead.
  These are private headless measurements, not physical input/display latency.
- All **17 surface checks** pass on the final desktop binary, including native
  Vulkan blur, focus/input, reservations, hotplug and session isolation. Monitor
  property observation fixes GDK connectors arriving after list insertion.
- Existing lifecycle, Material gallery and **21 adapter scenarios** pass.
  [Verification records](../artifacts/t06/verification/README.md) identify suite
  binaries, commands, logs and the final workspace-scroll follow-up.
- Fresh-cache native binding generation matches SHA-256
  `c1cfb6bbd6ff33e83e18ca9f73e095fe9f6c1f10e5825f2f38ef92bc0ac16fdf`.

[DESKTOP.md](DESKTOP.md) documents implementation, commands and limits.
The [visual comparison](../artifacts/t06/comparison.html) pairs actual Pearl
captures with the frozen DMS reference and records deliberate scope differences.
Tests use private sessions without changing the host desktop. Physical-display
performance, extended soak, full service coverage and accessibility remain later
release gates. **T07 was next at this milestone; see the completed entry above.**

## T05 — Complete, September 13, 2026

Session mode now owns wallpaper/bar surfaces per matched GDK/Aqueous connector,
a single modal popup, expiring click-through OSD and invisible frame strips.
Pure logical geometry handles negative origins, mixed scale, rotation and usable
bounds. Bar/frame reservations are unique per edge; GTK's measured bar thickness
updates its zone. Hotplug invalidates monitor mappings and dismisses affected
popups. Escape/outside-click dismissal, OSD focus/input and crash cleanup are
verified with independent application windows in private Aqueous.

`pearlctl` and Pearl control v1 use a per-session Unix endpoint with same-UID
peers, private directories, an instance lock, strict 8 KiB flat frames, eight
clients and five-second deadlines. Stale session and mixed display identities
fail. Pearl also reads the native Aqueous shell capability session on GTK's
actual connection and requires it to match IPC before mapping or claiming the
endpoint. Graceful quit drains its reply; disconnected mutations are not replayed.

Pinned zig-wayland v0.6.0 generates native bindings from vendored/licensed XML.
The GTK Wayland connection remains the sole reader/dispatcher. Actual GTK
surfaces receive rounded blur regions with capability, resize and map/unmap
lifecycle handling. Opaque backgrounds cover absent/disabled effects; Aqueous
namespace vetoes remain authoritative and no user rules are written.

Validation and evidence:

- **36/36 pure tests**, **7/7 adapter unit tests**, and the generated binding API
  test pass on exact Zig 0.16.0, ReleaseSafe.
- **17 acceptance measurements/checks** pass in
  [t05/latest/results.json](../artifacts/t05/latest/results.json), including zero
  idle CPU ticks over 1.5 seconds, SIGKILL reservation release and stale socket
  recovery, duplicate-instance exclusion, eight-client/deadline/frame limits,
  hotplug/rotation and private parent/nested session isolation.
- Native blur is exercised in a Vulkan-effects Aqueous build on the NVIDIA
  RTX 5090. A `pearl:popup` rule veto changes the interior by mean RGB **1.3244**;
  restoring the rule yields **0.0** difference from the enabled capture. The
  protocol trace covers capability loss/re-enable, resized regions, repeated
  remapping, GTK buffer attachment and effect destruction.
- Fresh-cache native binding regeneration matches SHA-256
  `18d6d099fd39f75964bc7bb93bd1b64c2819e33c9e5cfd42d819d52df80cfbc8`.
- Existing lifecycle, Material gallery and all **21 adapter scenarios** pass.
  [Verification logs](../artifacts/t05/verification/) retain the commands' output.

[SURFACES.md](SURFACES.md) documents APIs, ownership, error schema, commands,
reproduction and limitations. Aqueous's private Vulkan teardown reports one
wlroots shared-buffer allocation; Pearl exits without fatal GTK warnings or
protocol errors. Physical output/DPMS/resume, other GPUs and accessibility remain
release-gate work. The popup/bar are explicit T05 primitives, not completed
launcher or control-center services.

**T06 was next at this milestone; see the completed T06 entry above.**


## T04 — Complete, September 13, 2026

Implemented two persistent nonblocking GIO sockets using Ghostty's generated
bindings, with same-UID peer checks, paired hello/session validation, subscription,
atomic state publication and exact acknowledgements. Session mode owns the adapter;
the demo gallery remains fixture-only. Sources use generations and monotonic
one-shot deadlines; idle state has no timer or periodic socket traffic.

Typed actions cover window activation/close/state/move, workspace activate/rename,
keyboard set/next, overview and session exit/reload. The bounded queue copies
caller data and validates policy at enqueue and dispatch. Completion distinguishes
applied, accepted, rejected, dropped and unknown. Disconnect invalidates both
channels, drops queued work and never replays sent mutations without a reply.
Backoff reconnects only to the inherited endpoint; a new endpoint needs relaunch.

Window icons have session/revision/size/scale cache identity, command priority,
stale-result rejection, 16 pending entries and 32 cache entries (8 MiB maximum
pixels). A bounded Zig PNG decoder validates RGBA dimensions, CRCs, zlib checksum
and all five filters, skips ancillary metadata, and rejects excess inflation.
Generated GdkPixbuf bindings wrap the pixels without invoking image helpers.

[AQUEOUS_ADAPTER.md](AQUEOUS_ADAPTER.md) documents public APIs, observer/model/pixbuf
lifetimes, deadline/backoff constants, negative caching and reproduction.

Validation and evidence:

- **31/31 pure tests** pass, including every action's strict encoding, copied
  ownership, capabilities, runtime IDs and seat/keyboard policy.
- **7/7 adapter unit tests** pass, covering endpoint boundaries, credential query
  failure, bounded PNG validation and cache limits (plus inherited startup tests).
- **21 protocol/nested scenarios** pass in
  [adapter/results.json](../artifacts/t04/adapter/results.json). Cases include
  byte fragmentation, kernel send-buffer backpressure, bounded queues, one
  outstanding request, invalid ack/sequence/session/ID/order, timeouts, recovery
  with a new session at the same endpoint, no replay, locked/restricted policy,
  target disappearance, ambiguous seat, stale icons, PNG filters/inflation bounds,
  command priority, exact server rejections and lower negotiated request limits.
- Real nested Aqueous verifies workspace rename/activation and config reload
  against queried state, accepted session exit, and refusal to discover a
  replacement compositor's different endpoint. Healthy idle reports no timer;
  scripted peers observe no heartbeat or pipelined requests.
- [Lifecycle regression](../artifacts/t04/lifecycle/results.json) passes with live
  session transport, repeated GTK startup/shutdown, cancellation/drain and fatal
  GTK/CSS warnings enabled. The ordinary application and spike build successfully.

Tests use temporary sockets, private buses and disposable parent/nested compositors.
No host configuration or desktop state is changed. Private PNG fixtures cover
pixel decoding; the live nested checks exercise workspace/session commands rather
than a real application's custom icon publication. Physical multi-seat and lock
integration remain release checks; deterministic peers cover adapter policy now.
**T05 was next at this milestone; see the completed T05 entry above.**

## T03 — Complete, September 13, 2026

Implemented semantic dark/light palettes and scoped Material-style CSS, with
reusable cards, icon buttons, pills, tiles, section rows, switches, sliders and
empty/error/pending states. The maximized, scrollable gallery demonstrates these
components at default/compact density, enlarged text and reduced motion. English
and German catalogs cover labels and accessible names. Eleven original symbolic
SVG icons provide a consistent family without copying DMS font assets.

The gallery uses T02's decoder/reducer for workspace fixtures. Search uses GTK's
filter/selection models and recycling ListView factory over 518 sample entries.
Keyboard actions exercise filtering, sample activation, navigation, toggles,
sliders and workspace pills. Sample interactions remain local to the gallery;
session mode keeps its separate unavailable-services UI. T04 will add transport.

[COMPONENTS.md](COMPONENTS.md) documents APIs, ownership, localization and keyboard
controls. [Side-by-side captures](../artifacts/t03/comparison.html) compare the
gallery with the frozen T00 DMS control-center, launcher and settings references.
Deviations include the native GTK title bar, gallery composition, opaque surfaces,
original icons and this machine's Noto Sans fallback for Inter. Native Aqueous
blur remains T05; the absence of blur in these captures is not a compositor gap.

Validation commands and evidence:

- `ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build test -Doptimize=ReleaseSafe --summary all`:
  **29/29 pure tests pass**, including palette contrast and catalog coverage.
- `ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build test-components -Doptimize=ReleaseSafe`:
  [private component suite](../artifacts/t03/latest/results.json) checks keyboard
  search/activation, Unicode case matching, empty results, Tab/Space toggles,
  arrow-key slider adjustment, palette/density/translation changes and 640 px
  enlarged-German reflow. Captured Pango labels show no detected horizontal clipping;
  the 518-item list retains 205 row widgets, including after navigating to its end.
- The idle measurement records **one settling frame in three seconds**, with no
  input injected during that interval. Production gallery code adds no recurring
  timers or frame callbacks; pending indicators remain static.
- `ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build integration -Doptimize=ReleaseSafe -- --output "$PWD/artifacts/t03/lifecycle"`:
  [lifecycle regression](../artifacts/t03/lifecycle/results.json) passes repeated
  startup/shutdown, cancellation/drain, resource removal and weak-reference
  finalization, including gallery models/factory. Fatal GTK/CSS warnings are enabled.
- `ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build -Doptimize=ReleaseSafe --summary all`:
  **8/8 build steps succeed** and install the current application/spike.
- `zig fmt --check src/theme src/ui src/core/application.zig src/main.zig src/tests.zig build.zig`: pass.

Tests create private displays, buses and runtime directories. The narrow-layout
check changes only a private headless output. No host configuration or service is
modified. Real screen-reader and physical mixed-DPI checks remain release work.
**T04 is next.**

## T02 — Complete, September 13, 2026

Implemented a pure Zig 0.16.0 NDJSON framer, operation-aware IPC v1 server
decoder, all seven schema-1 entity types and an owned atomic reducer. Candidate
validation covers identity, continuity, references, output/workspace migration,
focus and seat associations. Full replacements clear omitted optional fields;
snapshots replace session-scoped state. Queries provide connector mapping,
per-output sorted workspaces, filtered windows and explicit seat focus.

The codec checks UTF-8, frame/batch/depth bounds, required fields, strict types,
versions, duplicate JSON keys, decimal counters and icon response encoding.
State accounting is bounded across successive deltas. Allocation failure and
validation failure preserve the accepted state without leaking candidate data.
[AQUEOUS_MODEL.md](AQUEOUS_MODEL.md) records API lifetimes, limits and T04 duties.

Ten compacted upstream frames and two explicitly synthetic derived cases are
checked in with a reproducible generator, source/output hashes and GPL-3.0-only
fixture license text. Source inspection used Aqueous revision
`7611e23c653a72b24d6dd4d8b6404d1d1feb7480`; exact hashes also cover the schemas,
protocol prose and serializers. The reference checkout was read only.

Validation actually run:

- `ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build test --summary all`:
  **27/27 tests pass**, Debug, including the existing lifecycle/startup cases.
- `ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build test -Doptimize=ReleaseSafe --summary all`:
  **27/27 tests pass**, including exhaustive representative byte splits,
  malformed prefixes, semantic failure cases and allocation-failure injection.
- `ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build -Doptimize=ReleaseSafe --summary all`:
  **8/8 build steps succeed**; existing application/spike compilation was cached.
- `python3 tests/fixtures/aqueous/generate.py --source /home/zoey/RiderProjects/Aqueous --check`:
  **14 fixture/license/provenance files match**.
- `zig fmt --check src/aqueous src/tests.zig build.zig tests/fixtures/aqueous/fixtures.zig`: pass.

No host session, bus or configuration was changed. This task has no visual
changes and does not connect the application to Aqueous; no live transport
test is claimed. T04 will consume this model and own handshake/session matching,
requests, acknowledgements, backpressure and recovery. T03 followed this task;
its completion is recorded above.

## T01 — Complete, September 13, 2026

Added the `pearl` application with explicit session/demo modes, compiled
GResource/GtkBuilder assets, scoped CSS and structured lifecycle logs. The
gallery uses sample content; session mode does not load fixtures or claim a
working service adapter. The application validates launch prerequisites and
reports unsupported desktops, unavailable displays and invalid socket paths.

Shutdown cancels and drains its bounded GTask work before releasing GTK state.
The development launcher creates private headless or Wayland-nested Aqueous
sessions, temporary HOME/XDG directories and private buses. Local launches do
not redirect to a shared application activation name. Verified instance
deduplication and control remain T04/T05 work.

Build targets now include `test` (pure), `test-bindings`, `integration`, `run`
and `gallery`. The application keeps the exact Zig 0.16.0 requirement and uses
the generated T00 bindings. [DEVELOPMENT.md](DEVELOPMENT.md) documents commands,
allocator/GObject ownership, cancellation and main-context completion rules.

Validation:

- ReleaseSafe application build, pure tests and binding tests pass.
- Binding regeneration still matches the pinned inputs.
- The isolated integration suite passes sixteen repeated lifecycles, both
  completed and canceled jobs, GTK close requests, SIGINT/SIGTERM, object
  finalization, resource unregistration, failed compositor-start cleanup,
  invalid environments and concurrent same-display/nested instances. A reused
  bus does not redirect activation. The ordinary executable ignores test hooks.
- Editing an embedded text resource rebuilds the binary; restoring the resource
  reproduces the original binary. The resource compiler's dependency file is
  tracked by Zig.
- The development launcher successfully runs the installed executable in a
  private headless session. The gallery was captured and visually inspected.

Evidence: [results](../artifacts/t01/latest/results.json),
[gallery](../artifacts/t01/latest/gallery.png),
[resource rebuild](../artifacts/t01/resource-rebuild.json).
The private floating parent permits the tested nested startup; a populated
monocle parent stalled in this setup. This is documented as a test-environment
limitation without claiming its upstream cause. No host layout or reference
source was modified. At T01 completion, T02–T16 had not started; the T02 entry
above records the subsequent codec/model implementation.

## T00 — Complete, September 13, 2026

The exact Zig 0.16.0 / Ghostty GTK stack builds and runs against isolated
Aqueous. Full layer-shell and session-lock GIR bindings replace the proposed C
bridge. Their generated GTK parameter types are shared with Ghostty's modules.

Delivered build and generation pins, preserved notices, a minimal GTK/layer/lock
spike, private-session harness, source/hardware metadata, and dark/light DMS
reference captures. [COMPATIBILITY.md](COMPATIBILITY.md) is the handoff for the
next task; [bindings/README.md](../bindings/README.md) explains regeneration.

Checks actually run:

- `zig build -Doptimize=ReleaseSafe` and `zig build test -Doptimize=ReleaseSafe`,
  with `ZIG_GLOBAL_CACHE_DIR` set to the workspace cache: pass.
- `python3 scripts/generate-bindings.py --check`: complete generated file set
  and contents match pinned inputs.
- `python3 scripts/t00.py --idle-seconds 60`: pass, including two-output
  reservation restoration, actual keyboard/pointer behavior, private IPC and
  generated session-lock callbacks. Raw results and screenshots are retained.
- `python3 scripts/t00.py --references-only --output artifacts/t00/dms`: pass;
  16 DMS dark/light captures, including a private notification, pinned fixture
  dock applications, empty media state, settings and lock **demo**.
- `python3 scripts/t00-metadata.py`: recorded revisions, dirty reference status,
  file/library hashes, versions, binding inventory, renderer and machine data.

Keyboard injection uses Aqueous's persistent virtual-keyboard test client:
short-lived `wlrctl keyboard type` did not deliver text in this setup. Pointer
injection still uses `wlrctl`. The final harness disables private-bus automatic
service activation, and temporary sessions are removed on exit.

No production API gap blocks T01/T02. Missing future protocol/service bindings
have explicit implementation paths in the compatibility record. Software-rendered
captures and the test-only lock do not satisfy later GPU, physical-display or
authentication gates. T01 was the next task at this milestone; see its completed
entry above for current progress.

### Blur clarification

Aqueous implements and advertises `ext-background-effect-v1` in Vulkan-effects
builds. T00 explicitly disabled that feature; its registry and screenshots
describe only that test configuration. The compatibility record now identifies
the source gate and runtime capability updates, and T05 explicitly includes
generated protocol bindings and GTK native-blur integration validation. No new
runtime blur test is claimed by this documentation correction.
