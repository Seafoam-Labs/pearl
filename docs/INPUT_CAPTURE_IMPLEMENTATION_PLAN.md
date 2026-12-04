# InputCapture portal support (issue #198)

Status: **implemented and privately accepted, 2026-12-03**. Phases 0–3 and the
private half of Phase 5 are delivered in both repositories (see the
implementation record below). Shell UX (Phase 4: capture indicator, Settings
grant revocation, `pearlctl` listing) and physical real-hardware acceptance
remain open. This document defines the scope, contracts, architecture and
acceptance for
[issue #198](https://github.com/Seafoam-Labs/pearl/issues/198):
implement `org.freedesktop.portal.InputCapture` so applications can capture
pointer and keyboard input through libei (Steam on Wayland, input-sharing
tools such as Deskflow/Input Leap, and accessibility use cases).

The work spans two repositories:

- **Aqueous** (compositor): input interception, barrier geometry, user
  approval, permission grants and the EIS (libei server) endpoint.
- **Pearl** (this repository): `org.freedesktop.impl.portal.InputCapture` in
  `xdg-desktop-portal-pearl`, packaging, shell UX and acceptance evidence.

Neither repository has any libei/input-capture code today. The compositor
side is a hard upstream prerequisite, in the same pattern as
[Night Light](NIGHT_LIGHT.md#aqueous-prerequisite) and
[input activity](PLUGIN_INPUT_ACTIVITY_IMPLEMENTATION_PLAN.md).

## Outcome

When an application requests input capture through the standard portal
frontend, Pearl's backend creates a session, the compositor asks the user to
approve it with a physical key press, and the application receives an EIS
file descriptor. After `Enable`, crossing an approved pointer barrier freezes
the local cursor and routes pointer/keyboard events to the application over
libei until `Release`, `Disable`, an emergency release, or session teardown.
Older frontends, older Aqueous builds and headless/nested sessions degrade
gracefully instead of failing the whole backend.

Non-goals for the first delivery: touchscreen/tablet/gesture capture, the
`org.freedesktop.portal.Clipboard` integration, the RemoteDesktop portal, and
Xwayland input emulation changes. These are listed as follow-ups.

## Verified local state (2026-12-03)

| Item | Finding |
| --- | --- |
| Pearl portal backend | Zig + GDBus, `src/portal/backend.zig`; 12 pinned contracts generated from `tests/fixtures/portal/*.xml` by `tests/portal/generate_contracts.py` (`--check` in CI); `--interfaces` prints the `implemented` list |
| Portal sessions | `org.freedesktop.impl.portal.Session` fixture already generated; `src/portal/portal_session.zig` holds shell-session inhibit state (unrelated to portal sessions) |
| Wayland client precedent | `src/platform/wayland/warming_control.zig` speaks `aqueous_output_warming_manager_v1` on GTK's connection; `build.zig` already imports the generated `wayland` module into `portal_main` and links `wayland-client`; custom XML lives in `bindings/protocols/` |
| ScreenCast precedent | `xdg-desktop-portal-aqueous` is a patched xdg-desktop-portal-wlr 0.8.4 (C) plus the Zig `aqueous-portal-picker`; it does **not** implement InputCapture |
| Portal registration | `packaging/portal/pearl.portal` (Interfaces list, `UseIn=Pearl`), `pearl-portals.conf` (`default=pearl`), `xdg-desktop-portal-pearl.service` (Type=dbus) |
| Aqueous compositor | Zig on zig-wlroots 0.20.2; input ingress in `compositor/aqueous/InputManager.zig`, `Seat.zig`, `Keyboard.zig`, `Cursor.zig`; `PointerConstraint.zig`, `PointerWarpManager.zig`, `OutputManager.zig` exist; no capture/barrier/libei code (grep-verified) |
| wlroots 0.20.2 | No input-capture protocol (local checkout `protocol/` verified); the compositor must implement capture itself |
| Authorization precedent | `aqueous-input-activity-v1`: dedicated `activity.sock` next to `AQUEOUS_SOCKET`, peer UID + PIDFD + systemd MainPID checks, sealed single-use memfd capability over SCM_RIGHTS, `authorize(fd)` on the Wayland connection |
| Compositor-drawn UI precedent | `BellOverlay.zig`, `SnapOverlay.zig`, `DragOverlay.zig`, `Overview.zig`; `XdgDialogManager.zig` exists |
| System dependencies | `libei-1.0` / `libeis-1.0` **1.6.0**, `xdg-desktop-portal` **1.22.1** (pkg-config verified). Umbriel requires `libeis >= 1.3`; pin the same minimum |

## Upstream D-Bus contract (pinned)

Source: `data/org.freedesktop.impl.portal.InputCapture.xml` from
flatpak/xdg-desktop-portal (interface **version 2**, fetched 2026-12-03).
Vendor the XML into `tests/fixtures/portal/` with its license notice and add
`InputCapture` to the generator's `names` list; do not hand-edit
`src/portal/contracts.zig`.

Methods (all on `/org/freedesktop/portal/desktop`):

| Method | Signature (in → out) | Notes |
| --- | --- | --- |
| `CreateSession` (v1, deprecated) | `o handle, o session_handle, s app_id, s parent_window, a{sv} options → u response, a{sv} results` | `options.capabilities` (u) required; `results.capabilities` (u). Implement for frontends that do not negotiate v2 |
| `CreateSession2` (v2) | `o session_handle, s app_id, a{sv} options → a{sv} results` | Creates an **unstarted** session; no options/results keys yet |
| `Start` (v2) | `o handle, o session_handle, s app_id, s parent_window, a{sv} options → u response, a{sv} results` | `options`: `capabilities` (u, required, nonzero), `restore_data` (`(suv)`), `persist_mode` (u: 0/1/2). `results`: `capabilities` (u), `clipboard_enabled` (b), `restore_data` (`(suv)`). Once per session |
| `GetZones` | `o handle, o session_handle, s app_id, a{sv} options → u response, a{sv} results` | `results`: `zones` (`a(uuii)` = width, height, x, y), `zone_set` (u) |
| `SetPointerBarriers` | `o handle, o session_handle, s app_id, a{sv} options, aa{sv} barriers, u zone_set → u response, a{sv} results` | Barrier vardict: `barrier_id` (u, nonzero), `position` (`(iiii)` x1 y1 x2 y2; horizontal/vertical only). `results`: `failed_barriers` (`au`) |
| `Enable` / `Disable` | `o session_handle, s app_id, a{sv} options → u response, a{sv} results` | Arm/disarm barriers |
| `Release` | `o session_handle, s app_id, a{sv} options → u response, a{sv} results` | `options`: `activation_id` (u), `cursor_position` (`(dd)`, suggestion) |
| `ConnectToEIS` | `o session_handle, s app_id, a{sv} options → h fd` | `org.gtk.GDBus.C.UnixFD` annotation; **must be called before `Enable`**; one EIS connection per session, reused across Enable/Disable cycles |

Signals (impl → frontend): `Activated`, `Deactivated`, `ZonesChanged`,
`Disabled`, each `(o session_handle, a{sv} options)`.

- `Activated`: `activation_id` (u, monotonically increasing with wraparound
  headroom), `cursor_position` (`(dd)`, may overshoot zones), `barrier_id`
  (u, optional; 0 = undetermined). The compositor must set the EIS
  `start_emulating` sequence to the same `activation_id` before the first
  device event.
- `Deactivated`: same `activation_id`, `cursor_position`.
- `Disabled`: emitted when capture is no longer possible; compositor-initiated
  suspension emits `Deactivated` first. Explicit `Disable`/`Release` calls do
  **not** emit the unsolicited signals.
- `ZonesChanged`: zones for this session changed; app re-calls `GetZones`.

Properties: `SupportedCapabilities` (u, read) — bitmask `1` KEYBOARD,
`2` POINTER, `4` TOUCHSCREEN; advertise **3**. `version` (u, read) — **2**.

Sessions use the standard `org.freedesktop.impl.portal.Session` `Close`
method; the frontend closes sessions when the application peer disappears.

## Prior art

- **Umbriel** (`noctalia-dev/umbriel`, C++/wlroots) implements exactly this
  split; its `docs/design/input-capture.md` is the primary reference for
  capture semantics on wlroots. Reviewed 2026-12-03; key adopted rules are
  cited inline below.
- **KDE Plasma** (KWin + xdg-desktop-portal-kde) and **GNOME** (mutter owns
  the EIS server) are the other implementations named in the issue.
- **libei** provides both the client (`libei`) and server (`libeis`)
  implementations; the portal only ever passes an fd, never input events.

## Architecture

Responsibilities:

1. **Aqueous** owns input interception, approval, barrier geometry, permission
   grants and the EIS server (links `libeis`). It exposes a private Wayland
   bridge protocol, `aqueous-input-capture-v1`, versioned independently of the
   D-Bus interface version. The XML lives in both repositories and must stay
   byte-identical (same convention as `aqueous-input-activity-v1.xml`).
2. **Pearl's backend** (`xdg-desktop-portal-pearl`) implements the impl portal
   in Zig: D-Bus marshalling, session table, request/response plumbing,
   restore-token translation, and forwarding the EIS fd. It does **not** link
   libei/libeis and never sees input events.
3. **xdg-desktop-portal** (frontend, ≥ 1.18 for the portal to exist; 1.22.1
   verified locally) exposes `org.freedesktop.portal.InputCapture` to apps and
   negotiates v2 via our `version` property.

Rejected alternatives:

- *Patch xdg-desktop-portal-wlr (C) like ScreenCast*: xdpw has no InputCapture
  support, and new C implementation code conflicts with the Zig-first policy.
- *EIS server inside the portal backend*: duplicates input routing, adds
  latency and a second event encoding; the compositor must intercept input
  anyway. Umbriel/mutter both keep EIS in the compositor.
- *Shell IPC (JSON) as the only bridge*: IPC v1 has no fd passing; the EIS fd
  and per-event activation signalling fit Wayland naturally, and the
  input-activity precedent already chose a Wayland protocol over IPC.

### EIS fd and activation flow

```mermaid
sequenceDiagram
    participant App as Application (libei client)
    participant XDP as xdg-desktop-portal frontend
    participant Pearl as xdg-desktop-portal-pearl
    participant Aq as Aqueous (EIS server)
    App->>XDP: CreateSession / Start
    XDP->>Pearl: CreateSession2 / Start (impl v2)
    Pearl->>Aq: bridge: create session, start
    Aq-->>Pearl: approval result, capabilities, restore_data
    Pearl-->>XDP: response + results
    XDP-->>App: session started
    App->>XDP: ConnectToEIS
    XDP->>Pearl: ConnectToEIS
    Pearl->>Aq: bridge: connect_eis
    Aq-->>Pearl: EIS fd (Wayland fd event)
    Pearl-->>XDP: fd (D-Bus UnixFD)
    XDP-->>App: fd
    App->>Aq: EI handshake directly on the socketpair
    App->>XDP: Enable
    XDP->>Pearl: Enable
    Pearl->>Aq: bridge: enable
    Note over Aq: pointer crosses an approved barrier
    Aq-->>Pearl: activated (activation_id, cursor_position, barrier_id)
    Pearl-->>XDP: Activated
    XDP-->>App: Activated
    Aq->>App: EI start_emulating (sequence = activation_id), then events
    App->>XDP: Release (activation_id, cursor_position)
    XDP->>Pearl: Release
    Pearl->>Aq: bridge: release
    Aq-->>Pearl: deactivated
    Pearl-->>XDP: Deactivated
    XDP-->>App: Deactivated
```

### Bridge protocol sketch (`aqueous-input-capture-v1`)

To be drafted as XML and reviewed in Aqueous before implementation; this is
the proposed shape, not a frozen contract:

- Manager global, hidden from security-context clients by default; binding
  requires `authorize(fd)` with a single-use capability (see Authorization).
- Requests: `create_session`, `start` (capabilities, restore_data,
  persist_mode), `get_zones`, `set_pointer_barriers` (barrier array,
  zone_set), `enable`, `disable`, `release` (activation_id, cursor_position),
  `connect_eis`, `close_session`; permission administration: `list_grants`,
  `revoke_grant` (IDs and scopes only, never credentials).
- Events: `session_result`, `zones` (logical rectangles + zone_set),
  `barriers_result` (failed IDs), `activated`, `deactivated`, `zones_changed`
  (previous zone_set), `disabled`, `eis_fd` (fd), `grant_changed`.
- Bounds mirroring input-activity: small fixed resource caps (e.g. 16
  sessions), per-resource request rate limits, bounded string/array sizes,
  abuse disconnects that leave the shared display intact.
- One capturing session at a time across the whole bridge; other sessions
  stay armed-but-inactive or report a clear error (decision: queue vs reject;
  Umbriel allows only one active capture).

### Authorization

Follow the input-activity bootstrap, adapted to a D-Bus-activated backend:

- Aqueous creates `input-capture.sock` alongside `ipc.sock` (0700 dir, 0600
  socket, peer-UID verified).
- Before issuing a capability, verify: kernel peer credentials, a PIDFD
  pinning the live process, environment naming this instance's
  `AQUEOUS_SOCKET`, the executable inode of the installed
  `xdg-desktop-portal-pearl`, and `sd_pidfd_get_user_unit` identifying the
  expected `xdg-desktop-portal-pearl.service` with that process as MainPID.
  Bounded worker outside the compositor event thread, as in input-activity.
- Capability: sealed empty memfd over SCM_RIGHTS, single-use, ~10 s expiry,
  consumed by `authorize(fd)` on the bridge Wayland connection.
- The backend uses its existing GTK/GDK Wayland connection
  (`gdk_wayland_display_get_wl_display`), as `warming_control.zig` does.
- Failure is non-fatal: the backend stays up and reports InputCapture as
  unavailable; other portal interfaces are unaffected.

### Approval, grants and persistence

Adopt Umbriel's model (compositor-owned, because approval input must be
trustworthy):

- `CreateSession`/`CreateSession2` grant nothing. `Start` triggers a
  compositor-owned confirmation unless a valid grant is restored. Only
  **physical backend keyboard** input can approve; virtual-keyboard and
  EI-emulated events cannot. Prompt labels are requester-supplied and must be
  rendered as untrusted text.
- Rendering decision (open): preferred is a compositor scene overlay
  (precedent: `BellOverlay`/`SnapOverlay`), keeping approval independent of
  shell liveness; fallback is a Pearl-drawn prompt with the compositor still
  gating the approving key event at ingress. Compositor-side i18n for the
  prompt must be resolved either way.
- Grants: opaque 256-bit credentials owned by Aqueous, bound to the exact
  `app_id` (including empty) and maximum approved capability mask. Restore
  consumes and replaces the credential; identity/capability/persistence
  escalation is rejected without touching the stored grant.
- `restore_data` vendor tag `aqueous-input-capture`, implementation version 1.
  The frontend's public restore tokens are translated by the frontend; Pearl
  only shuttles the `(suv)` blob.
- `persist_mode` 0: allow-once (restore consumes the grant). 1: in-memory
  grant bound to the application instance (derived from the session path and
  the frontend D-Bus peer; expires when that peer disappears or the bridge
  disconnects). 2: durable store in an owned 0700 directory, atomic 0600
  JSON, nonblocking lock, replay-safe across compositor instances; malformed
  or insecure stores never silently create remembered permission.
- Revocation (Settings or `pearlctl`) stops live sessions of that grant,
  including restored-once sessions. Remembered approval only authorizes
  session creation; barriers, emergency release and lock rules still apply.

### Capture semantics (compositor)

Rules adopted from Umbriel's design, to be verified against Aqueous internals
during implementation:

- **Zones**: logical desktop-layout rectangles (including negative offsets),
  never Xwayland-transformed coordinates. `zone_set` increments on layout
  changes; `ZonesChanged` carries the previous set ID and invalidates barriers.
- **Barriers**: exterior zone edges only; reject shared interior edges,
  diagonals, zero/invalid IDs and segments outside their zone; report
  `failed_barriers`. First exterior barrier crossed by the unclipped motion
  segment wins.
- **Activation**: freeze the local cursor at the intersection; `Activated`
  reports the unclipped target (preserve overshoot). `activation_id` is also
  the EIS `start_emulating` sequence. Stale release IDs must not terminate a
  later activation. `Enable` may arm barriers before the async EI handshake
  completes, but a crossing activates only once required devices exist.
- **Event routing**: intercept relative motion before relative-pointer
  broadcasts, pointer constraints and output clamping; buttons/scroll before
  mouse bindings and seat delivery. Absolute devices keep a separate previous
  sample per device (reset on relative motion). Each backend keyboard gets an
  EI device with its own XKB keymap; captured keys/modifiers bypass bindings,
  local delivery and input-method grabs while physical XKB/lock state keeps
  updating. Pointer-only clients never receive keyboard modifiers.
- **Held state**: activation clears local focus and transfers eligible held
  keys; deactivation releases remote keys/buttons and consumes still-held
  keys before restoring local focus. Keymap changes disable capture before
  replacing an affected EI keyboard.
- **EI regions**: one logical region per enabled output with that output's
  physical scale; translate origins to the layout minimum (EI offsets are
  unsigned) while portal coordinates stay signed. Layout/scale changes replace
  the pointer device (regions are immutable after publication).
- **Safety**: reserved emergency chord (proposed Ctrl+Alt+Escape,
  configurable) always releases; lock screen, VT/session loss, device or
  transport loss and output changes release captured state and require a
  fresh `Enable`. Touch/tablet input restores local control and is not
  exported. While the session is locked, capture is refused entirely.
- Explicit `Disable`/`Release` do not emit unsolicited `Deactivated`/
  `Disabled`; compositor-initiated suspension emits `Deactivated` then
  `Disabled`.

### Backend session security (Pearl)

- Accept control calls only from the current unique owner of
  `org.freedesktop.portal.Desktop`; bind sessions to that owner + `app_id`.
  The existing `owner_watch`/`vanished` plumbing in `backend.zig` closes
  sessions when the frontend owner is lost. Request cancellation validates
  the owner before mutating pending operations.
- `ConnectToEIS` forwards the bridge fd with `GDBus` UnixFD handling; close
  the local copy after sending. Never log fd numbers with session identities
  beyond ordinary diagnostics.
- Bound the session table; reject duplicate `Start`, `Enable` before
  `ConnectToEIS`, unknown session handles and malformed vardicts with proper
  D-Bus errors; validate `zone_set`/`barrier_id` ranges before forwarding.

## Work phases

### Phase 0 — Contracts and upstream coordination

1. Vendor `org.freedesktop.impl.portal.InputCapture.xml` (v2) into
   `tests/fixtures/portal/` with license notices; add `InputCapture` to
   `tests/portal/generate_contracts.py`; regenerate `src/portal/contracts.zig`.
2. Draft `aqueous-input-capture-v1.xml` + consumer contract `.md` in
   `Aqueous/compositor/protocol/`, review in Aqueous, copy byte-identical XML
   to `pearl/bindings/protocols/`. Record commit pins and XML SHA-256 in this
   document once reviewed (input-activity convention).
3. Open the companion Aqueous issue/PR; agree on the bridge versioning,
   authorization socket name and approval-rendering decision.
4. Confirm minimums: `libeis-1.0 >= 1.3`, `xdg-desktop-portal >= 1.18`
   (v2 negotiation needs the frontend to read `version`; 1.22.1 verified).

### Phase 1 — Aqueous capture engine (upstream prerequisite)

Expected integration points (confirm during implementation):
`InputManager.zig`/`Seat.zig`/`Keyboard.zig` (ingress interception),
`Cursor.zig`/`PointerConstraint.zig`/`PointerWarpManager.zig` (freeze/warp
interaction), `OutputManager.zig` (zones), `LockManager.zig` (lock exclusion),
`InputActivityManager.zig` + `activity_bootstrap.c` (authorization precedent),
`global_filter.zig` (bridge visibility).

Deliverables:

1. libeis bindings (translate-c or hand-written externs; minimal documented C
   glue only where unavoidable, per language policy) and EIS endpoint
   lifecycle (socketpair fd backend, device/region publication, keymaps).
2. `InputCaptureManager.zig` + capture policy module: session table, barrier
   geometry, activation state machine, event routing, held-state cleanup,
   emergency release, lock/VT exclusion.
3. Bridge protocol implementation + `input-capture.sock` authorization.
4. Approval overlay and grant store (modes 0/1/2), permission administration
   requests.
5. Tests: geometry unit tests with mutation checks (logical coordinates,
   shared/exposed edges, inclusive endpoints, single-pixel corners, unclipped
   crossings, one-event multi-output motion); headless integration script in
   the `scripts/test-input-activity.py` style with backend-boundary devices.
6. Build option to disable the feature when libeis is absent; never ship
   test-only hooks enabled (input-activity convention).

### Phase 2 — Pearl backend interface

1. `src/portal/input_capture.zig`: bridge client on GTK's Wayland connection
   (pattern: `src/platform/wayland/warming_control.zig`), capability
   bootstrap, session table, all v1+v2 methods, four signals, properties
   (`version=2`, `SupportedCapabilities=3`), restore-data shuttling,
   mode-1 instance tracking via frontend peer lifetime.
2. `backend.zig`: add `xml_InputCapture` to the registered array,
   `InputCapture` to `implemented`, init/stop hooks; extend `method` dispatch
   and the property getter; UnixFD support in the completion path for
   `ConnectToEIS`.
3. `build.zig`: `scanner.addCustomProtocol` + `scanner.generate` for the
   bridge manager; `portal_main` already links `wayland-client`.
4. Graceful degradation: bridge absent/unauthorized → `CreateSession`/
   `Start` return a clear error; the rest of the backend is unaffected.
5. Unit tests: contract shape (`tests/portal/test_contracts.py`), vardict
   validation, session lifecycle state machine, stale-owner rejection,
   restore-data round-trip, fd hygiene.

### Phase 3 — Packaging and session integration

1. `packaging/portal/pearl.portal`: append
   `org.freedesktop.impl.portal.InputCapture` to `Interfaces`.
2. `packaging/portal/pearl-portals.conf`: add
   `org.freedesktop.impl.portal.InputCapture=pearl`.
3. `packaging/portal/install.sh` and the Arch PKGBUILD targets: dependency
   updates (`libeis` for the compositor package, `xdg-desktop-portal`
   minimum), service environment so the backend inherits
   `WAYLAND_DISPLAY`/`AQUEOUS_SOCKET` (graphical-session import already
   applies; verify for D-Bus activation).
4. Update `packaging/portal/aqueous-integration.patch` / session-runtime
   pieces if the authorization socket or service identity changes.
5. Installer/staging fixtures: `tests/portal/test_package.py`,
   `test_startup.py`, `--interfaces` output expectations.

### Phase 4 — Shell UX and administration

1. Active-capture indicator (bar/OSD via the existing session-service paths)
   driven by `Activated`/`Deactivated`/`Disabled`, so capture is never
   invisible.
2. Settings → Privacy/Permissions: list capture grants (IDs, app, capabilities,
   persistence) and revoke them via the bridge permission requests; follow
   the existing permission-editing conventions.
3. `pearlctl` diagnostics: session/grant listing and a capture status entry
   in `pearlctl report`.
4. All new user-visible strings through the i18n catalogs; regenerate
   `translations/pearl-files.pot` and pass `check-templates` before merging.

### Phase 5 — Validation and acceptance

Private (no host input/devices), mirroring Umbriel's runner and Pearl's
existing portal harnesses:

1. Private D-Bus + real frontend (`xdg-desktop-portal` 1.22.1) + Pearl backend
   + headless Aqueous with backend-boundary keyboard/pointer devices + an EI
   receiver test client (Python ctypes/libei is acceptable for tests; a Zig
   libei test client is preferred if bindings exist).
2. Cover: physical approval and virtual-keyboard rejection, async activation,
   event routing, held-state cleanup, stale releases, EIS connection reuse,
   emergency escape, absolute deltas, lock-screen exclusion, monitor
   hotplug/scale/negative-position changes, all four exterior barrier sides,
   persistence modes (allow-once, unrelated apps, empty app IDs, replay and
   escalation rejection, durable restart, active revocation), session
   teardown and frontend-owner loss.
3. Older-frontend path (`CreateSession` v1) and older-Aqueous degradation.
4. Record evidence under `artifacts/input-capture/` and link it here.

Physical acceptance (release gate, separate hardware session):

- Steam on Wayland (the issue's motivating case) and an input-sharing client
  (Deskflow/Input Leap) across a real multi-monitor layout, including
  mixed scales and negative positions.
- Emergency release and lock-screen behavior with real devices; VT switch.
- Accessibility review of the approval prompt and indicator.
- Latency sanity: captured-event delivery comparable to native input
  (methodology in the input-activity latency record).

## Compatibility

- **Older Aqueous** (no bridge global or capability): backend reports
  InputCapture unavailable; all other interfaces keep working. Capability
  discovery, never version guessing (IPC convention).
- **Older frontend** (< v2 negotiation): deprecated `CreateSession` path with
  the same approval flow. Frontends without the InputCapture portal at all
  (< 1.18) simply never call us.
- **Nested/headless sessions**: supported for private tests via
  backend-boundary devices; production nested sessions follow the
  input-activity eligibility rules.
- **No libeis at build time**: Aqueous build option disables the feature;
  Pearl packaging must then not advertise the interface (install-time or
  runtime capability check — decide in Phase 3).

## Risks and open questions

1. **libeis Zig binding surface** — EIS device/region/keymap callbacks are
   the largest new FFI surface in Aqueous; translate-c output needs review.
   Mitigation: start with pointer-only capture behind the same bridge, add
   keyboard second (capabilities are independently requestable).
2. **Held-key/modifier synchronization** across activation/deactivation and
   keymap changes is the most bug-prone area; Umbriel's rules are explicit
   and its integration runner is the model for our tests.
3. **Interaction with existing pointer machinery** (`PointerConstraint`,
   `PointerWarpManager`, cursor lock/restore, Xwayland) needs an ingress-order
   audit before implementation; interception must precede all of them.
4. **Approval prompt rendering/i18n in the compositor** — decide overlay vs
   shell-drawn prompt in Phase 0; security requirement (physical-keyboard-only
   approval) is non-negotiable either way.
5. **Multi-seat**: v1 scopes to the default seat (input-activity precedent);
   document the restriction.
6. **activation_id wraparound** and EIS sequence synchronization need
   explicit tests; apps must tolerate wrapping.
7. **One-active-capture policy**: reject vs queue concurrent sessions —
   propose reject with a clear error, matching Umbriel.
8. **Clipboard portal** (`clipboard_enabled` in `Start` results) is a separate
   frontend portal; return `false` and track as a follow-up issue.

## Acceptance criteria

- [x] Bridge XML reviewed and byte-identical in both repositories
      (`Aqueous/compositor/protocol/aqueous-input-capture-v1.xml`,
      `pearl/bindings/protocols/aqueous-input-capture-v1.xml`).
- [x] `generate_contracts.py --check` passes with the vendored v2 XML.
- [x] Backend advertises `version=2`, `SupportedCapabilities=3`; v1 fallback
      implemented for older frontends.
- [x] Private integration runner passes in isolated sessions
      (`Aqueous/compositor/scripts/test-input-capture.py`); geometry mutation
      rules covered by 14 unit tests in `input_capture.zig`.
- [x] No capture without physical-keyboard approval (virtual keyboards
      rejected); emergency Ctrl+Alt+Escape suspension verified; grants are
      identity-bound, restore consumes/replaces credentials, mode-2 store is
      0700/0600 and replay-safe.
- [x] Packaging registers the interface; installer/staging tests pass;
      degradation verified on a bridge-less session (private-bus conformance).
- [x] Translation templates regenerated and `check-templates` passes.
- [ ] Shell UX: active-capture indicator, Settings grant revocation,
      `pearlctl` diagnostics (Phase 4, open).
- [ ] Physical acceptance (Steam, input sharing, accessibility) recorded as
      pending until performed on real hardware, per release-gate convention.

## Implementation record (2026-12-03)

Delivered:

- **Aqueous**: `protocol/aqueous-input-capture-v1.xml` (+ consumer contract in
  the XML descriptions), `aqueous/input_capture.zig` (pure geometry/grant
  policy, 14 unit tests), `aqueous/eis.zig` (hand-written libeis externs),
  `aqueous/capture_bootstrap.zig` (Zig authorization endpoint, input-activity
  security model), `aqueous/InputCaptureManager.zig` (bridge, approval,
  grants, EIS endpoint, activation routing), `aqueous/InputCaptureTest.zig`
  (diagnostic control-FD fixture), ingress hooks in `Seat.zig`/`Cursor.zig`,
  `Server.zig`/`main.zig` lifecycle, global-filter blocklisting, build options
  `-Dinput-capture` / `-Dinput-capture-testing`, `build-policy.json` +
  `packaging/components/common.sh` production gate, and
  `scripts/test-input-capture.py`.
- **Pearl**: vendored `tests/fixtures/portal/org.freedesktop.impl.portal.InputCapture.xml`
  (+ baseline entry), `src/portal/input_capture.zig` (D-Bus v1+v2 interface,
  bridge client on GTK's connection, capability bootstrap client, approval
  prompt, restore shuttling, EIS fd transfer), `backend.zig` registration,
  `ffi.zig` additions, `build.zig` scanner registration, `packaging/portal`
  registration, `tests/portal/test_contracts.py` conformance section and
  `test_package.py` route count.

Verified commands (all passing):

```sh
# Aqueous (from compositor/)
zig build -Doptimize=safe                      # production, libeis linked
zig build test -Doptimize=safe                 # includes input_capture tests
zig build -Doptimize=safe -Dinput-capture-testing=true
python3 scripts/test-input-capture.py          # full private acceptance
# Pearl
zig build -Doptimize=safe
zig build test-portals -Doptimize=safe
zig build --build-file translations/build.zig check-templates
```

The private acceptance covers: capability-bootstrap authorization,
physical-keyboard-only approval with virtual-keyboard rejection and Escape
cancellation, capabilities subsets, `ConnectToEIS` fd handoff with a real
passive libei receiver, logical zones and barrier validation (interior and
diagonal denial), barrier activation with `activation_id`/EIS
`start_emulating` sequence synchronization, captured pointer motion and
keyboard keys, Release with cursor suggestion and stale-id rejection,
emergency Ctrl+Alt+Escape suspension, enable/disable cycles, session
teardown, mode-2 persistence with restore and identity-bound grants.

Decisions and deviations from the original proposal:

1. **Approval presentation**: the compositor owns the decision (physical
   Enter/R/Escape at ingress); Pearl draws an informational prompt that never
   takes keyboard focus (`accept-focus=false`), so emulated input cannot
   activate its buttons. This is the plan's fallback variant, chosen to reuse
   Pearl's GTK/i18n infrastructure.
2. **Absolute pointers** use a single previous-sample baseline reset by
   relative motion, not per-device baselines (the seat event payloads carry
   no device identity). Multi-absolute-device capture is a documented
   limitation.
3. **Keyboard**: one EI keyboard device fed from the seat's active keyboard
   group; keymap changes suspend capture before replacement. Per-keyboard EI
   devices (Umbriel) remain a refinement.
4. **Mode-1 grants** expire with their creating session or bridge loss,
   approximating the application-instance lifetime (the bridge cannot see
   D-Bus peers).
5. **Emergency chord** is compositor-controlled regardless of the session's
   captured capabilities.
6. **Grant revocation** bridge requests (`list_grants`, `revoke_grant`)
   exist; the Settings/`pearlctl` surface is Phase 4.
7. `clipboard_enabled` is always `false`; the Clipboard portal is a separate
   follow-up.

Remaining work: Phase 4 shell UX, per-keyboard EI devices and per-device
absolute baselines, lock/VT/hotplug acceptance on real hardware, Steam and
Deskflow/Input Leap physical qualification, and the accessibility review of
the prompt and indicator.

## References

- Issue: https://github.com/Seafoam-Labs/pearl/issues/198
- Impl contract: https://github.com/flatpak/xdg-desktop-portal/blob/main/data/org.freedesktop.impl.portal.InputCapture.xml
- Umbriel design: https://github.com/noctalia-dev/umbriel/blob/main/docs/design/input-capture.md
- libei: https://gitlab.freedesktop.org/libinput/libei
- Local precedents: `Aqueous/compositor/protocol/aqueous-input-activity-v1.md`,
  `pearl/docs/PLUGIN_INPUT_ACTIVITY_IMPLEMENTATION_PLAN.md`,
  `pearl/src/platform/wayland/warming_control.zig`,
  `pearl/tests/portal/generate_contracts.py`.
