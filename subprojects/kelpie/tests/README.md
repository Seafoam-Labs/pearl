# Tests

- `zig build test` runs the daemon/shared unit tests (`src/support_tests.zig`)
  and the GTK-free view-model tests (`src/app_viewmodel_tests.zig`). It stays
  offline and never touches the dev stack.
- `zig build test-integration` runs the opt-in Python harness under
  `tests/integration/` (fake Kelpie server and private D-Bus fixtures).
- `KELPIE_DEV_E2E=1 zig build test-e2e` runs the opt-in dev-stack harness under
  `tests/e2e/`.
