# Display refresh-rate information for Pearl plugins

Pearl plugins can read an output's refresh rate and adaptive-sync (VRR) state
through the `pearl:plugin@0.2.0` host import `display-state`. The bundled
**Refresh Tracker** example (`plugins/examples/refresh-tracker-zig`) shows a live
Hz figure in the bar or as a desktop floating overlay, and cycles outputs on
click.

This is a read-only tracker. It never changes display configuration; display
editing stays in Settings → Displays.

## Enable it

1. Use a Wasm-enabled Pearl build (`-Dwasm-plugins=true -Dwasmtime-prefix=…`) and
   an Aqueous build that publishes `live_refresh_mhz` in the display observation.
2. Install the Refresh Tracker package and select **Refresh plugins** (or
   `pearlctl plugins refresh`).
3. In **main Settings → Plugins**, review and approve the package, enable it,
   grant **Allow display refresh-rate information**, then **Apply & save**.
4. Add `plugin:pearl.refresh-tracker/main` to the active bar group and apply.

Without the grant, `display-state` reports `permission-denied` and the widget
shows a prompt. Without a measured rate (older Aqueous, VRR off, idle or
nested/headless sessions) the widget falls back to the mode rate.

## Desktop floating overlay

The package also declares the `overlay` capability, so the tracker can float on
the desktop instead of living in the bar:

1. In **main Settings → Plugins**, review the package and grant **Allow desktop
   overlay** (choosing **Placement → Desktop overlay** grants it as well), then
   **Apply & save**.
2. Under **Placement**, pick the display, position and size. With **Lock
   placement** off you can drag the overlay to a new spot; the position is
   saved. With **Accept clicks** off the overlay is click-through; enable it to
   cycle outputs by clicking.
3. Turn off **Hide over fullscreen windows** to keep the tracker visible over
   fullscreen games and video. While shown above a fullscreen window the
   overlay joins the compositor's overlay layer, which prevents direct
   scan-out of the fullscreen client on that output. Turn the toggle back on
   (or use the bar widget) when you want the game scanned out directly; the
   overlay then hides automatically whenever a fullscreen window covers the
   output.

## What the guest sees

`display-state()` returns a bounded snapshot:

| Field | Meaning |
| --- | --- |
| `availability` | `available`, `permission-denied`, `unsupported`, `suspended` |
| `outputs[].connector` | output name, e.g. `DP-1` (first = primary/first) |
| `outputs[].mode-mhz` | mode refresh in mHz (fixed at the mode maximum under VRR) |
| `outputs[].live-mhz` | measured live refresh in mHz (0 when unavailable) |
| `outputs[].vrr` | `off`, `enabled`, `active`, `fullscreen-only`, `unsupported`, `error` |
| `outputs[].source` | `mode`, `present-refresh`, `present-delta` |
| `outputs[].age-ms` | age of the live sample (idle/stale detection) |

No window titles, application identity, input data or device serials are exposed.

## How the rate is measured

Aqueous estimates the live rate per output from presented-commit intervals
(`compositor/aqueous/output_refresh.zig`): it prefers the backend's reported
refresh interval and falls back to presentation-timestamp deltas, smoothing with
an integer EMA and rejecting suspend/resume gaps and out-of-range samples. The
figure is published in the display observation as `live_refresh_mhz`,
`refresh_age_ms` and `refresh_source`.

Pearl keeps the observation current and drives a **demand-gated** refresh
(500 ms) only while a display-granted guest wants data
(`plugins.Manager.displayDemand`). The guest polls `display-state` on its own
timer (default 500 ms) and re-publishes only when the rendered text changes,
staying within the plugin view-event and host-call budgets.

## Availability and privacy

| State | Meaning |
| --- | --- |
| `available` | The observation has enabled outputs and the guest holds the grant |
| `permission-denied` | The manifest capability or saved grant is missing |
| `unsupported` | No display observation is available (e.g. nested/headless) |
| `suspended` | The session is locked or inactive |

Delivery requires the manifest `display_info` capability, a saved grant, an
approved package and an enabled/live instance — the same trust pattern as input
activity. The helper protocol is version 3; mixed versions fail with a clear
mismatch. Existing `pearl:plugin@0.1.0` packages are unaffected: the host links
both interface versions.

See the [implementation plan](PLUGIN_VRR_REFRESH_TRACKER_IMPLEMENTATION_PLAN.md)
for the contract, the feed-transport deviation from the original dedicated
protocol design, and the open tool/hardware gates.
