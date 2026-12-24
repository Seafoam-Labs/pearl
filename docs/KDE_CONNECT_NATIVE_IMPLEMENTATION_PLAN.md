# Native KDE Connect implementation plan

Status: proposed. Decisions recorded; implementation not started.

Scope: Pearl session shell (Zig 0.17.1, GTK4, existing GIO bindings). Pearl
implements the KDE Connect protocol v8 directly and does not depend on
`kdeconnectd`, Qt, KDE Frameworks, `openssl`, or vendored upstream code. The
service runs in the Pearl process and integrates with Pearl's existing
notifications, clipboard, media, audio, file chooser, settings and bar
surfaces.

The user-visible behavior is modelled on GSConnect (GNOME Shell's KDE Connect
implementation): a panel indicator and per-device menu, device headers with
battery and cellular signal, actions such as ring/share/commands/messaging,
notification mirroring with replies and actions, clipboard sync, remote media
control, SMS messaging and contact resolution. KDE Connect and GSConnect are
read-only protocol and behavior references; they are not copied or translated.

## Decision record

1. **Native protocol, no daemon.** Pearl owns discovery, TLS links, pairing,
   packet framing, payload transfers and plugin behavior in Zig. No
   `kdeconnectd`, Qt, KDE, `kdeconnect-cli`, or external certificate tooling.
   TLS uses the GIO bindings already imported by Pearl; identity certificates
   are generated and parsed with Zig crypto/DER code.
2. **SMS is required.** SMS conversations, sending, replies and attachments are
   a release gate, not an optional late feature. Contact resolution is included
   because SMS threads need names rather than raw numbers.
3. **Remote input is deferred.** Mousepad, presenter, remote keyboard and
   remote-control packets are not advertised or exposed in UI until Aqueous
   provides an authenticated virtual-input mechanism.
4. **Separate store.** KDE Connect identity, trusted devices, settings, plugin
   state and caches live under a dedicated `$XDG_CONFIG_HOME/pearl/kdeconnect/`
   and `$XDG_CACHE_HOME/pearl/kdeconnect/` store. KDE-specific data is not added
   to `preferences.json`; bar placement continues to use `bar.groups`.
5. **Settings use the existing authenticated settings endpoint.** The standalone
   Settings app talks to the shell through `settings.sock`
   (`src/settings/server.zig`, `client.zig`, `backend.zig`, `live_backend.zig`).
   A new KDE Connect live page and typed operations are added there. The
   Settings app never edits the KDE Connect store directly and no second socket
   is introduced.
6. **Explicit conflict state.** If another KDE Connect implementation or process
   occupies the protocol ports, Pearl enters a visible conflict state. It does
   not fall back to another port or silently share discovery with another stack.
7. **Zig-first implementation.** All production code is Zig. Python is used only
   for test harnesses/fake peers, as allowed by project rules. Upstream source
   is used to derive protocol behavior and small test vectors; no upstream code
   is copied into the repository.

## Protocol reference

Behavior and test vectors are derived from the KDE Connect protocol v8
implementation and GSConnect's use of it. Relevant upstream reference points:

- `core/backends/lan/lanlinkprovider.cpp`: UDP/TCP discovery, identities,
  connection role inversion, protocol version/port limits, rate limits,
  certificate checks.
- `core/networkpacket.cpp`: newline-delimited JSON packet format and payload
  metadata.
- `core/deviceinfo.h`: identity validation, device types, ID/name sanitization.
- `core/backends/pairinghandler.cpp`: pairing state machine, timestamp rules,
  verification key.
- `core/kdeconnectconfig.cpp`: identity/certificate generation and trusted
  device storage.
- `plugins/*/*.h` and `kdeconnect-android` plugin sources: packet fields,
  versions and attachment formats.
- GSConnect `src/service/backends/lan.js`, `core.js`, `device.js` and
  `src/service/plugins/*.js`: observable behavior, edge cases and menu semantics.

Protocol constants and rules to implement exactly:

