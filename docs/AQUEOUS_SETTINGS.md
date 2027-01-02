# Aqueous settings in Pearl

Run `pearlctl aqueous show`, `pearlctl aqueous show --section displays`, or
`pearl-settings --page aqueous --section displays` to open Pearl Settings.
The legacy `--text SECTION` spelling still selects the same Aqueous section.
The compact editor remains available at **Control center → Aqueous settings**.
Pearl's new Zig frontend replaces the old external Aqueous settings application;
it does not launch that application. The standalone `aqueous-config` helper remains the canonical
TOML backend; install that helper alongside Pearl. Shell appearance, including
system/installed GTK themes, remains under **Pearl settings**.

The current target is Aqueous master
`88587243059d58d72dd0fe2146d0ebdb64f26474`, helper **0.8.2**, protocol 1.
Pearl selects the helper beside the verified compositor executable, negotiates capabilities and always uses
`--shell none`. Older helpers can remain readable, but writes require the modern
receipt, candidate-impact and recoverable-commit capabilities.

An upgrade can replace the compositor executable while its process is still
running. Pearl continues using the helper in that executable's original
installation directory, with the running compositor's configuration paths and
the usual capability checks. It never substitutes a helper found earlier on
`PATH`. A missing replacement helper requires repairing or finishing that
installation; a removed compositor working directory requires a session restart.

See [capability coverage](AQUEOUS_CAPABILITY_COVERAGE.md), the
[implementation plan](AQUEOUS_082_UPDATE_PLAN.md), and the concrete
[upstream dependencies](AQUEOUS_MASTER_DEPENDENCIES.md). The original
[additions request](AQUEOUS_T11_ADDITIONS.md) is historical.

The normal window keeps Aqueous edits separate from Pearl preferences. Navigation
and closing retain acknowledged drafts without saving. Apply uses the shell's
existing helper/receipt authority; display Keep/Revert stays available across
page changes. Close, lock or frontend crash requests rollback through the native
lease. Backend loss requires explicit review/rebase or local discard after Retry.

## Navigation

The Aqueous editors are permanent top-level destinations in Pearl Settings;
there is no separate Aqueous category. **Displays**, **Input** and **Shortcuts**
are grouped under DEVICES; **Window appearance**, **Layouts** and **Rules** are
grouped under DESKTOP next to Pearl's own pages. The selected entry is
highlighted and the header shows its title. Narrow windows use the same entries
in **Sections**; choosing an entry closes the popover.

Each section retains its scroll position and valid control focus; if
refreshing replaces those controls, focus falls back to the section heading.
Explicit CLI links open at the heading, and an Aqueous launch without a section
opens Window appearance. Shortcuts retains the stable CLI section ID `keybinds`.
Navigation transfers pending draft edits without applying or discarding them.

The former Aqueous **Advanced** section is merged into the shared **Advanced**
page under SYSTEM, below the Pearl preferences document. `--section advanced`
(and the legacy `--text advanced`) still resolve to that page. The compact
Control-center editor keeps its own tabbed Advanced section.

## Editing and outcomes

Appearance, Layouts, Input, Keybindings, Rules and Displays are generated from the
helper's current fields. All 221 fields in the tested schema have controls; the
[field inventory](AQUEOUS_FIELD_INVENTORY.md) records their coverage. Descriptions,
select choices, numeric limits, colors and default values come from the helper.
The shared Advanced page exposes the six raw TOML files and the complete helper
request JSON alongside the Pearl preferences document; the two drafts remain
independent. Unknown TOML settings and comments are left to the canonical backend.

Drafts belong to the service and survive closing/reopening the view. Invalid JSON
and invalid values remain editable. Raw edits are retained as you type; a raw
file and structured changes to that same file conflict and cannot be applied.
Remove one representation in Advanced to resolve that conflict. Drafts currently
survive view destruction, not a whole Pearl process restart.

**Validate** prepares a candidate without writing and without advancing the
draft's `expected_generation`. **Apply & save** validates again and sends that
original generation. Refresh reads current files without discarding the draft.
**Rebase draft** merges independent structured fields; conflicting fields,
changed raw files and changed index-based collections require manual resolution.
Refreshing/rebasing is explicit, so a newer version cannot silently replace the
base of an older edit. A draft edited while an operation runs remains retained.

