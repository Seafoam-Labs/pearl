# libpearl extraction plan

Status: extraction complete through shim cleanup; the remaining work is release
pins/packaging and optional refinements (see Progress and Remaining below).
The **libpearl** repository lives at `~/Projects/libpearl`
(`github.com/Seafoam-Labs/libpearl`), a sibling workspace root. Pearl consumes it
via a path dependency (`../libpearl`).

This plan extracts Pearl's theming engine and widget system into a reusable
library, **libpearl**, in the same spirit as libadwaita: a stylesheet, a style
manager, a component set, an appearance client and a packaged demo, consumable
by applications that are not the Pearl shell.

## Progress (implemented and validated)

Validation environment: Zig 0.17.1, GTK4 4.24.1, GLib 2.91.0; the pinned Aqueous
test prefix `.cache/aqueous-zig17-e32ab7f` is built (symlinked to `.cache/aqueous`),
so headless session suites run.

- **Phase 0 — done.** `libpearl/` scaffold (`build.zig`, `build.zig.zon`,
  `.zigversion`, `src/root.zig`) exposing module `libpearl`; Pearl
  `build.zig.zon` path dependency + `createModule` injects the `libpearl` import
  into every module.
- **Phase 1 — done.** Pure core moved to `libpearl/src/theme/` (theme, style,
  palette_model, palette_resolver, render_data, package_model, terminal_colors,
  asset_model, progress) + `material/palette.json`; `hex`/`boundedJson` absorbed
  into `libpearl/src/util.zig`; the preferences↔theme cycle is broken (core no
  longer imports shell config). Pearl files are re-export shims.
  Green: `zig build test` (both repos), full `zig build`, `test-theme-assets`,
  `test-matugen`.
- **Phase 2 (widgets) — done.** Generic constructors moved to
  `libpearl/src/widgets.zig` (GTK linked); the two RTL/i18n-coupled helpers
  (`backIcon`/`forwardIcon`) stay shell-side pending the Phase 3 i18n move.
  Pearl `widgets.zig` is a re-export shim. Green: both repos' tests, full build,
  and the headless `test-components` gallery suite (pixel/behavior baseline).
- **Phase 2 (bundle + resource path) — done.** libpearl compiles and embeds its
  own GResource bundle under **`/org/libpearl`** containing the base stylesheet
  (`style.css`, moved verbatim) and the full 82-icon symbolic set. `pearl.init()`
  registers the bundle (idempotent). Pearl's runtime readers
  (`config/service.zig`, `core/application.zig`) now look up
  `/org/libpearl/style.css`; the five icon registrations use
  `/org/libpearl/icons`; `init()` is called in shell, settings, greeter and lock.
  The five build-time embeds (`greeter_style`, `lock_style`, `settings_base_style`)
  repoint to `libpearl.path("resources/style.css")`; Pearl's `style.css`/`icons`
  source removed. Green: full build, pure tests, `test-components`, and
  `test-settings-appearance` (9 checks incl. event-driven theme refresh).
  Note: `test-preferences`/`test-settings-appearance` abort at the *file chooser*
  step due to a pre-existing private-session GVFS `UDisks2VolumeMonitor` warning
  under `G_DEBUG=fatal-warnings` — unrelated to the extraction (appearance and
  theme-refresh checks pass before it).

- **Phase 3 (appearance contract + subprojects) — partial, done.** The committed
  `Snapshot` moved to `libpearl/src/appearance.zig`; generic strict-JSON wire
  helpers (`read`/`field`/`decimal`/`clone`) extracted to `libpearl/src/wire.zig`
  (the Aqueous `entities.zig` decoder stays untouched); a minimal `selection`
  enum contract (`Mode`/`Variant`/`Density`) added and `preferences.Theme.mode`,
  `Theme.variant`, `Preferences.density` repointed to it so the wire format is
  identical. `settings/appearance.zig` is a shim. **All three subprojects**
  (Phyto/Dome/Coral) now depend on libpearl (path dep + `createModule` injection;
  gobject dependency options standardized to avoid duplicate-module collisions).
  Green: both repos' tests, full build, all subproject builds + phyto tests,
  `test-settings-appearance` (9 checks incl. theme refresh).

- **Phase 6 (demo) — done.** `libpearl-demo` (`libpearl/src/demo.zig`) is a
  standalone GTK4 application consuming **only** libpearl (widgets + scoped
  stylesheet + icons + `init()`), with no Pearl shell or Aqueous dependency. It
  builds, installs a desktop entry, and renders headless in a private Aqueous
  session (compositor rect draws, no GTK errors) — proving standalone
  consumability, the library's core goal.

- **Phase 2 (Style manager API) — done.** `pearl.Style`
  (`libpearl/src/style_manager.zig`) owns the component provider at the
  documented priority (601) and the root scope contract (`apply`, `refresh`,
  `setPalette`, `deinit`). The demo now uses it instead of ad-hoc provider
  setup; validated headless. The 12+ shell surface migrations remain.

- **Phase 2 (surface scoping) — done.** All 14 `pearl-root` sites migrated to
  `libpearl.scope(widget, classes)` (shell, settings window/palette-editor/
  themes-view, greeter/lock via the shell graph, agent, capture, chooser,
  bar/dock/panels/manager, bar-autohide, window-menu, wallpaper-crop, plugin
  overlay, palette-preview). The helper centralizes the root convention; the
  component provider stays display-wide under the appearance authority
  (`service.zig`), so live appearance is unchanged. The chooser module gained
  the `libpearl` import via its host. Green: full build, pure tests,
  `test-components`, `test-settings-appearance` (9 checks), subproject builds.

