# Phyto

A native **Zig 0.17.1 / GTK4** file explorer following Pearl's design, with
Nemo-inspired navigation. The revised layout is implemented: one navigation
and view toolbar, per-pane tabs, file content and an optional details sidebar.
There is no large Home/location heading or subtitle.

## Build and run

Use Zig 0.17.1 and GTK4/GLib development packages (verified with GTK 4.22.5 and
GLib 2.88.3). The manifest pins Pearl's Ghostty-generated GObject bindings.

```sh
cd subprojects/phyto
zig build -Doptimize=safe
./zig-out/bin/phyto
./zig-out/bin/phyto --light ~/Documents
```

Within this Pearl checkout, the existing dependency cache can be reused with
`ZIG_GLOBAL_CACHE_DIR=/home/zoey/Pearl/.cache/zig` before the build command.
`zig build run -- PATH_OR_URI` also launches it. `--follow-pearl`, `--light`,
`--dark`, `--native-theme`, `--compact`, `--width=N` and `--height=N` are
available, as are `--log-level LEVEL` and
`--log-scopes LIST`: diagnostics share Pearl's log handler and land wherever
stderr goes, see [logging](../../docs/LOGGING.md). The compositor can override
initial window size. Build installation stages a desktop entry and icon under
`zig-out/`; no MIME defaults or system packages are changed.

## Arch packages

Phyto is included in Pearl's release, `pearl-git`, and `pearl-intel-git`
PKGBUILDs. Launch `phyto` from the release package, or `phyto-git` from either
Git package. Both include a desktop launcher and icon; Git uses a separate
application identity so release and Git installs can coexist.

## Implemented

- Independent application windows, with no Pearl process or Aqueous API dependency.
- Real, asynchronous GIO folder enumeration and monitoring. Grid and detailed list
  use recycled GTK rows; names, MIME icons, sizes, dates and permissions are real.
- Local JPEG/PNG/WebP/GIF thumbnails, optional PDF first pages and video stills,
  larger image and UTF-8 text previews in
  details, and a Space-key preview window. Preview generation is bounded and
  asynchronous, with shared memory and freedesktop disk caches.
- Saved SMB, SFTP and WebDAV connections, with per-device reconnect on startup
  or device click, native authentication and persistent disconnected Places rows.
- XDG Places, Home, local paths, supported GIO URIs, editable location, back,
  forward, parent and refresh. Missing/empty locations retain navigation.
  Removable drives and unmounted volumes list under Devices; OS-internal mounts
  stay hidden, and unsaved GVfs mounts stay with the network devices.
- Multiple tabs in each pane, split view, active-pane targeting and independent
  view, location, history and selection state. Narrow windows retain both panes.
  Creating a split starts the second pane with a single fresh tab: Home for F3,
  or just the clicked tab for “Split with this tab” in the tab menu.
- Unicode case-insensitive filename filtering of the **current directory**, hidden
  files, native multi-selection, opening files through the default application,
  metadata details and Properties.
- Native right-click, Menu-key and Shift+F10 menus for files, background,
  Places/bookmarks, devices, location and tabs. Targets remain tied to the clicked
  files and originating tab; multi-selection works in grid and list views.
- Drag and drop in grid and list views: drag selections onto folder items, the
  background, Places rows (including Trash) and tab headers; hovering a tab
  reveals it. The drag image is a card showing the held file's thumbnail (or
  MIME icon), its name, and a count badge for multi-selection. Files exchange
  with other applications through text/uri-list.
  Drops reuse the batch operation engine, so collisions, progress, receipts and
  undo match Paste. Ctrl forces copy, Shift forces move, Ctrl+Shift asks
  (copy/move/link); without modifiers a drop moves within one filesystem and
  copies across filesystems. A move accepted by another application trashes the
  originals so they stay recoverable.
- System Copy/Cut/Paste, folder-specific paste, recursive batch copy/move,
  collision Skip/Replace/Keep both, cancellation, duplicate/link, and guarded
  session undo/redo. Existing destinations are never silently overwritten:
  Replace moves the previous non-folder item to Trash first. Folder/folder
  Replace merges recursively, preserving unrelated destination files and moving
  matching non-folder items to Trash individually. Keep both and pasting onto
  the source's own folder write numbered copies such as “Folder (2)”.
- Transfer progress in the desktop notification bar: while a copy/move batch
  runs, Pearl's notification card shows a live progress bar, transferred size
  and item count with a Cancel action, and the result replaces the card when
  the batch ends. Dismissing the card stops the updates, not the transfer.
  Without a notification service, operations run unchanged.
- Open with, terminal, empty documents/templates, aggregate Properties, Trash
  restore and permanent deletion with confirmation. GIO capabilities govern
  availability; optional integrations depend on installed providers.
