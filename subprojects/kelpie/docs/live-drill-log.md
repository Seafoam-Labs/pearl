# Live dev drill log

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