- **Phases 4–5 (integrations module) — partial, done.** `libpearl-integrations`
  module created (imports core; GIO/GLib + translate-c pinned headers for
  libc/png/archive/curl). Moved: `qt`, `matugen_profiles`, `io`, `publication`,
  `application_adapters`, `package`, `assets`, `archive_writer`, `snapshots`,
  `material` (+24 profile data dirs), `generator` (signature narrowed to
  `selection.Theme`; 5 callers updated), and the gated cluster `install`,
  `catalog`, `palette_file`, `github`, `repository`, `resolve`, `publishing`.
  **Prerequisites done:** full `Theme` selection contract +
  `Scheme`/`matugenScheme` moved to `libpearl.selection` (preferences
  re-exports); `safe_text` moved to core. **Per-artifact `test_hooks`
  propagation done:** libpearl exposes `test-hooks`/`community-theme-repository`
  options; Pearl builds prod (`false`) and test (`true`) dependency instances
  and `createModule` selects per artifact via a flag set at each instrumented
  block. `log_events` scan roots include `../libpearl/src`. Green: both repos'
  tests, full build, `test-theme-assets`, `test-matugen`, and the instrumented
  `test-theme-publishing`/`test-theme-packages`/`test-theme-github` (proving
  `test_hooks=true` reaches the library: crash-recovery + GitHub fixtures work).
- **Package restructure — done.** The engine is now a **separate `pearl-themes`
  package** (`libpearl/themes/`, own `build.zig.zon`, depends on libpearl), not a
  module inside libpearl. **libpearl is now the pure presentation library**
  (widgets, stylesheet, `Style`, `Snapshot`, contracts; GTK-only deps — no
  curl/archive/png/translate-c). pearl-themes holds the 22 engine files +
  translate-c infra + `test_hooks`. Pearl depends on both (prod/test pearl-themes
  instances); the subprojects depend on both (their appearance client uses
  `assets.Provider` for image blobs). All shims import `pearl-themes`. Green:
  libpearl + pearl-themes + Pearl builds/tests, all subproject builds, and the
  instrumented theme suites. Note: a pure external app using only widgets/style
  needs just libpearl; the shell-following appearance client pulls pearl-themes
  for image assets.
- **Phase 6 (docs/demo/packaging) — partial, done.** Library docs written:
  `libpearl/README.md`, `themes/README.md` (pearl-themes), `i18n/README.md`
  (libpearl-i18n); Pearl `docs/LIBPEARL.md` + `COMPONENTS.md` ownership updated.
  Demo gained an AppStream metainfo + icon (installed). `scripts/release-source.py`
  now **bundles the sibling libpearl** (libpearl/pearl-themes/libpearl-i18n) into
  the source archive so path deps resolve in the local recipe (verified). Green:
  Pearl build/tests. **Remaining Phase 6:** published-tag URL+hash pins (blocked
  on releasing the packages to a remote) and distro PKGBUILD/CI fetching of the
  published packages.
- **Shim cleanup — done.** All 40 migration re-export shims removed
  (`src/theme/*` engine files, `config/io.zig`, `diagnostics/safe_text.zig`,
  `ui/components/widgets.zig`, `settings/appearance.zig`,
  `i18n/{catalog,format,locale,plural}.zig`); 345 imports across 124 files
  rewritten to resolved library paths. `backIcon`/`forwardIcon` moved into
  `libpearl.widgets` as `backIcon(rtl)`/`forwardIcon(rtl)` (callers pass
  `i18n.rtl()`), keeping the library free of shell i18n. The duplicated base
  Material data tree (`src/theme/material/`, byte-identical to the engine's
  embedded copy) removed: Pearl installs `share/pearl/material` from
  `pearl_themes.path("src/material")`, and `generate-material-palette.py` /
  `test_base_material_profiles.py` read/write the library copy.
  `material_test_main.zig` projects `Preferences` into `theme_provider.Input`
  like the production caller. The one-shot `scripts/cleanup-shims.py` deleted.
  Green: Pearl build + tests, libpearl / pearl-themes / libpearl-i18n tests, all
  subproject tests, translations tests, `test-components`, `test-matugen`,
  `test-theme-assets`, `test-theme-publishing`, `test-theme-packages`,
  `test-theme-github`, `test-settings-appearance` (9 checks),
  `test-base-material-profiles` (13 checks) and 14 extra unit steps
  (capture-picker, file-chooser-state, file-previews, greeter-unit, agent,
  bindings, notification-filters, bar-clock, night-light-clock, catalog-watch,
  steam-library, accounts, emoji-state, plugin-unit).
  Pre-existing failures, unchanged by the extraction: the
  `test-preferences`/`test-settings-appearance` file-chooser GVFS abort and the
  `test-master-ui` rules-editor a11y assertion (documented earlier);
  `test-base-material-session` times out expanding the per-application group
  disclosures — reproduced identically on pre-extraction `origin/main`
  (95c1fc5e) in a detached worktree, so it is a stale test-helper/layout issue,
  not a regression.
- **Release pinning + independent install — done.** The libpearl repository is
  published (`github.com/Seafoam-Labs/libpearl`, GPL-3.0). The three packages
  nest in one repository tarball, so zon url deps cannot address them
  individually; the release contract therefore uses **multiple pinned
  sources**: `packaging/release.json` records `libpearl_revision/url/sha256`
  (published commit tarball), the stable recipes (arch, Devario/pearl) and both
  lang recipes carry it as a second source marked `# libpearl-pin`, and
  `prepare()` places it as the `libpearl` sibling the path deps resolve
  against. `-git` recipes track libpearl master as a git sibling.
  `release-source.py --pinned` reproduces the contract offline via
  `git archive` at the pinned revision (separate tarball + checksummed
  two-source recipe); default mode still bundles the worktree sibling and
  drops the pin. libpearl gained `packaging/PKGBUILD` (demo install + source
  trees under `/usr/share/zig/libpearl`) so it installs independently, and
  `.github/workflows/{ci,pr}.yml` (tag gate + PR validation sharing one
  reusable job). Pearl CI and the translations workflow clone the libpearl
  sibling for path deps. `launch_aqueous_pearl.sh` gained `LIBPEARL_DIR`
  preflight and a staleness watch over the sibling so local dev builds
  invalidate on library edits. Green: `test-release-tools` (9 checks incl.
  pinned-mode determinism), a pinned-layout build (pearl + phyto +
  translations test/check from the extracted archives), working-tree
  build/tests, and `bash -n` on every touched recipe and the launch script.
