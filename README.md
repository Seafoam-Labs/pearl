# Pearl

Pearl is the desktop shell for [Aqueous](https://github.com/Seafoam-Labs/Aqueous): the bar, dock, launcher, lock screen, settings app, and all the little surfaces in between. It's written in Zig 0.17.1 with GTK4, and it only runs on Aqueous — there's no generic Wayland or X11 fallback.

If you've used Dank Material Shell, the look and feel will feel familiar. That's the design we're chasing: Material-style surfaces, dynamic colors, and a desktop that stays out of your way.

Pearl was built spec-first: we wrote down the behavior, visuals, architecture and acceptance criteria before implementing, then used AI-assisted implementation and verification against those specs. The original specification was based on Aqueous and DMS source inspected in September 2026, plus upstream GTK and Ghostty documentation.

![Pearl shell demo: bar, workspaces, dock and desktop icons, launcher search, and the built-in calculator](docs/pearl-shell-demo.gif)

*The shell:* bar, workspaces, dock and desktop icons, launcher search, and the built-in calculator.

![Pearl panels demo: control center, calendar, notifications, media controls, tray menus, and clipboard history](docs/pearl-panels-demo.gif)

*The panels:* control center, calendar, notification toasts and history, MPRIS media controls, tray menus, and clipboard history.

![Pearl settings demo: Pearl Settings, live light and dark themes, Aqueous settings, and workspace overview](docs/pearl-settings-demo.gif)

*The settings:* Pearl Settings, live light/dark theming, Aqueous settings, and the workspace overview.

All three demos use the default devario-os Seafoam Labs wallpaper with Pearl's
wallpaper-derived Material palette.

## What you get

- **A full desktop.** A live bar with configurable groups (horizontal bars wrap, vertical bars scroll), a dock with opening animations, floating bar islands, workspace indicators, a launcher with app search, a calculator and optional local semantic search, a calendar, and a compact control center.
- **The session services you'd expect.** Notifications with history and Do Not Disturb, tray icons with real menus, MPRIS media controls, Wi-Fi and Bluetooth with proper connection/pairing flows, audio devices and streams, battery, brightness and power profiles. Power-off and restart always ask first.
- **Clipboard history and screenshots.** Private clipboard history plus native output/region capture with save-or-copy controls.
- **Locking and logging in.** A native GTK/PAM lock screen, a real polkit agent, AC/battery idle policies, an optional greetd [greeter](docs/GREETER.md), and [fingerprint login](docs/FINGERPRINT_LOGIN.md) with password fallback.
- **Theming, everywhere.** Dynamic Material palettes from your wallpaper (or just three colors you pick), community theme repositories, native GTK themes, opt-in [Qt app theming](docs/QT_THEMING.md), per-application color profiles, and Night Light.
- **A real Settings app.** Pearl replaces the Aqueous settings frontend with schema-driven pages, typed editors, shortcut recording and display previews. Drafts survive crashes and external edits, and saves are atomic.
- **Plugins (experimental).** WebAssembly components written in C, Zig or Rust, with native widgets, companion overlays, and install/update/remove without restarting the shell. See the [plugin guide](docs/PLUGIN_DEVELOPMENT.md).
- **Three bundled apps.** [Phyto](subprojects/phyto/README.md) (file manager), [Dome](subprojects/dome/README.md) (system monitor) and [Coral](subprojects/coral/README.md) (text editor). Each one also runs standalone, outside Pearl.

Everything is scriptable through the session-scoped `pearlctl` CLI.

## Opening Settings

Launch **Pearl Settings** from the launcher, pin it to the dock, or run:

```sh
pearl-settings
pearlctl settings show --page appearance
pearlctl aqueous show --section displays
```

It's a normal window with one instance per Aqueous session — launching it again just focuses the existing window and jumps to the page you asked for. Pearl needs to be running to edit anything; if it isn't, you'll get an unavailable-session window with a Retry button rather than a second shell.

Device controls apply immediately. **Apply & save** commits your Pearl preference draft; Aqueous settings have their own explicit Apply and display-preview flow. Closed-window drafts are kept, and if the backend disappears you get a local copy to recover from — nothing is replayed behind your back. Details in [Preferences](docs/PREFERENCES.md) and [Aqueous Settings](docs/AQUEOUS_SETTINGS.md).

## Building from source

You'll need exactly Zig 0.17.1 plus the usual GTK4/Wayland development headers — see the [development guide](docs/DEVELOPMENT.md) for the full list.

```sh
ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build -Doptimize=safe
ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build test -Doptimize=safe
```

Want to poke at the component gallery without leaving your current desktop? Run it in a nested window:

```sh
ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" zig build gallery -Doptimize=safe -Ddev-backend=nested
```

[TESTING.md](docs/TESTING.md) covers fixtures, suites and CI; [COMPATIBILITY.md](docs/COMPATIBILITY.md) lists verified dependencies and known gaps.

## Documentation

### Everyday use

- [Live desktop](docs/DESKTOP.md) — bar, launcher, calculator, calendar, control center, desktop icons.
- [Dock and islands](docs/DOCK_ISLANDS.md) — pins, custom launchers, floating bar islands.
- [Notifications, tray and media](docs/SESSION_SERVICES.md)
- [Network and Bluetooth](docs/CONNECTIVITY.md)
- [Audio and power](docs/SERVICES.md)
- [Clipboard and screenshots](docs/CLIPBOARD_CAPTURE.md)
- [Session security and the lock screen](docs/SESSION_SECURITY.md), plus [lock screen details](docs/LOCK_SCREEN.md).
- [Greeter](docs/GREETER.md) and [fingerprint login](docs/FINGERPRINT_LOGIN.md)
- [Logging and support diagnostics](docs/LOGGING.md) — where logs go, verbosity flags, and `pearlctl report`.
- [Translations](translations/README.md) — language packs and how to contribute. German is partial; English is the fallback.

### Making it yours

- [Preferences, wallpaper and themes](docs/PREFERENCES.md), including [launcher button icons](docs/PREFERENCES.md#launcher-button-icon).
- [Community themes](docs/CUSTOM_THEMES.md) — start with the [step-by-step creation guide](docs/CREATE_COMMUNITY_THEME.md), or [create a theme from three colors](docs/THEME_CREATION_TUTORIAL.md). Publishing a repository: [THEME_REPOSITORIES.md](docs/THEME_REPOSITORIES.md).
- [Application color profiles](docs/CUSTOM_THEMES.md#application-management-and-recovery) and the [base Material defaults](docs/BASE_MATERIAL_PROFILES.md).
- [Night Light](docs/NIGHT_LIGHT.md)
- [Qt application theming](docs/QT_THEMING.md)
- [Plugins](docs/PLUGINS.md) and the [plugin development guide](docs/PLUGIN_DEVELOPMENT.md).
- [Semantic search](docs/SEMANTIC_SEARCH_IMPLEMENTATION_PLAN.md) — opt-in, local EmbeddingGemma 2 model, your folders only. [Idle reindexing](docs/SEMANTIC_IDLE_REINDEX_PLAN.md) keeps it fresh without hogging the machine.

### Under the hood

- [Implementation plan](docs/IMPLEMENTATION_PLAN.md) — scope, visual design, architecture, integration contracts and risks.
- [Development guide](docs/DEVELOPMENT.md) and [running tests](docs/TESTING.md).
- [Aqueous model](docs/AQUEOUS_MODEL.md) and [adapter](docs/AQUEOUS_ADAPTER.md) — decoding, atomic state, connections and recovery.
- [Surfaces and CLI](docs/SURFACES.md) — output identity, reservations, popups, blur, `pearlctl`.
- [Components](docs/COMPONENTS.md) — the gallery and its keyboard behavior.
- [Generated bindings](bindings/README.md) — layer-shell/session-lock in pure Zig, no C bridge.
- [Shell-drawn decorations](docs/DECORATIONS.md)
- [Aqueous settings coverage](docs/AQUEOUS_SETTINGS.md): [field inventory](docs/AQUEOUS_FIELD_INVENTORY.md) and [capability coverage](docs/AQUEOUS_CAPABILITY_COVERAGE.md).
- [Release and packaging](docs/RELEASE.md), [DMS migration / switch-back](docs/MIGRATION.md).
- [Application repository migration plan](docs/APP_REPO_MIGRATION_PLAN.md) — moving Phyto, Dome and Coral into their own repositories built on libpearl.
- [Progress](docs/PROGRESS.md) and the [development specification](docs/TASKS.md).

Most features also have an implementation plan, design mockups and validation captures next to their docs — browse `docs/` and `artifacts/` if you want the full story, including the [Aqueous 0.8.2 integration evidence](artifacts/aqueous-082/README.md) and the DMS visual comparisons.