- Persisted view and hidden-file defaults, bookmarks, pinning/favorites, sorting
  and menu preferences. Archive,
  bulk rename and user-installed script/sharing actions have provider adapters.
- Live Pearl appearance: the committed palette, variant, font and GTK theme
  mode are followed through the shared appearance boundary, with manual
  light/dark and native GTK modes as overrides (Appearance submenu, persisted).
  Without Pearl, Phyto keeps its own dark palette. Compact density is separate.
  System GTK animation preferences remain respected; Phyto adds no animation loop.
- Native icon labels/tooltips, keyboard focus and adaptive Places navigation.

## Shortcuts

| Keys | Action |
| --- | --- |
| Ctrl+L | Enter a path or URI |
| Alt+Left / Right / Up; F5 | Back / forward / parent; refresh |
| Ctrl+1 / Ctrl+2 | Grid / detailed list |
| Space | Preview one selected file; Escape closes the preview |
| Ctrl+F; Escape | Filter the current folder; clear search/location editor |
| Ctrl+H | Show/hide hidden files |
| Ctrl+T / Ctrl+W | New / close tab; last tab closes window |
| Middle-click tab | Close that tab |
| Ctrl+Tab / Ctrl+Shift+Tab | Next / previous tab in current pane |
| Ctrl+N | New window |
| F3 / F6 | Toggle split / switch active pane |
| Ctrl+Shift+N; F2 | Create folder; rename selected item |
| Ctrl+C / Ctrl+X / Ctrl+V | System clipboard Copy / Cut / Paste |
| Drag; Ctrl / Shift / Ctrl+Shift | Move or copy by filesystem; force copy / force move / ask (copy, move, link) |
| Ctrl+Z / Ctrl+Shift+Z | Undo / redo completed reversible operations |
| Menu / Shift+F10 | Context menu for the focused target |
| Shift+F4 | Open local folder in an available terminal |
| Delete / Shift+Delete | Confirm Trash / permanent deletion (when enabled) |
| Alt+Enter | Properties |

More options contains the same file actions, appearance choices and split control.
Phyto remembers the last explicitly chosen grid/list view and hidden-file setting
for new tabs and windows, including after restarting. Existing tabs keep their
own settings; switching tabs or revealing an existing split pane does not change
the saved defaults. A fresh configuration uses grid view with hidden files off.
Closing a window during an operation reveals its progress/cancel dialog; finish or
cancel the operation before closing. Executable files and desktop entries are not
launched by double-click.

## Review and validation

- [Native implementation report](docs/IMPLEMENTATION.md) and [native results](artifacts/native/results.json).
- [Native dark capture](artifacts/native/browse-dark.png), [split](artifacts/native/split.png),
  [light](artifacts/native/browse-light.png), [narrow](artifacts/native/narrow.png).
- [Context-menu implementation and differences](docs/CONTEXT_MENUS_IMPLEMENTATION.md),
  [native menu captures](artifacts/context-menus/native/file-menu-dark.png), and [custom providers](docs/PROVIDERS.md).
- [Nemo-style context menu plan](docs/CONTEXT_MENUS_PLAN.md) and [menu review mockup](docs/mockups/context-menus.html).
- [Longer-term implementation plan](docs/IMPLEMENTATION_PLAN.md).
- [View and hidden-file persistence plan](docs/VIEW_PREFERENCES_PLAN.md).
- [Network connections implementation and qualification](docs/NETWORK_SHARES_IMPLEMENTATION.md).
- [Saved network connections plan](docs/NETWORK_SHARES_PLAN.md) and [interactive process mockup](docs/mockups/network-shares/index.html).
- [Thumbnails and file previews plan](docs/THUMBNAILS_PREVIEWS_PLAN.md).
- [PDF and video providers](docs/PDF_VIDEO_PROVIDERS_IMPLEMENTATION.md) and [implementation plan](docs/PDF_VIDEO_PROVIDERS_PLAN.md).
- [Browser design reference](docs/mockups/index.html) and [mockup guide](docs/mockups/README.md).

```sh
zig build test
zig build integration -Doptimize=safe
zig build integration-themes -Doptimize=safe
zig build test-context-menus -Doptimize=safe
zig build test-network -Doptimize=safe
zig build test-previews -Doptimize=safe
zig build test-preview-providers -Doptimize=safe
```

The native suite uses Pearl's private Aqueous test harness, Python, `wtype`, `grim`,
`wlr-randr`, `wlrctl`, `wl-copy`/`wl-paste`, GVfs, and the verified `.cache/aqueous-activity-production` tools. It runs on
its own display and D-Bus with disposable home/config/data directories. The app
itself has no such test dependencies. `integration` builds a separate instrumented
binary; the normal build contains no F12 test inspection shortcut.

