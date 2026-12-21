# Pearl greeter

The optional administrator-controlled `language` in `/etc/pearl/greeter.json`
selects a separately installed language pack (for example, `"de"`). Missing or
empty values follow the greeter service's system language preferences. The
greeter validates its trusted configuration before initializing translations and
ignores user preferences and shell language overrides. Packs can be installed
without the desktop shell; their `pearl-greeter` catalog falls back to English
for untranslated messages. This does not change authentication-provider prompts
or the locale of the session being started. See [language packs](../translations/README.md).

Pearl includes a separate Zig 0.16.0 / GTK4 greeter implementation for greetd,
with generated Ghostty bindings, Material or installed GTK themes, and an installed
Wayland/X11 desktop chooser. The host uses ordinary Aqueous with its existing
`-c` startup command; no special compositor mode or patched Aqueous build is
required. Real greetd/PAM and desktop handoff acceptance remains pending.
The [compatibility record](GREETER_COMPATIBILITY.md) distinguishes private tests
from real greetd/PAM, desktop, hardware and accessibility acceptance.

The greeter shares presentation with `pearl-lock`. Login authentication belongs
to greetd; the existing locker still unlocks an already running Aqueous session.
Other selected desktops own their shells, services and lockers.

The [fingerprint integration](FINGERPRINT_LOGIN.md) supports automatic passive
scan-message acknowledgement, retained instructions and PAM-controlled password
fallback. Private protocol, GTK, PAM-policy and upstream-module tests are available;
real-reader login remains unaccepted. See its [checklist](FINGERPRINT_LOGIN_IMPLEMENTATION_PLAN.md).

## Build and private verification

```sh
ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build build-greeter -Doptimize=ReleaseSafe
ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build test-greeter-unit -Doptimize=ReleaseSafe
ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build test-greeter-ipc test-greeter-catalog test-greeter-session test-greeter-services test-greeter-ui test-greeter-login test-greeter-host test-greeter-soak -Doptimize=ReleaseSafe
```

`build-greeter` stages production binaries under `zig-out/greeter/bin` and test
binaries under `zig-out/test`. It does not install into the running system or
alter the ordinary Pearl build/install. Test binaries accept private fixture
configuration and socket peers; production binaries do not accept those hooks.
Tests need private Unix sockets and, for UI tests, the repository's private
Aqueous tools. UI screenshots are under `artifacts/greeter/latest/ui/session`.
The graphical suite supplies an isolated passwd fixture with two login users and
excluded system users. Theme captures exercise the account dropdown with the
first discovered user selected. Additional cases verify switching users,
preserving selection on refresh, “Other user…” manual entry, empty discovery,
and disabled discovery. The fake greetd checks the exact selected username and
one session handoff. `report.json` lists the screenshots produced by that run;
`greeter-accounts-switch-menu.png` shows the available choices and
`greeter-password-accounts-switch.png` shows the selected user's password prompt.
The passwd override exists only in test builds.
Never type real credentials into a mock preview.

`test-greeter-login` covers the native form with password pre-entry enabled:
one Enter press, user switching, manual entry, empty/disabled discovery,
fingerprint success, blank responses, additional questions, input clearing,
cancellation, denied authentication and changed desktop metadata. It also checks
oversized UTF-8 input, changed policy, failed catalog validation and pending-input
timeout cleanup. Its screenshots and report are under `artifacts/greeter-login/native`.

The production `--catalog` command performs read-only discovery using the fixed
administrator config. `--version` works without a display or configuration. The
private `--probe` mode exercises the real Zig socket client against fake greetd;
it is compiled out of production.

## Arch package installation