- Protocol version **8**; reject lower versions. Do not advertise capabilities
  for unimplemented plugins.
- Discovery UDP port **1716**. TCP control listeners use **1716–1764**. Payload
  transfers use **1739–1764**.
- Identity packets are newline-terminated JSON `kdeconnect.identity` lines.
  - Discovery body: `deviceId`, `deviceName`, `protocolVersion`, `tcpPort`.
  - Connection body: the same fields plus `targetDeviceId` and
    `targetProtocolVersion`.
  - Post-TLS full identity: `deviceId`, `deviceName`, `deviceType`,
    `protocolVersion`, `incomingCapabilities`, `outgoingCapabilities`.
- After TLS on protocol v8, both peers exchange full identity packets and must
  verify that the post-TLS `deviceId` and `protocolVersion` match the pre-TLS
  identity.
- TLS uses self-signed peer certificates whose subject common name is the
  device ID. Follow KDE Connect's role convention:
  - **Control connection:** the TCP connector is the TLS server; the TCP
    acceptor is the TLS client.
  - **Payload transfer:** the sender listens as TLS server; the receiver
    connects as TLS client.
- Packet wire format: one compact JSON object per line terminated by `\n`:
  `{ "id": <epoch-ms>, "type": "<packet type>", "body": { ... } }`.
  Payload-bearing packets additionally carry `payloadSize` and
  `payloadTransferInfo` (usually `{ "port": <n> }`).
- Device IDs match `^[a-zA-Z0-9_-]{32,38}$`. Device names are filtered by
  removing `"',;:.!?()[]<>` and truncating to 32 characters. Device types are
  `desktop`, `laptop`, `phone`/`smartphone`, `tablet`, `tv`, or unknown.
- Identity line limit is 8 KiB. Enforce bounded packet lines, JSON depth and
  item limits, connection rate limits (including KDE's ~500 ms per IP/device
  throttle), a limit on unpaired connections (KDE uses 42), and handshake
  timeouts.
- Pairing uses `kdeconnect.pair` with `pair: true` plus a timestamp; rejection
  uses `pair: false`. Require timestamp skew ≤ 1800 seconds and a ~30 second
  pairing timeout. The verification key is the first 8 uppercase hex characters
  of SHA-256 over the larger-first sorted certificate SPKI DER values followed
  by the pairing timestamp in decimal ASCII. Store the peer certificate on
  success and reject later certificate changes; refuse protocol downgrades for
  trusted devices.
- `payloadSize` may be `-1` for an unbounded stream; bound it in Pearl, verify
  announced sizes, and never allocate the whole payload in memory. Where a
  `payloadHash` is present (MD5 is used by KDE for notification icon cache
  names), validate it as a bounded cache/integrity check, not as a security
  primitive.

## Architecture

```mermaid
flowchart LR
    Peer[KDE Connect phone / desktop] <-->|UDP 1716 discovery; TCP/TLS 1716-1764; payload 1739-1764| Core[kdeconnect core]
    Core --> Device[device + plugin registry]
    Device --> Service[Pearl KDE Connect service]
    Service --> Store[(pearl/kdeconnect store)]
    Service --> UI[bar widget / popup / dialogs]
    Service --> Notif[notifications service]
    Service --> Clip[clipboard service]
    Service --> Media[media / MPRIS]
    Service --> Audio[audio / telephony]
    Service --> Settings[settings live backend]
```

Proposed source layout under `src/kdeconnect/`:

- `protocol.zig`: packet encode/decode, identity/device validation, capability
  sets, packet constants, bounded JSON parsing and serialization.
- `cert.zig`: ECDSA P-256 key generation, self-signed X.509 DER/PEM creation
  and parsing, peer certificate CN and SPKI extraction, verification-key
  derivation, certificate equality/pinning.
- `pairing.zig`: pure pairing state machine (not paired, requested, requested
  by peer, paired), timeout, cancel, unpair, certificate mismatch, downgrade.
- `store.zig`: identity/trusted-device store, settings schema, atomic writes,
  permissions, cache management.
