# VRR refresh-rate tracker plugin

Status: implemented. The pure contract layers and the GTK shell are verified by
build/tests; the WASM helper, SDK regeneration and the component build are
tool-gated in this environment (see [Implementation record](#implementation-record)).
Spec-first plan for a Pearl WebAssembly plugin that shows an output's current
refresh rate and adaptive-sync (VRR) state in the bar.

## Outcome

A plugin package **Refresh Tracker** contributes a bar widget that reads, for a
user-selected output:

- the **live refresh rate** in Hz while VRR is actively varying the panel rate,
- the **mode refresh rate** when VRR is off or unsupported,
- a compact **VRR state** indicator (active / enabled / fullscreen-only /
  unsupported / error).

Clicking the widget cycles the tracked output. Settings expose output choice,
decimal precision, update cadence and which fields to show. The widget degrades
gracefully on older Aqueous builds, nested/headless sessions, locked sessions and
revoked grants.

This is a *tracker*, not a control: it never changes display configuration.
Display editing stays in Settings → Displays.

## Verified starting point

Facts below were inspected in the local checkouts; they anchor the design.

### Pearl plugin runtime (`pearl`)

- Public contract is `plugins/wit/plugin.wit`, package `pearl:plugin@0.1.0`.
  Host imports are exactly `publish`, `log`, `set-timer`, `input-activity`;
  guest exports `pearl:plugin/guest@0.1.0.handle-event`.
  `src/plugins/runtime.zig` links a single `pearl:plugin/host@0.1.0` instance
  with those four functions (Wasmtime 48.0.2 pinned).
- Scenes are flat: `label`, `button`, `image` nodes, ≤32 nodes, ≤4 images, plain
  text only (no markup/CSS). One guest instance serves all its views.
- Budgets: 1,000,000 fuel and ≤64 host calls per callback; 100 ms callback
  deadline; view events ≤10/s; one-shot timers 100 ms–86,400,000 ms (re-arm each
  timer event to repeat). A trap/timeout/malformed reply fails the instance.
- Trust model: manifest `capabilities` (`Grants` in `src/plugins/model.zig`,
  currently `input_activity` + `overlay`), a saved per-plugin grant, package
  approval by digest, and an enabled/live instance. No WASI, network,
  filesystem, devices or system-service interfaces reach the guest.
- `Manifest.interface` must currently equal `model.api`
  (`pearl:plugin/guest@0.1.0`); validation rejects anything else
  (`UnsupportedPluginInterface`). The field already anticipates multi-version
  support.
- Supervisor/helper IPC is `src/plugins/protocol.zig` **version 2**
  (`Request`/`Reply`), one private socketpair + helper per instance
  (`src/plugin_host_main.zig`, fd 3). Host availability/state is pushed to the
  helper in `Request.state`; the guest's subscription intent comes back in
  `Reply.activity_requested`.
- Live data precedent: **input activity**. A session-owned broker
  (`src/platform/wayland/input_activity.zig`) consumes
  `aqueous-input-activity-v1` on GTK's existing Wayland connection; pure policy
  in `src/plugins/activity_policy.zig` (`available`, `permission-denied`,
  `unsupported`, `suspended`); `Manager.setActivity`/`noteActivity` fan out to
  slots; Settings grant toggle in `src/settings/plugins_view.zig`. It kept WIT
  `0.1.0` by reusing the existing `activity` event and explicitly deferred new
  guest-visible data to "a separately versioned WIT change later".

### Aqueous display facts (`Aqueous`)

- `compositor/aqueous/DisplayModel.zig` writes per-output observation:
  `actual.mode.refresh_mhz` (the **mode** rate), `actual_vrr`
  (`Output.actualAdaptiveSync()` → `wlr_output.adaptive_sync_status == .enabled`),
  `effective_adaptive_sync` (runtime target honoring fullscreen-only policy),
  `adaptive_sync_error`, and `support.vrr` (test/preview/reason).
- `compositor/aqueous/wm/output/Service.zig` `writeOutputs` exposes the same
  facts plus `current_mode`/`modes`; `aqueousctl` renders them.
- **The mode rate is fixed at the mode's maximum under VRR.** Nothing in the
  observation reports the instantaneous panel rate.
- The compositor already receives per-commit presentation events:
  `Output.zig` `processPresent` handles `wlr.Output.event.Present`, which (in the
  pinned `zig-wlroots` 0.20.2, `src/types/output.zig`) carries
  `when: timespec`, `refresh: c_int` (nanoseconds; 0 when unknown), `presented`,
  `commit_seq`, `seq` and `flags`. **No live-rate measurement exists yet.**
- Pearl's settings observation (`src/config/aqueous_client.zig`) refreshes on the
  compositor's **output signature** (hotplug/mode changes), not per frame. A
  refresh-only change would either never trigger a snapshot refresh or, if added
  to the signature, spam heavy settings snapshots. The live feed must not ride
  that path.

## Key decisions

1. **Two tiers, ship the fallback first.**
   - **Tier 1 (Pearl-only):** VRR *status* + *mode* refresh tracker built from the
     existing display observation. No compositor change. Under active VRR it
     shows the mode maximum, clearly labeled, plus the VRR state. This is the
     degraded mode for older Aqueous / unsupported backends.
   - **Tier 2 (full):** live measured Hz via an Aqueous extension. This is the
     actual "VRR refresh-rate tracker" and the primary goal.
   Tier 1 is a strict subset of Tier 2's UI and remains the fallback whenever the
   live source is `unsupported`/`suspended`.

2. **Measure in the compositor, not in the shell.** Pearl is a Wayland client; it
   cannot see output presentation. The authoritative live rate is an EMA of
   per-output present intervals computed in Aqueous from `event.Present`
   (`refresh` when nonzero, else deltas of `when`). Client-side frame-callback
   timing would measure Pearl's own rendering, not the panel — rejected.

3. **Dedicated bounded subscription for the live feed.** Follow the
   input-activity precedent: a new Wayland protocol
   `aqueous-output-refresh-v1` consumed on GTK's existing connection, with a
   session-owned broker. Capability-negotiated so older Aqueous falls back to
   Tier 1. Keep heavy settings snapshots out of the hot path. Display facts are
   non-sensitive (no window/application/input identity), so no launch
   authorization FD is required, but delivery stays session-bound and stops on
   lock/inactive sessions.

4. **Version the WIT contract to `pearl:plugin@0.2.0`.** Add a host import
   `display-state() -> display-info` plus its types. The host links **both**
   `host@0.1.0` and `host@0.2.0`; `Manifest.interface` accepts either; existing
   0.1.0 packages are unaffected. Rationale: a new guest-visible data import is
   exactly the "separately versioned WIT change" the activity plan deferred, and
   an explicit version makes the host requirement fail cleanly
   (`UnsupportedPluginInterface`) on old hosts instead of a link error.
   *Alternative considered:* stay on 0.1.0 and add the import (additive, experimental).
   Rejected for the explicitness above; revisit only if dual-link cost is prohibitive.

5. **New capability + grant `display_info`.** Mirror `input_activity` end to end:
   manifest capability, saved grant, Settings toggle, helper env, runtime gate,
   availability enum. Even though display facts are low-sensitivity, keeping the
   same trust pattern avoids a special case and is future-proof.

6. **Poll on a timer, publish on change.** The guest calls `display-state()` from
   its timer callback (default 500 ms ≈ 2 Hz, configurable 250–2000 ms) and only
   re-publishes when the rendered text changes. This respects the 100 ms timer
   floor, the ≤10 view-events/s limit and avoids bar churn. The host serves a
   cached bounded snapshot; no per-frame guest callbacks.

## Payload contract (bounded)

`display-info` returns a small, fixed-shape record per tracked output (host
selects by the guest's requested connector, empty = primary/first):

| Field | Type | Meaning |
| --- | --- | --- |
| `connector` | string | output name, e.g. `DP-1` |
| `mode_mhz` | u32 | mode refresh in mHz (0 = unknown) |
| `live_mhz` | u32 | measured live refresh in mHz (0 = unavailable) |
| `vrr` | enum | `active`, `enabled`, `fullscreen_only`, `unsupported`, `error`, `off` |
| `source` | enum | `present_refresh`, `present_delta`, `mode` |
| `age_ms` | u32 | age of the live sample (stale/idle detection) |
| `availability` | enum | `available`, `permission-denied`, `unsupported`, `suspended` |

No window titles, application identity, input data, timestamps beyond sample
age, or device serials. Payload fits well under the 64 KiB frame limit.

## Implementation stages

### Stage 1 — Aqueous: per-output live refresh measurement

Files: new `compositor/aqueous/output_refresh.zig` (pure policy),
`compositor/aqueous/Output.zig` (`processPresent`),
`compositor/aqueous/DisplayModel.zig`,
`compositor/aqueous/wm/output/Service.zig`.

- Pure EMA/ring policy: feed presented-commit intervals; prefer `event.refresh`
  (ns) when nonzero, else delta of `event.when`; skip non-presented/failed
  commits; clamp to a plausible panel range; expose `live_mhz`, `age_ms`,
  `source`. Recompute at most every ~250 ms.
- Semantics: VRR off → live == mode; idle (no presents > ~1 s) → mark stale so
  the UI shows mode/last-good rather than a fabricated rate; mirroring →
  measure on the source output; nested/headless (no DRM presents) → unsupported.
- Surface `live_refresh_mhz` / `refresh_age_ms` / `refresh_source` in the
  observation `actual` object and `writeOutputs` for `aqueousctl` diagnostics.
- Tests: pure unit tests (synthetic intervals, gaps, clamping, idle), plus
  headless integration asserting unsupported where no presents occur.

Exit check: `aqueousctl outputs --json` reports a live rate on a VRR session and
a stable mode rate otherwise; policy unit tests pass.

### Stage 2 — Aqueous: refresh subscription protocol

Files: new `compositor/protocol/aqueous-output-refresh-v1.xml` (+ `.md`
contract), new manager Zig, capability advertisement in the session hello,
binding generation inputs.

- Manager + subscription interfaces version 1: subscribe/unsubscribe; bounded
  per-output updates (≥100 ms interval, coalesced), generation + sequence;
  stops on lock/inactive; no sensitive identity.
- Advertise a capability (e.g. `output_refresh_v1`) so Pearl negotiates and
  falls back to Tier 1 when absent.
- Vendor XML with license/provenance per the bindings convention
  (`bindings/protocols/inputs.json` style used by Pearl); generate through the
  existing scanner. Keep any testing-only injection out of production builds.

Exit check: a minimal client subscribes on GTK's connection and receives bounded
updates; older-build fallback is exercised.

### Stage 3 — Pearl: broker + plugin-host display feed

Files: new `src/platform/wayland/output_refresh.zig` (broker, mirrors
`input_activity.zig`), new pure `src/plugins/display_policy.zig`,
`src/plugins/manager.zig`, `src/plugins/runtime.zig`,
`src/plugins/protocol.zig` (→ v3), `src/plugin_host_main.zig`,
`src/plugins/model.zig`, `src/settings/plugins_view.zig`,
`src/core/application.zig` (wiring).

- Broker binds the protocol on the existing GDK connection; no competing reader
  or private display connection. Pure availability/coalescing policy in
  `display_policy.zig` (same four-state enum as activity).
- `Manager`: add `display_state`, `setDisplay`, `noteDisplay`, per-slot
  `display_granted`/`display_requested`, and demand-based subscription
  (subscribe only while an eligible guest wants it), mirroring activity.
- Helper protocol **v3**: carry the display snapshot + availability in
  `Request.state`; guest intent in `Reply`. Mixed versions fail with a clear
  mismatch (per the activity precedent).
- Runtime: implement the `display-state` host function gated on
  `grants.display_info and manifest.capabilities.display_info`; return the cached
  bounded record; count against the ≤64 host-call budget.
- Settings: add a **Display information** grant toggle + status row, visible only
  when the manifest declares the capability; preserve approval/digest semantics.
- Tier 1 wiring: even without the broker, populate `mode_mhz`/`vrr` from the
  shell's existing display observation so the plugin works on older Aqueous.

Exit check: a granted, enabled instance receives display records; revocation and
lock suspend delivery; older-Aqueous sessions still serve Tier 1 facts.

### Stage 4 — WIT 0.2.0 + SDK regeneration

Files: `plugins/wit/plugin.wit`, `plugins/sdk/c/plugin.{c,h}`,
`plugins/build-examples.py`, `src/plugins/model.zig` (`api` → accepted set),
`src/plugins/runtime.zig` (dual-link), examples.

- Add `display-info` types + `display-state` host import under
  `pearl:plugin@0.2.0`; keep the 0.1.0 world intact.
- Host links both host-interface versions; manifest validation accepts
  `guest@0.1.0` and `guest@0.2.0`; export lookup uses the manifest `interface`.
- Regenerate the C SDK with the pinned wit-bindgen 0.62.0; `build-examples.py`
  must still verify the existing C/Zig/Rust examples unchanged in behavior.

Exit check: existing 0.1.0 examples build, install and run; a 0.2.0 component
links and calls `display-state`; a 0.2.0 component on an old host fails cleanly.

### Stage 5 — The plugin (Zig)

Files: new `plugins/examples/refresh-tracker-zig/` (`build.zig`,
`build.zig.zon`, `plugin.json`, `plugin.zig`), modeled on `counter-zig`.

- Freestanding reactor, no WASI; import the generated C header and link its glue
  (follow the Zig example's allocator/link setup).
- `plugin.json`: `capabilities.display_info = true`; settings schema for
  `output` (text, empty = primary), `decimals` (number 0–2), `interval_ms`
  (number 250–2000), `show_mode` (toggle), `show_vrr` (toggle).
- Behavior: on `activate`/`settings` read effective settings, call
  `display-state`, render a label (e.g. `143.7 Hz` + `VRR` tag), arm the timer.
  On `timer` re-poll and re-publish only if text changed; re-arm. On `click`
  cycle the tracked connector. On `deactivate` cancel the timer.
- Degraded rendering: `unsupported` → mode rate + `VRR n/a`;
  `permission-denied` → a prompt to grant access in Settings; `suspended` →
  last-good with a stale marker; idle/stale `age_ms` → mode rate.
- Keep node IDs unique, plain text, ≤32 nodes; return promptly within fuel/time.

Exit check: package installs, appears in the bar via `plugin:<id>/main`, tracks
a VRR output, cycles on click, and honors settings/grants.

### Stage 6 — Tests and validation

- Pure unit: `output_refresh` EMA, `display_policy`, protocol v3 parse,
  model capability/grant/interface acceptance.
- Helper suite (`test-plugin-host`): real component, `display-state` gating,
  fuel/host-call limits, invalid scenes, stale generations.
- Desktop suite (`test-plugins`): private headless Aqueous, Settings grant toggle
  + Apply & save, bar contribution, failure isolation, older-Aqueous Tier 1
  fallback, inactive-session cleanup.
- Compositor suite: synthetic present intervals; VRR on/off; idle; hotplug;
  mirroring; nested/headless unsupported.
- Discovery suite: unchanged approval/fingerprint behavior with the new
  capability and 0.2.0 interface.
- **Physical hardware acceptance (open gate):** on a real VRR monitor, compare
  the plugin's live Hz against compositor ground truth (present logs / panel
  OSD) at ≥2 Hz; verify ±1 Hz tracking and correct idle/off behavior. If hardware
  is unavailable, explicitly leave this gate open per repo convention.

### Stage 7 — Docs and packaging

- Update `docs/PLUGINS.md`, `docs/PLUGIN_DEVELOPMENT.md`, `plugins/README.md`;
  add `docs/AQUEOUS_PLUGIN_REFRESH.md` (mirrors the activity integration doc) and
  a validation record. Extend `pearlctl plugins list` report fields.
- i18n: new user-facing strings through `i18n.dtr`. **Do not commit `.pot`
  changes on the feature branch** — the Translations workflow regenerates
  templates on `main` (per `AGENTS.md`).
- Packaging: build examples with `--fixtures`; document the
  `-Dwasm-plugins=true -Dwasmtime-prefix=…` test flags.

## Risks and open questions

- **Present `refresh` semantics:** confirm the pinned wlroots reports a usable
  per-commit `refresh` under VRR on DRM; fall back to `when` deltas when 0.
  Tearing/async presentation may skew intervals — validate against ground truth.
- **Idle outputs:** no presents → must show stale/mode, never a fabricated rate.
- **Accuracy/tuning:** EMA window vs responsiveness; default 2 Hz UI update to
  stay within view-event limits and avoid bar churn.
- **Fullscreen-only VRR:** reflect `effective_adaptive_sync` vs `actual_vrr`
  distinctly so "enabled for fullscreen apps" is not shown as continuously active.
- **WIT churn:** dual-link adds surface area; keep 0.1.0 path regression-tested.
- **Nested/headless:** live tier unsupported; ensure Tier 1 renders without the
  broker and without errors.
- **Multi-output:** one guest instance serves all views; output selection is via
  settings/click, not per-view handles (the contract has none).

## Acceptance criteria

- With VRR active on a physical monitor, the label tracks the measured rate
  within ±1 Hz of compositor ground truth, updating at the configured cadence
  (default 2 Hz, ≤4 Hz).
- VRR off → mode rate; unsupported → clear indicator; grant revoked →
  `permission-denied` with no data; locked/inactive → suspended.
- Older Aqueous (no protocol) → Tier 1 status/mode display, no crash.
- Existing 0.1.0 packages and all current plugin tests pass unchanged.
- No `.pot` changes on the feature branch; no compositor control side effects.
- Physical hardware gate either passed with recorded evidence or explicitly left
  open.

## Implementation record

Implemented across `Aqueous` and `pearl`. Verified where the local toolchain
allows; the remainder is tool-gated and listed explicitly.

### Landed and verified

- **Aqueous measurement** — `compositor/aqueous/output_refresh.zig` (pure integer
  EMA tracker, unit-tested with `zig test`: steady rates, timestamp-delta
  fallback, gap/bogus rejection, reset/staleness). Wired into `Output.zig`
  (`refresh_tracker` field, feed on presented commits in `processPresent`, reset
  on modeset/enable in `handleCommit`) and exposed as `live_refresh_mhz`,
  `refresh_age_ms`, `refresh_source` in `DisplayModel.zig` and
  `wm/output/Service.zig`. A `test-output-refresh` build step is registered.
  The full compositor binary could not be linked here (pinned
  `libwlroots-0.20.so` absent); the pure policy is tested directly.
- **Pearl contract (pure, tested via `zig build test-plugin-unit`)** —
  `plugins/model.zig` (`api_v2`, accepted `interfaces`, `display_info` capability
  and grant, `DisplayInfo`/`VrrState`/`RefreshSource`, bounded validation),
  `plugins/display_policy.zig` (availability + self-owned bounded `Snapshot` +
  staleness), `plugins/display_feed.zig` (pure observation→facts mapper),
  `plugins/protocol.zig` (helper wire **v3** carrying display facts + intent).
- **Pearl GTK shell (verified by a full `zig build -Doptimize=safe`)** —
  `plugins/manager.zig` (per-slot display grant/intent, `setDisplay`,
  `displayDemand`, report fields), `settings/plugins_view.zig` (Display
  information grant toggle + permission-review checkbox),
  `settings/live_protocol.zig` + `settings/live_backend.zig` (`display_info`
  status), `ui/surfaces/manager.zig` (`syncPluginDisplay`, demand-gated 500 ms
  observation refresh, cleanup).
- **Desktop floating overlay** — the example manifest now declares the `overlay`
  capability (package 0.2.0), so the tracker can be placed as a desktop overlay
  via Settings → Plugins. `plugins/placement.zig` gained the pure
  `aboveFullscreen` policy (unit-tested): an overlay kept visible over
  fullscreen (`hide_fullscreen` off) is promoted to the layer-shell overlay
  layer by `plugins/overlay.zig`, while hidden or non-fullscreen overlays stay
  on `top` so the compositor can cull them and direct-scan-out the fullscreen
  client (issue #199). `ui/surfaces/manager.zig` passes the per-output
  fullscreen state into `Overlay.update`. The manifest is validated by
  `plugins/example_manifest_test.zig` (`test-plugin-unit`).

### Tool-gated (written, not compiled here)

- `plugins/runtime.zig` (dual-link `host@0.1.0`/`host@0.2.0`, gated
  `display-state` returning a bounded snapshot) and `plugin_host_main.zig`
  (v3 + `PEARL_PLUGIN_DISPLAY`) require Wasmtime 48.0.2 (`-Dwasmtime-prefix`),
  which is not installed.
- `plugins/wit-v2/plugin.wit` is the 0.2.0 contract (kept outside `plugins/wit`
  so the 0.1.0 SDK generation in `build-examples.py` stays unambiguous); the C SDK
  regeneration and the `refresh-tracker-zig` component build require `wit-bindgen`
  0.62.0 and `wasm-tools`, which are not installed. The example sources
  (`plugins/examples/refresh-tracker-zig/`) are written against the expected
  generated 0.2.0 C API.

### Deviation from the plan

- **Feed transport.** Stage 2 proposed a dedicated `aqueous-output-refresh-v1`
  Wayland protocol. Generating and vendoring a new protocol binding set needs
  scanner tooling unavailable here, so the live feed instead rides the existing
  display observation: Aqueous publishes the measured rate in the observation,
  and the shell drives a **demand-gated** 500 ms observation refresh only while a
  display-granted guest wants data (`Manager.displayDemand`). This delivers live
  Hz without a new protocol and without refreshing when unused, at the cost of a
  heavier snapshot per refresh. The dedicated protocol remains the recommended
  hardening (lower overhead, push-based) and is left as follow-up.
- **`display-state` shape.** Returns the whole bounded snapshot
  (`display-snapshot{availability, outputs}`) rather than a single per-connector
  record, so the guest can enumerate outputs and cycle them on click.

### Open gates

- WASM helper/host tests (`test-plugin-host`, `test-plugins`) — need Wasmtime.
- 0.2.0 SDK regeneration + component build — need wit-bindgen/wasm-tools.
- Compositor link/integration — need the pinned wlroots library.
- Physical VRR hardware acceptance (±1 Hz vs panel ground truth) — open.