Recursive search, localization and FileManager1 remain future work. Optional
Trash/network/admin support requires the relevant GIO/GVfs backends; file-roller
provides archive actions. Preferences live in
`$XDG_CONFIG_HOME/phyto/preferences.ini` (normally `~/.config/phyto/preferences.ini`).
The `[View]` keys `mode=grid|list` and `show-hidden=true|false` store the browsing
defaults; `[Appearance] theme=follow_pearl|light|dark|native_gtk` stores the
appearance mode, Follow Pearl by default. Changes are saved immediately; a failed save displays a message while
keeping the current settings usable. Optional actions are described in
[PROVIDERS.md](docs/PROVIDERS.md). Full Nemo extension ABI compatibility is not
claimed. See the implementation report for operation limits and manual release
qualification still required.

## Thumbnails and previews

Use **File view options…** in More options to toggle local thumbnails or details
previews and set the image file-size cap (1–50 MiB). The background menu also
provides the two toggles. Explicit **Preview** (Space or the file context menu)
works even when automatic previews are disabled, including in narrow/split views.
Enter/double-click still opens the file normally.

Images retain their aspect ratio, transparency and orientation. GIF and WebP
previews are still images. Text previews show UTF-8 source without rendering
HTML/Markdown, limited to 64 KiB / 500 lines. Directories, symlinks, remote GIO
URIs, unsupported formats and special files retain icons. Known remote native
mounts are rejected when GIO reports their filesystem as remote. Optional PDF
first pages require `poppler`; video stills require `ffmpeg`. Both require
`bubblewrap` and working unprivileged namespaces. PDF files are limited to 50 MiB
and videos to 2 GiB, independently of the image-size preference. PDF navigation,
video playback and HDR tone mapping are outside this release. Missing tools leave
icons and an explanation in details/Space; no packages are installed automatically.
See the [provider report](docs/PDF_VIDEO_PROVIDERS_IMPLEMENTATION.md) for formats,
sandbox behavior and cache/version handling.

The helper runs in the same executable before GTK initialization, using the
pinned GdkPixbuf bindings (verified with GdkPixbuf 2.44.7). It enforces a 512 MiB
address-space ceiling, timeouts and image limits. The UI shares two decode jobs,
a 128-request queue and a 64 MiB texture-pixel cache across windows. At most one
PDF/video job runs at a time. Full previews
are capped at 2048 px; generated disk thumbnails have a 256 MiB ownership budget.
Cache-write errors leave previews usable. See the
[implementation report](docs/THUMBNAILS_PREVIEWS_IMPLEMENTATION.md) and
[native preview results](artifacts/previews/results.json).

The preview tests additionally use Python Pillow to encode JPEG/WebP/GIF fixtures.
Pillow is not an application dependency. Like the existing native suites, they
require local sockets for the private compositor/D-Bus and installed image loaders.
The provider tests also require Poppler, FFmpeg and working bubblewrap namespaces;
`test-preview-providers` runs those checks without a graphical session.

## Saved network connections

Choose **Network → Add connection…** (also in More options), enter a name and an
`smb://`, `sftp://`, `davs://` or `dav://` server URI, and select **When Phyto opens**
or **When I click the network device**. Connection on click is the default.
**Save for later** saves without connecting; **Save and connect** saves first and
then opens the remote folder after authentication. A failed connection stays saved.

Each device stays in Places when disconnected. Use its settings button or context
menu to edit the connection, cancel, disconnect or forget it. Disconnect retains
the profile. Forget removes the saved entry without deleting files or unmounting
a connection another application may be using. The Network page also provides
these actions and **Browse discovered servers**. Use **Save connection…** in a
remote location or mount's context menu to save an existing connection.

Startup connects eligible profiles in the background without changing the current
folder. New windows in the same process do not repeat startup attempts. Password
or trust prompts wait for an explicit device click. Failed attempts offer Retry;
there is no automatic retry loop. Reconnect preference changes apply on the next
process launch. Existing session mounts can already be available regardless of
the preference.

Profiles live in `$XDG_CONFIG_HOME/phyto/connections.ini`, separately from browsing
preferences. Only names, server URIs, identifiers and reconnect policies are
saved. Passwords are excluded from addresses and this file; the native provider
prompt controls credential remembering through the desktop keyring. Concurrent
edits are detected, and saving errors keep the editor open instead of claiming
success. Keep an address's path case intact; custom ports and IPv6 are supported.

The appropriate GVfs backend must be installed. On the verified Arch packaging,
`gvfs` supplies SFTP, `gvfs-smb` supplies SMB, and `gvfs-dnssd` supplies WebDAV and
network discovery. A working session D-Bus and, for remembered passwords, a Secret
Service provider are needed. Backend packaging can differ by distribution.
Phyto does not install packages or configure system-wide mounts automatically.
See [network qualification](docs/NETWORK_SHARES_IMPLEMENTATION.md) for the tested
protocols and remaining environment-specific release checks.