- **libpearl as packaged dependency — done (supersedes the second-source
  pin).** Pearl recipes no longer fetch or build libpearl: all six declare
  `libpearl>=0.1.0` in `makedepends` (Shelly installs it), and `prepare()`
  links `${LIBPEARL_PREFIX:-/usr/share/zig/libpearl}` as the `libpearl`
  sibling the path deps resolve against. `-git` recipes are satisfied by
  `libpearl-git` (`provides`/`conflicts`), added beside the stable recipe in
  `libpearl/packaging/Devario/{libpearl,libpearl-git}` (single Devario family;
  the Arch and Devario recipes would be identical for this library). `release-source.py` drops the bundle
  and the `--pinned` export (pearl-only archive); `release.json` keeps
  revision/url/sha256 as provenance for the libpearl package's own pin.
  Green: `test-release-tools` (8 checks), a dependency-layout build (pearl +
  phyto + translations test/check against a symlinked installed prefix),
  recipe `bash -n`, working-tree build/tests.
- **Live dev-session validation — user-confirmed.** `launch_aqueous_pearl.sh`
  selected/built the working-tree shell with libpearl compiled in and ran it
  in a nested session; startup log normal. The staleness trigger fired on
  recipe/CI edits but the install was a cached no-op (identical artifacts),
  confirming the watch and shared-cache behavior. Dev-mode contract validated
  beyond the headless suites.
- **Nightly prerelease system — done.** The rolling variant is
  `libpearl-nightly` (renamed from `libpearl-git`): source pinned to
  `#tag=nightly`, same `provides`/`conflicts`, so pearl-git's makedepends
  resolve against the prerelease. `.github/workflows/nightly.yml` runs on
  `schedule` (cron `0 6 * * *`) plus dispatch: reuses ci.yml's build+test job
  via `workflow_call`, then — only when HEAD differs from the current nightly
  tag — force-moves the `nightly` tag and creates/refreshes a GitHub
  **prerelease** via `gh`. The `v*` tag gate is unaffected (nightly does not
  match). Caveats: cron fires only on the default branch, is disabled after
  60 days of repository inactivity, and can lag under load.

### Remaining (staged follow-up)

- **Phase 2 (refinement):** the component/shell *split within* the library
  sheet (currently moves verbatim, so cascade order and pixels are unchanged);
  optional adoption of `pearl.Style`'s standalone provider by app-local surfaces.
- **Phase 3 (rest):** the shell appearance client/subscription/observer stay
  in **Pearl** (they handle the shell); optionally add a pure
  `Style.applySnapshot` helper so Pearl's observer delegates rendering.
  i18n primitives extracted to a **dependency-free `libpearl-i18n` package**
  (`libpearl/i18n/`, pure std, no GTK): `catalog`/`format`/`locale`/`plural`.
  Pearl's i18n helper files were removed with the shim cleanup; the `pearl_i18n` module, the **GTK-free
  translations build**, and the subprojects all depend on libpearl-i18n. This
  respects the translations build's no-GTK constraint. Green: libpearl-i18n +
  translations + Pearl + subproject builds/tests. The runtime orchestration +
  `aqueous_fields` + `region` (libc) stay in Pearl. **Caveat:** the translations
  `source` archive (independent release) must now also bundle libpearl-i18n.
  Optional standalone Settings-portal source for non-shell apps.
- **Phases 4–5 (engine extraction) — complete.** `application_profiles`
  (narrowed to `Input{theme, matugen, wallpaper_path}`; callers project
  Preferences) and `vscode_theme` moved to pearl-themes; the Seafoam profile
  fixtures + matugen fixture copied for its tests. **`commands`, `jobs`,
  `palette_commands` stay in Pearl** — they are shell orchestration
  (`parseRecovering`/preferences-file reading, request dispatch, session-owned
  async jobs), which the boundary keeps shell-side. All desktop-generic engine
  code now lives in pearl-themes. Green: libpearl + pearl-themes + Pearl
  builds/tests, subproject builds, `test-matugen`, `test-theme-publishing`.
- **Phase 6 (rest):** libpearl package + URL+hash release pin, CI/PKGBUILD
  source fetching.

## Goal

Today the theming engine (`src/theme/`), the widget constructors
(`src/ui/components/widgets.zig`), the component stylesheet
(`resources/style.css`) and the read-only appearance client
(`src/appearance_client.zig`) live inside the shell source tree. The bundled
applications (Phyto, Dome, Coral) already consume them through relative-path
imports (`../../src/appearance_client.zig`, `../../src/i18n/runtime.zig`, …),
and every Pearl surface (shell, Settings, greeter, lock, agent, portal,
chooser, capture picker) re-implements root scoping and CSS provider setup.

libpearl makes that boundary explicit and reusable:

- One library owns palettes, style tokens, the component stylesheet, the
  symbolic icon set, widget constructors, dark/light/custom scoping, density,
  reduced motion, and live appearance updates.
- The shell and every companion application depend on it as a normal Zig
  package instead of reaching into `src/`.
- Theme packages, CSS class names, `--pearl-*` variables and the appearance
  wire format stay compatible; nothing about the user-visible design changes.

### What libpearl is not

- Not a C shared library and not a GObject-introspected library, at least
  initially. Every current consumer is Zig (shell binaries, Phyto/Dome/Coral);
  the WASM plugin contract (`plugins/wit/plugin.wit`) renders host-side and
  needs no Pearl C ABI; Aqueous consumes Pearl only as a process. A C ABI /
  pkg-config layer can be added later if a non-Zig consumer appears, but it is
  not required by this extraction.
