# libpearl (extracted libraries)

Pearl's theming and widget system is extracted into reusable sibling packages
(checkout `../libpearl`). Pearl consumes them via path dependencies; the shell
keeps orchestration (preferences file, session IPC, request dispatch).

| Package | Module | Role | Pearl dependency |
| --- | --- | --- | --- |
| **libpearl** | `libpearl` | presentation: widgets, scoped stylesheet, `Style`, `Snapshot`, contracts | GTK-only |
| **pearl-themes** | `pearl-themes` | theme engine: packages, matugen, application profiles, publication | libpearl + libpng/archive/curl |
| **libpearl-i18n** | `libpearl-i18n` | dependency-free i18n primitives (MO/format/locale/plural) | none (pure std) |

## What moved where

- **Presentation → libpearl**: `theme` (Palette/Tokens/CSS grammar/package
  contract), `widgets`, the `/org/libpearl` stylesheet + icon bundle, `Style`,
  `appearance.Snapshot`, `selection`, `wire`, `util`, `safe_text`.
- **Engine → pearl-themes**: package machinery (catalog/discovery/install/
  assets/repository/github/publishing…), matugen `generator`, `theme_provider`,
  `application_profiles`, `qt`, `vscode_theme`, `material` data. Functions take
  narrow `Input`s; the shell projects `Preferences`.
- **i18n primitives → libpearl-i18n**: `catalog`/`format`/`locale`/`plural`.
  Shared with the GTK-free translations build.
- **Stays in Pearl (shell orchestration)**: `commands`, `jobs`,
  `palette_commands` (preferences-file reading via `parseRecovering`, request
  dispatch, session-owned async jobs), the appearance client/subscription/
  observer (Aqueous hello hop), i18n `runtime`/`aqueous_fields`/`region`.

Internal imports point directly at the libraries (`@import("libpearl")`,
`@import("pearl-themes")`, `@import("libpearl-i18n")`); the migration re-export
shims were removed once every call site was rewritten.

## Build options

pearl-themes exposes `test-hooks` and `community-theme-repository`. Pearl builds
a production instance (`test_hooks=false`) and an instrumented instance (`true`)
and selects per artifact, so the theme test fixtures work only in test binaries.

## Status

See [LIBPEARL_EXTRACTION_PLAN.md](LIBPEARL_EXTRACTION_PLAN.md) for the full
plan, progress, and remaining release/packaging work. The packages are currently
path dependencies; release URL+hash pins and distro packaging are pending.
