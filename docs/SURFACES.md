# Output surfaces and control (T05)

## Desktop icon surface

The selected output's wallpaper hosts a GTK overlay: wallpaper transitions stay
in the image stack, while icon widgets, selection and menus live above it. The
wallpaper remains on the background layer and reserves no additional work area.
Icon placement uses compositor usable bounds plus stable dock/autohide clearance.
Only visible icon rows allocate widgets; overflow scrolls inside that area.

The host uses on-demand keyboard input while interactive. Initial wallpaper
creation uses keyboard mode `none`, and ordinary updates do not remap it. The
explicit `pearlctl desktop focus` command briefly remaps the host with on-demand
mode to use Aqueous's nonexclusive layer focus behavior. This is a visible
background surface, not an invisible exclusive overlay.

Desktop presence and popup dismissal share one input-region decision. A principal
popup suspends icon actions; its outside-dismissal press is claimed before the
icon gesture can act. Lock, authentication, inactive session and backend loss
revoke interaction and cancel owned work. Disabling icons restores wallpaper
pass-through. Output removal destroys its view, and a single shared directory
service supplies the selected fallback output without duplicating watchers.

Desktop menus use GTK popovers owned by the background view. Opening a shell
popup, disabling the feature or removing its output closes them. See
[desktop icons](DESKTOP.md#desktop-icons) for user-facing behavior.

[T15 dock and island layouts](DOCK_ISLANDS.md) add persistent app pins, per-output
dock behavior, split bar sections and matching native input/blur regions.

Session mode owns desktop surfaces on the verified Aqueous display.
T06 now supplies their live desktop content; see [DESKTOP.md](DESKTOP.md).
The primitive descriptions below record the T05 milestone. The
wallpaper, bar, modal popup, OSD and invisible frame are primitives for T06 and
later services. The bar currently has one Pearl button; the popup has a title,
explanatory text and Close button. There is no application launcher, complete
control center, audio service or persistent surface configuration yet.

## Running applications chooser

`running-apps show [--output ID]` opens a keyboard-capable principal popup listing
all taskbar application groups. The bar widget opens the same surface filtered
to an application or its overflow list. It uses existing usable-area placement,
exclusive keyboard input, Escape/backdrop dismissal and single-popup ownership.
Bar keyboard mode remains `none`. Lock, session/IPC loss, output removal and
bar preference reconstruction dismiss the chooser. Window rows retain copied
opaque IDs and validate activation against the current model.

## Compact settings flyout

The Overview contains Night Light status, a temporary-off control and a link to
Appearance. `pearlctl night-light status|on|off|toggle|resume|retry` exposes the same
service. Screen warming is currently unavailable pending validated Aqueous output
color eligibility; see [Night Light](NIGHT_LIGHT.md).

The settings flyout uses the existing principal popup surface, usable-area limits,
output anchoring, blur and exclusive keyboard/dismissal behavior. A typed shared
route selects Overview, Sound, Network, Bluetooth or Power & battery. Same-output
page changes reuse that surface; repeating an external toggle of the same page
closes it. Route/output validation precedes visible changes. `status.popup.page`
reports the selected settings route and is `null` for task popups.

The host keeps a fixed header and one stack with five page viewports. Only the
selected viewport has a live body. Page departure disconnects callbacks, clears
secret entries and releases that page's service lease. Internal navigation
restores scroll, expansion and valid focus identity; explicit links reset to the
heading. Lock and session loss revoke interactive ownership; removing the target
output dismisses its flyout. Other frontend owners retain their independent
interest on ordinary flyout navigation/close. See
[SETTINGS_SERVICE_OWNERSHIP.md](SETTINGS_SERVICE_OWNERSHIP.md).

The header and service action groups wrap when the output or text size leaves
insufficient width. The header remains outside the page viewport. This avoids
clipping controls on narrow portrait outputs without adding a shared category
scroller. Bar keyboard mode remains `none`, as explicitly approved during F4;
the flyout retains exclusive keyboard input.

`control-center show/toggle [--output ID] [--page PAGE]` always addresses this
flyout. The full Settings application has an independent window lifecycle
and does not count as the principal popup.

## Identity and ownership

`src/core/application.zig` owns the T04 adapter, surface manager and control
server, in that teardown order: close control, destroy surfaces, stop adapter.
The adapter's paired IPC hello must agree with the `session` from
`aqueous_shell_manager_v1.capabilities` on **GTK's actual Wayland connection**.
The native manager is destroyed after reading identity; it does not subscribe
or send mutations. A mismatch exits before mapping surfaces or claiming control.
An initial five-second deadline prevents an unverified session from hanging.

`src/ui/surfaces/manager.zig` reconciles live enabled/powered output records with
valid `GdkMonitor` connector names. It requires one exact match, retains the
monitor, and copies runtime IDs. It supports at most 16 mapped outputs. IPC and
monitor notifications schedule one coalesced GLib idle callback; idle state has
no repeating timer. Disable/removal destroys the affected surfaces and dismisses
its popup/OSD. Re-enabling creates fresh surfaces. IPC unavailability clears all
surfaces and control; the adapter's normal recovery supplies fresh state.

GTK stays on the creating GLib thread. Each stable allocated surface owns its
window reference, native effect and signal connections. Native GDK surfaces and
frame clocks have explicit references and tolerate GTK disposing them during
hotplug. Unmap/unrealize destroys the effect; remap binds the new native surface.
`policy.zig` contains the pure reservation and popup geometry rules.

## Surface policies

All dimensions are logical pixels. GTK handles buffer scaling. Output and
usable bounds from Aqueous are global; popup status coordinates are output-local.
Negative origins and rotation do not introduce another scale multiplication.

| Primitive / namespace | Layer | Exclusive zone | Keyboard / input |
| --- | --- | --- | --- |
| Wallpaper / `pearl:wallpaper` | background | -1, fills output without reserving space | none / empty |
| Desktop icons with skwd / `pearl:desktop` | bottom | -1, fills output without reserving space | none / on-demand while icons interactive |
| Bar / `pearl:bar` | top | measured thickness, default 48 at top | none / rounded panel only |
| Autohide bar / `pearl:bar` | top; overlay when revealed above fullscreen | -1, no reservation | none / rounded panel or island union while visible |
| Bar reveal / `pearl:bar-reveal` | overlay; top below fullscreen while hidden | -1, no reservation | none / 2-logical-pixel strip along the configured edge |
| Popup / `pearl:popup` | overlay | 0 | exclusive while visible / usable-area backdrop |
| OSD / `pearl:osd` | overlay | 0 | none / empty |
| Onscreen keyboard / `pearl:osk` | overlay | 0 | none / rounded panel only |
| Frame / `pearl:frame-exclusion` | top | configured strip thickness | none / empty |

The `pearl:desktop` surface is used only when `background.provider` is
`skwd_wall_v2` and skwd is the effective renderer. A layer-shell layer cannot
change after mapping, so switching provider/effective renderer rebuilds the
affected background surface. It hosts only desktop icons, menus, popup dismissal
and focus/arrange behavior in a transparent overlay, with no wallpaper
pictures, override color, texture stack, transitions or crop gesture; a
high-priority scoped transparent CSS provider (priority 604) and matching
base rule keep theme gradients/solid backgrounds from showing through. With
desktop icons disabled in skwd mode, no background or desktop surface is created
at all. Open crop windows close on the switch. On fallback, Pearl's normal
wallpaper surface and painting behavior are restored.

One bar per output may occupy any edge. A frame may reserve each other edge;
bar/frame conflicts return `EdgeOccupied` without changing the reservation.
Frames default to zero and use a transparent texture to ensure GTK attaches a
buffer: an empty transparent box alone may never map. No full-screen invisible
reservation surface intercepts desktop input. Killing Pearl releases all zones
through normal Wayland client destruction.

The onscreen keyboard tray (`pearl:osk`, `src/ui/surfaces/osk.zig`) is the one
surface that combines keyboard interactivity `none` with a live panel input
region: the typed-into application keeps focus and physical typing while taps
land on keys. It anchors bottom, centers horizontally, adds only the bar
clearance to its bottom margin (zero exclusive zone, like the OSD) and never
expires on a timer. Keys inject through `zwp_virtual_keyboard_v1`
(`src/platform/wayland/virtual_keyboard.zig`); opt-in auto-show observes
`zwp_input_method_v2` without grabbing or committing
(`src/platform/wayland/input_method.zig`). Locking, session loss or output
removal destroys it; the real-compositor gate is `test-surfaces -- --osk-only`.
See [ONSCREEN_KEYBOARD_IMPLEMENTATION_PLAN.md](ONSCREEN_KEYBOARD_IMPLEMENTATION_PLAN.md).

`bar.mode = "autohide"` unmaps the bar while keeping its content and services.
Edge entry reveals it immediately; leaving starts a cancellable 450 ms hide
delay. Principal popups on that output and active bar gestures hold it open.
Neither the hidden nor revealed autohide bar reserves application work area.
The bar still owns its configured edge for frame conflicts and dock placement.
Always visible restores the measured reservation and unmaps the reveal strip.
While a fullscreen window is visible on the output's active workspace and the bar
is hidden, the reveal strip drops to the top layer below the fullscreen surface so
the client can direct-scanout (issue #199); it returns to overlay when fullscreen
ends or the active workspace changes.
Lock, authentication and inactive-session transitions inhibit autohide input;
output removal destroys the sensor and cancels its timer.

Anchored popups account for the bar footprint without changing Aqueous usable
bounds or counting existing reservations twice. Centered popups retain centered
placement. OSD and notifications also leave clearance at the bar edge. Output
status exposes `bar_mode`, `bar_visible`, `bar_visibility_reason`,
`bar_sensor_visible` and `bar_exclusive_zone`; `bar_size` remains the measured
thickness, including when the exclusive zone is `-1`.

The standalone Settings application is a separate xdg toplevel, excluded from the
shell popup count. Its launch handoff dismisses the compact flyout only after the
fixed installed executable starts; failure retains the flyout and
shows feedback. Closing that application does not stop Pearl. The bar retains
keyboard mode `none`.

The **Open full settings** action and its feedback are inside the selected page's
scroll area, so large text and short outputs retain space for service controls.

There is one popup across all outputs. Showing a new target replaces it. It is
centered and clamped inside the target's usable bounds, including updates after
reservation/rotation changes. Escape, Close and a backdrop click dismiss it.
The dismissal click is consumed; the next click can reach the application below.
This primitive deliberately uses modal keyboard focus. Future nonmodal menus
must explicitly choose their own focus policy. OSD is a single replaceable,
expiring display (default two seconds) that neither takes focus nor handles
pointer input. Locked state dismisses popup/OSD and rejects control mutations.
Audio and brightness feedback use the same surface for volume/brightness cards;
generic text commands remain compatible. Service updates expire after 1.8 seconds and stay on their
selected output during a burst. Bottom placement accounts for Pearl's bar/frame
reservation. See [Audio and OSD](SERVICES.md#cli-and-osd) for trigger policy.

## Background blur ownership

`src/platform/wayland/effects.zig` uses pinned generated Zig Wayland bindings and
Ghostty's `gdkwayland4` accessors. It borrows GTK's display and actual rendered
`wl_surface`; it opens no second display, performs no socket read/dispatch or
roundtrip, and never attaches or commits a GTK buffer. GTK dispatches its
registry listeners on the default queue.

Ownership is selected from the loaded GTK version before Pearl surfaces are
created and remains fixed for their lifetime. GTK 4.22.5 retains Pearl's native
protocol implementation. Upstream GTK 4.23.3 first acquired an effect for every
Wayland surface (MR !10145); GTK 4.24 therefore owns these objects itself.
Pearl still binds the manager to observe capabilities on both paths, but only
the native path calls `get_background_effect` or destroys an effect.

On the GTK path, a separate built-in `gtk-background-blur.css` provider requests
`backdrop-filter: blur(14px)` on the existing effect panel, or individual bar
islands. GTK clips this to their rounded CSS border boxes, including island
padding, while empty host space stays clear. The CSS value becomes GSK radius
28, above GTK's compositor-blur extraction threshold of 20. This is a request
for a region, not a change to Aqueous's configured blur radius. The provider is
loaded only on that runtime path and remains separate from theme providers and
the custom CSS allowlist. No new GTK ABI symbols or binding regeneration are
required; the build and package minimum remains 4.22.5.

Bars, docks, popups, notifications, OSDs and the switcher request rounded,
surface-local blur. An after-paint callback observes actual panel
allocation. Changes update blur/input regions and queue one GTK draw for the
next double-buffered commit. Unchanged geometry produces no extra frame. The
capability event controls background alpha: unavailable/disabled effects use
opaque panel tokens in Automatic mode. A user-selected Custom bar background
opacity applies its absolute alpha independently of blur availability, including
0% and 100%; it changes only the continuous bar panel or individual island
backgrounds. Foregrounds and input regions retain their existing behavior.
Other surfaces retain the automatic fallback. Window opacity below 0.72 clears
the native region or GTK CSS request while keeping the translucent theme class.
Unmap, detach, capability loss and global removal clear the GTK request without
touching GTK's protocol object. Native cleanup destroys only Pearl's own object.
Wallpaper and frame surfaces never request blur (GTK may own an empty effect).

Pearl does not write Aqueous rules or set global widget opacity. A native request
on a main layer surface needs no enabling rule; the compositor still applies
an explicit namespace veto. `pearl:popup` is a main overlay layer surface, **not
an XDG popup**. GTK-created XDG popovers receive no blanket blur inheritance:
Aqueous's `blur` plus `blur_popups` policy remains authoritative. The protocol
does not report individual rule vetoes to Pearl, so `status.blur` reports the
global native capability, not whether every panel's effect is allowed.

See [binding inputs and regeneration](../bindings/protocols/README.md).

`zig build test-surfaces -Doptimize=ReleaseSafe` runs the real-compositor gate.
Repeat with `-- --gtk-library-path /path/to/staged/lib --output /tmp/surfaces-gtk424`
to run the same binary against a newer loaded GTK runtime. The staged directory
must include that GTK's required GLib libraries. The option applies only to test
clients, after private Aqueous starts. `--blur-only` selects the focused blur gate.
Results record the loaded library path, hash, runtime version, chosen owner and
binary hashes. Traces track live surface/effect lifetimes, committed nonempty and
cleared regions, padded island bounds, rounded corners, remaps and capability
changes; screenshots retain the compositor rule-veto comparison. Default and
explicit Vulkan launches run without protocol-disable variables. The driver may
emit `VK_SUBOPTIMAL_KHR` during resizing; those warnings are recorded, while
protocol errors, CSS errors and other warnings still fail the test.

The first affected release is verified by the
[4.23.3 release notes](https://github.com/GNOME/gtk/blob/4.23.3/NEWS),
[4.23.2 surface implementation](https://github.com/GNOME/gtk/blob/4.23.2/gdk/wayland/gdksurface-wayland.c),
and [4.23.3 surface implementation](https://github.com/GNOME/gtk/blob/4.23.3/gdk/wayland/gdksurface-wayland.c).
A downstream backport that changes ownership without changing its GTK runtime
version needs a separately documented compatibility contract; guessing private
GTK objects or falling back to native ownership is unsafe.

## pearlctl and control v1

`zig build` installs `pearl` and `pearlctl`. Run the CLI in the same Aqueous
environment as the intended shell. It performs a fresh same-UID Aqueous hello
and derives `$XDG_RUNTIME_DIR/pearl/<session>/control.sock`. There is no endpoint
override, directory discovery, D-Bus activation, global instance name or replay.
The server additionally checks the session and normalized Wayland display path.
A mixed parent/nested environment fails rather than controlling the parent.
A deliberately supplied complete environment identifies that session; this is
session routing, not a security boundary against another process of the same UID.

The server validates private owned mode-0700 directories, accepts same-UID peers,
and holds an exclusive `instance.lock`. Only its owner removes a stale socket.
The lock inode stays on disk across shutdown to prevent locking different inodes.
A second Pearl exits `AlreadyRunning` without disturbing the original endpoint.
A restart after SIGKILL safely reclaims its stale socket.

```sh
pearlctl status
pearlctl popup show --output OUTPUT_ID
pearlctl popup toggle                    # unique seat's current output
pearlctl popup hide
pearlctl bar set --output OUTPUT_ID --edge bottom --size 64
pearlctl frame set --output OUTPUT_ID --edge top --size 8
pearlctl frame set --output OUTPUT_ID --edge top --size 0
pearlctl osd show --text 'Sound muted' --duration 1200
pearlctl quit
```

Use opaque IDs from `status.outputs[].id`; do not persist them between sessions.
Bar sizes are 32–160; frame sizes 0–160; OSD text is 1–512 UTF-8 bytes and duration
100–10000 ms. Missing popup/OSD output uses the unique seat; ambiguous seats fail.

Control uses one flat JSON request and reply per Unix stream connection, each
LF-terminated with at most 8192 payload bytes. Version `pearl:1` is independent
of Aqueous `ipc:1`. There are at most eight active clients, each with a five-second
deadline including partial requests and blocked replies. Nested JSON, duplicate
or unknown fields, wrong types, unknown operations and invalid values fail.
Oversized frames and excess clients are disconnected. Required request fields:

```json
{"pearl":1,"id":"7","session":"0123456789abcdef0123456789abcdef","display":"/run/user/1000/wayland-1","op":"popup_show","output":"OUTPUT_ID"}
```

| Operation | Additional fields |
| --- | --- |
| `status`, `quit`, `popup_hide` | none |
| `popup_show`, `popup_toggle` | optional `output` |
| `bar_set`, `frame_set` | required `output`, `edge`, `size` |
| `osd_show` | required `text`; optional `output`, `duration_ms` |

Success is `{"pearl":1,"id":"7","ok":true,"result":{"applied":true}}`.
`applied` means the surface change was queued on GTK's thread; the compositor
may deliver geometry afterwards. `status` returns session, adapter availability,
global blur capability, mapped outputs, popup and OSD state. Each output contains
connector, scale, global bounds/usable bounds, bar edge/measured size and frame
sizes in **top, right, bottom, left** order.
`osd_text` contains the current readable summary. `osd_detail` is null when
hidden, otherwise `{kind, output, device, name, percent, muted}`. `kind` is
`text`, `volume` or `brightness`; audio fields are null for text and
brightness. `device` is the audio key `{generation, kind, index}`; `name` is
the audio service name or the backlight device name.

Failure is `{"pearl":1,"id":"7","ok":false,"err":{"code":"EdgeOccupied"}}`.
Stable server codes are `Version`, `InvalidRequest`, `StaleSession`,
`DisplayMismatch`, `Unavailable`, `OutputUnavailable`, `Locked`, `AmbiguousSeat`,
`EdgeOccupied`, `InvalidSize`, `ResponseTooLarge` and `Internal`. Unparseable
requests use ID `"0"`; validated requests echo their decimal string ID. Clients
must tolerate future error codes. `quit` stops Pearl after the reply drains.

CLI exit codes: **0** success, **2** usage, **3** connection/environment failure
or unknown completion, **4** server rejection. Successful connections print the
server's JSON. Local connection errors also print an error JSON (without request
ID); launch/usage errors print stderr. If a request may have been sent but its
reply is lost, the CLI reports `UnknownCompletion` and never retries a mutation.
`--help` and `--version` work without a display or GTK initialization.

## Reproduce validation

```sh
export ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig"
zig build test test-bindings test-adapter-unit -Doptimize=ReleaseSafe
python3 scripts/check-wayland-bindings.py
zig build test-surfaces -Doptimize=ReleaseSafe
```

The surface suite needs Python/Pillow, `dbus-daemon`, `grim`, `wlrctl`, `wtype`,
`wlr-randr`, the T00 private no-effects compositor and a Vulkan-effects build.
All buses, outputs, input injection, config reloads and parent/nested displays
belong to temporary sessions. Test rule edits never reach user configuration.
Default evidence is [artifacts/t05/latest](../artifacts/t05/latest/results.json).
Override the effects binary with `-- --effects-aqueous /path/to/aqueous`.

The tested effects build used Aqueous revision
`7611e23c653a72b24d6dd4d8b6404d1d1feb7480` and its patched wlroots:

```sh
PKG_CONFIG_PATH=/home/zoey/RiderProjects/Aqueous/compositor/.deps/wlroots-render-hook/lib/pkgconfig \
ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" \
zig build --build-file /home/zoey/RiderProjects/Aqueous/compositor/build.zig \
  --cache-dir "$PWD/.cache/aqueous-effects-build" \
  --prefix "$PWD/.cache/aqueous-effects" \
  -Dvulkan-effects=true -Dman-pages=false -Doptimize=ReleaseSafe -Dllvm
```

Adapt the source paths for another checkout. These flags produce test binaries
in Pearl's ignored cache, without modifying the reference source or host session.
The blur test uses Aqueous Vulkan on an NVIDIA RTX 5090, GTK cairo buffers, and
`grim` captures. It compares the same popup over a static gallery with native
blur, a namespace veto, and the restored rule; then checks capability disable,
opaque fallback, re-enable, region resize and repeated remapping in the protocol
trace. Rule tests await Aqueous's actual one-second configuration monitor reload.

Physical display unplug/DPMS/resume, other GPUs, HDR/VRR and accessibility remain
release-gate checks. Private Vulkan compositor teardown logs a wlroots
`shared_buffer_finish: 1 allocations left` diagnostic; Pearl exits cleanly under
fatal GTK warnings, but this test does not establish compositor allocation
cleanup or production GPU performance.

## Window switcher HUD

`pearl:window-switcher` is a separate overlay surface with keyboard mode `none`,
zero exclusive zone and a pointer region around its previous/cycle control row.
It follows the compositor's committed `session.switcher_*` state and disappears
on dismissal, lock, connection loss or output removal. Labels use Pearl's theme
and coalesced accessible announcements. A principal popup dismisses the switcher;
cycling closes the principal popup before submitting a command. `status` includes
`window_switcher` with output, label, serial, keyboard mode and HUD rectangle.

Window textures, cycle order and immediate application focus belong to Aqueous.
The compositor keeps its stack below top/overlay shell layers, so repeated bar
and HUD clicks work while the stack is visible. It restores presentation before
ordinary pointer input is delivered. The session request connection owns stacks
started by Pearl; disconnect dismisses them without replaying queued requests.

Global cycling keeps the deck/HUD on the initiating output while window focus
and the selected seat follow the destination workspace/output. HUD labels use
`switcher_workspace` and `switcher_destination_output`, not the presentation
output's active workspace. The title and destination/count occupy separate rows
to keep the numeric position visible. Pending selections are not announced as confirmed.
The compositor restores the live scene before the final cursor handoff; physical
pointer intent or lifecycle cancellation suppresses that handoff.
