# Tests

- `zig build test` runs the daemon/shared unit tests (`src/support_tests.zig`)
  and the GTK-free view-model tests (`src/app_viewmodel_tests.zig`), plus the
  per-module unit tests (wire, signing, identity, config, store, outbox, API,
  WebSocket framing/URLs, controller). It stays offline and never touches the
  dev stack.
- `zig build test-integration` runs the opt-in Python harness under
  `tests/integration/` against the fake Kelpie HTTP and raw WebSocket servers.
  It needs PyNaCl: create `tests/integration/.venv` and install
  `tests/integration/requirements.txt` (the harness re-execs that interpreter),
  then run the build step. The harness drives the test-only
  `kelpie-api-driver` and `kelpie-controller-driver` binaries plus a `kelpied`
  smoke run; no system install is needed.
- `KELPIE_DEV_E2E=1 zig build test-e2e` runs the opt-in dev-stack harness under
  `tests/e2e/`.