- Not a move of shell functionality. Bar/dock/panels, greeter/lock screens,
  the Settings server/editor, Aqueous session identity, wallpaper surface
  semantics, the privileged greeter sync and the plugin host stay in the shell.

## Resolved decisions

| # | Question | Decision |
| --- | --- | --- |
| 1 | Repository layout | **Separate repository from day one** at `~/Projects/libpearl`, added to the workspace as a sibling root. Consumers use a path dependency during migration and a URL+hash pin for release. |
| 2 | Naming | Resource prefix **`/org/libpearl`**; i18n domain **`libpearl`**. CSS classes and `--pearl-*` variables keep their existing names for compatibility. |
| 3 | Tier granularity | **Two modules**: `libpearl` (core) and `libpearl-integrations` (theme packages + application profiles merged). |
| 4 | Widget API | **Constructor functions** returning floating GTK widgets (the existing Pearl idiom). GObject-subclassed types are deferred and forward-compatible. |
| 5 | Demo | **Packaged `libpearl-demo` binary** (the adwaita-demo analogue), shipped by the libpearl package with a desktop entry, icon and metainfo. |

## Current state (inventory)

### Theming — `src/theme/` (36 files, ~5,600 lines)

| Group | Files | Library disposition |
| --- | --- | --- |
| Pure palette/style core (~1,200 lines, no GTK) | `theme.zig` (13-role `Palette`, dark/light defaults, `scopedCss`/`cssPalettes`/`cssVar`, matugen projection, WCAG `validate`), `style.zig` (`Tokens`, `tokenCss`, bounded component CSS grammar), `palette_model.zig`, `palette_resolver.zig`, `render_data.zig`, `package_model.zig`, `terminal_colors.zig`, `material.zig` (base palette), `asset_model.zig`, `progress.zig` | `libpearl` core |
| Package machinery (~2,450 lines, GIO/GLib) | `package.zig`, `catalog.zig`, `discovery.zig`, `install.zig`, `assets.zig` (libpng), `asset_store.zig`, `snapshots.zig`, `resolve.zig`, `github.zig`, `jobs.zig`, `commands.zig`, `publication.zig`, palette authoring file ops (`palette_file`, `palette_commands`, `palette_runtime`, `publishing`, `archive_writer`, `repository`) | `libpearl-integrations` |
| Application adapters (~1,300 lines) | `generator.zig` (matugen subprocess), `theme_provider.zig`, `matugen_profiles.zig`, `application_adapters.zig`, `application_profiles.zig`, `qt.zig` (pure policy), `vscode_theme.zig`, `material/` application-profile data | `libpearl-integrations` |
| Authoring preview | `palette_preview.zig` (only GTK-bound theme file) | stays shell-side (Settings authoring window) or moves to the demo |

Coupling to break:

- Theme files import `../config/preferences.zig` only for `hex` (~5 lines),
  `boundedJson` (~22 lines) and the `Theme`/`Wallpaper`/`Preferences` types.
  `preferences.zig` (896 lines) is shell-coupled and cannot move; it also
  imports `theme/qt.zig`, `theme/matugen_profiles.zig` and
  `theme/package_model.zig`, so the dependency is **circular** today.
- `config/io.zig` (93 lines, GIO-bound) is the shared async/file helper used by
  the integrations tier; it moves with that tier.
- `style.zig` compiles theme-asset URLs to
  `resource:///org/aqueous/Pearl/theme-assets/{digest}.png`; the resource
  prefix becomes a parameter (shell keeps its value as the default).
- `material.zig` embeds both the base `palette.json` (core) and the 24
  application-profile directories (integrations); it splits accordingly.
  `palette_resolver.zig` embeds `material/palette.json` directly and stays core.

### Widgets and styles

- `src/ui/components/widgets.zig` (351 lines): generic floating-widget
  constructors — `card`, `tile`, `pill`, `menuItem`, `section`, `slider`,
  `status`, `disclosure`/`expander` (incl. the GTK arrow workaround),
  `formRow`/`formLine`, `disclosureStack`, `clamp` (an AdwClamp analogue via
  `GtkCustomLayout`), `flow`/`actionFlow`, `icon`/`iconButton`, `label`,
  `name` (a11y). Shell-coupled helpers: `backIcon`/`forwardIcon` (RTL icon
  names), `volumeSymbol`, `listSetup`/`listBind` (executable icon).
- Shell-specific components stay: `launcher_icon.zig`, `layout_diagram.zig`
  (Aqueous tiling layouts), `network.zig`; `ui/gallery.zig` is the demo seed.
- Duplication to eliminate: `addCssClass("pearl-root")` in 12+ sites; every
  surface creates its own `gtk.CssProvider` at ad-hoc priorities
  (599/600/601/602/603/APPLICATION); `settings-card` built inline in ~10
  Settings views; the `Section` + radio-flow pattern duplicated between
  `settings/assistant_layout.zig` and `settings/preferences_view.zig`;
  `files/chooser.zig` and `capture/picker.zig` bypass `widgets.zig` entirely.
- Stylesheets: `style.css` (378 lines) mixes component rules
  (`pearl-card/-tile/-pill/-menu-item/-row/-state/-icon/-secondary`, base
  controls, `pearl-compact/-reduced-motion`) with shell layout
  (`pearl-shell`, bar/islands/dock/launcher/calendar/control-center/desktop/
  task/tray, greeter/lock frost). `settings.css` (109) and
  `settings-layout.css` (368) are Settings chrome; `gtk-theme.css` (127) is the
  native-GTK-mode mirror; `portal.css` (14), `agent.css` (15),
  `capture-picker.css` (5) are per-binary embedded subsets.
- Scope contract: `.pearl-root.$scope` with `pearl-dark`/`pearl-light`/
  `pearl-custom`; modifiers `pearl-compact`, `pearl-large`,
  `pearl-reduced-motion`; surface classes `pearl-shell`, `pearl-greeter`,
  `pearl-lock`, `pearl-agent`, …
