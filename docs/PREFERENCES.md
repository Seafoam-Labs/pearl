# Preferences, wallpaper and themes

## Interface language

The optional version-1 `language` field defaults to `""` (Follow system).
`"en"` explicitly selects the built-in English fallback; another locale, such as
`"de"`, selects a separately installed language pack. Identifiers are validated;
paths are rejected. A missing pack is retained as a saved choice and falls back
to English. Appearance → Interface language lists compatible installed packs
with their native names and coverage, using the existing Apply/Discard draft.
Changes take full effect on the next session start. The running shell, connected
Settings, and shell-launched helpers retain their startup language. The setting
does not alter regional formatting, keyboard layout, or the greeter's language.
See [language packs](../translations/README.md). Older strict parsers may require
removing this field before downgrading.

## Power and battery

Power & battery applies brightness and power modes immediately. Its sleep,
dimming, and automatic power-saver controls also save immediately, through a
revision-checked patch limited to the selected power field. This does not apply
unrelated pending preferences. Disjoint shared drafts are rebased; conflicting
or invalid drafts remain retained and prevent the power save.

The version-1 `idle` block now accepts:

```json
"idle": {
  "ac": {"lock_seconds": 0, "suspend_seconds": 0, "screen_off_seconds": 0, "dim": false},
  "battery": {"lock_seconds": 0, "suspend_seconds": 0, "screen_off_seconds": 0, "dim": false},
  "automatic_saver": 0
}
```

These are the migration defaults: zero disables a timeout or automatic saver.
Timeouts are bounded to 86400 seconds. Suspend requires an earlier nonzero lock
timeout; screen off cannot be later than an enabled suspend timeout. Dimming
reduces brightness to 20% before screen off (up to 30 seconds beforehand) and
restores the prior brightness on activity unless the user changed it. Dimming
does nothing when screen off is Never or brightness is already at or below 20%.
Screen off requires the compositor's output-power protocol and idle notifications.

Automatic saver accepts 0, 10, 20, or 30. It selects power-saver below the enabled
threshold while discharging and exits after a five-point recovery margin or AC
connection. It restores only a profile it still owns. A manual/external profile
change suppresses automation until the low-battery episode ends. It runs while
Settings is closed and never rewrites the user's saved threshold.

Without a system battery, the battery card, source selector, and automatic-saver
row are hidden; timers edit AC settings. Battery settings remain saved. The
session-only history contains at most 361 samples covering six hours; it resets
on battery identity/service changes. Unknown charge or health is never shown as
zero or “Good.” UPS and peripheral batteries do not appear as laptop batteries.

Older strict parsers reject these new fields. Remove them before downgrading.

## Desktop icons

**Appearance → Desktop icons** edits the enabled state, display connector, icon
size (32, 48, 64 or 96 logical pixels), automatic/manual arrangement and hidden
files. All controls use the shared draft and **Apply & save / Discard** workflow.

Fresh installations receive:

```json
"desktop_icons": {
  "enabled": true,
  "output": "",
  "icon_size": 48,
  "show_hidden": false,
  "arrangement": "automatic"
}
```

An existing document that omits this block uses `enabled: false`. First-install
seeding occurs only when both preferences and last-known-good storage are absent;
recovery, upgrades and explicit disabled choices do not enable icons. An empty
output selects the first connected connector in lexical order; a disconnected
saved connector falls back until it returns. This setting is independent of
per-output bar replacement rules.

Desktop files come from `XDG_DESKTOP_DIR` in the user's `user-dirs.dirs`. Missing
configuration and a home-valued directory are treated as disabled directory
support. The grid provides Retry and, for a configured missing path, explicit
folder creation. Changing the enable setting never creates sample content.

