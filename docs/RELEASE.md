# Release candidate and acceptance

The step-by-step release process is in [RELEASE_PROCESS.md](RELEASE_PROCESS.md).

Qt/Darkly integration is opt-in at runtime. Stable/Git packages build separate
Qt probes, declare QtEngine/application-only Darkly optional dependencies, and install the direct-login
and UWSM environment hooks without activating management. The shell remains a
GTK application. [Qt release evidence](../artifacts/qtengine/README.md) covers
private native consumers, Settings commits and staged packaging. Fresh physical
login/activation propagation and screen-reader speech are still acceptance gates;
no Flatpak-wide support is claimed. Before downgrade/removal, disable Qt management
and complete conditional restoration using the [recovery procedure](QT_THEMING.md#shared-files-conflicts-and-recovery).
Preserve user ownership records; package scripts must not remove them.

Pearl `1.0.0` targets Aqueous exclusively and builds with exactly Zig 0.17.1.
This release overhauls Settings with shared cards, rows and choice styles, adds
font and cursor theme pickers, a compact desktop control center and dock opening
animations, and fixes the standalone dock reveal during fullscreen games and
desktop trash handling. Window rules gain scrolling admission placement. The
package bundles Phyto `1.0.0`, Dome `1.0.0` and Coral `1.0.0` with the Pearl
Material VS Code theme `1.0.1` and refreshed Arch and Devario packaging. Pair it
with Aqueous `1.4.0`: the compositor keeps minimized windows in its switcher and
reserves Pearl titlebar extents inside tiles.
This is a release candidate: physical, actual login-session, screen-reader and
visual/presentation signoffs remain required. The owner's license selection is
recorded: the project is granted under GPL-3.0-only (`LICENSE`,
`packaging/release.json` and the package recipes), matching libpearl. Do not
publish this candidate as an accepted 1.0 release until the remaining signoffs
pass. The previous candidate gate is `artifacts/aqueous-master/gate.json`. The 0.8.2
integration has separate [automated evidence](../artifacts/aqueous-082/README.md);
that evidence does not grant public release acceptance.

## Build and package

Pearl's portal backend is bundled in `pearl`, `pearl-git` and `pearl-intel-git`.
The normal build and installer include its executable, thumbnail helper, portal
descriptor, routing profile, D-Bus activation, user unit and policy file. There
is no separate `xdg-desktop-portal-pearl` package job. The frontend
`xdg-desktop-portal` and Aqueous capture backend remain separate dependencies.
Publish these changes from an updated source revision/tag; rebuilding an older
tag will not include the bundled backend.

The capture source picker is also bundled in Pearl. The Aqueous Pearl preset
requires the versioned `pearl-capture-picker>=1` capability (Git uses
`pearl-capture-picker-git>=1`), provided by Pearl itself. Ship the matching Aqueous
session dispatcher and asynchronous capture-backend patch together. See the
[capture picker implementation record](FILE_CHOOSER_IMPLEMENTATION_PLAN.md#capture-picker-implementation-record)
for verification and rebuild details.

The checked-in `packaging/arch/PKGBUILD` targets the source archive for `v1.0.0`.
Both stable PKGBUILDs and their `.SRCINFO` files use `SKIP` for the Pearl source
archive, matching Aqueous packaging, so publishing a tag requires no checksum refresh.
Its Arch version is `1:1.0.0-1`; the epoch allows upgrades from the earlier
`1.0.0rc2` packages. The local source and runtime version are also `1.0.0`.
The Devario [standard split recipe](../packaging/Devario/pearl/PKGBUILD) uses the
same archive and produces `pearl` and `pearl-greeter` from one source tree and build.
The [Devario Git split recipe](../packaging/Devario/pearl-git/PKGBUILD) tracks the
default branch and produces `pearl-git` and `pearl-greeter-git`, matching the Arch
Git recipe. Run `makepkg` in the corresponding directory, keeping its `.install`
files beside the PKGBUILD. The former `packaging/Devario/pearl-greeter` build job
is replaced by the greeter output of `packaging/Devario/pearl`. The existing
`devario-desktop` metapackage continues to select the standard packages.
Each output has its own runtime dependencies and backups; installing either
shell alone does not install a greeter. Installing a greeter retains the existing
next-boot setup hook. PKGBUILDs and pacman install hooks use shell because these
are the package manager's required integration format; application builds use Zig.
Publish `v1.0.0` from the commit containing this version bump before these recipes
can fetch the release. The standard packages install
`pearl-agent`; Git packages install `pearl-agent-git` and the matching desktop entry.
Git sources
use `SKIP` in `sha256sums`; downloaded SDK archives retain their pinned checksums.
This version bump does not change release acceptance. Run `makepkg` in
`packaging/arch` to build once the release tag is available.

To package the local worktree instead, use:

```sh
ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build -Drelease=true -Doptimize=safe
python3 scripts/release-source.py --output /tmp/pearl-release-source
python3 scripts/release-reproduce.py
python3 scripts/release-package.py
```

`-Drelease=true` requires `safe` optimization and strips production binaries. Source
archives normalize order, ownership, modes and timestamps using the recorded
`SOURCE_DATE_EPOCH`. They include source, pinned dependency hashes, generated
binding inputs, tests, packaging and documentation; local caches, DMS reference
assets and test artifacts are excluded. The generated Arch recipe contains the
actual archive SHA-256, never `SKIP`. Run `makepkg` beside the archive and generated
recipe, or use the private package script. Neither path installs the package or
enables services. The source generator replaces the published recipe's version,
source URL and source checksum with the local archive's metadata.

The release, Git and Intel Git Pearl recipes also build and test
[Phyto](../subprojects/phyto/README.md) with `safe` optimization and the baseline CPU.
They install its executable, file-manager desktop entry and icon. Release packages
provide `phyto` (**Phyto**); both Git variants provide `phyto-git` (**Phyto Git**)
with application ID `org.aqueous.Phyto.Git`, allowing stable/Git coexistence.
The source archive includes Phyto and excludes its caches and generated artifacts.
Installing the package does not change the default file manager.

All three Pearl recipes also build and test [Dome](../subprojects/dome/README.md)
with `safe` optimization and the baseline CPU. They install its executable, desktop entry,
AppStream metadata and icon. Release packages provide `dome` with application ID
`org.aqueous.Dome`; both Git variants provide `dome-git` with application ID
`org.aqueous.Dome.Git`. The source archive includes Dome's source and build files
and excludes its caches and generated artifacts. `nvidia-utils` is optional for
NVIDIA metrics; Dome runs without it. Installation does not launch Dome.

All three recipes build and test [Coral](../subprojects/coral/README.md) with
`safe` optimization and the baseline CPU, installing its executable, desktop launcher,
AppStream metadata, icon, and both editor color schemes. Release packages supply
`coral` (`org.aqueous.Coral`); Git packages supply `coral-git`
(`org.aqueous.Coral.Git`), with styles under `share/coral` and `share/coral-git`
respectively. `gtksourceview5`, `enchant`, and the `hunspell` provider are runtime
dependencies;
`hunspell-en_us` is an optional English dictionary. Other Enchant dictionaries
are supported. The release archive includes Coral's sources while excluding
caches and generated artifacts. Installation does not launch Coral.

The source archive also carries `subprojects/kelpie` for the separate `kelpie`
package (daemon, GTK client and CLI). [`subprojects/kelpie/packaging/PKGBUILD`](../subprojects/kelpie/packaging/PKGBUILD)
is the Arch recipe and [`packaging/Devario/kelpie/PKGBUILD`](../packaging/Devario/kelpie/PKGBUILD)
is the Devario recipe. Both track the Pearl archive through `_pearlver`, pass
`-Dapp-version="$pkgver"` so the reported client version matches the recipe, and
ship `/usr/bin/kelpie`, `/usr/bin/kelpied`, `/usr/bin/kelpictl`, the desktop
entry, AppStream metadata, icon, systemd/sysusers/tmpfiles manifests and D-Bus
activation policy. The package does not enable services or create
`/etc/kelpie.conf`. Kelpie is not part of the Pearl package. Its own `pkgver`
is independent of Pearl releases; update both recipes, `build.zig.zon`, the
`-Dapp-version` default, AppStream release metadata and packaging test
expectations together when the client version changes. On each Pearl release,
update `_pearlver` in both recipes and `PEARL_VERSION` in
`subprojects/kelpie/tests/packaging/run.py` to the new release tag.

Separate Intel-compatible generic x86-64 baseline Git packages are available:

- [`pearl-intel-git`](../packaging/arch-intel-git/PKGBUILD)
- [`pearl-darkly-style-intel-git`](../packaging/arch-darkly-style-intel-git/PKGBUILD)

The original recipes retain their existing CPU settings. Both Intel variants
fetch the upstream Git default branch and derive their versions from Git. Build
these packages with:

```sh
(cd packaging/arch-intel-git && makepkg)
(cd packaging/arch-darkly-style-intel-git && makepkg)
```

Pearl uses `-Dcpu=baseline` for build and checks; Darkly uses
`-march=x86-64 -mtune=generic` after the configured compiler flags. Compiler
optimizations remain enabled. `pearl-intel-git` provides and conflicts with
`pearl-git`, retaining its `pearl-git` commands, service and integration paths.
It can coexist with the release `pearl` package. `pearl-darkly-style-intel-git`
provides and conflicts with `pearl-darkly-style` and the other Darkly providers.
The consolidated Git shell and greeter build also uses `-Dcpu=baseline`.

For the latest upstream Git revision, use the consolidated split
[`pearl-git` recipe](../packaging/arch-git/PKGBUILD):

```sh
cd packaging/arch-git
makepkg
```

This fetches the upstream repository's default branch and generates a version
from its release metadata, commit count and abbreviated commit hash (for example,
`1:0.2.8.r233.gfecc966-1`). It uses the same dependencies, `safe` build and
checks as the release recipe, with `-Dcpu=baseline` for baseline x86-64 CPU
compatibility. Both the moving Git source and the published Pearl release archive
use `SKIP` for their source checksums. One checkout and build produce:

- `pearl-git`: shell, settings, bundled Phyto/Dome/Coral apps, portal backend,
  thumbnail helper and capture picker.
- `pearl-greeter-git`: optional greetd login screen, appearance helper, defaults
  and service setup/recovery hooks.

Both outputs share the same epoch, Git version and package release. They remain
independently installable, with their own dependencies, backups and install hooks;
installing the shell does not pull in the greeter. `packaging/arch-greeter` retains
its setup/recovery documentation; its former recipe and install hook have moved
into `packaging/arch-git`. Copy both `.install` files alongside the PKGBUILD when
preparing a build job. Replace the old separate greeter job with the second output
of this job. Darkly keeps its own source/version and separate build recipe.

The split build does not require an installed Aqueous compositor, integration
package, greetd or UWSM. Its build dependencies contain the compiler tools and
linked libraries; the checks use private fixtures and vendored Aqueous protocols.
Aqueous and the session tools remain runtime dependencies of the resulting
packages. Keep them out of `makedepends` and `checkdepends` so Aqueous's Pearl
preset can depend on `pearl-git` without a build-order cycle. Build the archives
without `-i`, publish the required Aqueous/Pearl outputs, then install the preset.

`makepkg` only builds the packages. Install the desired output with `pacman -U`;
`makepkg -si` installs both outputs and therefore runs the greeter's existing
next-boot setup hook. Use `makepkg --packagelist` to find the output paths and
pass only the desired archive to `pacman -U`. The shared build and checks cover
both components.

`pearl-git` can be installed alongside `pearl`. Its commands are `pearl-git`,
`pearlctl-git`, `pearl-lock-git` and `pearl-settings-git`; its user unit is `pearl-git.service` and its
desktop launcher is **Pearl Git Settings**. The Git shell launches its own locker,
which uses `/etc/pam.d/pearl-git`. Package metadata, documentation and licenses live
under `/usr/share/pearl-git`, `/usr/share/doc/pearl-git` and
`/usr/share/licenses/pearl-git`. The Git direct-start example is
`/usr/share/doc/pearl-git/examples/aqueous-init-pearl-git`.
Both builds use the same user preferences and session control socket, so run one
shell per session and use the matching startup command or service.

Installing `pearl-git` alone does not select a shell or change UWSM arguments.
For the **Aqueous-Git** desktop, run `aqueous-welcome-git` and choose Pearl;
setup installs `aqueous-shell-pearl-git` and saves the choice for the next login.
For **Aqueous-Intel-Git**, use `aqueous-welcome-intel-git` and its matching preset.
These integrations must launch `pearl-git` and route actions through
`pearlctl-git`. They own startup; leave the standalone `pearl-git.service`
disabled to avoid duplicate shells.

The legacy combined **`aqueous-git` package** still uses the **Aqueous** login
entry. For that session, disable the previous shell's startup, then run
`systemctl --user daemon-reload` and `systemctl --user enable pearl-git.service`
as the session user. Log out and back in. No additional `uwsm start` arguments
are required: Aqueous finalizes its environment and UWSM starts the enabled unit.
The package prints these setup instructions on installation and upgrade.

The reproduction script builds in two fresh extraction roots and compares all
four production binary hashes. It can copy the already downloaded `zig-pkg`
cache; otherwise Zig fetches its hash-pinned dependencies. This proves identical
binaries for the recorded compiler, libraries and architecture; it does not claim
cross-distro reproducibility. The package script runs normal dependency checks and
`check()` with no `--nodeps`, `--nocheck` or dependency installation. Its package,
source archive, recipe, `.BUILDINFO`, `.PKGINFO`, payload list and hashes remain in
`artifacts/aqueous-master/package`. Package container byte reproducibility is not asserted;
production ELF and source archive reproducibility are checked separately.

The payload contains `pearl`, `pearlctl`, `pearl-lock`, `pearl-settings`, embedded GTK resources and
original icons, settings desktop entry, reviewed PAM policy, user unit, release
metadata, docs, examples and third-party notices. The installer requires an
absolute private `DESTDIR`; never use it as a live-system installer. Debug probes,
instrumented lockers and fixture PAM modules are excluded from the package.

| Runtime | Conservative package floor |
| --- | --- |
| GTK4 / GLib / gtk4-layer-shell | 4.22.5 / 2.88.3 / 1.3.0 |
| libpulse / PAM / polkit | 17.0 / 1.7.2 / 127 |
| glibc / Wayland / Pango | 2.44 / 1.26.0 / 1.58.2 |
| GdkPixbuf / Cairo / systemd | 2.44.7 / 1.18.4 / 261.3 |
| Optional matugen / NetworkManager / BlueZ | 4.2.0 / 1.58.1 / 5.87 |
| Optional UPower / power-profiles-daemon / UWSM | 1.91.4 / 0.30 / 0.26.7 |

Arch epochs are preserved in the recipe. These are tested conservative floors,
not evidence that every older library is incompatible. Matching compositor,
aqueousctl and helper are built from `1d038dc3bafa0044d9599f8f51f84105a6a85bb3`.
The compositor enables Vulkan effects against the recorded patched wlroots;
private tests select pixman or Vulkan explicitly. Production tool hashes, helper
0.8.0 and dependency hash are separate entries in `packaging/release.json`.
Test-only crash/fault binaries are labelled separately and never packaged.
Pearl (release, Git and Intel Git) and Pearl Greeter require `aqueous>0.7`.
Alternative packages must advertise a versioned provider such as
`provides=("aqueous=$pkgver")`; an unversioned `provides=('aqueous')` does not
satisfy this dependency. This is a strict package-version comparison against
`0.7`, not an exclusion of the entire `0.7.x` series. A package version alone
cannot certify Pearl's native protocol and settings capabilities. Startup/runtime
handshakes and the [compatibility contract](COMPATIBILITY.md) enforce them. Review
that contract when updating Aqueous. Optional missing services leave dependent
controls unavailable; they do not prevent static theming or basic shell startup.

## Direct and UWSM startup

Both paths require the live Aqueous `WAYLAND_DISPLAY`, `AQUEOUS_SOCKET`,
`XDG_RUNTIME_DIR`, an `Aqueous`, `Aqueous-Git` or `Aqueous-Intel-Git` desktop
identity and Wayland session type. The corresponding IPC directories are
`aqueous`, `aqueous-git` and `aqueous-intel-git` under `XDG_RUNTIME_DIR`. Never
copy socket values from a prior login or a nested compositor into the host user
manager. `pearl --check-environment` checks launch prerequisites and IPC socket
existence, then exits before GTK. The running application additionally validates
IPC/native display identity; the preflight alone does not prove a connection.

For direct startup, launch `/usr/bin/pearl` from Aqueous's post-initialization
command with its live environment. `packaging/examples/aqueous-init-pearl` is a
minimal command example. The owner of that session must stop/reap Pearl on logout.
Keep the shell command separate from compositor configuration helpers and replace
only the previous shell's startup command. Save the original first.

For UWSM, Aqueous initialization must export/finalize its live environment before
`graphical-session.target` starts Pearl. The env example adds `AQUEOUS_SOCKET` to
`UWSM_FINALIZE_VARNAMES` without hardcoding a value. The packaged user unit belongs
to `graphical-session.target`, rejects missing or explicitly nested environments,
and runs the preflight. Enable it for a future login only after disabling the
previous shell's startup path; do not enable both direct and service startup.
Current Aqueous initialization's private contract tests cover UWSM, direct
D-Bus/systemctl exports and nested isolation using mocks. Real UWSM startup and
logout lifecycle still require the manual signoff below.

`KillMode=process` is intentional: an active locker survives a shell service
restart and must finish through normal authentication. PAM's packaged `pearl`
service includes the distribution's `system-auth` auth/account stacks. The locker
is a normal 0755 binary, with no setuid bit or custom permissive PAM rule. Arch
marks `/etc/pam.d/pearl` as a backup file. Private PAM fixtures prove control flow;
the user's actual PAM policy, failure handling and suspend/resume require physical
acceptance. Never test a release by replacing host PAM with fixture policies.

See [MIGRATION.md](MIGRATION.md) for offline import, revision-safe apply, backup
restoration and returning to DMS. No script in this release changes the running
shell or host service enablement.

## Automated and human evidence

Standalone Settings has a complete private acceptance target,
`zig build test-settings-acceptance -Doptimize=safe`. It includes the
normal-window Aqueous UI checks and the affected shell regressions. The release
matrix runs `test-settings-app` as a report-only diagnostic; its result remains
visible in the release report but does not block qualification. This exception
also applies to the acceptance aggregate's `window` check. Normal-session popup
and keyboard navigation were manually verified; the private GTK 4.24.1 timing
warning remains recorded. All other Settings checks retain their gates. The release
functional matrix additionally requires `test-settings-presentation`; the master
UI gate matches both the production Pearl and Settings hashes. See the
[S6 review](../artifacts/settings-app/s6/REVIEW.md) and
[physical/Orca checklist](../artifacts/settings-app/s6/MANUAL.md). Automated success
does not fill the separate manual release signoffs.

```sh
python3 scripts/release-validate.py
PEARL_TEST_AQUEOUS_PREFIX="$PWD/.cache/aqueous-master" ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build test-release-performance -Drelease=true -Doptimize=safe
ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build test-master-ui -Drelease=true -Doptimize=safe
python3 scripts/release-gate.py
```

Private integration tests require permission to create local sockets and run a
headless compositor. They use temporary HOME/XDG paths, session buses, synthetic
system services and test-only PAM. The regression runner records each exit code,
command and complete log, continues after failures and returns nonzero if any
check fails or the source fingerprint changes during the matrix. Private prefixes
verify their recorded tool hashes before startup. Captures are under each target's output directory. Earlier reference
comparisons remain in T06–T15 evidence; current screenshots require visual review,
not a claim of pixel parity based on successful capture.

The performance report names the machine, CPU, kernel, renderer, output geometry,
exact production binary, every idle/PSS sample, startup measurements, popup
acknowledgements and 100-cycle checkpoints through 1,000 cycles, including ten native preview/revert transactions and ten
canonical helper writer-lock contentions. PSS apportions
shared libraries across mappings and includes Pearl descendants; the compositor
is excluded. Idle measurement uses two virtual outputs, static wallpaper, no
active player and 60 seconds after warmup. Locker idle cost is recorded separately
by the T13 suite. A 32 MiB retained-growth alarm detects large soak regressions;
finite-duration testing alone cannot establish absence of every leak. GUI frame
presentation, cold-cache starts and real keybinding-to-visible timing are not
substituted by CLI acknowledgements.

Copy `docs/release-signoff.example.json` to `artifacts/aqueous-master/manual.json` only when
collecting real review evidence. Each passed item needs reviewer, date, machine,
notes, a relative evidence file and its SHA-256, plus the exact package binary
hashes at the top level. Keep failed or unperformed items pending. The gate checks
all automated suites, package and binary identity, matching source reproduction,
license and every manual item; it exits nonzero while anything is missing.

| Signoff | Required observation and retained evidence |
| --- | --- |
| `direct-login` | Fresh user/session starts one Pearl from live Aqueous environment, handles compositor exit, logs out cleanly and restores saved DMS startup |
| `uwsm-login` | Real managed login exports correct socket/display before service startup; duplicate prevention, logout, restart and independent locked helper behave correctly |
| `visual-review` | Human compare bar/islands, dock, launcher, control center, notifications, lock and settings against DMS references in dark/light, compact/default, GTK theme and enlarged text; document intentional island/GTK deviations |
| `physical-displays` | Mixed DPI/rotation, physical hotplug while locked, GPU/driver identity, native blur/no effects, VRR/HDR interactions; Intel/AMD and NVIDIA evidence or an explicitly narrowed release scope |
| `physical-security` | Real PAM rejection/success, polkit agent interaction, lock before suspend, lid/DPMS/resume, restart while locked, output recovery without exposing session content |
| `hardware-services` | Actual network scan/connect, Bluetooth pair/cancel/reconnect, audio routing, brightness, battery/profile feedback and unavailable-service behavior |
| `accessibility` | AT-SPI/Orca speech, names/roles/states, focus order/restoration, keyboard-only workflows, large text, reduced motion, 4.5:1 normal text and 3:1 important indicators including generated palettes |
| `presentation-performance` | Warm keybinding-to-visible <100 ms, search p95 <50 ms for 2,000 apps, frame times at 60/120 Hz, cold startup separately, GPU/refresh metadata and raw traces |

## Ownership, idle and failure audit

Clock updates are boundary-driven; service property refreshes are signal-driven
with one-shot coalescing timers. MPRIS has eight player slots; artwork uses one
cancellable worker, at most 2 MiB encoded input and a 256 px output. Tray state has
32 items with 128 menu nodes per item. Notification history holds 64 records and
up to eight actions each. The Aqueous icon cache holds 32 entries/8 MiB decoded
pixels and 16 queued fetches. Clipboard history holds 20 entries/16 MiB total,
with 256 KiB text and 8 MiB image limits; it clears on lock. These bounds are
implemented in `src/services`, `src/aqueous/icons.zig` and their policy tests.

The existing regression matrix covers missing/replaced service owners, late
callbacks, queue limits, malformed input, failed save/generation, conflicting
settings edits, output rollback, lock failure and cancellation. No unconditional
idle polling or new resident migration worker is introduced. Native display status
polling exists only during an active lease. DMS import
is a short-lived offline CLI operation. Headless GTK keyboard/role tests are
retained; they do not replace a real assistive-technology session.

Third-party notices are shipped from `bindings/licenses`. Generated Ghostty GIR
bindings, pinned protocol XML and translated PAM/Pulse headers retain their
upstream notices. GTK/GLib and other shared libraries remain dynamically linked;
the package does not copy their shared objects. Original Pearl icons are embedded;
DMS reference images are excluded from release source/package assets. Choosing
Pearl's project license remains an owner decision and blocks public release until
recorded consistently in LICENSE, package metadata and the source archive.

## Master migration and reproduction

Read [AQUEOUS_MASTER_MIGRATION.md](AQUEOUS_MASTER_MIGRATION.md) before switching.
Build the pinned tools with `python3 scripts/build-aqueous-master.py`; it archives
source into a private prefix and never changes the original Aqueous checkout.
Run `python3 scripts/aqueous-master-inventory.py` to capture matching contracts,
then `python3 scripts/aqueous-coverage.py` to regenerate coverage. For upstream
adversarial schema checks, create `.cache/aqueous-master/test-venv` with Python
3.11 and install `tests/fixtures/aqueous-master/schema-test-requirements.txt` there;
`python3 scripts/aqueous-master-upstream-tests.py` builds explicitly instrumented
fixtures and exercises upstream journal and preview failure boundaries.

The release gate requires matching master integration/capture, the upstream
adversarial baseline, capability coverage and private UI evidence in addition to
the existing regression, performance, package, reproduction and human checks.
Current-master hardware refusals and unavailable scene color metadata are expected
gates, not evidence that those features passed. Previous candidate evidence in
`artifacts/t16` is preserved and is not reused to certify these binaries.

Use `python3 scripts/render-master-evidence.py` after validation to refresh the
local evidence index and screenshot gallery. It never grants manual acceptance.


Community theme images link libpng. The staged installation includes attributed
Seafoam profiles under share/pearl/matugen/profiles and their licenses. Source
archives include themes and the reviewable community-repository scaffold; no
Python theme or publishing executable is deployed. The hosted default must stay
disabled until the scaffold launch checklist and real GitHub round trip pass.


The built-in Material palette and 23 application profiles are embedded in Pearl
and its theme worker. Reviewable assets and notices are also installed under
`share/pearl/material`; they require no DMS installation or downloaded repository.
Package staging must include this directory. Existing Seafoam assets remain
under `share/pearl/matugen/profiles`. External template rendering requires Matugen
4.x. Application defaults are opt-in and versioned; existing enabled users retain
legacy assignments until adoption. Restart shell and Settings together after an
upgrade because the expanded application status contract is version 2. Disable
and restore managed targets before downgrading to a binary that lacks the new
preference fields and ownership metadata.