- Icons: 82 `pearl-*-symbolic.svg` in `resources/icons/scalable/actions/`,
  registered via `GtkIconTheme.addResourcePath`; no `index.theme`. Mostly
  generic names; a few shell-specific ones (`window-switcher`, `scheduler`,
  `power-profile-*`, `desktop`).
- Resources are compiled into `/org/aqueous/Pearl` (`pearl.gresource.xml`) and
  embedded per binary; several sheets are also embedded as anonymous imports
  (`greeter_style`, `lock_style`, `settings_base_style`, `portal_style`,
  `agent_style`).

### Appearance runtime

- Authority: `config/service.zig` `Job` pipeline — `prepareAppearance`
  (L662–794) resolves the palette (static / package / local / matugen via
  `generator.zig`), assembles scoped CSS from GResource sheets + tokens +
  custom CSS + font + wallpaper, `validateProviders` (L1178–1196) swaps
  `CssProvider`s (custom 601, native 599), then notifies.
- Clients: `settings/appearance.zig` `Snapshot` (57 lines: revision, mode,
  variant, gtk_name, font, font_size, density, reduced_motion, 13-role palette,
  style_tokens, style_css, images) over the two-hop Unix-socket protocol
  (`settings/client.zig` + `settings/identity.zig` Aqueous session check);
  `ui/appearance_subscription.zig` (dedupe + reconnect) and
  `ui/appearance_observer.zig` (client-side CSS rebuild). The subscription
  hardcodes the Aqueous hop (`AQUEOUS_SOCKET`, `identity.zig`,
  `cli/protocol.zig displayPath`).
- Other channels: lock reads `config/published_appearance.zig`
  (`$XDG_RUNTIME_DIR/pearl/appearance.json`) then runs its own Service; agent
  receives palettes over its socketpair; greeter receives a privileged push
  (`settings/greeter_sync.zig`, polkit) — all stay shell-side.
- `src/appearance_client.zig` is the existing façade: `Subscription`,
  `Snapshot`, `theme`, `style`, `diagnostics`. Phyto, Dome and Coral import it
  by relative path, alongside `i18n/runtime.zig`, `core/logging.zig`,
  `diagnostics_bridge.zig`, `files/preview` and `files/chooser`.

### Build, i18n, packaging

- `build.zig createModule` injects `i18n` and `pearl_version` into **every**
  module; `gtkModule` links the full shell stack (layer-shell before gtk4 for
  interposition, polkit, pulse); `greeterModule` is the minimal-stack precedent
  the library follows.
- i18n: custom `.mo` runtime (`src/i18n/runtime.zig`) with a hardcoded domain
  whitelist (L8: `pearl, pearl-greeter, pearl-lock, pearl-files, pearl-agent,
  phyto, dome, coral`) and Aqueous coupling (`aqueous_fields.zig` imported at
  L300/L310). Language packs live under `share/pearl/language-packs/`.
- `pearl_ffi` (`bindings/c`) is a translate-c header injector (libc, curl,
  archive, png, xml), not an export library; the integrations tier needs these
  pinned headers.
- Packaging (arch, arch-git, Devario) has no library/devel/pkg-config concept;
  CSS/icons are embedded, `share/pearl/material` and matugen profiles are
  installed as data. The `-git` variants rename binaries and `share/pearl`.
- Tests: pure theme tests in `src/tests.zig`; `theme_native_tests.zig`
  (`test-matugen`, `test-theme-discovery`, `test-base-material-profiles`),
  `theme_assets_tests.zig`, ~18 Python theme/appearance suites, gallery
  coverage via `test-components`.

## Target architecture

### Location and distribution

**Separate repository** `~/Projects/libpearl` (`github.com/Seafoam-Labs/libpearl`),
a sibling project root in the workspace alongside `pearl` and `Aqueous`. It is
self-contained: own `build.zig`, `build.zig.zon`, `.zigversion` (0.17.1),
fingerprint, version (starting 0.1.0), README, docs and tests. It pins the same
Ghostty `gobject` bindings tarball as the shell so GTK types are interchangeable
across the boundary.

Consumption:

- **During migration — path dependency.** Pearl adds
  `.libpearl = .{ .path = "../libpearl" }`; the bundled subprojects add
  `.libpearl = .{ .path = "../../../libpearl" }` (they live at
  `pearl/subprojects/<app>`). Both repos sit in the same workspace, so edits in
  libpearl are picked up immediately by Pearl builds and cross-repo changes stay
  atomic. CI clones libpearl at a pinned ref alongside pearl before building.
- **At release (Phase 6) — URL+hash pin.** Consumers switch to
  `.url = "https://github.com/Seafoam-Labs/libpearl/archive/refs/tags/vX.Y.Z.tar.gz"`
  with a `.hash`, giving reproducible builds without a sibling checkout.
  Packaging fetches the libpearl source tarball the same way.

The separate-repo choice means CI workflows and PKGBUILDs must fetch libpearl
sources (a new coordination cost the in-repo option avoided); this is tracked in
Risks and handled in Phase 0 (CI) and Phase 6 (packaging).

### Modules (two)

| Module | Contents | System deps |
| --- | --- | --- |
| `libpearl` (core) | `theme` (palette, tokens, CSS engine, base material palette), `widgets`, `Style` manager, `init`, resource bundle + icons, `appearance` (Snapshot data contract + pure `Style` rendering; **no** shell client/subscription/IPC), `util` (`hex`, `boundedJson`, safe text), i18n runtime | gtk4/gdk4/gio2/glib2/gobject2 + libc; **no** layer-shell, polkit, pulse, wayland, curl, archive, png |
| `libpearl-integrations` | theme package machinery (catalog/discovery/install/assets/asset_store/snapshots/resolve/github/repository/jobs/commands/publication/palette authoring file ops, `io` helper) **and** application profiles (matugen generator, `theme_provider`, `matugen_profiles`, `application_adapters`, `application_profiles`, `qt` policy, `vscode_theme`, material application-profile data) | core + gio/glib + pinned libarchive/libpng/libcurl headers + GIO subprocess |

