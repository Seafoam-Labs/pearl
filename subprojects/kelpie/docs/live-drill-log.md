# Live drill log

Includes pre-TOFU dev-stack drills (2026-12-18) and the beta-target
production-guild cutover and post-TOFU verification (2026-12-25).

Recorded 2026-12-18 against the deployed dev stack
(`https://yr19kot2yd.execute-api.us-east-1.amazonaws.com`,
`wss://75n0bdsj96.execute-api.us-east-1.amazonaws.com/prod`) with throwaway
machine-ids, private D-Bus, and `~/.config/kelpie/` dev state.

## Staging install and packaging

- `zig build test-package` passed from a clean copied tree with
  `LIBPEARL_PREFIX=/usr/share/zig/libpearl` and `DESTDIR` install using
  `-Dsystem-core=true -Doptimize=safe -Dcpu=baseline`.
- Installed tree matches the package allowlist; no tests, secrets, or
  development files are present; `/usr/bin/kelpied` has no GTK/libpearl
  dependency; `/usr/bin/kelpie` links `libpearl-1.so.0` and has no `gtk_mcp`
  dependency.
- `systemd-analyze verify`, `desktop-file-validate`, `appstreamcli validate`
  and XML validation pass for the staged manifests.
- D-Bus activation on a private bus starts the installed daemon from the staged
  path; the first installed `kelpictl status --json` call succeeds, the daemon
  creates `device.key`/`identity.json`/`state.db` with modes 0600/0644/0600 and
  shuts down cleanly on SIGTERM.
- The installed app binary launches on the session display and stays running
  (`timeout 5` exited 124 with no crash; only the session's missing
  accessibility-bus warning). `--version` reports `0.1.0` for all three
  binaries.

## Dev-stack regression references

- `dev_client.py probe` passed (healthz, auth negatives, route/query errors,
  owned-chat history, replay-window info, stale timestamp, WSS valid/tampered/
  unknown-device handshakes).
- `dev_client.py e2e --full --staff-reply` passed: open chat, list, history and
  `after=` cursor, `client_msg_id` dedupe, presigned attachment PUT, send with
  attachment, re-download byte match, never-uploaded rejection, live staff
  push, close, and `chat.closed` push. Re-run after the drills with the same
  result.

## WSS idle, ping and rollover

Command: `KELPIE_DEV_DRILLS=1 python3 tests/e2e/drills.py --artifact-dir
/tmp/kelpie-drills wss-rollover`.

- Connection held online through the 10-minute idle window.
- Client PING frames emitted at +300.1 s and +600.2 s; no socket close during
  the idle window.
- The >=110-minute live rollover portion was stopped early by request and left
  for a later run; the unit/integration rollover tests with an injected clock
  remain green.

## Network cut and reconnect

Command: `KELPIE_DEV_DRILLS=1 python3 tests/e2e/drills.py network-kill`.

The daemon ran inside a `pasta` network namespace; `nft` dropped traffic and
`ss -K` reset its sockets for an 8-second outage, then rules were flushed.

- Daemon logged `connection.offline code=NETWORK` immediately after the cut.
- A message sent through the D-Bus API queued as pending in the outbox.
- A staff reply posted to the Fluxer thread during the outage produced no
  `message.received` push.
- After restore, the daemon reconnected, completed catch-up, recovered the
  missed staff reply exactly once, and flushed the queued message exactly once
  as sent (no duplicates).

## Bot restart catch-up

Command: `KELPIE_DEV_DRILLS=1 python3 tests/e2e/drills.py bot-restart`.

- `run_bot_local.sh --pause-ecs` paused ECS and ran the local gateway; ECS
  tasks were waited to `STOPPED` before trusting local-only delivery to avoid
  the ECS draining window.
- Local gateway delivered a live staff push.
- After killing the local gateway, a staff reply posted to Fluxer produced no
  push for 8 seconds.
- `Refresh` triggered catch-up via `GET /v1/chats/{id}/messages?after=...`
  (history lazy-sync) and recovered the staff reply exactly once.
- A restarted local gateway delivered the next live staff push. ECS
  desiredCount was restored to 1 and the service returned to running.

## Revocation

Command: `KELPIE_DEV_DRILLS=1 python3 tests/e2e/drills.py revocation`.

- Device revoked in DynamoDB while a daemon socket was open.
- Accepted window: a staff reply posted after revocation still arrived over the
  pre-existing socket and was cached once; daemon stayed online until its next
  request.
- An HTTP `SendMessage` through the daemon observed 403 `DEVICE_REVOKED`;
  daemon logged `device.revoked code=DEVICE_REVOKED`, entered `revoked`, marked
  the pending outbox item failed, kept cached chats readable, and produced no
  retry traffic during a 5-second observation.
- Restarting the daemon against the same revoked device hit WSS handshake
  refusal (`ws.closed code=HANDSHAKE_FAILED`), resolved through the HTTP probe
  to `device.revoked code=DEVICE_REVOKED`, and entered terminal `revoked`.
- The app's revoked banner/copy path is covered by the GTK-free view-model
  banner tests; the daemon terminal state drives it.
- The throwaway device was restored, its chat closed, and its row deleted from
  DynamoDB.

## Cleanup and observations