The status reports these independently:

- **Canonical save:** saved, unchanged, failed, uncertain or recovery conflict.
  Pearl parses structured results even when the helper exits unsuccessfully.
  A saved configuration can have a failed reload or partial toolkit synchronization.
- **Receipt:** complete, recovered, unavailable, unknown or recovery conflict.
  Before an apply, Pearl atomically records its timestamped random operation ID,
  generation, candidate digest and exact request hash under
  `$XDG_STATE_HOME/pearl/aqueous-operations/pending.json`. A private writer lock
  serializes operations across instances. The record contains no raw configuration.
- **Reload and display commit:** their own reported states. The helper owns reload,
  display authorization, persistence and finalization. Pearl never repeats those
  side effects merely because a response was lost.
- **Toolkit synchronization:** not requested, synced, partial or unknown. Target
  reports remain visible separately from file persistence.

A lost apply reply causes an `operation-status` query, not another apply. Refresh
also queries a pending receipt after Pearl restarts. Unknown/conflicting outcomes
keep writes and reload retry blocked; discarding or rebasing a draft does not
clear that durable uncertainty. Definitive receipts resolve the record. A missing
or expired receipt remains unresolved: do not delete the record to manufacture
permission to replay a save. Canonical helper recovery must establish the outcome.
An early rejection with a complete failure receipt can resolve the operation even
before candidate bindings exist: no write, reload or display change was requested.
Pearl retains that draft and permits an explicit retry; it does not retry the write
automatically.
Writer-lock admission conflicts are a separate case. When a new Apply receives
an explicit rejection before transaction processing starts, Pearl retries for
up to eight seconds. Persistent contention reports `ConfigWriterBusy`, retains
the draft and resolves the local pending record so another Apply remains usable.
This supports both the structured `admission: "busy"` response and the older
helper's exact `config_writer_busy` error envelope. Confirmed display previews
are reverted without this retry loop to preserve their commit deadline. A lost
admission reply still requires receipt recovery; old ambiguous pending records
are never automatically cleared. Older Pearl versions do not use the additive
admission field and retain their conservative recovery behavior.
Unsaved editor text itself is still memory-only across process restarts.

`pearlctl aqueous status --text operation` shows the bounded stage report;
`--text review` shows authoritative candidate impact. Large snapshot/font catalogs
are omitted from the operation summary. `Validate` can report valid syntax while
an unknown semantic impact still blocks persistence. Pure comment edits can be
saved without a display lease when the helper classifies them as having no runtime
effect. Unknown effects never become a runtime-only save by assumption.

The user-session backend adds `"create_user_override": true` to validation and
Apply requests, including retained drafts. Apply creates personal copies of
changed system defaults; no JSON edit or administrator access is required.
The helper keeps system files unchanged. Multi-file backups are written below
`$XDG_STATE_HOME/pearl/aqueous-backups/<original-generation>/`. Advanced cannot
redirect that backup directory.

## Shortcut recording

Record a binding on the Keybindings page. Pearl waits for GDK's
`shortcuts-inhibited` acknowledgement before accepting a chord. Escape, page
changes, loss of inhibition, compositor unavailability, closing the view and the
30-second deadline restore shortcuts. Modifier-only presses are ignored.
The integration test checks a real Aqueous `spawn:` marker binding: it must not
run while recording, and must run again after the popup closes.

