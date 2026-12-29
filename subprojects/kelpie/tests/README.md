# Tests

- `zig build test` runs the daemon/shared unit tests (`src/support_tests.zig`),
  the GTK-free view-model tests (`src/app_viewmodel_tests.zig`) and the app
  prefs/i18n tests (`src/app_aux_tests.zig`), plus the per-module unit tests
  (wire, signing, identity, config, store, outbox, API, WebSocket framing/URLs,
  controller, D-Bus service XML, attachment rules/cache pruning, the S3
  transfer worker and the notification body/tracker). It stays offline and
  never touches the deployed stack.
- `zig build test-integration` runs the opt-in Python harness under
  `tests/integration/` against the fake Kelpie HTTP and raw WebSocket servers.
  It needs PyNaCl: create `tests/integration/.venv` and install
  `tests/integration/requirements.txt` (the harness re-execs that interpreter),
  then run the build step. The harness drives the test-only
  `kelpie-api-driver`, `kelpie-controller-driver` and `kelpie-s3-driver`
  binaries, a `kelpied` smoke run, local fake S3 upload/download endpoints, and
  private-bus `kelpictl`/D-Bus method and signal scenarios
  (`dbus-daemon --session --nofork --address=...` with
  `DBUS_SYSTEM_BUS_ADDRESS`); no system install is needed. Attachment scenarios
  cover exact Content-Type uploads, progress/cancel/orphan handling, download
  cache modes and `.part` rename, expired 404s, never-uploaded rejection,
  oversize/bad-type validation and community reply URL refresh through
  `SyncChat`.
  Notifications run against a fake `org.freedesktop.Notifications` service
  (`fake_notifications.py`, driven by the test-only
  `kelpie-notification-driver`) on the same private bus and check the Notify
  payload, per-chat id replacement, `ActionInvoked`, `NotificationClosed` and
  explicit dismissal; it needs a `python3` with the `gi` and `dbus` modules and
  reports SKIP when none is available. Activation runs the test-only
  `kelpie-activation-driver` against a private bus with a service directory,
  proving the shared client's queued `StartServiceByName` request starts the
  daemon.
- `KELPIE_DEV_E2E=1 zig build -Dtest-hooks test-e2e` runs the opt-in live-stack
  harness under `tests/e2e/`: throwaway machine-id, register, open chat through
  `kelpictl`, upload/send/re-download an attachment through real presigned S3 URLs,
  reject oversize/bad-type/incomplete attachments, verify the Fluxer thread,
  post a community reply with the Fluxer session token, wait for the live push, and
  close the chat. It requires the deployed stack and the Fluxer credential files
  under `~/.config/kelpie`.
- `KELPIE_DEV_DRILLS=1 python3 tests/e2e/drills.py COMMAND` runs the opt-in
  live drills (`wss-rollover`, `network-kill`, `revocation`, `bot-restart`)
  with the same throwaway state and Fluxer credential files. `network-kill` runs the daemon
  inside a `pasta` network namespace and cuts connectivity with `nft`/`ss`
  without touching the host network. `revocation` and `bot-restart` also
  mutate DynamoDB/ECS through the AWS CLI and need workstation credentials.
- `zig build test-package` runs the offline staging check under
  `tests/packaging/run.py`: clean-tree install with `DESTDIR`, manifest
  validation, installed binary linkage, D-Bus activation and installed CLI.
