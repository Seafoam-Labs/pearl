# Tests

- `zig build test` runs the daemon/shared unit tests (`src/support_tests.zig`),
  the GTK-free view-model tests (`src/app_viewmodel_tests.zig`) and the app
  prefs/i18n tests (`src/app_aux_tests.zig`), plus the per-module unit tests
  (wire, signing, identity, config, store, outbox, API, WebSocket framing/URLs,
  controller, D-Bus service XML). It stays offline and never touches the dev
  stack.
- `zig build test-integration` runs the opt-in Python harness under
  `tests/integration/` against the fake Kelpie HTTP and raw WebSocket servers.
  It needs PyNaCl: create `tests/integration/.venv` and install
  `tests/integration/requirements.txt` (the harness re-execs that interpreter),
  then run the build step. The harness drives the test-only
  `kelpie-api-driver` and `kelpie-controller-driver` binaries, a `kelpied`
  smoke run, and private-bus `kelpictl`/D-Bus method and signal scenarios
  (`dbus-daemon --session --nofork --address=...` with
  `DBUS_SYSTEM_BUS_ADDRESS`); no system install is needed.
- `KELPIE_DEV_E2E=1 zig build -Dtest-hooks test-e2e` runs the opt-in dev-stack
  harness under `tests/e2e/`: throwaway machine-id, register, open chat through
  `kelpictl`, verify the Fluxer thread, post a staff reply with the dev session
  token, wait for the live push, and close the chat. It requires the dev stack,
  `~/.config/kelpie/app_attest.secret`, and the dev Fluxer token files.