- `link.zig`: UDP discovery/broadcast, TCP listeners/clients, identity exchange,
  GIO TLS wrapping, keepalive/timeouts, duplicate suppression, reconnect and
  network-change handling.
- `transfer.zig`: payload upload/download, TLS roles, streaming, size/hash
  checks, cancellation, progress, temporary files and safe naming.
- `device.zig`: per-device lifecycle, capability/plugin dispatch, send queue and
  connection state.
- `plugins/*.zig`: one Zig module per implemented plugin, declaring incoming and
  outgoing capabilities, actions and packet handlers.
- `policy.zig`: pure formatting, validation and presentation helpers suitable
  for the GTK-free test root.

Pearl integration lives in `src/services/kdeconnect.zig` (GLib main-loop adapter
and service API), `src/desktop/kdeconnect_view.zig` (device menu/pairing/share
handling), a messaging window/dialog module, and the settings view described
below. Pure protocol/state modules must not depend on GTK; transport and service
adapters use asynchronous GIO operations only, never blocking the GTK main loop.

## Identity, discovery, links and pairing

- Generate a Pearl identity on first service start: random 32-char device ID,
  sanitized hostname, detected device type, protocol version 8, capabilities
  derived from implemented plugins, and a self-signed ECDSA P-256 certificate
  with CN = device ID. The private key and certificate are stored with `0600`
  file permissions in a `0700` directory.