The [consolidated Git PKGBUILD](../packaging/arch-git/PKGBUILD) builds
`pearl-git` and `pearl-greeter-git` from one checkout. The greeter is independently
installable. From `packaging/arch-git`, run `makepkg -s`, then install only the
newly built `pearl-greeter-git` archive with `pacman -U`. Installation creates the default
`/etc/pearl/greeter.json` (UWSM allowed), preserves existing `/etc/greetd/config.toml`, provisions
the greeter account/directories, and selects `pearl-greeter.service` for the next
boot without restarting the current desktop. Appearance configuration edits survive
upgrades through pacman's backup handling. Install/upgrade hooks create Pearl's
greetd configuration on VT7 only when `/etc/greetd/config.toml` is absent.

Existing configuration and symlinks are preserved, including graphics-session
wrappers and their environment. Review `/usr/share/pearl-greeter/greetd.toml`
when explicitly selecting Pearl in an existing greetd setup. Legacy
`config.toml.bak` files are left untouched; automatic migration never replaces
the current configuration with a template or backup.
Both the packaged service and a direct greetd invocation use `/etc/greetd/config.toml`.
The package saves the previous display-manager selection/default target and
restores them on removal unless the administrator has since changed the selection.
It also disables and records enabled `ly.service` and `ly@…service` instances,
which can start independently of `display-manager.service`. If an older install
left Ly enabled, update the package, run
`sudo /usr/lib/pearl/pearl-greeter-setup enable`, then reboot. Rerunning setup
repairs this case while keeping the original restore backup.
Removal only deletes a config recorded as created by the install hook and still
matching its creation snapshot. Preserved files, symlinks and later edits remain.
Run `sudo /usr/lib/pearl/pearl-greeter-setup restore` to restore boot selection earlier.
See [package setup and recovery](../packaging/arch-greeter/README.md) for details.

