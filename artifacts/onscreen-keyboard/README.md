# Onscreen keyboard validation evidence

Real-compositor gate for the onscreen keyboard (Pearl shell on private Aqueous).

## Passing gate

```sh
PEARL_LIBPEARL_DATA="$PWD/.cache/libpearl-tier1" \
PEARL_TEST_AQUEOUS_PREFIX=<aqueous-prefix> \
ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig" \
zig build test-surfaces -Doptimize=safe -- --osk-only --output artifacts/onscreen-keyboard
```

`osk/` holds the passing run: `osk-shown.png` (tray over the focused T00 probe
popup, Material keys, primary Enter, checked bar widget), `pearl.log`,
`spike.log`, `compositor.log`. The gate asserts:

- `pearlctl osk show` creates the `pearl:osk` surface with keyboard interactivity
  `none`, clamped inside the output usable area;
- physical typing (`wtype x`) still reaches the focused probe entry while the
  tray is shown;
- clicking the period key injects `.` into that entry (`event=entry text=x.`)
  and clicking Backspace removes it — injection through
  `zwp_virtual_keyboard_v1` with the generated ONE_LEVEL keymap;
- clicking the left Ctrl toggle latches it (`osk.mods == 4` in control status)
  and clicking again releases it (`osk.mods == 0`);
- the seat focus kind never leaves the probe surface (the tray never steals
  focus);
- `pearlctl osk hide` destroys the surface.

`PEARL_LIBPEARL_DATA` points the session at current libpearl Tier-1 data
(`.cache/libpearl-tier1`, staged from `../libpearl/resources`): an installed
`/usr/share/libpearl/1` sheet of the same version otherwise shadows the embedded
bundle, so a dev install must be refreshed (libpearl `zig build install`) or
overridden for the styling to appear. `scripts/pearl_session.py` passes the
variable through to session children.

## Known pre-existing environment failure

The full `test-surfaces` gate (without `--osk-only`) fails in `basic()` on this
machine at the bar/frame reservation wait: a bottom bar requested at 64 px
measures 68 px, so `usable.height` is `bounds - 76`, not `bounds - 72`. A
pristine HEAD worktree (pearl + libpearl at HEAD, no OSK changes) reproduces the
same measurement, so the failure predates the onscreen keyboard work and is
environmental (GTK 4.24.1 metrics). `surfaces/` and `results.json` record that
run; `barprobe/` and `barprobe-base/` hold the attribution probes.

## Unit and reproducibility gates

- `zig build test -Doptimize=safe` — includes `osk_policy` / `osk_layout` tests
  (row weights, shift state machine, keysym mapping, keymap shape regression).
- `python3 scripts/check-wayland-bindings.py` — pinned virtual-keyboard-v1,
  input-method-v2 and text-input-v3 (v2) inputs and generated hash.
- libpearl `zig build test` — component sheet and resource bundle checks.