- Implement X.509 DER/PEM construction and parsing in Zig. `std.crypto` provides
  ECDSA P-256 primitives; a small DER encoder builds a minimal self-signed
  certificate with the required CN and SPKI. Use GIO `TlsClientConnection` and
  `TlsServerConnection` to perform the TLS handshake and wrap GIO sockets. Phase
  0 must confirm GIO's TLS backend accepts the generated key/certificate encoding
  (PKCS#8 or SEC1 private key as required) in both roles.
- Discovery runs over UDP 1716. Broadcast Pearl's discovery identity, rebroadcast
  on network changes, and optionally send to user-configured custom addresses.
  Validate incoming discovery identities, ignore self and loopback/own
  broadcasts, apply rate limits, then initiate a TCP connection to the
  advertised port range. Discovered duplicates resolve by device ID and keep one
  valid link.
- Incoming TCP connections read and validate the pre-TLS identity, bound its
  size and wait time, wrap the connection as TLS client, then exchange full
  post-TLS identities. Outgoing TCP connections send the connection identity,
  wrap as TLS server, then exchange full identities. Use keepalive settings and
  bounded handshake/identity timeouts; close and retry links on network loss.
- Verify the peer certificate CN against the identity device ID. For trusted
  devices, compare the certificate with the pinned certificate and unpair on
  mismatch. For untrusted connections, permit only identity/pairing packets.
- Pairing requests are explicit: show the device and verification key in UI,
  allow accept/reject, expire after the pairing timeout, and propagate rejects.
  Never auto-accept. Store trusted device ID, certificate and metadata only
  after successful pairing.
- mDNS discovery is not required for v1; custom addresses cover broadcast-
  filtered networks. Bluetooth link providers are out of scope.

## Packets, transfers and plugins

- Cap packet line size (8 KiB for identity; a policy limit such as 1 MiB for
  general packets), JSON nesting, array/object sizes and text lengths. Reject
  malformed UTF-8/JSON and unknown required fields safely. Keep one serialized
  send queue per link and coalesce reads/writes asynchronously.
- Payload transfers open a separate TLS connection on the negotiated port,
  authenticate the peer certificate, stream with fixed-size buffers, enforce
  announced size limits, verify optional hashes, report progress, support
  cancellation and remove partial files on failure. Rejecting a transfer
  follows KDE Connect's connection-and-close convention so senders do not hang.
- File destinations use a sanitized basename only (no absolute paths, `..`,
  path separators or control characters), a private temp file, no-follow/
  exclusive creation where possible, automatic rename on collisions like KDE
  Connect, and atomic rename. Respect the configured download directory and
  size limits.
- Implement plugins incrementally and advertise only their capabilities:
  - `battery`, `connectivity_report`, `ping`, `findmyphone`
  - `share` (text/URL/file sending and receiving)
  - `notification` (bidirectional notifications, replies, actions, icons)
  - `clipboard` (text/image/file with opt-in sync and privacy filters)
  - `runcommand`/`remotecommands` (user-configured allowlist, no arbitrary
    default shell execution)
  - `mpris` (bidirectional media control; phone player export)
  - `telephony` and `systemvolume` (notifications, mute, audio integration)
  - `contacts` and `sms` (required, see below)
- Remote input (`mousepad`/`presenter`/`remotekeyboard`) is not advertised.
- SFTP is not in the first implementation; it depends on a host mount/SSH stack
  and may be evaluated separately later.

## SMS and contacts (required)

SMS is part of the release scope and must be tested against the Android app.

### Protocol

Capabilities:

- Incoming: `kdeconnect.sms.messages`, `kdeconnect.sms.attachment_file`
- Outgoing: `kdeconnect.sms.request`, `kdeconnect.sms.request_conversations`,
  `kdeconnect.sms.request_conversation`, `kdeconnect.sms.request_attachment`

Implementation:

- Parse **version 2** `kdeconnect.sms.messages` packets: `messages` array with
  `event` bitmask, `body`, `addresses: [{address}]`, `date`, `type`,
  `thread_id`, `read`, optional `sub_id`, and optional `attachments` entries
  `{part_id, mime_type, encoded_thumbnail, unique_identifier}`. Tolerate numeric
  or string JSON forms used by Android where safe, validate bounds, and reject
  unknown packet versions rather than misinterpreting them. A version 1 adapter
  is added only if supported Android versions require it.
- Request thread summaries with `kdeconnect.sms.request_conversations` and
  thread history with `kdeconnect.sms.request_conversation`
  (`threadID`, optional `rangeStartTimestamp`, `numberToRequest`). Merge
  paginated results and pushes, handle equal timestamps and deduplicate repeated
  messages.
- Send messages with `kdeconnect.sms.request` version 2: `addresses`,
  `messageBody`, optional `attachments` (`fileName`, `base64EncodedFile`,
  `mimeType`), and `sub_id` when replying on a known SIM. Include legacy
  `phoneNumber` only if needed for older phone compatibility. Treat sending as
  queued until the phone pushes the updated message; do not claim delivery
  without confirmation.
- Request attachment payloads with `kdeconnect.sms.request_attachment`
  (`part_id`, `unique_identifier`) and receive `kdeconnect.sms.attachment_file`
  with `filename` plus payload. Validate base64/decoded sizes, MIME/file names
  and payload limits; preview bounded `encoded_thumbnail` values.

### Contacts

Implement the contacts plugin (vCard 2.1 response/request packet family) with a
bounded parser and cache for names, numbers and avatars. Normalize phone numbers
for matching using the same general suffix/format rules as KDE Connect/GSConnect,
and fall back to the raw number when no contact matches. Do not persist SMS
bodies; contacts cache is bounded and clearable.

### Messaging UI and notifications

- Add a per-device **Messaging** window opened from the device menu, SMS
  notifications, or reply actions: thread list, conversation history with
  pagination, direction and timestamp display, unread markers, composer,
  attachment picker/preview and SIM choice derived from `sub_id` values.
- Replyable phone notifications use `kdeconnect.notification.reply`. SMS or
  missed-call notifications without a reply ID may open a prefilled compose view
  only when the sender can be resolved unambiguously; never send automatically.
- SMS packet updates keep the thread UI and unread state fresh; notification
  mirroring remains responsible for alerting so an SMS is not announced twice.
  Phone-side sending/MMS failures are not reliably reported by the protocol;
  show queued/pending states and surface errors that are actually observable.
- Conversation bodies live in a bounded in-memory cache per device; after
  restart, history is requested again. Hide/close messaging UI and block sends
  under session lock; clear composer text on close and never log message bodies,
  numbers, attachment paths or notification text.
- Test v2 message/attachment fixtures, pagination and timestamp ties, optimistic
  send reconciliation, multi-SIM preservation, contact normalization,
  attachment request/payload/cancel/path safety, notification reply routing and
  messaging UI accessibility.

## Pearl integration

### Widget and popup

- Register one `kdeconnect` builtin bar widget (`src/desktop/policy.zig`,
  `src/settings/bar_model.zig`, `src/desktop/bar.zig`,
  `src/ui/surfaces/manager.zig`), opening a `kdeconnect` popup pane.
- Match GSConnect's default single-indicator model with optional per-device
  indicator mode (implemented inside the widget host, similar to tray items, or
  via a dynamic bar-item mechanism if added).
- Device sections show device icon/name, battery percentage/charging state and
  cellular type/signal icons. Device menu actions follow GSConnect's ordering
  where supported: SMS/messaging, ring, commands, share, and other implemented
  plugin actions; unsupported actions are hidden.
- Pairing prompts show device name, verification key, accept/reject and expiry.
  Conflict, error, unpaired, unreachable and certificate-mismatch states have
  explicit UI.

### Notifications

- Integrate the notification plugin with Pearl's notification server/model
  (`src/services/notifications.zig`, `src/services/notification_policy.zig`,
  `src/desktop/notifications.zig`): create Pearl records for phone notifications,
  map icons, title/body, actions, default action, replyable notifications,
  dismiss/update/withdraw, priority/silent flags and app filters.
- Extend Pearl's notification UI only as needed for replies (inline entry or a
  reply dialog), action buttons and TOTP copy behavior. Forward eligible local
  Pearl notifications to paired phones, excluding notifications that originated
  from a phone, with loop-prevention markers and existing DND/filter/lock rules.
