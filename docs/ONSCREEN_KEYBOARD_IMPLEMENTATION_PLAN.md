# Onscreen keyboard

Status: implemented in the working tree (uncommitted). The design below is the
specification the implementation follows; deviations and validation are recorded
in [Implementation record](#implementation-record) and
[the evidence directory](../artifacts/onscreen-keyboard/README.md).

Add an **onscreen keyboard (OSK)** to Pearl: a bottom-anchored Material tray
built from libpearl components, summoned from the bar, control center, Settings
or `pearlctl`. Tapping a key injects it into the focused application through a
Wayland virtual keyboard, so the application — not the tray — keeps keyboard
focus. The feature is enabled out of the box (the tray stays hidden until
summoned); automatic show-on-focus is a separate opt-in.

## Mockup

[Open the interactive mockup](mockups/onscreen-keyboard/index.html).
Use the bar's keyboard button to summon the tray, then type into the simulated
Coral note. Try:

- **Shift** (single tap latches for one letter, double tap is Caps lock),
  **hold Backspace** for repeat, **hold `a`** and slide for accents.
- **?123** for symbols plus the navigation cluster (arrows, Tab, Esc); the
  Ctrl/Alt/Super keys on both pages toggle held modifiers; the emoji key for
  the emoji page; the layout pill (or the bar's `us` indicator) to switch US ↔ DE.
- Review controls: **auto-show on focus**, **compact size**, **number row**,
  **reduced motion**, and the header's **light preview** (the tray re-scopes to
  libpearl's light palette).

The mockup uses a simulated application and sends no input to your desktop.
Key colors are libpearl's actual palette roles, not invented values. The real
tray is a layer-shell surface; the mockup's slide-up transition stands in for
the surface map/unmap animation. Append `#show` to the mockup URL to open it
with the tray already summoned, and `#light` for the light scope.

![Onscreen keyboard tray over a simulated Coral note](mockups/onscreen-keyboard/desktop.png)

## Interaction contract

### Visibility

| Input or state | Result |
| --- | --- |
| Bar OSK button, control-center toggle, `pearlctl osk toggle` | Show if hidden, hide if shown. A manual show is *pinned*: it never auto-hides |
| Hide button in the tray header | Hide immediately; clears the pinned state |
| Auto-show enabled, text entry gains focus | Show (unpinned) on the focused window's output |
| Auto-show enabled, text entry loses focus | Hide after a 250 ms grace period, unless pinned |
| Session locks, session becomes inactive, output removed | Hide and destroy the surface (same gate as the OSD) |
| Focus moves to another output | Recreate/move the tray on the new output; keep visibility state |
| `osk.enabled = false` | Hide, destroy, and disable every trigger; the bar item hides |

The tray never takes keyboard focus: layer-shell keyboard interactivity is
`none`, so the focused application keeps its caret and physical typing keeps
working while the tray is shown. Pointer/touch input lands on the tray through
its input region. The tray does not expire on a timer (unlike the OSD).

### Keys

| Input | Result |
| --- | --- |
| Letter/symbol key | Insert the character at the application's caret via the virtual keyboard |
| Shift, single tap | Latch for exactly one character, then release automatically |
| Shift, double tap (< 350 ms) | Caps lock; stays latched (checked style + indicator dot) until tapped again |
| Backspace, hold | Delete once immediately, then repeat after 400 ms at the configured repeat rate (mirror `input.repeat_delay` / `input.repeat_rate`, defaults 400 ms / 40 Hz) |
| Enter | Return keysym; primary-colored key |
| Space | Space keysym |
| Long-press a letter with variants (350 ms) | Accent popup above the key; slide to a variant and release to insert; release without a selection cancels |
| Left Ctrl / Alt / Super, tap | Toggle the modifier: while checked it stays held at the compositor and applies to every injected key until tapped again. Present on the letters and symbols pages |
| Arrows / Tab / Esc (symbols page) | Corresponding keysyms to the focused application |
| `?123` / `ABC` / emoji key | Switch page; shift state persists across pages, Ctrl does not |
| Layout pill | Cycle the same layouts as the bar's layout indicator (`keyboard_next`); the tray and bar stay in sync |

### Pages and layouts

- **Letters**: the active layout's rows (US and DE ship first; tables are data,
  extensible without code changes). Optional number row.
- **Symbols**: numbers, punctuation, a navigation cluster (← ↑ ↓ →, Tab, Esc)
  and the Ctrl/Alt/Super modifier toggles for terminal and editor use.
- **Emoji**: the existing emoji catalog rendered as a key grid; insertion goes
  through the injector, not the clipboard.

The layout mirrors `focus.keyboard.layouts[index]` from the Aqueous model when
`follow_layout` is on (a virtual keyboard may publish an empty layout name —
fall back to the configured layout, exactly as the bar indicator does). Layout
changes from the bar or `keyboard_set` update the tray live.

## Visual design

Everything is libpearl's existing component vocabulary; no new palette roles.

| Element | Treatment |
| --- | --- |
| Tray | `container` at ~94% opacity + blur, `--pearl-radius-surface` (20px), 10px padding, soft shadow |
| Letter keys | Stock libpearl button: `high` background, `text` foreground, `--pearl-radius-control` (12px); hover/active are the existing primary mixes |
| Function keys (Shift, Backspace, ?123, nav) | `low` background, `secondary` foreground — visually quieter than letters |
| Enter | `pearl-primary`: `primary` / `on_primary` |
| Latched Shift/Caps/Ctrl | `ToggleButton` checked style: `--pearl-checked-bg` / `-fg` (primary-container / on-container); Caps adds a dot |
| Layout pill, emoji categories | `pearl-pill` styling (999px radius) |
| Emoji keys | The existing `pearl-emoji` key class from the emoji picker |
| Header | Layout pill, settings icon (`pearl-emblem-system-symbolic`), hide icon; 30px tall |

Geometry (logical pixels, 1× scale): tray width `min(860, usable width − 32)`,
centered; bottom margin 12 plus bar clearance (reuse the OSD's
`barPlacementBounds` math). Rows total 10 width-units each, rendered as
flex/weighted rows (FlowBox homogeneity cannot express 1.5u/2.4u keys). Key
height 52px comfortable / 40px compact; font 18px / 15px; 6px gaps. The tray
tunes `--pearl-button-min-height` / `--pearl-button-padding` on its root rather
than overriding component rules; geometry lives in an app-level CSS provider
scoped `.pearl-root.$scope .osk-…` (the libpearl `Layer` enum is closed, so no
library layer is added).

Motion: 240 ms ease-out slide-up on show (`cubic-bezier(.2,.8,.2,1)`), 160 ms
slide-down on hide, 110 ms key press flash. Reduced motion (desktop animation
preference) skips all translation. New symbolic icons needed: shift, backspace,
enter, hide-keyboard (24-unit artwork per the icon README; the library already
ships `pearl-keyboard-symbolic`, globe can reuse the layout pill affordance).

Accessibility: every key carries an accessible name (`widgets.name`); modifier
toggles expose pressed state; page/layout/shift changes are announced; the tray
is fully pointer-operable without a physical keyboard. Because keyboard
interactivity is `none`, the tray is intentionally not in the Tab chain — it is
a pointer/touch input device, and screen-reader users keep their physical
keyboard path.

## Architecture

New modules (all Zig, following existing patterns):

| Module | Role | Pattern source |
| --- | --- | --- |
| `src/ui/surfaces/osk.zig` | View: tray, pages, key grid, shift/Caps state machine wiring; no window ownership | `src/ui/surfaces/osd.zig` |
| `src/ui/surfaces/osk_policy.zig` | Pure placement/geometry constants + `Config` with `validate()`; unit-testable | `policy.zig`, `services/night_light_policy.zig` |
| `src/desktop/osk_layout.zig` | Layout tables (rows, weights, labels, accent variants), page definitions, Unicode→keysym mapping | data-only, like `emoji_data` |
| `src/platform/wayland/virtual_keyboard.zig` | Bind `zwp_virtual_keyboard_manager_v1`, create the keyboard on the default seat, send the keymap, inject keys/modifiers; keep the device alive for the session | `effects.zig` connection discipline; `scripts/wayland_test_input.py` |
| `src/platform/wayland/input_method.zig` (phase 4) | Observer IM: bind `zwp_input_method_manager_v2`, watch activate/deactivate/content_type; never grab, never commit | same discipline |
| `src/ui/surfaces/manager.zig` (extend) | `.osk` surface kind, `showOsk`/`hideOsk`, lifecycle gates, control ops | `showOsd`/`dismissOsd`/`osdAllowed` |

### Surface

Created through `Manager.create(output, .osk)` like every other layer surface:

```zig
layer.initForWindow(window);
layer.setMonitor(window, output.monitor);
layer.setNamespace(window, "pearl:osk");
layer.setLayer(window, .overlay);
layer.setAnchor(window, .bottom, 1);   // + left/right for full-width centering
layer.setExclusiveZone(window, 0);     // v1: overlay, no desktop resize
layer.setKeyboardMode(window, .none);  // the app keeps focus
// effects.init(..., blur = true, input = .panel)
```

This is the one combination no existing Pearl surface uses — keyboard `none`
with a live input region (OSD is `none` + empty input; popups are `on_demand`).
It is valid layer-shell and must be covered explicitly in the surfaces gate.
Theming goes through `styleSurface` so the tray follows the wallpaper palette
and light/dark scope like the rest of the shell.

Exclusive zone 0 means the tray can cover the bottom of applications in v1.
That is the deliberate, safe default (a positive zone interacts with the bar's
bottom reservation and tiled placement). A later "resize desktop while typing"
option can opt into a positive exclusive zone, verified against bar
coexistence; the compositor-side panel-hint work below is the cleaner long-term
path.

### Key injection

- Bind `zwp_virtual_keyboard_manager_v1` (v1, advertised by Aqueous today) on
  GTK's borrowed `wl_display`; GTK remains the sole socket reader/dispatcher,
  flush with `gdk.Display.flush()` — the `effects.zig` discipline.
- Send a **pure-Zig generated ONE_LEVEL XKB keymap** (memfd, `XKB_V1` format):
  one explicit level per keycode, no xkbcommon dependency (Pearl does not link
  it today). Character keys use Unicode keysyms (`0x01000000 | codepoint`),
  which covers every layout and emoji without composition; functional keys use
  named keysyms (Return `0xff0d`, BackSpace `0xff08`, Tab `0xff09`, Escape
  `0xff1b`, arrows `0xff51–54`, Shift_L `0xffe1`, Caps_Lock `0xffe5`,
  Control_L `0xffe3`, Alt_L `0xffe9`, Super_L `0xffeb`). Shift/Caps are UI state
  selecting the character table; the toggleable left modifiers are held as
  depressed modifier keys plus a `modifiers` mask while latched, restored after
  any keymap rebuild and released when the tray is destroyed.
- **Keep the virtual keyboard alive** for the whole session. Pearl's own input
  harness learned that short-lived virtual keyboards deliver unreliably
  (`docs/PROGRESS.md`, `scripts/wayland_test_input.py`); Aqueous's
  `Seat.resyncKeyboardFocus` already repairs focus when a virtual keyboard is
  the seat's only keyboard.
- Aqueous routes virtual-keyboard keys straight to the focused client,
  bypassing input-method grabs (`KeyboardGroup.getInputMethodGrab` returns null
  for virtual groups) — no feedback loop into the observer IM, and injection
  works for Xwayland and non-text-input clients too.

### Auto-show (opt-in, phase 4)

Bind `zwp_input_method_manager_v2` as an **observer**: no `grab_keyboard`, no
`commit_string`. Aqueous's `InputRelay` then delivers `activate`/`deactivate`,
`content_type` (hint/purpose) and `done` to Pearl whenever a text input is
enabled/focused — exactly the auto-show signal. Content purpose steers the
initial page (password → letters without emoji; terminal purpose → no
auto-show). Tradeoff to document in Settings: Aqueous allows **one IM per
seat**, so enabling auto-show claims the seat's IM slot and a third-party IME
would get `unavailable`. The binding is created only while `auto_show` is on and
released when it is turned off. Physical typing is unaffected because the
observer never grabs.

App-driven `show_input_panel`/`hide_input_panel` (text-input-v3 v2, implemented
in Aqueous's patched wlroots) is **not forwarded anywhere** in the compositor
today; it is a follow-up, not a dependency (see below).

### Enablement and triggers

- **Preferences**: `osk: osk_policy.Config` in `src/config/preferences.zig`:
  `enabled: bool = true` (feature available; tray hidden until summoned),
  `auto_show: bool = false`, `size: enum { comfortable, compact }`,
  `number_row: bool = false`, `follow_layout: bool = true`,
  `layout: []const u8 = "us"` (fallback). `validate()` like every sub-config.
  React in `Manager.preferencesChanged`; full-document `pearlctl preferences
  apply` exposes it automatically.
- **Settings UI**: an "Onscreen keyboard" section (master switch, auto-show,
  size, number row, follow-layout) in `preferences_view.zig`, hosted on the
  **System** page (`Route.system`), wired through `fill()`/`saveForm()` like the
  desktop-icons section. The auto-show row explains the IM-slot tradeoff.
- **Bar**: new `policy.Item.osk` (icon `pearl-keyboard-symbolic`, checked while
  shown, tooltip "Show onscreen keyboard"). Opt-in placement via the bar
  editor; not added to default groups. The existing `keyboard` layout
  indicator is unchanged.
- **Control center**: a quick-settings toggle in `panels.zig`.
- **CLI**: `osk_show` / `osk_hide` / `osk_toggle` ops in `src/cli/protocol.zig`,
  handled in `Manager.control`, exposed as `pearlctl osk show|hide|toggle`.
- **i18n**: all strings through `i18n.mark`/`dtr`; templates regenerate on
  `main` via CI (never hand-edit `.pot`).

## Repository basis and required compositor work

Inspected locally for this proposal:

| Existing component | Reuse / limitation |
| --- | --- |
| `src/ui/surfaces/manager.zig`: `create`, `showOsd`, `positionOsd`, `osdAllowed`, `lifecycleChanged`, `control` | Surface factory, output selection, lock/session gates and CLI dispatch exist; add `.osk` kind + lifecycle without expiry |
| `src/ui/surfaces/osd.zig`, `policy.zig` | View-without-window pattern and pure placement math; reuse bottom-clearance computation |
| `src/platform/wayland/effects.zig` | Borrowed-connection discipline, blur and input regions (`.panel`); the OSK is its interactive inverse |
| `src/desktop/emoji.zig`, emoji catalog | Key-grid precedent (`flow` + `pearl-emoji`), categories as pills; reuse data, replace clipboard insertion with injection |
| `src/desktop/bar.zig` `.keyboard` item; `src/desktop/policy.zig` `Item` | Layout indicator + widget catalog; add `osk` item, keep layout cycling |
| `src/aqueous/entities.zig` `Keyboard { layouts, index }`; `commands.zig` `keyboard_set/next` | Active layout mirroring and cycling already modeled |
| `src/config/preferences.zig`, `settings/preferences_view.zig`, `settings/window.zig` | Config/toggle/fill/saveForm pattern; System page hosts the section |
| `bindings/protocols/` + `inputs.json` + `build.zig` scanner | **No virtual-keyboard or input-method bindings exist yet** — vendor XMLs, pin, generate (below) |
| `scripts/wayland_test_input.py` | Proven ONE_LEVEL keymap injection against Aqueous; the reference for the Zig injector and its test |
| libpearl `widgets`, `style.css`, `theme` | Button/toggle/pill styling, 13-role palette, tuning properties, `Style.apply` scoping; `Layer` enum is closed → app-level CSS |
| Aqueous `InputManager.zig`, `InputRelay.zig`, `KeyboardGroup.zig`, `Seat.zig` | virtual-keyboard-v1, input-method-v2 (grab + popups) and text-input-v3 all implemented; virtual keys bypass IM grabs; one IM per seat |
| Aqueous `Server.zig` `globalFilter` | Sandboxed clients cannot bind virtual-keyboard/input-method/layer-shell; Pearl is unsandboxed, so the OSK must live in the shell (it does) |

**Required binding work (Pearl, no compositor changes):**

1. Vendor `virtual-keyboard-unstable-v1.xml` and `input-method-unstable-v2.xml`
   into `bindings/protocols/` (retain license text; sources pinned like the
   others).
2. Add `inputs.json` entries (source, sha256, global versions).
3. `scanner.addCustomProtocol` + `scanner.generate("zwp_virtual_keyboard_manager_v1", 1)`
   and `…("zwp_input_method_manager_v2", 1)` in `build.zig`.
4. `python3 scripts/check-wayland-bindings.py --update` after review; consume
   via the `wayland` module's `zwp` namespace.

**Optional Aqueous follow-ups (not blocking):**

- Forward text-input-v3 v2 `show_input_panel`/`hide_input_panel`
  (`wlr_text_input_v3_get_panel_requested` exists in the patched wlroots; no
  Zig code reads it) to the IM or `aqueous_shell_manager_v1` state, so apps can
  explicitly request the panel. The extended v2 XML would need vendoring in
  Pearl to bind it.
- Cursor-rectangle-aware positioning (the IM popup surface's
  `text_input_rectangle`) and the `InputPopup` lock-surface positioning TODO —
  prerequisites for a lock-screen/greeter OSK, which is deferred: the lock
  screen is a separate session-lock process that cannot map popups, and the
  greeter plan already lists a bundled OSK as deferred. The `osk.zig` view is
  designed to be embeddable there later.
- Tablet/touch-mode detection does not exist (switch devices are ignored), so
  there is no hardware tablet-mode auto-trigger; auto-show is focus-driven.

## Implementation sequence

### 1. Bindings and injection proof

Vendor + generate the two protocol bindings; build
`virtual_keyboard.zig` with the ONE_LEVEL keymap generator. Prove injection
with a harness test (extend `scripts/wayland_test_input.py` or a Zig fixture):
keys land in a focused GTK entry **and** an Xwayland client; the device stays
alive across focus changes; modifiers compose. Unit-test keymap text generation
and Unicode→keysym mapping. Gate: `zig build test`,
`python3 scripts/check-wayland-bindings.py`.

### 2. View and surface

`osk_layout.zig` tables (US, DE), shift/Caps state machine (pure, unit-tested),
`osk.zig` view, `osk_policy.zig` geometry; `.osk` kind in the manager with
show/hide, lock/session gates, output migration, teardown. Add the app-level
CSS and the four new symbolic icons. Gate: `zig build test-surfaces` on a real
compositor, explicitly covering keyboard-`none` + panel-input (clicks land,
focus does not move, physical typing continues).

### 3. Enablement

Preferences config + Settings section + control-center toggle + bar item +
`pearlctl osk` ops; `preferencesChanged` reaction; layout mirroring from the
Aqueous model. Manual flow complete end-to-end: enable → summon → type into
Coral, a terminal, and a GTK entry → hide → lock hides it.

### 4. Auto-show (opt-in)

Observer IM binding, activate/deactivate → show/hide with the 250 ms grace and
pin semantics, purpose-based page selection, IM-slot release on disable.
Document the third-party-IME tradeoff in Settings and `docs/PREFERENCES.md`.

### 5. Depth

Long-press accents, backspace repeat tuned to `input.repeat_*`, emoji page on
the shared catalog, additional layouts, compact/number-row polish, reduced
motion and large-text checks, a11y audit (names, pressed states, announcements).

### 6. Verification and delivery

Real-compositor captures (dark/light, US/DE, all pages, compact) into
`artifacts/onscreen-keyboard/`; update `docs/SURFACES.md` policy table,
`docs/PREFERENCES.md`, `docs/DESKTOP.md`, and the emoji picker's "no synthetic
typing" boundary note (the OSK is a deliberate user input device, distinct from
clipboard/emoji-pane insertion — the boundary there stays). Record acceptance
evidence like the window-switcher delivery.

## Risks and boundaries

- **IM slot occupancy**: auto-show claims the seat's single input-method slot;
  off by default, released on disable, documented. Manual mode binds no IM.
- **No composition in v1**: CJK/dead-key sequences are out of scope; Unicode
  keysyms plus long-press accents cover Latin-family input. Preedit support
  would need the observer IM to become a committing IM — a separate proposal.
- **Idle policy**: `aqueous_input_activity` counts only non-virtual keyboards,
  so OSK typing does not inhibit idle. Acceptable for v1; note it.
- **Coverage**: exclusive zone 0 can cover app content behind the tray; the
  opt-in resize option and compositor panel hints are the follow-up path.
- **Xwayland**: Unicode keysym delivery must be verified in step 1, not assumed.
- **Lock screen / greeter**: deferred (separate processes, session-lock popup
  restrictions); the view module is reusable when that lands.
- **Sandboxing**: the OSK cannot be a sandboxed plugin — the required globals
  are blocklisted for security-context clients. It lives in the shell.

## Acceptance criteria

1. With `osk.enabled` (default), the bar item, control-center toggle, Settings
   section and `pearlctl osk show|hide|toggle` all summon/dismiss the tray; a
   manual show persists until hidden.
2. While the tray is shown, the focused application keeps keyboard focus and
   physical typing; taps inject the correct characters into GTK, terminal and
   Xwayland clients.
3. Shift latches for one character, double-tap is Caps lock with checked
   styling; left Ctrl/Alt/Super toggle and stay held until tapped again
   (reported as `osk.mods` in control status); Backspace repeats per
   `input.repeat_*`; long-press accents insert the selected variant.
4. Letters/symbols/emoji pages work; emoji inserts via the injector; the
   layout pill and bar indicator stay in sync and cycle the same layouts.
5. Auto-show (opt-in) shows on text-entry focus and hides on blur unless
   pinned; disabling it releases the IM slot; purpose=password avoids the
   emoji page.
6. Locking the session or removing the output hides/destroys the tray; it
   reappears only on an explicit trigger afterwards.
7. The tray follows the active palette scope (dark/light/wallpaper) and honors
   reduced motion, compact size and the number row; every key has an
   accessible name and modifier state is announced.
8. `zig build test`, `zig build test-surfaces` (including the
   keyboard-`none` + input-region case) and the binding reproducibility check
   pass; real-compositor evidence is recorded under `artifacts/`.

## Implementation record

Landed modules: `src/ui/surfaces/osk.zig` (view), `src/ui/surfaces/osk_policy.zig`
(config + geometry), `src/desktop/osk_layout.zig` (tables, shift state, keysyms,
ONE_LEVEL keymap), `src/platform/wayland/virtual_keyboard.zig` (injector),
`src/platform/wayland/input_method.zig` (observer IM), manager `.osk` kind and
lifecycle, `osk` preferences + Settings System section, bar `osk` item,
control-center toggle, `pearlctl osk`, `osk_show/osk_hide/osk_toggle` control ops,
libpearl shell-scope key CSS + four new symbolic icons, and the
`test-surfaces -- --osk-only` real-compositor gate.

Deviations and findings from implementation:

- The keymap's `xkb_compatibility` include must not carry a stray semicolon;
  the compositor rejects the whole map otherwise. Regression-tested in
  `osk_layout.zig` and proven by the gate.
- Key font sizes are `em`-relative so the shell font-size preference scales
  keys; key heights are `min-height` so large text can grow rows.
- An installed libpearl Tier-1 sheet of the same version shadows the embedded
  bundle (`resources.zig` `styleCss`). libpearl 0.1.4 resolves this for the
  current tree: the stale installed 0.1.3 sheet is older than the build, so the
  embedded bundle (with the OSK CSS and icons) is used; the gate passes with no
  override. `PEARL_LIBPEARL_DATA` still passes through the session harness for
  equally new installed sheets.
- The full `test-surfaces` gate's `basic()` bar-reservation wait fails on this
  machine (64 px bar measures 68 px) on pristine HEAD as well; pre-existing and
  environmental, not an OSK regression. The OSK gate passes.
- Lock-screen/greeter embedding, compositor panel-hint forwarding and CJK
  composition remain deferred exactly as scoped above.
- Left Ctrl/Alt/Super are persistent toggles on the letters and symbols pages
  (superseding the earlier one-shot Ctrl): the injector holds them as depressed
  modifier keys with a wire modifier mask, re-applies them after keymap
  rebuilds, and releases them on tray destruction so physical typing is never
  left modified. The gate clicks the Ctrl toggle and asserts `osk.mods` 4 → 0.