Manual positions are stored separately in
`$XDG_STATE_HOME/pearl/desktop-icons.json`, or
`~/.local/state/pearl/desktop-icons.json`. Launcher approvals use the adjacent
`desktop-launchers.json`. Positions use file URIs and preserve preferred grid
coordinates across temporary output changes. State writes are atomic; malformed
state is retained with a `.corrupt-<timestamp>` suffix when replacement is needed.
Deleting placement state does not grant launcher approval. See
[desktop behavior](DESKTOP.md#desktop-icons).

This is an additive version-1 preference. Older strict parsers reject the new
block; remove it from saved preferences before downgrading.

## Accessibility

**Settings → Accessibility** combines visual, input, screen-reader and speech
settings. The standalone page route is `accessibility`; open it with
`pearlctl settings show --page accessibility`.

### Colorblind filter

The filter and strength controls remain Aqueous-owned: they use Aqueous's
draft, validation and Apply flow, not Pearl's preference draft. The filter
changes the display output only; it does not change screenshots, screen
recordings, or captured frames. Per-output overrides stay in **Displays /
Advanced** output configuration and are not duplicated here.

### Screen reader

The policy uses the same Aqueous draft/Apply flow and accepts `auto` (follow
the session accessibility preference), `enabled` (on), or `disabled` (off);
the default is `disabled`.
The card shows Aqueous's live Orca owner state and accessibility-manager,
monitoring and grab status when reported. Aqueous owns the Orca process
lifecycle and handoff; Pearl Settings does not launch, stop, or kill Orca.

### Speech

Speech controls Speech Dispatcher defaults, not Orca's own preferences.
Output module and language options are queried from `spd-say -O`/`-L`, voice
type uses Speech Dispatcher's standard voice types, and numeric rate, pitch,
pitch range and volume are bounded controls.
**Apply** explicitly writes the edited defaults to the Speech
Dispatcher user configuration (`$XDG_CONFIG_HOME/speech-dispatcher/speechd.conf`,
normally `~/.config/speech-dispatcher/speechd.conf` when XDG is unset).
`/etc/speech-dispatcher/speechd.conf` is only a read-only system fallback.
**Test speech** runs a bounded `spd-say` test without saving edits, and
**Reload** rereads the selected configuration.

The displayed revision/digest is checked by both Apply and Test
speech. **Apply** will not overwrite a source that changed elsewhere:
it reports a conflict and requires **Reload** to reread and review the newer
configuration. If Speech Dispatcher or `spd-say` is unavailable, the card
shows “Install speech-dispatcher and spd-say to enable speech settings.”

These are separate save scopes, not one combined transaction: On-screen
keyboard saves the Pearl `osk` draft with **Apply & save / Discard**;
Colorblind filter and Screen reader save through the Aqueous draft/Apply flow;
Speech saves only through **Apply**. Saving one scope does not save or
discard another scope's unsaved changes.

## Onscreen keyboard

**Settings → Accessibility → On-screen keyboard** edits the `osk` block in the
shared Pearl draft. All controls use the shared **Apply & save / Discard**
workflow; the tray and its triggers react after Apply & save, without
restarting Pearl.

Omitted fields use these defaults:

```json
"osk": {
  "enabled": true,
  "auto_show": false,
  "size": "comfortable",
  "number_row": false,
  "follow_layout": true,
  "layout": "us"
}
```

`enabled` (bool, default `true`) makes the feature available: the bar item,
control-center toggle and `pearlctl osk show|hide|toggle` triggers work, while
the tray itself stays hidden until summoned. Setting it to `false` hides and
destroys the tray, disables every trigger and hides the bar item.

`auto_show` (bool, default `false`) shows the tray when a text field gains focus
and hides it shortly after focus leaves, unless a manual show pinned it.
Aqueous allows one input method per seat, so enabling auto-show claims the
session's input-method slot and a third-party IME cannot run at the same time;
the observer binding is released when the setting is turned off again. Physical
typing is unaffected because the observer never grabs the keyboard.

`size` is `comfortable` (default) or `compact` and chooses the key size.
`number_row` (bool, default `false`) adds a number row above the letters.
`follow_layout` (bool, default `true`) mirrors the active keyboard layout from
the bar's layout indicator; when the active layout publishes an empty name, or
following is off, the tray uses `layout` (string, default `"us"`) as the
fallback. Settings has no picker for `layout`; edit it in Advanced.

The full-document apply semantics documented under [CLI and limits](#cli-and-limits)
apply here too: `pearlctl preferences apply` submits a full configuration, so
omitting `osk` resets it to the defaults above rather than keeping saved values.
This is an additive version-1 preference. Older strict parsers reject the new
block; remove it from saved preferences before downgrading.

## Appearance services

**Appearance → Night Light** adds a disabled-by-default `night_light` block to the
shared draft. Temperature and custom local-time schedules save through Apply & save.
Screen warming remains unavailable until Aqueous supplies validated output color
eligibility. See [Night Light](NIGHT_LIGHT.md) for fields, temporary-off overrides,
CLI controls and the upstream prerequisite.

Community package mode and independent `theme.package_id`, `palette_id` and
`style_id` selections are documented in [Community themes](CUSTOM_THEMES.md).
Their catalog/snapshot hashes are backend-managed. Installing a package does
not activate it; selection and Apply & save use the existing shared draft.

[T15 dock and island layouts](DOCK_ISLANDS.md) add persistent app pins, per-output
dock behavior, split bar sections and matching native input/blur regions.

The default-empty `application_launchers` list remembers explicit launcher
choices made through the dock's **Use launcher…** picker:

```json
{
  "application_launchers": [
    {"backend": "xdg", "identity": "org.example.App", "desktop_id": "CustomApp.desktop"}
  ]
}
```

The key is an exact Wayland app ID (`xdg`) or XWayland class (`xwayland`). A choice
applies to every window with that identity. Up to 128 choices are supported;
keys must be unique, nonempty valid UTF-8 of at most 1024 bytes without ASCII
control characters. Desktop IDs follow the same validator as dock pins: nonempty
UTF-8 names ending in `.desktop`, up to 1024 bytes, allowing spaces and Unicode
but excluding path separators and control characters. Existing GIO entries are
required when choosing or adding a pin; unavailable saved IDs remain retained.

Without an explicit choice, matching prefers a unique matching pin, then a unique
matching user-local entry, then a unique system entry. Pin edits update both dock
and Running applications immediately. Resetting an explicit choice returns to
this policy, including any pins that remain saved.

The picker saves immediately and atomically replaces an initiating pin when
needed. **Settings → Bar & dock → Application launchers** can remove choices
through the shared Apply/Discard draft. Resetting a choice preserves explicit
pins. Conflicting edits to the list retain the draft for conflict resolution.
Removed or hidden selected entries remain unavailable rather than falling back
to a different launch command. Existing configuration files default to no
choices; before downgrading to a version without this field, remove
`application_launchers` from the saved configuration because older parsers are
strict about unknown fields.

Open **Pearl Settings** from the launcher or use
`pearlctl settings show --page appearance`. The compact preference editor remains
available from **Control center → Pearl settings**. They apply across all output surfaces without restarting
Pearl. The implementation uses Zig 0.16.0 and the pinned Ghostty GTK/GIO bindings.

## Standalone editor

**Bar & dock → Layout presets** starts the bar and dock from a shipped layout —
**Cupertino** (slim top bar, always-visible bottom dock), **Redmond** (bottom
taskbar with the applications strip centered in the bar) and **Redmond Classic**
(bottom taskbar with launcher and applications on the left). A preset rewrites only the bar
and dock settings it names and their widgets; everything else — other
preferences, per-display overrides, pinned applications and widget data such as
the weather location and custom clocks — is left exactly as it was. Installed
plugin widgets and custom clock references keep their place in the group they
were in.

The Redmond Classic preset does not change compositor settings. On Aqueous, the
optional [window behavior example](aqueous-windows-10.example.json) enables
Pearl titlebars for apps that request server-side decorations, removes the
floating snap gap and edge resistance, and maximizes windows dragged to the
top edge. It does not change window corner radius or select a window layout.

To try it, finish any existing Aqueous draft first. Copy `result.generation`
from `pearlctl aqueous status` in your current session and replace
`COPY_CURRENT_GENERATION` in the example. Paste the result into **Advanced →
Aqueous draft request JSON**, choose **Validate**, and review the changes before
**Apply & save**. If validation reports a stale generation or unsupported
fields, leave it unapplied and review the current settings. See
[Aqueous settings](AQUEOUS_SETTINGS.md#cli-and-verification) for CLI commands.

Each preset tile shows a small clickable preview of the layout; clicking the
image opens it large in a modal window, while clicking the rest of the tile
selects the preset. The `preview` field in `src/config/bar_dock_presets.json`
names a bundled GResource image (`/org/aqueous/Pearl/previews/<file>`). The
shipped previews are real 16:9 desktop captures of each preset (AVIF, a few
kilobytes); the tile shows the whole desktop and clicking it opens the capture
at full size. `scripts/preset-screenshot.py` produces them in a private
headless Aqueous session; re-run it to refresh after layout changes
(`--reuse` re-encodes the stored captures without a session, `--detail`
encodes close-up bar/dock sheets instead of the whole desktop). The source
captures stay in `artifacts/preset-screenshot/`. Swapping in a different
image is a data change only. Decoding uses the installed gdk-pixbuf loaders,
so AVIF or WebP keep even 4K captures to a few hundred kilobytes; PNG is the
universal fallback. A missing or undecodable image leaves the tile without a
picture.

The JSON field is the top-level `bar_dock_preset`, recording the id of the last
applied preset (for example `"macos"` for Cupertino). It is informational only: the `bar` and
`dock` values remain the source of truth. Changing any bar or dock setting, or
moving a widget, clears it back to `""` so the picker reports a custom layout.
Presets are authored in `src/config/bar_dock_presets.json`; `bar` and `dock` keys
are matched against the live preference fields and `widgets` against the live
widget names, so new settings and widgets need no code change. Keys a preset may
not own — `groups`, `clocks` and `launcher_icon` — are refused by the preset
tests and at apply time.

**Bar & dock → Bar visibility** offers **Always visible** (default) and
**Autohide**. Autohide reveals the bar at its screen edge and hides it 450 ms
after the pointer leaves. An open Pearl flyout keeps its output's bar visible.
Applications use the full available work area even while the bar is revealed.
Choose a mode, then **Apply & save**; Discard leaves the live bar unchanged.

The JSON field is `bar.mode`, accepting `always` or `autohide`. Missing fields
default to `always`. An `outputs[].bar` object replaces the entire default bar:
if that object omits `mode`, that display uses `always`, even if `bar.mode` is
`autohide`. Edit display overrides in Advanced. Visibility changes apply live
and survive restart. See [the implementation plan](BAR_AUTOHIDE_IMPLEMENTATION_PLAN.md).

An output entry with **no** `bar` object (or `"bar": null`) inherits the global
bar instead, so adding a per-display wallpaper or dock override never resets bar
settings such as islands, opacity, size or layout. A `bar` object that is exactly
the built-in defaults *and* accompanies a wallpaper override is also treated as
no override; this heals displays whose bar was reset by older wallpaper/crop
saves that materialized a default bar. An explicit, non-default `bar` object
still replaces the global bar completely. The Bar page shows a notice when a
connected display's override replaces the defaults shown there.

**Bar & dock → Bar displays** switches the bar off per connected display, for
setups where the bar should stay always visible on one screen only. The JSON
field is the top-level `bar_hidden_outputs`, a list of connector names (for
example `["DP-2"]`); connectors not in the list keep the bar in the configured
`bar.mode`. A hidden bar releases its exclusive zone, so applications use the
full screen, and an embedded dock hides with it. The form keeps the switch of
the last display showing a bar insensitive, and the shell additionally refuses
to hide every bar: if a hand-edited document lists all connected outputs, the
first output keeps its bar. The list is independent of `outputs[].bar`
overrides, so a display override never re-enables a hidden bar.

**Sound → Hidden devices** hides individual sound devices from the enabled
Output/Input lists without changing the server. The JSON field is the top-level
`sound_hidden_devices`, a list of Pulse device names (for example
`["alsa_output.pci-0000_01_00.1.hdmi-stereo"]`), bounded to 64 unique names of at
most 256 bytes. Hiding is presentation-only: the device keeps its server-side
volume, mute and default, applications can still route to it, and the bar and
compact control center are unaffected. Hidden devices collect in a **Hidden
devices** section below the enabled ones with a **Show** action; a name whose
device is unplugged still lists as "Not connected" so it can be removed. The
current default device cannot be hidden, and a hidden name that becomes the
default stays visible in the enabled list. Hide/Show save immediately through
the same allowlisted, draft-isolated path as power settings, not the global
Apply & save draft.

The Zig `pearl-settings --page appearance` application edits the same session-owned
Pearl draft as the shell preference popup. A search box above the navigation
filters settings destinations by name, description and keywords. Advanced exposes the full JSON,
including output overrides, pinned applications and export templates. The same
Advanced page also hosts the Aqueous configuration status, receipts, raw TOML
files and draft request below the Pearl document; those edits belong to the
separate Aqueous draft and use its own footer actions. Use **Apply & save** to save all
Pearl changes, or **Discard** to discard the shared draft. Navigation and normal
close/reopen retain acknowledged drafts while the backend stays running; they
never save implicitly. Invalid JSON stays available in Advanced for repair.

Wallpaper selection uses a normal transient dialog and an asynchronous draft
preview. The application changes its own theme only after a confirmed commit.
External edits trigger conflict review; **Merge changes** combines independent
fields, and Advanced's **View saved JSON** helps review overlapping edits.
A lost backend requires explicit recovery of the local candidate. Closing before
retention succeeds offers Keep open or discarding only untransferred changes.

`pearlctl settings show` opens the standalone application's Overview by default.
Use `--page appearance`, `--page bar`, `--page session` or `--page advanced` for
Pearl preference editors. `control-center show/toggle` continues to open compact
flyouts. The installed executable, desktop ID and icon agree on
`org.aqueous.Pearl.Settings`; Git packages use `pearl-settings-git` and
`org.aqueous.Pearl.Git.Settings`.

Build with `zig build build-settings -Doptimize=ReleaseSafe` (also included in the
normal build). The application never writes preferences directly or starts Pearl.
With the backend absent, launch `pearl-settings` directly for the Retry window;
`pearlctl` requires the running session backend. Closing Pearl itself loses its
in-memory drafts; a still-open Settings window retains its local copy for review.
See [the standalone plan](STANDALONE_SETTINGS_APPLICATION_PLAN.md).

## Theme modes

Enable **Window borders follow Pearl theme** in Appearance to synchronize Aqueous
border colors after saving the theme. Focused borders use Material `primary`,
normal borders use `outline`, and urgent borders use `error`. Dynamic themes use
the current matugen palette, including seed, wallpaper, and dark/light changes.
The setting defaults off (`theme.sync_borders` in preferences JSON). GTK mode
pauses synchronization; disabling it keeps the last colors for manual editing in
**Window appearance**. Border width is unaffected.

Pearl-drawn window decorations mirror the same committed border colors, width
and edge visibility as Aqueous borders. Focused titlebars are tinted with the
focused border color and carry a thin bottom accent in that color; unfocused
and urgent windows follow the normal and urgent border colors respectively.
Unfocused urgent windows use the urgent border color in both compositor borders
and shell decorations. Manual border color changes in **Window appearance**
therefore update Pearl titlebars and frames too, without needing theme
synchronization. With an older Aqueous that does not publish resolved
`decoration_border`/`urgent` state, decorations fall back to the committed
`layout.border_*` fields in the settings snapshot; unapplied drafts never affect
live decorations.

Synchronization waits for pending Aqueous drafts and active operations, then
refreshes and saves only changed border colors through the normal Aqueous
transaction. Errors remain visible in Aqueous settings for review and retry;
failed or uncertain saves are not retried automatically.

- **Static Material**: Pearl's dark or light palette. No generator is required.
- **Dynamic Material**: derive a dark/light palette from a hex seed or the selected
  wallpaper. Requires **matugen 4.x**; tested with 4.2.0. Generator failure keeps
  the current appearance and reports the error.
- **GTK theme**: use GTK styling for controls, typography, surfaces and states.
  Leave **GTK theme name** empty to follow the process's normal GTK settings,
  including `GTK_THEME`, user `gtk.css`, and system setting updates. Enter an
  installed theme name to choose it for Pearl alone; the color variant selects
  its dark or default stylesheet. This never changes another application's
  settings. User GTK CSS retains GTK's normal highest priority.

GTK mode uses a small layout stylesheet; Material colors and component styles
are removed from its widget roots. Selected GTK providers are below Pearl's
layout rules and user CSS, but above the system provider. GTK4-compatible themes
are supported, including themes with assets and relative CSS imports in GTK's
normal XDG theme search paths and `~/.themes`. GTK3-only themes cannot style GTK4;
a theme's name alone (for example, one containing “gtk3”) does not determine its
compatibility. Missing themes and CSS parsing errors reject the candidate.
GTK reports deprecated theme syntax separately from parser errors. Native
Aqueous blur remains supported; GTK themes determine their surface opacity in
Automatic mode, so an opaque theme hides the blur behind it.

[GTK theme lookup](https://docs.gtk.org/gtk4/class.CssProvider.html),
[GTK named theme loading](https://docs.gtk.org/gtk4/method.CssProvider.load_named.html),
and [matugen usage](https://github.com/InioX/matugen) describe the upstream APIs.

An empty font family uses the Material font fallback in Material modes and
native GTK typography in GTK mode. An explicit family falls back to sans-serif
when unavailable. The default 14-pixel setting does not override GTK mode's
native font size; an explicit nondefault size does. Density and reduced motion
are live settings. The gallery's independent demo controls remain available.

## Preferences and drafts

**Qt applications · QtEngine + Darkly** in Appearance adds optional Qt 5/6 management to this
same draft/Apply workflow. It follows committed Material colors, uses a labelled
static fallback in GTK mode, and can synchronize font, icons, density and selected
Darkly/KDE settings. Management defaults off. Changes affect shared account-wide
Qt configuration; disabling restores only values still owned by Pearl. See
[Qt theming](QT_THEMING.md) for the `qt` preference fields, dependencies, login
activation, conflict review and recovery procedure.

The file is `$XDG_CONFIG_HOME/pearl/preferences.json`, falling back to
`~/.config/pearl/preferences.json`. Opening settings does not create this file.
The first shell session creates it when neither preferences nor a recovery
snapshot exists, enabling the managed GTK 3/4 profile to follow Pearl's colors.
Existing configurations and saved opt-outs retain their selections; see
[application themes](BASE_MATERIAL_PROFILES.md).
The validated recovery snapshot is `pearl/last-good.json` in the same directory.

The standalone Appearance, Bar & dock, Plugins and Advanced pages edit one shared
Pearl draft. Bar & dock uses ordered widget selections: **Add widget** opens a
searchable picker, and each widget's actions menu supports reordering, moving
between groups and removal. Every widget is optional, including Launcher. Used widgets
cannot be added twice; Clock supports multiple independent instances. Left/right bar edges show Top / Center / Bottom groups;
the saved field names remain `left / center / right`. The preview is a schematic
of the draft; the desktop changes only after Apply & save. Dock and Flyouts
controls are in expandable sections. The legacy Bar & behavior page links to
this standalone widget editor.

This form edits the default bar. Per-connector overrides continue to take
priority and remain in Advanced, along with pinned applications and export
templates. Existing plugin references are retained even if the plugin is
unavailable; adding a discovered plugin requires it to be enabled, approved and
configured for bar placement in Plugins. Removing a widget changes its placement
only. Invalid Advanced text disables structured editing and offers a repair link.
### Multiple time-zone clocks

In **Bar & dock → Add widget → Add another clock**, choose a time zone using the
searchable list or enter its installed identifier (for example `Europe/London`).
`local` follows the system time zone; `UTC` is always available. Each clock has
an optional label, 12/24-hour format and Show date setting. Empty labels use the
zone's city name. The original local clock keeps its existing date and appearance.
Use **Configure clock…** in a clock's actions menu to edit it. **Save to draft**
updates the draft and **Apply & save** updates the bar; Cancel and Discard work
as they do elsewhere in Settings.

Clocks can be reordered and moved independently. Removing one from the bar
retains its settings in the picker. **Delete saved clock** removes an unused
clock's definition. There are at most eight definitions/instances per bar,
including an implicit local clock when placed. Each display override has its
own clock definitions; the default-bar editor preserves those overrides.

`bar.clocks` stores definitions and group strings determine placement:

```json
{
  "bar": {
    "groups": {
      "left": "launcher,workspaces",
      "center": "clock,clock:london,clock:tokyo",
      "right": "control"
    },
    "clocks": [
      {"id":"london","timezone":"Europe/London","label":"London","hour_format":"24h","show_date":false},
      {"id":"tokyo","timezone":"Asia/Tokyo","label":"Tokyo","hour_format":"12h","show_date":false}
    ]
  }
}
```

Bare `clock` uses the reserved `local` definition, or the legacy local-time
configuration if that definition is omitted. To configure that original clock,
add a definition with `id: "local"`; its zone need not remain local. Added
instances use `clock:<id>`; `clock:local` is invalid. IDs are unique within a
bar and contain 1–32 ASCII letters, digits, hyphens or underscores. Labels allow
up to 64 UTF-8 bytes without control characters; zone identifiers allow up to
128 bytes. Multiple clocks may use the same zone. Each instance may be placed
only once across the three groups, and named references require a definition.

Named zones use the installed time-zone database, including daylight-saving
rules. Missing zones display `—` with an explanation instead of silently using
local time. The visual editor rejects unavailable new selections. Tooltips
show the full zone/date/time and current UTC offset. Labels and dates can shorten
on narrow bars while clock times remain readable. Clicking a clock opens the
**local calendar**, including when the clock shows another zone.

Old preference files need no migration. Older Pearl binaries reject the new
`clocks` field and named references because they parse preferences strictly;
remove those fields/references before downgrading.

### Bar background opacity

**Bar & dock → Background opacity** offers Automatic and Custom. Automatic is
the default: Pearl palettes use 86% background opacity when native blur is
available and 100% otherwise; GTK themes retain their own backgrounds. Custom
provides synchronized slider and numeric controls from 0% (transparent) to 100%
(opaque). Text, icons and control states keep their existing rendering, and
the bar remains interactive at 0%.

The field is `bar.background_opacity`, for example
`{"mode":"custom","percent":75}`. The percentage is absolute background alpha,
including without blur. Changes take effect with **Apply & save**; Discard
restores the saved setting. Switching to Automatic retains the last custom
percentage (initially 86) and restores theme backgrounds.

Custom uses a flat background in the active palette's container color. GTK
mode uses the theme's `theme_bg_color` RGB when defined, otherwise the selected
light/dark Pearl container color. Theme background images and existing alpha
are replaced on the bar background in Custom. Other shell surfaces keep their
appearance. Blur remains controlled by the compositor.

Each `outputs[].bar` can contain the same field. An explicit `bar` override is
complete: omitting `background_opacity` there selects Automatic, even if the
default bar uses Custom. An output with no `bar` object (or `"bar": null`)
inherits the global opacity instead, so a wallpaper-only override keeps the
default bar's Custom setting. Display overrides remain editable in Advanced.

### Launcher button icon

In **Bar & dock**, open the Launcher's actions menu, then **Change icon…**.
Choose Applications, Grid or System, enter an installed icon-theme name, or use
**Choose PNG…**. The preview reflects the draft; **Apply & save** updates the bar
without restarting. **Discard** restores the saved choice. **Reset to default**
is also a draft edit and restores the original Applications artwork when applied.

Local PNGs must be static, at most 2 MiB, and at most 2048 × 2048 pixels. Keep the
file at the selected absolute path. Pearl preserves its aspect ratio, colors and
transparency; symbolic theme icons use the current theme colors. Missing or
invalid images fall back to the bundled Applications icon and show a warning in
Settings. **Retry** reloads the preview and any live bar already using that same
saved selection, without saving the draft. Files are not watched automatically.

```json
{
  "bar": {
    "launcher_icon": { "kind": "theme", "value": "pearl-view-grid-symbolic" }
  },
  "outputs": [{
    "connector": "DP-1",
    "bar": {
      "edge": "top", "size": 48, "islands": true, "workspace_mode": "large",
      "groups": { "left": "launcher,workspaces,title", "center": "clock", "right": "control" },
      "launcher_icon": { "kind": "file", "value": "/home/user/Pictures/launcher.png" }
    }
  }]
}
```

An omitted icon field means `{ "kind": "default", "value": "" }`. Each output's
bar replaces the default bar completely: an output override with no icon field
uses the bundled icon, not the default bar's custom icon. Per-output editing stays
in Advanced. The feature changes the Applications button only; application icons
inside the launcher and dock retain their desktop-entry artwork.

Schema version remains 1. Before downgrading to a version without launcher icon
support, remove `launcher_icon` from the default bar and every output bar in the
saved configuration; older parsers reject unknown fields.

Bar group strings remain comma-separated.
See the [bar editor implementation](BAR_EDITOR_IMPLEMENTATION_PLAN.md) and the
[widget-to-JSON guide](BAR_WIDGETS.md) for every widget id, its settings fields
and the bar/dock form values.

Closing a popup, output removal, or lock hides the
view while retaining the draft in memory. Drafts do not survive process exit.
Apply validates the entire candidate before replacing the file. Invalid JSON,
missing images/themes, failed generators and failed saves retain the draft and
working appearance. Oversized text insertions are rejected without truncating
existing text.

A directory monitor observes file creation, atomic replacement and deletion.
External valid settings update live surfaces; corrupt settings retain the last
working state. Changes invalidate a draft's base revision. **Merge external
changes** performs a three-way field merge: disjoint object fields combine;
arrays and scalar fields are atomic. Changes to the same field that disagree
remain conflicts, with the draft retained. Review the current file alongside
Advanced, resolve overlapping fields to the desired current values, and merge
again, or explicitly discard the draft. Merging never saves automatically.

Saves compare the observed disk content and use GIO's etag check before atomic
replacement. First creation uses a no-replace hard link from a private, fsynced
temporary file. Files written by Pearl are private (0600); recovery/cache/export
snapshots use an atomic rename and directory fsync. Delayed monitor events for
unchanged bytes do not clear errors or regenerate a theme. Unknown fields,
duplicate fields and unsupported versions are rejected rather than silently
removed.

Version 0 migration accepts exactly `{ "version": 0, "dark": false,
"wallpaper": "/absolute/image.png" }`, with the last two fields optional.
It maps to version 1 in memory; only an explicit Apply rewrites the preferences
file in the new format. A corrupt startup file uses the validated recovery
snapshot and is left untouched. If the snapshot's external assets are no longer
usable, Pearl shows a static/solid fallback and reports recovery, while keeping
the snapshot on disk.

## Schema (version 1)

Omitted fields use these defaults:

```json
{
  "version": 1,
  "theme": {
    "mode": "static", "variant": "dark", "seed": "#6750a4",
    "source": "seed", "gtk_name": ""
  },
  "background": { "provider": "pearl", "item": null },
  "wallpaper": {
    "mode": "gradient", "path": "", "color": "#141218",
    "crops": [],
    "slideshow": {
      "enabled": false, "folder": "", "interval_seconds": 900,
      "order": "sequential", "transition": "fade", "transition_ms": 420
    }
  },
  "font": "", "font_size": 14, "density": "normal", "reduced_motion": false,
  "bar": {
    "edge": "top", "size": 48,
    "groups": {
      "left": "launcher,workspaces,title", "center": "clock",
      "right": "media,tray,audio,network,battery,notifications,keyboard,control"
    }
  },
  "outputs": [],
  "popup": {
    "dismiss_outside": true, "placement": "anchored",
    "max_width": 720, "max_height": 800
  },
  "exports": []
}
```

`theme.mode` is `static`, `dynamic` or `gtk`; `variant` is `dark` or `light`.
`source` is `seed` or `wallpaper`. Colors require `#RRGGBB`. Wallpaper modes are
`gradient`, `solid`, `cover` and `contain`. GTK mode's gradient default leaves
its wallpaper surface styled by GTK. `density` is `normal` or `compact`.
Popup placement is `anchored` or `centered`; all popup rectangles are clamped to
Aqueous's usable bounds. Escape always dismisses a popup.

`wallpaper.slideshow` rotates the wallpaper through one folder. `folder` is an
absolute path; only PNG and JPEG files in it are eligible, because the image
pipeline rejects other formats by magic bytes. `interval_seconds` is 10..86400,
`order` is `sequential` or `random`, and `transition` is `none`, `fade`, `slide`,
`rotate`, `cover` or `random` (which re-rolls one animation per change). Enabling
it requires an image fit (`cover` or `contain`) and a folder, otherwise
validation fails with `SlideshowNeedsImageMode` or
`SlideshowFolderRequired`. Each rotation commits preferences through the normal
apply path, so wallpaper-derived colors and matugen profiles regenerate per
slide when the theme follows the image. `reduced_motion` suppresses the
transition. The greeter keeps whatever image was last synced to it.

`wallpaper.crops` stores one placement per image, so double-clicking the desktop
background — or a thumbnail in the bar's **Wallpaper** pane — opens a crop editor
whose frame is locked to the output's aspect ratio and therefore fills that
display exactly. Drag places the frame, the scroll wheel zooms it, and Apply
saves through the normal apply path. Coordinates are fractions of the source
image (`x`, `y` for the top-left corner, `width` and `height` for its extent),
so an entry survives the file being resized. An image is cropped at texture
build time, which means every surface, rotation and restart reuses the same
placement; wallpaper-derived palettes keep reading the whole image, so editing a
crop does not shift dynamic colors. Crops are keyed by absolute path, at most one
per image and at most 16 in total, otherwise validation fails with
`InvalidCropPath`, `DuplicateCrop` or `TooManyCrops`. A frame covering the whole
image is the default and is dropped rather than stored. `Reset` restores it
without saving.

Per-output entries use stable connector names from `pearlctl status`, never
Aqueous's temporary output IDs. For example:

```json
{
  "outputs": [
    { "connector": "DP-1", "bar": {
      "edge": "bottom", "size": 48,
      "groups": { "left": "launcher,workspaces", "center": "clock", "right": "audio,control" }
    } }
  ]
}
```

`bar.workspace_mode` accepts `small`, `medium`, or `large` (default). Configure it
through **Bar & dock → Workspaces → ⋯ → Display mode**, then Apply. Small shows
the active workspace and one existing neighbor on each side; Medium shows two
on each side; Large shows all workspaces on that display. Ranges stop at the
first/last workspace without wrapping or filling from the other side. This
setting controls button count, independently of `bar.size` (thickness).

For example, merge `"workspace_mode": "medium"` into the global `bar` object
or an `outputs[].bar` override. An override omitting this field defaults to Large,
even when the global mode is Small. Existing version-1 files remain valid. Older
binaries reject the new field; remove it from global and output bar objects before
downgrading. Removing and re-adding the widget retains its selected mode.

`bar.tray_max_icons` accepts an integer from 0 to 32 (default 4). It controls how
many system-tray icons are shown on the bar; any remaining ready icons move
behind the overflow button. A value of 0 shows only the overflow button when a
tray icon exists. Change it with **Bar & dock → Tray icons shown on the bar**.
The same limit applies on horizontal, vertical and compact bars. A per-output
`outputs[].bar` override uses its own value and defaults to 4 when omitted.

Each override is a complete bar policy with its own schema defaults; it does
not partially inherit the global bar object. Absent connectors retain their
preferences for later hotplug. Widget groups require one launcher and reject
duplicates and unknown names. `running_apps` is the optional **Running applications**
widget; add it through the selection editor to any group. Its scope is all
workspaces and displays, even in a per-output layout. `wallpaper` is the optional
**Wallpaper** widget; it opens a thumbnail browser for the slideshow folder and
applies the clicked image immediately, and its **Choose folder…** button sets
that same folder. `resources` is the optional **Resource monitor** widget, and it
is the only widget with preferences of its own; see below. Otherwise there are no
additional widget preferences. Older binaries reject these tokens, so remove them
before a downgrade. The supported names are documented in
[DESKTOP.md](DESKTOP.md). The minimum bar size is 32–160 logical pixels; GTK's
actual measurement remains the reservation authority. Existing frame
reservations are checked before applying a conflicting bar edge. The older
`bar set` / `bar groups` commands remain temporary controls; the next preference
application restores the persisted policy.

## Resource monitor widget

`bar.resource_mode` accepts `icon` (default) or `graph`, and
`bar.resource_series` is an object of four booleans, all true by default:

```json
{
  "bar": {
    "resource_mode": "graph",
    "resource_series": { "cpu": true, "gpu": true, "memory": false, "network": true }
  }
}
```

Configure both through **Bar & dock → Resource monitor → ⋯**, then Apply. The
mode chooses the bar button's appearance: a plain icon, or a 2×2 grid of live
sparklines. Either way the button opens the same popup, and the series object
decides which graphs that popup draws; with all four false the popup shows a hint
instead of an empty grid. Sampling always covers all four series regardless of
the selection, so the button's tooltip keeps reporting every figure. As with the
workspace mode, an output override omitting these fields falls back to its own
schema defaults rather than inheriting the global bar object, and removing and
re-adding the widget retains both choices. Older binaries reject the fields;
remove them from global and output bar objects before downgrading.

## skwd-wall-v2 background

`background.provider` is `pearl` (default) or `skwd_wall_v2`. With `pearl`,
Pearl keeps its built-in wallpaper renderer and never probes or connects to
`skwd-walld`, resolves skwd stills, reads a published lock manifest, or syncs
skwd wallpapers to the greeter, even if skwd is installed or running. The
optional `background.item` records the last Pearl-picker selection passed to
skwd:

```json
{
  "background": {
    "provider": "skwd_wall_v2",
    "item": { "kind": "video", "path": "/home/user/clip.webm", "we_id": "" }
  }
}
```

`kind` is `static`, `video`, or `we`. Static and video items require a bounded
absolute `path` and no `we_id`; Wallpaper Engine items require a bounded
`we_id` and no `path`. Invalid items fail validation with
`InvalidBackgroundPath`, `InvalidBackgroundWeId` or
`IncompatibleBackgroundItem`. Missing fields default to provider `pearl` and no
item. Older strict Pearl binaries reject `background`; remove it before
downgrading.

With `skwd_wall_v2`, Pearl keeps its bar, dock, popups, icons, themes and
palette generation, while `skwd-walld` paints the desktop background. Pearl
connects directly to the newline-delimited JSON socket at
`$SKWD_WALL_V2_SOCK` or `$XDG_RUNTIME_DIR/skwd-wall-v2/wall.sock`, validates the
`skwd-wall` protocol version `1` and `skwd-walld` component handshake, then uses
`status`, `subscribe`, `wall.outputs`, `wall.list` and `wall.apply`. Pearl never
launches `skwd-wall-v2`, `skwd-helm`, a shell, or any daemon lifecycle command,
and never edits skwd's own configuration. Missing or incompatible daemons are
reported in Settings with a `systemctl --user enable --now skwd-walld.service`
hint; installation and starting the service remain explicit user actions.

Pearl's desktop picker, bar **Wallpaper** pane, Settings chooser and slideshow
remain the sole selection source. Static and video files selected there become
`background.item` and are sent to skwd as `wall.apply` params using only the
relevant fields (`type`, `path` or `we_id`, and `output`, with `*` for the global
picker item). Static items also keep Pearl's `wallpaper.path` and fit aligned
for fallback, colors and lock fallback; video/WE items never enter Pearl's
PNG/JPEG wallpaper path. On connect or provider switch the shell reapplies the
saved item; without one it initializes skwd from Pearl's valid static wallpaper
(and per-display static overrides). A saved item is authoritative globally;
per-display video/WE picker items are not supported. Rapid selections coalesce
to the newest desired generation, stale apply results are discarded, connection
loss falls back to Pearl's wallpaper/color (and clears the published lock
manifest), and reconnects retry with capped backoff. Switching back to `pearl`
stops all skwd timers/work and removes the manifest.

skwd owns fit, placement, transitions, video/Wallpaper Engine rendering and
audio. Pearl's fit/color/crop controls apply only to Pearl's renderer or
fallback and are disabled while skwd is applied; the picker and slideshow stay
active. With desktop icons enabled, the wallpaper surface is replaced by a
transparent bottom-layer desktop-icon surface (`pearl:desktop`) below normal
windows; with icons disabled no background/desktop surface is created. Pearl
still decodes its configured wallpaper for dynamic colors and matugen, and
publishes the Pearl theme to the lock screen unchanged.

While `skwd_wall_v2` is active, the shell worker resolves each connected
output's still under `$XDG_RUNTIME_DIR/pearl/`: static items use the original
image, videos prefer the matching `wall.list` item's `preview` then `thumb`
(and sibling-stem poster fallback), and Wallpaper Engine items use `thumb`.
Stills are bounded, decoded with GdkPixbuf (including WebP posters), normalized
to PNG within 3840×2160 and published atomically with
`skwd-background.json` under `$XDG_RUNTIME_DIR/pearl/skwd-stills/`, mapping
connector names to stills with a default/primary entry. Previous-generation
stills are retained once then pruned. Provider `pearl` and daemon loss clear
the publication; lock and greeter readers ignore it unless the saved provider
is `skwd_wall_v2`. See [LOCK_SCREEN.md](LOCK_SCREEN.md) and
[GREETER.md](GREETER.md) for the still consumers.

Verification: `zig build test` covers the pure policy, picker, protocol and
still-resolution tests; `zig build test-skwd-wall` runs the supervisor and
client against a fake Unix-socket daemon including Pearl gating, manifest
publication, daemon loss and reconnect; `zig build test-greeter-sync` covers the
native writer and optional provenance fields.

## Wallpaper and generator bounds

In **Appearance → Wallpaper image**, use **Choose image…** to browse for a PNG
or JPEG. The chooser starts at the current image when one is set. Selecting an
image sets Wallpaper fit to Cover and updates the draft. You can choose Contain
after selecting the image. Click **Apply & save** to use it; cancelling the chooser
keeps the draft unchanged. You can still edit or clear the path directly.

**Slideshow** is a section of the same Wallpaper card, below a divider.
**Choose folder…**
browses for a directory; picking one sets Wallpaper fit to Cover when it is not
already an image fit, and seeds Wallpaper image with the folder's first eligible
file when no image is set, so the draft validates. Change every, Order,
Transition and Animation length stay disabled until the switch is on. The folder is rescanned on each
rotation, so adding or removing images takes effect without reloading
preferences; an empty or unreadable folder simply keeps the current wallpaper and
retries at the next interval. A rejected commit (the service is busy, or another
writer moved the revision) also waits for the next interval rather than retrying
immediately.

One immutable wallpaper texture is shared across output surfaces and fitted
independently to their geometry. Input is an absolute, local, regular PNG/JPEG
file; symlinks, FIFOs, device files and remote URLs are rejected. Wallpaper file
size, dimensions and pixel count have no Pearl-imposed caps. Images are decoded
at their original resolution off the GTK thread; GPU presentation handles
display scaling. A current texture and one prepared candidate are retained
during a swap, with memory use depending on image size. The wallpaper is global;
output-specific bar settings do not select different images.
The active image is watched while it supplies the background or wallpaper-derived
colors. In-place edits, atomic replacements and deletion/recreation automatically
refresh it after a 180 ms debounce. Identical contents do not regenerate templates
or rewrite outputs. `preferences reload` also refreshes image contents and retries
watch setup. A removed/unavailable watched directory is reported in application
status; restore it and reload to reattach the watch. No idle polling is used.

There is one GTask worker at a time and a 180 ms event debounce. Obsolete external
loads are cancelled, with only the latest requested configuration retained.
Explicit Apply returns Busy while work is in progress. A 15-second deadline
covers preparation and persistence; generator pipes are capped at 128 KiB and
subprocesses are force-exited and reaped after cancellation or failure. GTK CSS
parsing happens on the main thread before saving and before the atomic provider
swap. Worker application holds drain during shutdown.

Matugen receives an argument vector, an empty Pearl-owned TOML configuration,
`--dry-run`, `--json hex`, an explicit variant and a noninteractive source index.
It cannot run the user's matugen templates, reload hooks or wallpaper commands.
Wallpaper extraction reads a snapshot of the same image bytes that were
validated and decoded. Cache identity includes the input, variant, source,
generator version and Pearl adapter version. Eight bounded disk slots under
`$XDG_CACHE_HOME/pearl/themes` retain validated palettes; collisions cause a
regeneration rather than returning another input's palette. Color roles and
text contrast are checked before installing cached or generated results.
There is no theme polling, recurring timer or generator process at idle.

## Opt-in exports

An export is a name and text template, for example:

```json
{
  "exports": [
    { "name": "terminal.conf", "template": "background={{surface}}\nforeground={{text}}\n" }
  ]
}
```

Files are generated only under `$XDG_CONFIG_HOME/pearl/exports`. Configure the
consumer to include or explicitly link the generated file. Pearl does not
implicitly rewrite GTK, Qt, terminal or Aqueous configuration. No shell hooks or
commands are accepted. Supported tokens are `surface`, `low`, `container`,
`high`, `text`, `secondary`, `primary`, `on_primary`, `primary_container`,
`on_container`, `outline`, `error_color`, and `error_container`, enclosed in
`{{...}}`. Unknown tokens report an export error.

A `.NAME.pearl-owner` sidecar records the exact hash Pearl last wrote. An existing
unowned or subsequently edited file is protected. The first replacement keeps
`NAME.bak`; an existing backup is never overwritten. Export errors are reported
separately from a successful shell save. Removing an export stops future writes
and leaves its files intact. GTK mode has no Material palette to export, so it
retains existing files and reports that condition when exports remain enabled.

## CLI and limits

```sh
pearlctl settings show
pearlctl preferences status
pearlctl preferences apply --revision 4 --text '{"theme":{"mode":"gtk","gtk_name":"Adwaita"}}'
pearlctl preferences reload
```

Apply submits a full configuration (omitted fields reset to defaults), not a
patch. Get the current revision from status; inspect `busy` and `err` after the
queued reply. `appearance` advances only for an installed candidate; `jobs`
helps verify absence of work at idle. Status also reports recovery, cache hits,
export errors and draft revision/dirty state without exposing draft text.
Mutations and settings surfaces obey Pearl's existing Aqueous session/lock gate.

Configuration is capped at 64 KiB and eight JSON nesting levels. There are at
most 16 connector overrides and eight export templates of 8192 bytes each.
Font and theme names are limited to 96 bytes, image and slideshow folder paths
to 1024, connector names and each widget group to 128. Font size is 10–24;
slideshow intervals are 10–86400 seconds and animation lengths 100–5000 ms;
popup maxima are
320–1280 wide and 320–1600 high, always clamped to the actual output.

The existing control protocol remains limited to 8192-byte frames. CLI Apply's
JSON text is limited to 6500 bytes and must also fit its escaped wire frame.
Use Advanced or edit the file for larger configurations. Status sets
`preferences_truncated` and omits the preferences object above 5500 serialized
bytes; revisions, errors and the file path remain available. This does not
truncate the stored configuration or the settings editor.

Run `zig build test-preferences -Doptimize=ReleaseSafe` in the documented
[private test environment](DEVELOPMENT.md). Evidence and known release limits
are tracked in [PROGRESS.md](PROGRESS.md).


## Application themes

The optional top-level `matugen` object defaults to disabled:

```json
{"enabled":false,"defaults_revision":0,"colors":{"source":"follow_pearl","seed":"#6750a4"},"applications":{"zed":{"mode":"theme","profile_id":""},"steam":{"mode":"off","profile_id":""}},"snapshot_digest":"","catalog_revision":""}
```

Colors may follow_pearl, seed or wallpaper. Application modes are theme, profile
(explicit profile_id), or off. Omitted applications inherit theme defaults while
management is enabled. Manual and Off choices survive changes to the active theme.
`defaults_revision` is 0 for legacy behavior and 1 for the bundled Material
assignments. First enablement in Settings and **Use Material defaults** adopt
revision 1 in the draft; neither changes explicit profiles or Off choices. A
previously enabled configuration with revision 0 stays unchanged until adoption.
qt5ct/qt6ct exports require individual profile selection. GTK mode has no implicit
Material assignments; packages retain their own defaults.

The backend owns snapshot_digest; the picker captures catalog_revision. Controls
share the ordinary draft, Apply/Discard and independent object merge behavior.
Application reconciliation follows preference commit and reports each app’s state
separately. Wallpaper-derived application colors update automatically when the
committed image changes, including with a static/GTK shell and an independent
wallpaper color source. Follow Pearl uses fixed built-in Material render data in
static mode and reuses the shell's complete dynamic palette;
seed and fixed package colors do not change with the wallpaper. Uncommitted
wallpaper selections continue to require Apply.

Automatic refresh preserves committed template bytes and application choices.
It does not adopt changed profile files, rewrite preferences, advance their
revision or apply a Settings draft. Runtime snapshots and per-application
generation counters track color updates separately. Failed input or rendering
retains last-good outputs; ownership conflicts remain per-application errors.
Application outputs are published before Qt integration, and newer wallpaper
events cancel obsolete extraction/rendering. See [application management and
recovery](CUSTOM_THEMES.md#application-management-and-recovery).

## Notification filters

**Settings → Notifications** edits `notifications` in the shared Pearl draft.
Save rule retains the draft; Apply & save commits all Pearl preferences and
activates filters without a restart. Discard restores the saved configuration.
Do Not Disturb and notification history actions remain immediate.

```json
"notifications": {
  "filters_enabled": true,
  "rules": [{
    "id": "finished-downloads",
    "name": "Finished downloads",
    "enabled": true,
    "action": "block",
    "match": "all",
    "conditions": [
      { "field": "app_name", "operator": "equals", "value": "Firefox", "case_sensitive": false },
      { "field": "summary", "operator": "contains", "value": "download complete", "case_sensitive": false }
    ]
  }]
}
```

Omitted configuration defaults to filtering enabled with no rules. The master
switch pauses filtering while retaining editable rules. Fields are `app_name`,
`desktop_entry`, `summary` (Title), `body`, and `urgency`. Text accepts `equals`
or `contains`; case-insensitive matching uses Unicode NFC then full case folding.
Whitespace and literal markup are significant. Matching uses Pearl's sanitized,
UTF-8-safe presentation limits: app name 160 bytes, title 256, body 2048.

`desktop_entry` requires `equals` and `case_sensitive: true`; one optional
`.desktop` suffix is ignored. A missing, malformed or oversized sender hint never
matches. IDs allow ASCII letters, digits, dots, hyphens and underscores, without
leading/trailing dots. `urgency` also requires exact, case-sensitive comparison
and accepts `low`, `normal` or `critical`. Missing urgency is Normal. Explicit
matching rules can block Critical notifications. Application identifiers come
from the sender and are not an authentication boundary.

`match: "all"` requires every condition; `"any"` requires one. `action: "block"`
omits both popups and history; `"history_only"` retains normal history/actions
without popups. If several enabled rules match, Block wins regardless of order.
DND and lock can further suppress popups. Changes affect future arrivals and
replacements, not existing history or popup cards, and never replay old items.
Transient notifications still disappear when closed.

There are at most 32 rules and 8 conditions per rule. Rule IDs are unique, 1–64
ASCII letters/digits/hyphens/underscores; names are 1–80 UTF-8 bytes; condition
values are 1–256 bytes (app names at most 160). Empty/whitespace-only strings,
controls, invalid UTF-8, invalid field/operator pairs and zero-condition rules
are rejected, even for disabled rules. The complete preference document must
still fit 64 KiB. Concurrent rule-list edits conflict atomically; unrelated
preference edits can merge. An open rule dialog retains input on a conflict and
requires reopening against the current rules before saving.

**Test filters** evaluates a manually entered sample against the synchronized
draft through the backend. It shows the decision and all matching rule names;
it sends no notification and writes no preferences or history. Rules can be
edited while another notification daemon owns the bus and take effect when
Pearl next handles notifications. See [notification services](SESSION_SERVICES.md).
