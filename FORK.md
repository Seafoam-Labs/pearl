# Pearl Sticky Notes fork

This repository is a feature fork of [Seafoam-Labs/pearl](https://github.com/Seafoam-Labs/pearl)
that adds **Sticky Notes** as a built-in Pearl feature: an in-process notes
service, native GTK note windows and board, the `pearl-notes` CLI, and the
built-in `sticky_notes` bar widget.

The design and staged delivery plan live in the parent workspace at
[`../PLAN.md`](../PLAN.md). That document is the source of truth for scope,
limits, UX and upstream compatibility rules.

## Base and toolchain

| Item | Value |
| --- | --- |
| Upstream base | `ee3dec608a80b3d44dfa09e1dea0278149cfb47e` (`translations: refresh catalog templates`, 2026-12-20) |
| Fork branch | `sticky-notes` |
| Remotes | `upstream` → `https://github.com/Seafoam-Labs/pearl.git` |
| Zig | 0.17.1 (Zig 0.17.1 tarball) |
| GTK / GLib | 4.24.1 / 2.91.0 (system pkg-config; upstream minimums are 4.22.5 / 2.88.3) |
| Sibling dependency | `../libpearl` (deep clone at `ee3dec6`; required by `build.zig.zon`) |

`libpearl` is not vendored in this repository. Keep a sibling checkout at
`../libpearl` at the same commit as upstream Pearl:

```sh
git clone --depth 1 https://github.com/Seafoam-Labs/pearl.git ../libpearl
```

## Build and test

```sh
cd pearl
export ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig"
zig build -Doptimize=safe          # builds the shell, settings, lock, pearlctl, pearl-notes, ...
zig build test -Doptimize=safe     # pure model/policy tests, including src/notes/*
zig build test-notes-rpc -Doptimize=safe  # notes socket loopback (needs GLib main loop)
zig build build-notes -Doptimize=safe     # pearl-notes CLI + standalone board
```

`zig build -Doptimize=safe` produces `zig-out/bin/{pearl,pearl-notes,pearlctl,pearl-settings,pearl-lock,pearl-agent,...}`.

The fork lives at <https://github.com/Shineything/pearl> (`origin`), with
`upstream` pointing at <https://github.com/Seafoam-Labs/pearl>. Branch
`sticky-notes` tracks `origin/sticky-notes` and is proposed upstream as
<https://github.com/Seafoam-Labs/pearl/pull/313>.

## Where the feature lives

```text
src/notes/
  model.zig         records, palette, limits, geometry clamping, summaries
  rich.zig          allowlisted rich-text sanitizer/parser/serializer/preview
  store.zig         atomic JSON store, .bak, quarantine, .lock, image blobs, export/import
  image.zig         pre-decode container bounds for PNG/JPEG/WebP/GIF
  scheduler.zig     reminder due-time math, catch-up, snooze/dismiss
  service_core.zig  pure mutations, undo slot, dirty revisions, board ordering
  service.zig       GLib-main-context session service (sole writer, debounce, reminders)
  app.zig           `pearl-notes` CLI and standalone board entry
  ui/               note editor, notes layer, board window, bar widget
resources/notes/    icons and notes.css (embedded via resources/pearl.gresource.xml)
docs/notes/         ADR and implementation notes
docs/STICKY_NOTES.md  user-facing feature documentation
```

Integration edits outside `src/notes/` are deliberately small and enumerated in
`PLAN.md` §4.4: `src/desktop/policy.zig` (one enum variant),
`src/settings/bar_model.zig` (one metadata arm), `src/desktop/bar.zig` (one
build arm, two events, a summary refresh hook), `src/ui/surfaces/manager.zig`
(service ownership, shortcuts and event handling), the shell stylesheet
template in `src/config/service.zig` and `src/core/application.zig`,
`build.zig` and resources/docs. `pearl-notes` talks to the session service
over its own `notes.sock` RPC (`src/notes/rpc.zig`), so `src/cli/protocol.zig`
is unchanged. `src/plugins/**` and `plugins/wit*` are untouched.

## Upstream sync

```sh
git fetch upstream
git rebase upstream/main sticky-notes
```

Keep the upstream base commit recorded in this file and in the release notes.
See `PLAN.md` §4.2 for the diffstat budget and §4.5 for the release/packaging
checklist.

## Release checklist

- [ ] Rebase onto the chosen `upstream/main` and run the full test matrix
      (`zig build test -Doptimize=safe`, `zig build test-settings-bar-editor`,
      existing plugin suites).
- [ ] Record the upstream diffstat and update the base commit above.
- [ ] Choose the fork package identity (see `docs/notes/ADR-001-surface.md`);
      never overwrite an upstream Pearl installation silently.
- [ ] Build artifacts, tag `sticky-notes-v0.1.0`, and write release notes with
      known divergences.
- [ ] Export `git format-patch upstream/main..sticky-notes`.