For startup failures, follow the greeter runbook in
[LOGGING.md](LOGGING.md#the-greeter-does-not-appear). A GNOME Keyring warning for
the greeter account is not itself evidence of a fatal PAM failure; look for the
process exit or crash that follows it. The host, UI and session launcher initialize
Zig's stderr environment cache before changing environment variables. This fixes
the startup abort caused by Zig 0.16's lazy stderr scan retaining the original
environment array after GLib removes inherited variables.

## Manual setup with greetd

Install the staged production binaries, launchers and runtime dependencies
(Aqueous, dbus-run-session, GTK4 and gtk4-layer-shell). Create the dedicated
`pearl-greeter` account and directories using the packaged sysusers/tmpfiles
examples, and install the example `greeter.json` as `/etc/pearl/greeter.json`,
owned by root. Configure greetd's default session as:

```toml
[general]
source_profile = false

[default_session]
command = "/usr/lib/pearl/pearl-greeter-host"
user = "pearl-greeter"
```

The host requires the runtime directory and `GREETD_SOCK` supplied by the greetd
session. It starts a private session bus and ordinary
`aqueous -no-xwayland -c /usr/lib/pearl/pearl-greeter-init`. The init script starts
`/usr/bin/pearl-greeter`; the host watches its lifetime, stops the compositor when
it exits (including crashes), and reaps descendants before returning to greetd.
Init startup is bounded to 30 seconds and graceful shutdown to 5 seconds before kill.
This lifecycle channel is internal to Pearl; Aqueous needs no greeter API.

`pearl-greeter` itself remains a standalone GTK/layer-shell greetd client and can
be launched by another compositor wrapper that handles compositor teardown.
Use the packaged host for automatic Aqueous startup and cleanup. Configure any
ordinary Aqueous preferences for the dedicated greeter account separately from
the authenticated desktop. This host does not claim to restrict Aqueous actions,
keybindings, capture or IPC; see [host behavior](AQUEOUS_GREETER_REQUIREMENTS.md).

## Configuration and sessions

Review `packaging/greeter/greeter.json` as the starting configuration. The
installed path is `/etc/pearl/greeter.json`, root-owned and not group/world writable.
The same restrictions apply to parent directories and discovered session entries;
symlinked entries are rejected. Invalid security-critical config stops startup.
Missing optional session directories are skipped; malformed entries contribute
to `--catalog`'s skipped count. Unavailable executables, TryExec dependencies, X11
adapters and explicitly disabled UWSM profiles remain unavailable in the chooser.

| Setting | Behavior |
| --- | --- |
| `theme` | `material_dark`, `material_light`, or `gtk` |
| `gtk_theme` | Optional trusted installed GTK theme name; otherwise GTK's default |
| `wallpaper` | Optional administrator-owned PNG/JPEG; at most 16 MiB input; current shared decoder restricts dimensions to 4096 per axis and 8 Mi pixels |
| `wallpaper_fit` | `cover` (default) or `contain` |
| `wallpaper_color` | Optional `#RRGGBB` solid background, also visible around a contained image; null retains the theme gradient |
| `wallpaper_origin` | Optional provenance: `pearl`, `manual` or `skwd_wall_v2`; absent in older configs |
| `wallpaper_kind` | Optional source kind: `static`, `video`, `we`, `image` or `color`; describes the synced still/source without changing the single-asset schema |
| `wallpaper_fingerprint` | Optional 64-hex source fingerprint for detecting a later skwd wallpaper change |
| `surface_opacity` | Optional 0–100 percent synced from the bar's custom background opacity; applied to the card and cluster frost; null keeps the greeter defaults |
| `font_size`, `reduced_motion`, `high_contrast` | 12–32 px base font, animation policy, and the startup state of the corner high-contrast toggle |
| `preferred_output` | Connector preference for initial card placement; output changes never authorize authentication |
| `preferred_output_edid` | Monitor identity hash, taking precedence over `preferred_output`; accepts 64 hex digits with an optional `sha256:` prefix |
| `roots` | Ordered session directories, each with `path` and `type` (`wayland` or `x11`); earlier entries mask later entries with the same ID |
| `default_session`, `force_session` | Preferred ID, or administrator-enforced ID |
| `allow`, `deny` | Optional lists of session IDs; deny wins |
| `remember_session` | Opt-in accepted selection memory per username; defaults off |
| `allow_uwsm` | Defaults true; permits UWSM-managed sessions. Set false to disable entries that directly invoke `uwsm`; use `allow` to constrain the catalog |
| `x11` | Defaults false; enabling also requires startx and the packaged X11 adapter, plus distribution/VM verification |
| `accounts`, `power`, `screen_reader` | Account discovery, permitted logind controls and fixed Orca launcher |
| `password_first` | Defaults true for standard password-first PAM stacks; accepts a password immediately and signs in with one Enter or Sign in action. Set false for custom stacks that request another credential first |
| `fingerprint_hint` | Optional generic fingerprint guidance; defaults off and does not enable authentication or inspect enrollment |
| `auth_timeout_seconds` | 30–300 seconds for the absolute attempt deadline and input inactivity; transport/cancellation and handoff deadlines are separately bounded |
| `handoff_hold`, `handoff_timeout_seconds` | `handoff_hold` defaults true: after an accepted start the greeter keeps rendering a disabled login card until greetd SIGTERMs the host (overlap handoff); set false for the classic immediate quit. `handoff_timeout_seconds` (5–60, default 15) bounds the hold with a fallback quit if that termination never arrives |

To keep the login card on the same monitor after changing ports, run
`aqueousctl outputs --json` in your desktop session and copy that monitor's
`edid_sha256` into `/etc/pearl/greeter.json`, for example:

```json
"preferred_output_edid": "sha256:daf5f59252c5a28c00c8f13b516d7ccb8afdce47b8f664ff18f3059e18f3057e",
"preferred_output": "DP-1"
```

Merge these entries into the existing JSON object and use your own identifier.
The identifier follows Aqueous's convention: SHA-256 of `make|model|serial`
as advertised by the compositor, not a checksum of the raw EDID bytes. The
greeter reads these fields through wlr-output-management v2 or later. No display
configuration is changed. Hex digits are case-insensitive; `sha256:` is optional.
The setting applies when the greeter next starts.

An identity match takes priority over the connector preference. If several
connected monitors have that identity, the configured connector breaks the tie,
then lexical connector order. If identity metadata or the matching monitor is
unavailable, the greeter uses `preferred_output`, then the first available monitor.
Startup waits at most one second for optional identity metadata. An active card
stays on its current monitor when other monitors appear or metadata arrives late;
if its monitor disappears, the preferences are applied again to available monitors.
Monitors with missing or identical serial numbers may share an identifier.

With `accounts` enabled (the default), the account dropdown selects the first
discovered user and hides the username textbox. AccountsService supplies the list;
if it has no cached users or is unavailable, local users from `/etc/passwd` are
listed in file order, respecting `UID_MIN` from `/etc/login.defs` (default 1000)
and excluding root, nobody and non-login shells. “Other user…” opens manual entry
for unlisted accounts. Manual entry is also available when discovery finds no
users or `accounts` is disabled. Refresh preserves a selected user when present.
Account discovery never grants authentication; greetd still verifies the login.
Authentication timeouts are shown explicitly when the greeter returns to selection.

The [user selection and password entry implementation](GREETER_LOGIN_FORM_IMPLEMENTATION_PLAN.md)
keeps User, Password and Desktop session together in the initial card. Known
users use the dropdown; manual entry adds a labeled Username field. Changing a
user or username, and refreshing discovery, clears password input. Changing only
the desktop preserves an unsubmitted password. Account changes immediately apply
the remembered session (when enabled), with fallback to the configured default.
An explicit desktop selection remains selected until the account changes.
Username and response length validation update Sign in readiness as you type;
authentication starts only when you submit.

With the default `password_first: true`, the password field accepts input
immediately. Enter and Sign in share one submission path: validate the displayed
selection, start authentication, send the password once to the first secret
question, and launch the selected desktop after success. User, password and
session controls stay visible during authentication; editing is temporarily
locked. Passive instructions update automatically in the same card.

Custom PAM stacks that request a PIN, code or another credential before the
password must explicitly set `password_first: false`. This compatibility mode
keeps the password field disabled with **Available when requested** until PAM
asks for input. A visible question arriving first discards any queued password;
every later question requires fresh input in the same card. Prompt text is never
used to guess which question asks for a password. Authentication failure clears
the password, preserves the user and selected session, and focuses Password for
another attempt.

A blank initial field starts authentication without queuing an empty response,
which supports fingerprint-only login. If PAM requests an empty password, submit
an empty response explicitly through Continue. All pending secret storage is
wiped on consumption, cancellation, timeout, failure and handoff. Moving the
card to another monitor preserves one pending attempt while clearing unsent
widget input.

On upgrade, configurations that omit `password_first` automatically use the new
true default. The packaged configuration also sets it to true. Pacman preserves
modified `/etc/pearl/greeter.json` files: if an existing file explicitly contains
`"password_first": false`, use `sudoedit /etc/pearl/greeter.json` to change it to
true for a standard password-first PAM stack, and merge any desired `.pacnew`
changes. Keep false for custom code-first stacks. The package upgrade notice
explains this migration; it does not overwrite an explicit authentication policy.
Changes take effect the next time the greeter starts.

Private tests exercise the default form and prompt sequencing using fake greetd.
They do not establish successful authentication with real account credentials;
real greetd/PAM login and desktop handoff remain deployment acceptance checks.

See the [interactive design mockup](mockups/greeter-login/index.html) and
[native validation record](../artifacts/greeter-login/README.md).

IDs look like `wayland:gnome.desktop` or `x11:xfce.desktop`; display labels use
localized desktop names and distinguish identical names. Selection memory contains
only username/ID records, never commands, environment or passwords, under
`/var/lib/pearl-greeter/selections.json` with mode 0600. A remembered ID is resolved
against current trusted metadata. Entry or policy changes during authentication
cancel that attempt; the authenticated launcher checks the fingerprint again.
A start acknowledgement records acceptance, not proof that the desktop became ready.

Desktop Exec lines are parsed into argv, not evaluated as shell text. A fixed
post-authentication helper is the only command submitted to greetd. Selection ID,
fingerprint and desktop identity travel as bounded non-secret environment values.
The helper preserves PAM user/runtime identity, clears pre-login display/bus and
loader values, and resolves the authenticated user's canonical runtime bus where
present. Packaged desktop launchers remain responsible for their own startup and
systemd environment finalization. No Pearl service starts for a non-Pearl entry.

X11 uses the reviewed `pearl-greeter-x11` startx adapter. The X client revalidates
its desktop entry inside the new user X session. This code path is not evidence
of successful Xorg authorization, seat ownership or logout; those remain required
VM cases. Likewise, installed desktop metadata is not a compatibility certificate.
Unsupported Terminal/Path requirements and malformed Exec forms are rejected;
desktop-specific wrapper requirements need pinned validation before deployment.

A corner cluster pinned to the interactive output offers larger text, high
contrast and, when configured, the Orca launcher beside the power control.
Larger text and high contrast apply to the current greeter session;
`high_contrast` seeds the toggle at startup. Reduced motion is
administrator-owned and also disables GTK cursor/widget animation,
keeping the idle login screen quiet on software rendering. The power popover
honors logind capability and requires confirmation. It never asks
for interactive privilege escalation or installs permissive polkit rules.
Orca launching is optional; private AT-SPI access,
speech and credential privacy still need explicit real accessibility acceptance.

## Sync appearance from Settings

In **Appearance → Login screen**, select **Sync to greeter**. The same button is
available in the Pearl settings flyout. It copies the background and theme currently
shown in the controls, including an unapplied draft, without applying that draft to
the desktop. Administrator authentication is required. The new appearance takes
effect the next time the greeter starts.

The action is implemented in Zig in both frontends and the packaged
`pearl-greeter-sync` helper. Settings reads and decodes the user's image before
authorization, resizes it to fit 3840×2160, and sends PNG bytes. **Choose image
and sync…** in the same section picks any PNG/JPEG instead of the desktop
background and runs the identical privileged sync with it; when colors derive
from a wallpaper, the picked image also seeds the palette.

When the saved/active background provider is `skwd_wall_v2`, the section adds
**Sync current background**. It resolves the current published skwd still in
the user session (`$XDG_RUNTIME_DIR/pearl/skwd-background.json`, default/primary
output) off the GTK thread, transfers the validated normalized PNG through the
same 3840×2160 cap and privileged writer, and reports the source kind
(static/video still/WE still). Video and Wallpaper Engine wallpapers therefore
sync as a poster still. skwd's fill mode maps to `wallpaper_fit`: `fit` and
`center` become `contain`, everything else `cover`; palette/theme remains
Pearl-owned. All no-picker sync paths, including the 12-hour clock toggle's
`syncNow`, resolve the skwd still rather than silently reverting to Pearl's old
image. If skwd still resolution fails, the sync falls back to Pearl's
wallpaper/color and reports the fallback; no invalid image is installed.
**Choose image and sync…** remains an explicit override that always wins. With
provider `pearl`, the section hides skwd actions and never reads the manifest
or probes skwd, even if a stale manifest exists. Syncing stays explicit because
each sync requires administrator authentication; changes are not auto-synced.
The privileged writer receives only validated PNG bytes and bounded metadata —
no skwd socket, manifest path or user file path crosses the boundary. The
optional `wallpaper_origin`, `wallpaper_kind` and `wallpaper_fingerprint`
fields record provenance in `greeter.json` (version remains 1, and missing
fields in older configs are accepted).

Transport: the client prefers the socket-activated root service
(`pearl-greeter-sync.socket`, `/run/pearl/greeter-sync.sock`). Each connection
runs `pearl-greeter-sync --service` as root; it identifies the caller with
`SO_PEERCRED`, resolves that uid's display session through logind, and calls
polkit `CheckAuthorization` with that session as the explicit subject — so the
Pearl shell's registered authentication agent prompts even when the client
process lives outside a logind session scope (user-service deployments where
pkexec's implicit subject has no session and can never prompt). Only after
authorization does the service read the request and apply it. When the socket
is absent (older installs) the client falls back to `pkexec
/usr/lib/pearl/pearl-greeter-sync --apply`, which works where the caller's
process is inside a login session scope. A custom bar background opacity rides
along as `surface_opacity`; automatic opacity leaves the greeter's default
frost untouched.

The helper writes
root-owned assets under `/etc/pearl/greeter-assets` and atomically updates only the
appearance fields in `/etc/pearl/greeter.json`. Session choices, UWSM, authentication
and other login settings are preserved. Solid color, gradient, cover and contain
background modes are supported; returning to solid or gradient clears the old
wallpaper reference.

GTK themes must be installed system-wide; personal theme directories are not
copied. When dynamic colors are enabled, the sync also ships the shell's matugen
palette: the helper stores it as `greeter-assets/palette.json`, and the greeter
expands its stylesheet from it after validating both variants' contrast, falling
back to the stock Material palettes when the sidecar is absent or invalid. A sync
without dynamic colors retires a published palette. The greeter never runs matugen
and never rotates wallpapers: the synced image is static until the next sync.
The button is disabled when the greeter helper is absent. The greeter package
includes the helper, polkit dependency and authorization policy.

Private verification: `zig build test-greeter-sync test-greeter-sync-ui
-Doptimize=ReleaseSafe`. The writer test checks configuration preservation and
invalid input; the UI test drives both buttons, wallpaper resizing and authorization
cancellation without changing the host configuration.

## Manual appearance export

```sh
python3 scripts/export-greeter-appearance.py \
  --preferences /path/to/pearl/preferences.json --output /tmp/pearl-greeter-appearance
```

This exports only appearance fields and an explicitly selected local wallpaper to
a new review bundle. It never installs globally. Dynamic user themes export a
static Material variant; no user generator or configuration script runs before login.
Review/merge the JSON into the administrator configuration and stage referenced
assets at the documented system path only during a later authorized deployment.

## Optional package and deployment gate

```sh
python3 packaging/greeter/stage.py --dest /tmp/pearl-greeter-package
```

Validate packaging with `python3 tests/test_greeter_package.py`. Reproduce stripped
binaries with `python3 scripts/greeter-reproduce.py`.

The destination must be new. The payload contains only production binaries,
trusted launchers, a Pearl desktop entry, documentation and configuration examples.
The staging command does not create system users, change PAM, enable services or replace
`/etc/greetd/config.toml`. The shipped release gate explicitly remains false.
Ordinary Pearl installs do not depend on a display manager. Aqueous is required as
the packaged greeter host; other desktops are installed separately as desired.
The package does not overwrite another desktop's session entry.

Before marking a release accepted, complete the real-greetd lifecycle and
real-desktop VM matrix, match the installed greetd package to its source/patches, reproduce release artifacts in two
fresh roots, settle license ownership and obtain the physical/Orca signoffs. A
build or nested UI pass cannot override these gates.

For activation, first back up `/etc/greetd`, record the current
`display-manager.service` target and enabled units, keep a working console login,
and snapshot the VM. Review the greeter account/home/config ownership and the
selected VT. Only then install the reviewed config, create the account/state paths
and change display-manager activation. For rollback, stop/disable greetd from the
retained console, restore the backed-up configuration and previous display-manager
unit, and reboot the guest. Distribution-specific activation/rollback commands
must be verified in that guest before they are offered for host execution.