- Pairing, battery low/full, file-transfer and telephony events use the same
  notification service with explicit actions; do not duplicate notices from
  multiple plugins.

### Clipboard, media and audio

- Clipboard integration hooks into `src/services/clipboard.zig` and its
  `ext-data-control` selection/offers. Auto-sync is off by default with explicit
  send and opt-in send/receive settings. Preserve password-manager/sensitive
  exclusions, apply size/type limits, prevent echo loops with timestamps/content
  comparison, and define whether received content enters history (default:
  avoid hidden capture; mark/clear appropriately). Support text, image and file
  clipboard variants where the protocol and size limits allow.
- MPRIS: watch/export host players to the phone and expose phone players as
  local MPRIS players (or in Pearl's media view/export path), with album-art
  payloads cached boundedly. Use `src/services/mpris.zig` and the media surface
  as the host integration point.
- Telephony: map ringing/talking/missed-call events to notifications, optional
  audio ducking/media pause via `src/services/audio.zig` and the media service,
  and a mute action. System-volume requests map to Pearl's audio sinks/streams.

### Files, lifecycle and background effects

- Sharing uses Pearl's file chooser/portal and configured download directory;
  incoming files produce progress/cancel/success notifications with
  open/show-in-folder actions where supported.
- Service start/stop follows the Pearl session lifecycle. On session lock,
  block pairing, sending, clipboard and messaging actions and follow Pearl's
  notification privacy policy. Keep links alive only while the session owns the
  service; stop listeners and clean up sockets/transfers on shutdown.

## Dedicated store

Layout under Pearl-owned paths:

- `$XDG_CONFIG_HOME/pearl/kdeconnect/`
  - `identity/private-key.pem` (`0600`), `identity/certificate.pem`
  - `settings.json`: global settings (device name, custom device addresses,
    download directory, clipboard send/receive flags, indicator mode,
    notification app filters, local command allowlist, plugin defaults)
  - `devices/<device-id>/certificate.pem`: pinned peer certificate
  - `devices/<device-id>/device.json`: name, type, protocol version, paired
    state, enabled plugins, menu actions, last connection metadata
- `$XDG_CACHE_HOME/pearl/kdeconnect/`
  - bounded icon cache, album-art cache, optional contacts cache/avatars,
    pruned on startup and unpair/clear.

Rules:

- Versioned, strict schemas with bounded sizes/counts; atomic temp-file and
  rename writes; profile integrity checks; private-key permissions enforced.
- Only the in-shell KDE Connect service writes this store. Settings edits go
  through the live backend operations below.
- Never persist SMS bodies, notification text, clipboard contents, transfer
  payloads or temporary files. Test hooks override config/cache roots and allow
  deterministic identity/time injection.
- Bar placement continues to use Pearl `bar.groups`; no KDE fields are added to
  `preferences.json`.

## Settings app integration

Use the existing authenticated settings endpoint and live-service framework:

```mermaid
flowchart LR
    View[settings app kdeconnect_view] --> Client[settings/client.zig]
    Client -->|settings.sock session protocol| Server[settings/server.zig]
    Server --> Backend[Backend.handle]
    Backend --> Live[Live.kdeconnect adapter]
    Live --> Service[services/kdeconnect.zig]
    Service --> Store[(pearl/kdeconnect store)]
```

Proposed implementation:

1. **Route and page**
   - Add `Route.kdeconnect` to `src/desktop/settings_navigation.zig` in the
     Connections group (non-compact), with title, icon, search keywords and
     `pearlctl settings show --page kdeconnect` support.
   - Add route cases in `src/settings/window.zig` and `preference_pages`/live
     page selection. Add an optional `kdeconnect` capability to
     `src/settings/protocol.zig` so mismatched frontends hide/disable the page.

2. **Live backend adapter**
   - Add `kdeconnect: *services.KdeConnect` to `Live` in
     `src/settings/live_backend.zig`, wired from `src/core/application.zig`.
   - Add `kdeconnect: ?Owner` to `Live.Scope`; `Live.enter(.kdeconnect)` acquires
     a view lease, and `release`/lock/session-change releases it through the
     service ownership mechanism.
   - Add `Pending`/`busy`/`failure` handling so operation receipts and page
     disable states work like existing live services.

3. **Protocol operations and snapshots**
   - Add optional `kdeconnect` data to `live_protocol.Page`: availability,
     conflict reason, generation/revision, pending/error state, global settings
     and bounded device entries (ID, name, type, paired/reachable/connection,
     pending pairing request serial + verification key, supported/enabled
     plugin flags). Never include secrets or raw certificates in ordinary UI
     snapshots; expose certificate fingerprint metadata only if needed.
   - Add `kdeconnect.action` with view/operation/generation/device and actions
     `pair`, `cancel_pair`, `accept_pair`, `reject_pair`, `unpair`, `connect`,
     `refresh`, `retry_conflict`. Pairing accept/reject requires the pending
     request serial; first valid actor wins, stale actors receive a stale error.
   - Add `kdeconnect.setting` with view/operation/revision plus typed, validated
     fields (device name, custom addresses, download directory, clipboard flags,
     indicator mode, per-device plugin enable, notification app filters, local
     command allowlist). Validate in the view and authoritatively in the shell;
     return receipts using the existing operation ledger.
   - All mutations go through the existing `liveMutate` path and require the
     unlocked session and a `kdeconnect` view lease. Service changes notify the
     existing `settings_observer` so `Server.preferencesChanged` refreshes
     subscribed Settings clients.

4. **Settings UI**
   - Add `src/settings/kdeconnect_view.zig`, created from
     `src/settings/live_view.zig` for `Route.kdeconnect` (same pattern as
     `network_view.zig`): conflict banner, device list with pairing/unpair/
     connect controls and verification-key prompt, per-device plugin toggles,
     clipboard/indicator options, download directory/custom addresses and
     notification filter/command editors.
   - Use existing `editor.request(...)` and operation receipts. KDE Connect
     changes apply immediately as live service changes; they are not stored in
     Pearl's main preferences draft.

## Conflict handling

Implement an explicit service state (`disabled`, `stopped`, `conflict`,
`running`) rather than silent fallback:

- On startup/enable, check known KDE Connect service owners on the session bus
  without activating them (`org.kde.kdeconnect`, `org.gnome.Shell.Extensions.GSConnect`,
  and Valent's service name when known).
- Attempt to bind Pearl's protocol sockets on the standard ports (UDP 1716 and
  TCP 1716). Do not fall back to 1717–1764 when port 1716 is occupied; enter
  conflict with the specific reason instead. Use a private runtime lock file to
  prevent a second Pearl service instance.
- Watch `NameOwnerChanged` for known implementations while running. If another
  stack appears, stop listeners/links and transition to conflict.
- Bar widget, popup, Settings page and `pearlctl kdeconnect status` show the
  conflict reason and how to resolve it (disable the other implementation or
  free the occupied port). Provide an explicit Retry action and re-check when
  the conflicting bus name disappears.
- Tests cover occupied TCP/UDP ports, known-bus-name presence, a competitor
  appearing after startup, and retry after removal: no advertisement, listeners
  or pairing actions while conflicted.

## Security and privacy requirements

- Enforce TLS on all control/payload connections; only pre-TLS identity exchange
  and discovery datagrams are plaintext. Verify cert CN equals device ID,
  enforce pinned certs for trusted devices, and unpair on mismatch.
- Pairing requires explicit acceptance on both sides, verification-key display,
  timestamp bound and timeout. Never auto-accept pairing or silently trust a
  changed certificate.
- Treat all remote data as untrusted: device names, notification text/actions,
  SMS bodies/addresses, file names, contacts, URLs and capability strings. Cap
  sizes/counts, sanitize display text, never evaluate markup/HTML, and never
  interpolate remote input into shell commands or object paths.
- Remote command execution is allowlist-only and user-configured. Remote input
  is disabled until Aqueous supplies a safe input-injection interface.
- Do not log private keys, pairing codes, notification bodies, clipboard
  contents, SMS bodies/numbers, attachment paths or file contents.
- Respect session lock and lifecycle state for all mutations, notifications,
  clipboard, messaging and UI.
- Fuzz or table-test packet, identity, certificate DER and payload parsers;
  enforce connection limits, transfer limits, cancellation cleanup and timeouts.

## Testing and validation

1. **Unit tests** (`src/tests.zig`):
   - packet framing/JSON validation/limits; identity ID/name/type validation.
   - pairing state machine, proof of verification-key formula against fixed
     certificate fixtures, timeout/skew/downgrade/cert-mismatch cases.
   - X.509 DER/PEM generation/parsing, CN/SPKI extraction, key permissions.
   - payload filename sanitization, size accounting, cancellation and partial
     file cleanup; filename conflict handling.
   - plugin models: battery/connectivity mapping, notification formatting/reply/
     action mapping, contacts vCard parser/number normalization, SMS thread/
     message merge/pagination, clipboard loop prevention.

2. **Protocol integration** with a fake peer (Python test harness or Zig helper
   over a private network namespace/sockets):
   - UDP discovery, TCP control roles and TLS both directions, identity exchange,
     packet round trips, rate limits, duplicate links, reconnect and keepalive.
   - Pairing both directions, cert/CN mismatch, timestamp skew, timeout, unpair,
     protocol <8 rejection, post-TLS identity mismatch.
   - Payload upload/download both directions: small/large streams, size/hash
     mismatch, truncation, cancel, path traversal and concurrent transfers.
   - SMS v2 messages, thread requests/pagination, send requests, attachment
     request/payload, contacts vCard sync, multi-SIM; notification replies and
     echo prevention.

3. **Pearl UI/settings integration** under nested Aqueous:
   - bar widget/popup, pairing prompt/key/accept/reject, device removal, share
     dialogs, transfer progress/cancel, messaging window and notification reply
     flow; accessibility/focus/keyboard behavior.
   - settings endpoint: capabilities, page enter/leave lease, operations,
     receipts, stale generation/revision, lock release, live refresh, conflict
     banner and retry; `settings show --page kdeconnect`.
   - persistence across restart: identity, trusted devices, settings, plugin
     toggles; corrupt store migration/recovery; conflict startup behavior.

4. **Real-device validation:** current KDE Connect Android over Wi-Fi covering
   discovery, pairing, battery/signal, file/text/URL sharing, notifications with
   reply/actions/dismiss, clipboard, MPRIS, telephony/system volume and SMS/MMS
   (including attachments and replies). Validate IPv4/IPv6 discovery, custom
   addresses, network changes and coexistence conflict with a running
   `kdeconnectd`/GSConnect.

5. **Build/test steps:** register pure tests in `src/tests.zig`; add integration
   suites such as `test-kdeconnect-native` and `test-kdeconnect-settings` in
   `build.zig` following existing nested-Aqueous/private-service harnesses. Add
   deterministic test hooks for config/cache roots, identity and time.

## Phases and exit criteria

### Phase 0 — Feasibility spike

- Zig-generated ECDSA P-256 self-signed X.509 certificate/key accepted by GIO
  TLS client and server roles; implement certificate CN/SPKI parsing and
  verification key.
- UDP discovery, TCP connection, inverse TLS roles, post-TLS identity exchange,
  pairing with a real KDE Connect Android device, and `kdeconnect.ping`.
- Conflict detection probe for known D-Bus names and port 1716.
- **Exit:** Pearl is discoverable and pairable without `kdeconnectd`; pairing key
  and certificate pinning match protocol expectations; no external key tools.

### Phase 1 — Protocol core and headless service

- `protocol.zig`, `cert.zig`, `pairing.zig`, `store.zig`, `link.zig`,
  `transfer.zig`, `device.zig`, plugin framework; plugins `battery`,
  `connectivity_report`, `ping`, `findmyphone`.
- Bounded parsers, rate limits, reconnect/network-change handling, trust store,
  certificate pinning, unit tests, fake-peer protocol tests, diagnostic status.
- **Exit:** reliable discovery/pairing/reconnect against Android; battery,
  signal, ping and ring work; malformed-input/rate-limit tests pass.

### Phase 2 — GSConnect-style shell UX, sharing and notification base

- Bar widget, device popup, pairing prompt, device/unpair state, share
  text/URL/file with transfer progress/cancel, command submenu; notification
  plugin base needed for pairing/transfer notifications and phone notification
  mirroring.
- File chooser/downloads integration and path safety tests.
- **Exit:** Android pairing/share/transfer flows work end-to-end; UI is keyboard
  and screen-reader usable; nested Aqueous UI tests pass.

### Phase 3 — SMS and contacts (required release gate)

- `sms` and `contacts` plugins, v2 messages/requests/attachments, thread model,
  contact normalization/cache, messaging window, notification reply/SMS
  integration, tests with fake peer and real Android.
- **Exit:** thread list/history pagination, send/reply, attachments, contact
  names, multi-SIM preservation and notification reply flows pass; no SMS bodies
  persisted.

### Phase 4 — Remaining GNOME-like integrations and polish

- Notification mirroring both ways with actions/reply/filter/lock/loop
  handling; clipboard sync with privacy rules; MPRIS export/control; telephony
  and audio ducking; system volume.
- Settings app page through the live backend (route, snapshot, operations,
  view), conflict UI/retry, CLI status/actions, security/perf/fuzz hardening,
  translation strings (`dtr`; no `.pot` commits from feature branches), docs
  and packaging metadata.
- **Exit:** agreed feature set passes nested-Aqueous and real-device validation;
  no `kdeconnect` runtime dependency; conflict state is explicit; security tests
  cover hostile packets and sensitive data.

## Deferred and out of scope

- Remote input / mousepad / presenter / remote keyboard until Aqueous provides
  authenticated virtual input.
- SFTP mount/browse unless a later decision adds a host mount stack.
- Bluetooth link provider, legacy protocol versions, mDNS discovery (custom
  addresses cover v1 discovery gaps), and running alongside another KDE Connect
  implementation.