Dependency direction is a clean DAG: `libpearl ← libpearl-integrations`.
Plain GTK applications (Phyto/Dome/Coral, greeter, lock, agent, portal,
chooser, capture) link only `libpearl`; the shell, Settings and the themes tool
link both. The library provides its own minimal `gtkModule`-style helper
mirroring `greeterModule` and must never force `gtk4-layer-shell` linkage or
interposition order on consumers.

**Image-asset seam (resolved by the two-module split):** the appearance
Snapshot carries image blobs, but PNG validation and GResource registration
(`assets.zig`) need libpng and therefore live in `libpearl-integrations`. The
core appearance client handles palette/CSS/tokens and accepts an **injected
asset provider** for images, keeping core libpng-free. `resolve.zig` (imports
`catalog.zig`) also lives in integrations; the pure `palette_resolver.zig`
stays core.

### Public API (constructor functions)

```zig
const pearl = @import("libpearl");          // module name: "libpearl"
// integrations, when needed:
const integrations = @import("libpearl-integrations");

// Once per process: register the library GResource bundle, icon path and
// translation domain. Idempotent.
pearl.init(.{});

// Style manager: owns the display's providers and the scope contract.
var style = pearl.Style.init(display);
style.apply(window);                 // adds pearl-root + active scope class
style.setVariant(.dark);             // or .light / .custom(palette)
style.setDensity(.compact);
style.setReducedMotion(true);
style.setFont("Inter", 14);

// Widgets: floating constructors, unchanged semantics.
const card = pearl.widgets.card();
pearl.widgets.formLine(card, title, description, control);
const clamped = pearl.widgets.clamp(720, body);

// Palette/CSS engine (unchanged names).
const sheet = try pearl.theme.scopedCss(a, template, "pearl-custom", palette);

// Live updates: source is injected, wire format unchanged.
var sub = try pearl.appearance.Subscription.start(.{
    .source = my_source, // shell provides the Aqueous implementation
}, onChanged);
```

**Widget API (decided): constructor functions returning floating GTK widgets.**
Widgets remain stock GTK types tagged with CSS classes; the "widget system" is
constructors + stylesheet + scope contract. CSS class names (`pearl-card`,
`pearl-tile`, `settings-card`, …) and `--pearl-*` variables are kept verbatim so
community theme packages and existing sheets keep working. Renaming
`settings-*` classes to `pearl-*` is a possible later cleanup, not part of this
extraction.

GObject-subclassed types are **deferred, not blocked**: the pinned bindings
support authoring GTypes in pure Zig (`gobject.ext.defineClass`, `implement`,
`defineBoxed` — verified), so a future `PearlCard`/`PearlClamp` GType with a CSS
element name and builder-file support is feasible without C glue. It is not
worth the per-widget extern-struct/class boilerplate and call-site churn while
every consumer is Zig and composes via constructors. The constructor API is
forward-compatible: a constructor can later return a registered subtype while
keeping its parent pointer return type (`*gtk.Box`), leaving `.as(gtk.Widget)`
call sites unchanged. Introspection (GIR/typelib) would still be separate work
and is only justified by a real non-Zig consumer.

### Resource bundle and icons

- Library-owned GResource bundle under **`/org/libpearl`** (decided): component
  stylesheet and library icon set. The shell keeps `/org/aqueous/Pearl` for
  shell sheets, UI files and shell-specific icons. `pearl.init` registers the
  bundle and `addResourcePath("/org/libpearl/icons")`.
- Split `resources/style.css` into `libpearl/resources/components.css`
  (component + base-control rules, `$scope` template) and a shell remainder
  (`pearl-shell`, bar/dock/launcher/etc.). Split `gtk-theme.css` the same way.
  `settings*.css`, `portal.css`, `agent.css`, `capture-picker.css` stay
  app-side; `portal.css`'s generic control subset can fold into the component
  sheet.
- Icons: move the generic `pearl-*-symbolic` set into the library bundle, keep
  names; shell-specific icons stay in the shell bundle. Both bundles may be
  registered simultaneously; names must not collide.
- `style.zig`'s theme-asset URL compilation takes the resource prefix as a
  parameter (shell passes `/org/aqueous/Pearl/theme-assets`), preserving
  existing package behavior.

### Style manager and provider contract

`pearl.Style` replaces the 12+ ad-hoc provider setups and documents the
priority contract currently implicit in the shell:

| Priority | Owner |
| --- | --- |
| 599 | native GTK theme provider (`loadNamed`) |
| 600 | blur / base providers (greeter, lock boot) |
| 601 | library palette/component provider (custom mode) |
| 602 | per-widget overrides (bar opacity/radius, surface specifics) |
| APPLICATION | app-local sheets (agent, capture) |

Surfaces keep their own 602+ overrides; the library owns everything below.
Migration is per-surface and pixel-verified (Phase 2).

### Appearance boundary — the shell stays in Pearl

libpearl does **not** handle the Pearl shell. It owns only the appearance
**data contract** (`Snapshot`) and **pure rendering** (`Style`,
`theme.scopedCss`). It has no IPC, no session discovery and no compositor
knowledge — exactly like libadwaita, which never talks to Mutter.

Everything that sources appearance from the shell stays in **Pearl**:
`settings/client.zig` (the Aqueous hello hop + `settings.sock`),
`settings/identity.zig` (the Wayland session cross-check),
`ui/appearance_subscription.zig`, `ui/appearance_observer.zig`,
`config/service.zig` (the write authority), `config/published_appearance.zig`
and the greeter sync. `src/appearance_client.zig` remains Pearl's shell
boundary for the subprojects; it re-exports libpearl's `Snapshot`/`theme`/
`style` alongside Pearl's own `Subscription`.