- Test chats were closed; all throwaway device rows created by the drills were
  deleted from DynamoDB, including the partially exercised WSS idle drill.
- Backend observation: history lazy-sync stores the raw Fluxer `timestamp`
  (for example `2026-12-18T18:30:18.781Z`) while other server timestamps are
  `YYYY-MM-DDTHH:MM:SSZ`. The client timestamp validator now accepts optional
  1-9 fractional-second digits before `Z` (other shape/range checks remain
  strict), matching the UI's fractional-second handling.
- D-Bus activation initially raced the first method call: the daemon acquired
  its bus name before exporting the object, so the activation-queued call
  failed. `Service.start` now exports the object before requesting the name;
  the staging activation test covers the first-call path.

## Production-guild cutover and post-TOFU verification (2026-12-25)

Target: production `Seafoam Labs` guild `1491098623729061280`, forum
`kelpie-support` `1586093249443926019`, existing AWS stack
(`https://yr19kot2yd.execute-api.us-east-1.amazonaws.com`,
`wss://75n0bdsj96.execute-api.us-east-1.amazonaws.com/prod`).

### Cutover and cleanup

- Session-token guild access verified for `Seafoam Labs` with
  `X-Fluxer-Features: channel_threads` (`MANAGE_GUILD`/admin, `mfa_level: 0`).
- Installed the existing `kelpie-dev` application (`1579935648918274048`) into
  the production guild; role mask `326954503184` includes `MANAGE_THREADS`
  and `MANAGE_WEBHOOKS`.
- Created `kelpie-support` forum `1586093249443926019` (type 15, no
  `REQUIRE_TAG`).
- `scripts/dev/fluxer_dev.py check` and `scripts/dev/dev_preflight.py` pass
  against the production ids, `/kelpie/guild-id`, `/kelpie/forum-channel-id`
  and the recreated `kelpie-support` webhook.
- `wire_github.sh` updated `FLUXER_GUILD_ID`/`FLUXER_FORUM_CHANNEL_ID` and the
  bot secret; deploy workflow `51831743679` succeeded, `terraform apply`
  recreated the webhook and rolled ECS `kelpie-bot` to a stable task
  (`COMPLETED`).
- Dev-side cleanup: deleted dev `kelpie-support` webhook
  `1579938743291228160`, deleted the dev forum channel, removed the bot from
  `Kelpie (dev)`, renamed the guild to `Kelpie (dev) [archived]`, cleared 337
  dev-era DynamoDB rows (50 chats, 55 thread mappings, 109 messages, 29
  attachments, 11 devices, quota/outbox/dedupe rows) and 17 S3 test objects.
  The dev guild delete route requires interactive sudo mode
  (`403 SUDO_MODE_REQUIRED`), so the empty guild remains owned by the account.
- Removed the old `~/.config/kelpie/dev-device.json`; the `dev` config files
  now point at the production guild/forum.

### Post-TOFU checks

- Fresh registration with the four-field body (`machine_id`, `public_key`,
  `app_version`, `timestamp`; no attestation file or field): `200`,
  `created: true`, `device_id` derived from `machine_id`.
- Idempotent re-registration with the same key: `200`, `created: false`, same
  `device_id` and `registered_at`.
- Different key for the same `machine_id`: `409 DEVICE_KEY_CONFLICT`.
- Registration rate limit: paced requests reached the application-layer quota
  and returned `429 RATE_LIMITED` with `Retry-After: 300` and body
  `retry_after: 300`. Rapid bursts can hit the API Gateway route throttle
  first with a bare `429` (no `Retry-After`); the client maps a missing value
  to its default 300 s backoff.
- Chat-create rate limit: with a throwaway device's hourly chat counter seeded
  to `9` (limit `10`), the tenth create was accepted (`201`) and the next
  returned `429 RATE_LIMITED` with `Retry-After: 300` / `retry_after: 300`;
  the accepted chat closed cleanly.
- `scripts/dev/dev_client.py e2e --full --staff-reply --guild-id
  1491098623729061280` passed: registration, chat open, list, history and
  `after=`, `client_msg_id` dedupe, presigned attachment upload/send/re-download,
  incomplete-upload rejection, staff reply live push, close and `chat.closed`.
- `scripts/dev/dev_client.py probe` passed: healthz, auth negatives, route and
  malformed-id errors, owned-chat history, unknown attachment/chat, replay
  observation (same signed request twice accepted inside the ±300 s window),
  stale timestamp `401 INVALID_TIMESTAMP`, and WSS valid/tampered/unknown
  device handshakes.
- Client native e2e (`KELPIE_DEV_E2E=1 python3 scripts/test.py run --suite
  kelpie:test-e2e`) passed in 26.5 s: daemon online, attachment lifecycle,
  incomplete rejection, thread verification, staff reply live push, staff
  reply cached, close push and thread archived/locked.
- UI drive with a temporary gtk-mcp-instrumented build against the local
  seeded fake server: activated New chat, filled subject/message, clicked
  Acknowledge and Open chat (new chat appeared and was selected), opened
  Support settings, and captured widget PNGs. Instrumentation was reverted;
  the default build again has no `gtk_mcp` link dependency.
- Post-verification cleanup removed the 32 verification DynamoDB rows, 2 S3
  attachment objects and 3 Fluxer test threads; the support table and
  production forum are left empty.