This uses Ghostty's generated GTK/GDK bindings, including
[`GdkToplevel` shortcut inhibition](https://docs.gtk.org/gdk4/method.Toplevel.inhibit_system_shortcuts.html).

## Protected display preview

The Displays page uses a numbered arrangement diagram and a single selected-screen
editor. Select a diagram screen or its matching button to change resolution,
refresh rate, scale, orientation, or enabled state. Drag screens to reposition
them, use arrow keys (Shift for one-pixel steps), or choose a relative side and
edge alignment. **Exact position** reveals X/Y. **Arrange side by side** stages
a top-aligned layout; **Identify** briefly labels the physical outputs through
Pearl's session service. Disabled connected screens remain selectable.

When Aqueous advertises the `virtual_outputs_v1` hello capability, the Displays
page offers **Add virtual display** in the header and on the empty page. Adding
immediately calls `display.virtual_output.create`; it creates runtime state
rather than a configuration draft and requires no unsaved Aqueous changes,
conflict, unresolved save, recording or active display preview. Virtual outputs
are labeled **Virtual display** and expose **Remove virtual display** only while
selected and when more than one output remains. Removal asks for confirmation,
calls `display.virtual_output.remove` with the exact connector, and relies on
Aqueous's ordinary hotplug workspace migration; saved display settings remain
available if the output is added again. Both actions are disabled while another
Aqueous operation, draft/conflict/recovery state, shortcut recording or display
preview is active. Older Aqueous without the capability hides the actions.
Virtual outputs are excluded from monitor-identity reconciliation.

**Enable HDR** defaults to automatic HDR brightness with inherited/default SDR
brightness. Existing customization is preserved when toggling HDR. **More display
options** contains HDR/SDR brightness controls and **Use automatic settings**, plus
mirroring, output information, profiles, declarations, custom settings, and
preview diagnostics. Automatic SDR brightness removes a local numeric override;
it does not write a string into the numeric field. The separate `auto_hdr`
conversion feature remains an advanced setting and is not enabled by this checkbox.
Unsupported HDR controls explain their availability. Preview capability remains
separate from the ability to retain a configuration draft.

**Adaptive sync (VRR)** sits directly below HDR in the selected-screen editor and
stages the `adaptive_sync` output declaration. The indented **Only when a
fullscreen app is running** checkbox stages `fullscreen_only_adaptive_sync`
(default off: VRR is always active while enabled). The master checkbox is
sensitive only while the display is enabled, VRR preview is supported, and the
screen is not mirroring; the fullscreen-only checkbox additionally requires the
master toggle to be on. Its help line explains unsupported hardware, unavailable
previews, mirroring and commit errors, and reports whether VRR is active or
waiting for a fullscreen app. Like HDR, a draft that enables adaptive sync on an
output without VRR preview support blocks Apply; store-only edits remain
available in the declaration editor. The helper persists both keys to
`~/.config/aqueous/outputs.toml`.

The diagram immediately shows the unsaved arrangement. A revision-matched
canonical validation result supplies authoritative candidate geometry. Edits
merge into the selected output's source-bound declaration; a new exact-connector
override can be added to the active output profile without modifying a shared
wildcard declaration. Ambiguous profiles remain accessible in the advanced
editor. Existing offline declarations and source precedence remain visible there.

The normal Displays footer offers **Discard** and **Apply changes**. Validation
and the native preview are automatic on Apply. A modal **Keep changes** / **Revert**
confirmation uses Aqueous's actual deadline and only enables Keep after
presentation. Escape reverts; reverting retains editable changes. Refresh,
Validate, and Rebase remain under More display options. When a shared draft also
contains edits from other Aqueous sections, Apply and Discard disclose them for
review before proceeding. Pearl's own preferences remain a separate draft.

Position, scale, rotation, mode and mirroring use canonical declaration
mutations when supported; older helpers retain their monitor editor. Scalar display policies use schema controls. Canonical validation determines
whether an edit changes live or deferred output configuration. Both require a native
lease: even `store:true` and an offline-only edit do not authorize unprotected save.

**Apply & save** binds a persistent authenticated native IPC connection to the
candidate generation/digest, compositor session and display revision. Aqueous tests
and applies the candidate and owns its deadline. **Keep displays** sends one
protected helper operation; the helper authorizes, journals, persists and finalizes.
**Revert**, timeout, owner disconnect or invalidation restore the compositor-owned
baseline under its concurrency rules. The former `--display-guard` process and
output-management rollback implementation have been removed.

The declaration editor supports outputs, profiles, profile members and policy in
`wm` or `outputs`. Select a declaration or create one, then choose **Keep current**,
**Set explicit value** or **Use inherited value** for each field. Current local
assignments remain visible. Stage combines edits into the shared draft. Destination
parent and insertion controls support membership and ordering; profile deletion
explicitly deletes or reassigns members. Newly staged profiles can receive members
in the same draft. Aqueous owns source precedence and TOML surgery.

Controls cover enabled/primary, name/EDID matching, position, scale, transform,
mode, mirroring, HDR/auto-HDR, HDR level, SDR white level, auto-HDR boost and adaptive
sync, plus all five policy fields. `identify_by` and `rollback_seconds` retain their
upstream compatibility semantics; the latter does not control the preview timer.
Draft editing is available independently of permission to apply it on hardware.

Production DRM previews remain unavailable. The upstream acceptance build can
exercise explicitly selected SDR outputs; Pearl labels such outputs as acceptance
only. HDR/VRR, DRM mirroring and custom modes remain separately gated. Headless
mirroring requires renderer support. Every display-affecting candidate, including
offline edits, still needs a native lease.

Pearl waits for presentation before showing Keep, and waits for native terminal
status before reporting Revert complete. Session suspension shows a waiting state;
rollback continues on resume. A private durable preview record retains the session,
digest and token across Pearl restarts. Refresh reconciles pending preview/receipt
state; bounded waits leave unresolved outcomes visible and block further saves.
If the begin reply was lost before its token arrived, upstream has no token-free
lookup: uncertainty remains until the compositor session changes. Pearl never
manufactures rollback success. `pearlctl aqueous status --text preview` shows the
last observed native status, including partial rollback and presentation details.

## Structured collection forms

Window rules use the same native dialog scaffolding as notification filters:
ordered cards, Add/Edit/Delete, condition rows and typed setting rows. The data
models remain separate. All present matchers must match; patterns are anchored,
case-sensitive byte globs, and the first matching rule wins. Scope alone is not
a matcher. Rules have no persisted name or enabled switch. Cards show 40 rules
per page, with source order and generated condition/effect summaries.

Scrolling admission placement (Aqueous issue #141): `scrolling_index` opens a
window in a fixed 1-based column slot and `scrolling_position` overrides the
layout's new-window position for one window. Both apply only when the window
first joins the scrolling order, so manual reordering survives reloads;
combining `scrolling_index` with Matching timing = Startup rebuilds a base
layout at login. The rows appear only when the running installation's
aqueous-config helper publishes the fields in its collection schema; older
helpers keep existing values visible and unchanged in the draft.

Remove a row to inherit normal behavior. Updating an existing rule sends `null`
for a removed field; omission leaves it untouched. Explicit Off and zero stay
explicit. Unknown or invalid newer values are visibly preserved for Advanced.
New rules need a matcher and a setting; existing rules with no effects remain
editable because they can intentionally stop later rules. Current helper v1
uses empty strings as removals except for Launch tag: existing empty values are
retained without rewriting them, and new unsupported empty values are rejected.
Launch tag offers an explicit advanced empty-pattern checkbox.

Save rule stages the shared Aqueous draft. Unsaved additions can be edited or
deleted before Apply; local draft indices never become backend identities.
Repeated saved-rule edits merge earlier field deltas. A changed snapshot or
shared draft rejects Save and retains the dialog input for review. Cancel
abandons only modal edits; Discard abandons the shared Aqueous draft.

When the helper advertises `window_rule_move_index_v1`, reordering is
drag-only: each saved rule offers a drag handle and the Move earlier/later
buttons are not rendered. One drag stages a single absolute move
(`{"op":"move","id":"rule:INDEX","index":N}`, the final zero-based position),
so any distance costs one review and apply. Dragging near the viewport edge
auto-scrolls long lists. Releasing outside the list or pressing Escape cancels
the drag without staging; focusing a handle and pressing Up/Down stages the
same single move for keyboard users. Moves are available only with no pending
Aqueous edits; Apply or Discard a move before making other mutations, including
changes on other Aqueous pages. Helpers without the capability keep the
Move earlier/later buttons as their only reorder path. Generation/source
checks, protected collection confirmation, receipts and reload outcomes follow
the ordinary Aqueous Apply path.

The Test window disclosure currently explains the missing authoritative tester.
The installed helper has no window-rule testing capability. The separately
planned helper/compositor evaluator and read-only transport are not implemented
in this editor change; Pearl does not guess compositor matches locally.

Custom shortcuts expose chord and compositor command syntax plus an acknowledged
recorder. Editing a spawn command never executes it; Validate reports collisions.
Named snap layouts expose IDs/names/padding, default selection and ordered zones
with numeric normalized geometry. Legacy zones are also editable. Changes are
staged into the same Advanced request, with generation-scoped source identities.
Collection-only saves copy descriptors for exactly the affected sources into the
v2 protected contract. The helper may accept a stale global generation only if
those source paths, existence and bytes are unchanged. Apply uses the validation
transaction's effective baseline and full candidate digest. A changed reviewed
digest produces `CandidateReviewChanged`; review the refreshed candidate before
applying again. External reorder or touched-source edits require conflict resolution.
Mixed scalar/raw/display/collection edits retain fresh-generation semantics and
use one atomic candidate; display effects require a native preview.

Rules, custom shortcuts, named layouts/default selection and legacy snap zones
now save through canonical classification and durable receipts. Unknown semantic
extensions still block save and preserve the draft.

## Collection request examples

Use the generation displayed by `pearlctl aqueous status`. Begin with:

```json
{
  "protocol": 1,
  "expected_generation": "COPY_CURRENT_GENERATION",
  "changes": [],
  "raw_files": {}
}
```

Add the relevant request member. IDs for existing records come from the
selectors and expandable inventories on each page and must stay attached to that generation.

| Editor | Request member and example |
| --- | --- |
| Custom keybindings | `"custom_keybind_changes": [{"op":"add","chord":"Super+E","command":"spawn:nemo"}]` |
| Update/delete custom binding | `{"op":"update","id":"custom:INDEX","chord":"Super+E","command":"spawn:nemo"}` or `{"op":"delete","id":"custom:INDEX"}` |
| Window rule | `"window_rule_changes": [{"op":"add","values":{"app_id":"example","floating":true}}]` (the helper validates supported keys) |
| Update/delete/reorder rule | `{"op":"update","id":"rule:INDEX","values":{...}}`, `{"op":"delete","id":"rule:INDEX"}`, or a separate `{"op":"move","id":"rule:INDEX","direction":1}` operation; with `window_rule_move_index_v1`, `{"op":"move","id":"rule:INDEX","index":0}` moves to a final zero-based position in one apply |
| Snap layouts | `"snap_layouts": [{"id":"halves","zones":[{"id":"left","x":0,"y":0,"width":0.5,"height":1}]}], "default_snap_layout":"halves"` |
| Legacy snap zone | `"snap_zone_changes": [{"id":"ID_FROM_SNAPSHOT","x":0,"y":0,"width":0.5,"height":1}]` |
| Display | `"monitor_changes": [{"id":"live:DP-1","name":"DP-1","x":0,"y":0,"scale":1.25,"transform":"normal"}]` |
| Font/cursor synchronization | `"sync_typography": true` / `"sync_cursor": true` |
| Normalize stacking aliases | `"normalize_stacking": true` |

## CLI and verification

Pearl selects `aqueous-config` beside the executable of the connected,
same-user compositor, identified through Unix socket peer credentials. It runs
the helper with that compositor's working directory and `HOME`,
`XDG_CONFIG_HOME`, and `AQUEOUS_CONFIG`, `AQUEOUS_LAYOUT`, `AQUEOUS_INPUT`,
`AQUEOUS_OUTPUTS`, `AQUEOUS_RULES`, and `AQUEOUS_APPEARANCE` overrides.
Overrides absent in the compositor are removed from the helper environment.
This keeps co-installed Aqueous packages and custom configuration paths separate
even when Pearl's launch environment or `PATH` belongs to another installation.
Development builds must stage the matching helper beside the compositor.
If that helper or the compositor's process information cannot be read, editing
reports an error instead of falling back to another installation.

```sh
pearlctl aqueous show
pearlctl aqueous show --text displays
pearlctl aqueous status
pearlctl aqueous status --text layout.gaps_outer
pearlctl aqueous status --text monitors
pearlctl aqueous status --text raw:layout
pearlctl aqueous draft --text '{"protocol":1,"expected_generation":"...","changes":[{"id":"layout.gaps_outer","value":16}]}'
pearlctl aqueous validate
pearlctl aqueous apply
pearlctl aqueous keep       # only during a pending preview
pearlctl aqueous revert
pearlctl aqueous refresh
pearlctl aqueous reload
pearlctl aqueous rebase
pearlctl aqueous discard
```

The CLI retains its 8 KiB frame bound (draft text up to 6,500 bytes). Larger
requests use GTK Advanced, with a 4 MiB UTF-8 bound and depth limit 32. Helper
stdout is capped at 16 MiB and stderr at 64 KiB, drained together. Each helper
invocation has a 35-second deadline and its own process group, killed and reaped
on cancellation. Native IPC calls have 3-second deadlines. Preview/recovery polling returns
after 35 seconds with a durable unresolved record when necessary; the native
confirmation lease remains 15 seconds. All work runs outside the GTK event thread.

```sh
ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build test test-adapter-unit test-bindings -Doptimize=ReleaseSafe
ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build test-aqueous-settings -Doptimize=ReleaseSafe
```

Tests use private buses, temporary HOME/configuration, synthetic keyboard input
and headless outputs. Physical monitor mode/rotation/mirroring behavior remains a
hardware validation task; virtual-output tests do not claim that coverage.


## Matching-master verification

```sh
python3 scripts/build-aqueous-master.py
python3 scripts/aqueous-master-inventory.py
zig build test-aqueous-master -Doptimize=ReleaseSafe
python3 scripts/aqueous-master-upstream-tests.py
zig build test-aqueous-preview test-capture-master test-master-ui -Doptimize=ReleaseSafe
```

Tests use private HOME/XDG paths, buses, helper wrappers and virtual displays.
Production master round trips cover structured results, lost stdout, restart-safe
receipt recovery, Keep/Revert, owner crash, invalid candidates and explicit gates.
The separately instrumented upstream suite covers journal crash points, writer
conflicts, replay, native lease races/hotplug/deadlines and rejected tests. Production
and instrumented compositor hashes are recorded separately. Hardware and real
assistive-technology acceptance remain separate from these automated checks.

Private UI validation uses `zig build test-master-ui -Drelease=true -Doptimize=ReleaseSafe`.
It records production themes/accessibility separately from a test-only synchronous
focus query used to verify actual keyboard navigation. Wrapping disclosure buttons avoid a GTK expander Tab trap. Settings actions wrap
at larger text sizes, and a bounded viewport keeps the panel inside its output.
Escape cancels recording and returns focus to the shortcut entry. Advanced also exposes the latest operation receipt and
validated candidate effects. Physical screen-reader acceptance remains separate.

## Single tiled window centering

With an Aqueous helper that advertises `layout.center_single_window` and
`layout.single_window_aspect_ratio`, the Layouts page automatically shows a
checkbox and numeric aspect-ratio control. The helper also advertises overrides
for tile, grid, rows, dwindle, and reverse-dwindle. Omitted overrides display the
effective inherited global value. The ratio caps width relative to the available
height; approximately 1.778 gives 16:9. Opening another tile resumes normal tiling.
Older helpers omit these fields, so the controls are absent with those versions.

The feature-specific integration test uses an explicit local prefix containing
matching `aqueous`, `aqueousctl`, and `aqueous-config` binaries:

```sh
ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build test-single-window-centering \
  -Doptimize=ReleaseSafe -- --prefix /path/to/local/aqueous
```

It verifies generated controls, real pointer edits, saved global values,
inherited per-layout values, an explicit override, and live geometry after
reload. Captured fields and results go to `artifacts/single-window-centering`.
`scripts/aqueous-target.json` tracks the latest Aqueous `master` commit, so
preparation builds current upstream. The captured master fixture bundle records
the exact commit it was taken from in its provenance; recapture and commit it
after changing the captured contracts rather than assigning an existing commit
to local edits.