The flow is one-directional — Pearl fetches, libpearl renders:

```
Pearl shell client (hello hop, settings.sock, identity) -> Snapshot -> libpearl.Style
```

A pure `Style.applySnapshot(snapshot)` helper (variant/palette/tokens) lets
Pearl's observer delegate rendering without the library knowing where the
Snapshot came from. The Settings **server**, editor protocol, drafts and
greeter sync remain shell-side: the shell stays the write authority.

An optional standalone desktop source — the freedesktop Settings portal
(`org.freedesktop.appearance` color-scheme/accent-color, as libadwaita uses) —
is a **separate** libpearl feature for apps running outside Pearl. It is not
shell handling and imports no Pearl code.

### i18n

Move the generic `.mo` runtime (`runtime.zig`, `catalog.zig`, `locale.zig`,
`format.zig`, `region.zig`) into `libpearl` with an **extensible domain
registry** replacing the hardcoded whitelist. The library registers its own
domain **`libpearl`** (decided); consumers register theirs (`pearl`,
`pearl-greeter`, …, `phyto`, `dome`, `coral`) at init. The Aqueous field
catalog (`aqueous_fields.zig`, `aqueousField`/`aqueousOption`) stays in the
shell; the runtime's dependency on it is removed (those two functions move
shell-side). Language-pack manifest validation keeps working; the pack prefix
becomes a parameter (`share/pearl/language-packs` today). The shell's
`src/i18n/build.zig` becomes a thin wrapper that registers shell domains and
the generated field catalog. Translation extraction for library strings uses
the `libpearl` domain; `.pot` refresh stays bot-owned on `main` per AGENTS.md.

### Breaking the preferences cycle

- `hex` and `boundedJson` move to `libpearl.util` (they are std-only).
- The theme **selection** types (`Theme`, `Wallpaper`-as-color-source, font,
  density, reduced-motion fields) move to the library as plain data contracts;
  `config/preferences.zig` embeds them and keeps persistence, validation of
  shell fields and all desktop/services coupling. Direction becomes
  `preferences → libpearl`, never the reverse.
- `theme/qt.zig` and `theme/matugen_profiles.zig` contracts move to
  `libpearl-integrations`; preferences imports them from there.

## Migration phases

Each phase is independently mergeable, keeps the shell green, and ends with
the stated acceptance. Old import paths keep working through thin re-export
shims (explicit `pub const` aliases) until the final cleanup. Because libpearl
is a separate repo, each phase lands as coordinated commits in libpearl and
pearl (path dependency keeps them buildable together throughout).

### Phase 0 — repo scaffold and wiring

- In `~/Projects/libpearl`: `build.zig`, `build.zig.zon` (gobject pin,
  translate-c, pinned headers subset for integrations), `.zigversion`,
  fingerprint, version 0.1.0, README, `zig build test` step; expose the two
  modules `libpearl` and `libpearl-integrations` (empty at first).
- Add `.libpearl = .{ .path = "../libpearl" }` to pearl and
  `.path = "../../../libpearl"` to each subproject manifest; add the imports to
  the relevant build modules without moving code yet.
- Update pearl CI workflows to clone libpearl at a pinned ref alongside pearl.
- Acceptance: `zig build` (shell) and all three subproject builds pass with the
  dependency present but unused; libpearl `zig build test` runs (empty).

### Phase 1 — pure core

- Move into `libpearl`: `theme.zig`, `style.zig`, `palette_model.zig`,
  `palette_resolver.zig`, `render_data.zig`, `package_model.zig`,
  `terminal_colors.zig`, `asset_model.zig`, `progress.zig`, base
  `material/palette.json`; absorb `hex`/`boundedJson` and safe text
  (`diagnostics/safe_text.zig`) into `libpearl.util`.
- Parameterize the theme-asset resource prefix in `style.zig`.
- Move the pure theme tests (`tests.zig` entries for package_model,
  palette_resolver, style, qt-policy) into the libpearl test step; shell tests
  re-export through shims.
- Break the cycle: preferences imports selection types from the library.
- Acceptance: `zig build test` (shell + libpearl) green; `test-matugen`,
  `test-theme-assets`, `test-base-material-profiles` and the Python theme
  suites pass unchanged; no behavior change (pure move + shims).

### Phase 2 — widgets, stylesheet split, Style manager

- Move `widgets.zig` into `libpearl.widgets`; keep shell-coupled helpers
  (`volumeSymbol`, `listSetup/listBind`, executable-icon row) shell-side or
  parameterize the icon names. Add the missing shared constructors
  (`settingsCard()`, one `Section`/radio-flow helper) and adopt them in the
  ~10 Settings views and `assistant_layout`/`preferences_view`.
- Split `style.css`/`gtk-theme.css` into component vs shell sheets; build the
  `/org/libpearl` GResource bundle; split the icon set; implement `pearl.init`
  and `pearl.Style` with the documented priority contract.
- Migrate surfaces one at a time (core/application, settings/window, agent,
  capture, chooser, greeter, lock, bar/dock/panels via surfaces/manager) to
  `pearl.init` + `Style`, deleting their duplicated root/provider code.
  Chooser and capture adopt `libpearl.widgets` where it removes parallel code.
- Acceptance: pixel parity — capture the gallery, Settings (wide + narrow),
  greeter and lock before/after and diff (artifact convention:
  `artifacts/libpearl/`); `zig build gallery`, `test-components`,
  `test-master-ui`, greeter/lock suites green; provider priorities audited
  against the table above.

### Phase 3 — appearance client + subprojects + i18n

- The `Snapshot` data contract is in `libpearl.appearance` (done). The shell
  client/subscription/observer (`settings/client.zig`, `identity.zig`,
  `appearance_subscription.zig`, `appearance_observer.zig`,
  `published_appearance.zig`) **stay in Pearl** — they handle the shell.
  Optionally add a pure `Style.applySnapshot` helper to libpearl so Pearl's
  observer delegates rendering; `appearance_client.zig` stays Pearl's shell
  boundary re-exporting libpearl's `Snapshot`/`theme`/`style`.
- Move the i18n runtime with the extensible domain registry; shell wrapper
  keeps domains + aqueous fields; register the `libpearl` domain.
- Switch Phyto, Dome and Coral from `../../src/...` imports to the `libpearl`
  module (appearance, i18n, util; logging/diagnostics bridge and
  files/preview/chooser remain shared shell code for now — their extraction is
  explicitly out of scope).
- Acceptance: `test-appearance-share`, `test-settings-appearance`,
  `test-preferences`, `test-greeter-sync-ui`, lock first-frame behavior and
  all three subproject builds/tests green; a subproject runs with the shell
  absent (standalone fallback palettes) and follows live shell updates.

### Phase 4 — integrations: theme packages

- Move the package machinery + `config/io.zig` + palette authoring file ops
  into `libpearl-integrations`, with the pinned libarchive/libpng/libcurl
  header modules. `palette_preview.zig` stays shell-side (Settings authoring
  window) or moves to the demo.
- `config/service.zig` consumes the library for resolve/catalog/install/
  discovery; split the `shell_appearance` flag into "shell is authority"
  (stays) vs "run integrations" (library).
- Acceptance: `test-theme-packages`, `test-theme-github`,
  `test-theme-publishing`, `test-theme-discovery`, `test-custom-themes`,
  `test-matugen` green; theme install/recovery journals byte-compatible.

### Phase 5 — integrations: application profiles

- Move `generator.zig`, `theme_provider.zig`, `matugen_profiles.zig`,
  `application_adapters.zig`, `application_profiles.zig`, `qt.zig`,
  `vscode_theme.zig` and the 24 material profile directories into
  `libpearl-integrations`. `config/qt_integration.zig` (file writer/repair)
  stays shell-side initially.
- Acceptance: `test-base-material-profiles`, `test-profile-formats`,
  `test-qt-session`, `test-qt-theme`, `test-border-theme`,
  `test-wallpaper-profiles` green; rendered application configs byte-identical
  for the pinned fixtures.

### Phase 6 — packaging, demo, docs, release

- **`libpearl-demo`**: a standalone gallery binary (from `ui/gallery.zig`,
  minus Aqueous reducer fixtures) built against `libpearl` only, living in the
  libpearl repo. **Packaged** (decided): installed binary + desktop entry, icon
  and AppStream metainfo, the adwaita-demo analogue and the library's living
  documentation. It runs on a plain GTK4/Wayland session without Aqueous.
- Packaging: a `libpearl` package ships the demo binary, material/profile data,
  `libpearl` language-pack catalogs and the source tree (for downstream Zig
  consumers); pearl's PKGBUILDs fetch libpearl sources (tarball or pinned git)
  as a build input. Keep `-git` variant renaming working. No pkg-config/.so
  until a C ABI exists.
- Release: tag libpearl, switch consumers from the path dependency to a
  URL+hash pin; CI builds against the pinned tarball.
- Docs: `libpearl/README.md` + `docs/` (API, scope contract, provider
  priorities, Source injection, theme-package compatibility); update Pearl's
  `COMPONENTS.md`, `DEVELOPMENT.md`, `CUSTOM_THEMES.md` references and README
  link.
- Remove all re-export shims and dead `../../src` imports.
- Acceptance: full `zig build test` + package `check()` gates green; demo runs
  standalone; release notes describe the new libpearl dependency for downstream
  packagers.

## Risks and mitigations

| Risk | Mitigation |
| --- | --- |
| Cross-repo CI/packaging coordination (separate repo) | Phase 0 updates CI to clone libpearl at a pinned ref; path dependency keeps local builds atomic; Phase 6 switches to URL+hash and adds the libpearl source to PKGBUILDs |
| Circular `preferences ↔ theme` imports block the move | Phase 1 moves selection types + helpers first; direction enforced by libpearl's import whitelist (no `../config` allowed in the library) |
| Pixel drift from stylesheet/provider reordering | Phase 2 is per-surface with before/after captures; priority contract written down before any move |
| Community theme package compatibility (`$role$`, `var(--pearl-*)`, theme-asset URLs) | Names/variables unchanged; asset prefix parameterized with the shell value as default; package suites are acceptance gates |
| Greeter/lock minimal stack accidentally links shell/integration libs | Two-module split keeps curl/archive/png out of core; library module helper mirrors `greeterModule`; CI checks greeter linkage |
| i18n domain whitelist / language-pack validation regressions | Extensible registry lands with manifest tests; `test-i18n` and German pack checks gate Phase 3 |
| Two GResource bundles registering colliding paths | Distinct prefixes (`/org/libpearl` vs `/org/aqueous/Pearl`); icon names partitioned, collision checked in tests |
| Core appearance client pulling libpng via image assets | Image validation/registration stays in integrations; core accepts an injected asset provider |
| Scope creep into `config/service.zig` orchestration | Only appearance assembly primitives move; the Job pipeline, persistence and authority stay shell-side |
| Subproject breakage during relative-import migration | Phase 3 migrates one subproject at a time; shims keep old paths alive until Phase 6 |
| Bindings/version skew between repos | Single pinned gobject tarball shared via the dependency graph; Zig 0.17.1 asserted in both builds |

## Out of scope

- C ABI, pkg-config, GObject introspection, GIR (revisit only with a real
  non-Zig consumer; `defineClass` makes future GTypes feasible in pure Zig).
- Extracting `files/preview`, `files/chooser`, `core/logging`,
  `diagnostics_bridge` (shared, but not theming/widgets; subprojects keep
  importing them until a separate effort).
- Renaming `settings-*` CSS classes or `--pearl-*` variables.
- Moving the Settings server/editor, greeter privileged sync, agent socketpair
  protocol, plugin host, or any Aqueous transport/identity code.
- Visual redesign of any component.
