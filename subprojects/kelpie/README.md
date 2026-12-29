# Kelpie

Account-less community support chat for Devario OS: a machine-wide support
daemon, a standalone libpearl GTK4 client, and a GTK-free CLI. Identity is the
machine (`/etc/machine-id` → Ed25519 keypair); chats are stored for 30 days
from last activity. Replies are handled by community volunteers and the
Seafoam Labs team; the community gathers at
https://fluxer.gg/seafoam-labs. The system D-Bus service is
`org.devario.Kelpie1` and daemon state lives under `/var/lib/kelpie`.

The checkout builds three binaries:

- `kelpied` - system daemon (GLib/GIO + libcurl + SQLite, no
  GTK/libpearl): identity, signed HTTP API, WebSocket push, SQLite cache and
  outbox, and the `org.devario.Kelpie1` system-bus service.
- `kelpie` - standalone libpearl app (GTK4 + libpearl + libcurl): chat list
  and thread, attachment picking/upload progress/download cache, new chat form
  with first-run retention notice and per-app preferences, in-app
  settings/status, and session-bus notifications for live community replies.
- `kelpictl` - CLI over the system D-Bus interface (`status`, `list`, `open`,
  `close`; GIO only).

## Build and test

Requires Zig 0.17.1, `pkg-config`, and the development headers for GTK4, GLib,
libcurl and SQLite. The sibling `libpearl` checkout is resolved through the
path dependency in `build.zig.zon`.

```sh
cd subprojects/kelpie
zig build
zig build test
```

Opt-in harnesses:

```sh
python3 -m venv tests/integration/.venv
tests/integration/.venv/bin/pip install -r tests/integration/requirements.txt
zig build test-integration           # offline fake-server/private-bus suite
zig build test-package               # offline staging install/manifest check
KELPIE_DEV_E2E=1 zig build -Dtest-hooks test-e2e  # real live-stack run
```

Live-stack drills are opt-in under `tests/e2e/drills.py`:

```sh
KELPIE_DEV_DRILLS=1 python3 tests/e2e/drills.py --artifact-dir /tmp/kelpie-drills wss-rollover
KELPIE_DEV_DRILLS=1 python3 tests/e2e/drills.py network-kill
KELPIE_DEV_DRILLS=1 python3 tests/e2e/drills.py revocation
KELPIE_DEV_DRILLS=1 python3 tests/e2e/drills.py bot-restart
```

`zig build` produces `zig-out/bin/kelpied`,
`zig-out/bin/kelpie`, and `zig-out/bin/kelpictl`. `zig build install
--prefix /usr` with `DESTDIR` installs the same binaries, desktop assets and
packaging manifests; see `packaging/README.md`.

## Build options

| Option | Default | Purpose |
| --- | --- | --- |
| `-Dapi-url` | `https://yr19kot2yd.execute-api.us-east-1.amazonaws.com` | Build-time HTTP API base URL |
| `-Dws-url` | `wss://75n0bdsj96.execute-api.us-east-1.amazonaws.com/prod` | Build-time WebSocket URL |
| `-Dapp-version` | `0.1.0` | Version reported by binaries and registration |
| `-Dsystem-core` | `false` | Link the installed `libpearl-1` core |
| `-Dtest-hooks` | `false` | Enable test-only daemon overrides |
| `-Di18n-prefix` | `/usr` | Installed locale catalog prefix |

## Beta limitations

These are accepted for the first beta and documented in the
[beta release notes](docs/beta-release-notes.md):

- **Closed-app notifications are deferred.** `kelpie` notifies only while the
  app is running and recovers missed messages on launch. `kelpied` does not
  fan out pushes to the session bus while no client is open.
- **Revocation is auth-only.** New HTTP requests and WebSocket connections are
  refused with `403 DEVICE_REVOKED` immediately, but a socket opened before
  revocation can receive pushes for up to roughly two hours until reconnect.
- **Replay protection is bounded.** Requests are accepted within the ±300 s
  timestamp window; `client_msg_id` and chat-create idempotency keys prevent
  duplicate effects, but there is no dedicated nonce replay table.
- **Attachment expiry is upload-based.** S3 objects expire 30 days after
  upload, so an active chat's attachment can return `404` before the chat
  expires.
- **No backup or point-in-time recovery.** The DynamoDB table and unversioned
  attachments bucket have no restore path; losing the table loses devices,
  chats and cached message rows. API Gateway TLS relies on the system CA store.

## Layout

| Path | Role |
| --- | --- |
| `src/support/` | Shared wire model and GIO D-Bus client; daemon-only modules (signing, identity, config, paths, logging, outbox, store, HTTP API, WebSocket, controller, system-bus service) live here too |
| `src/app/` | GTK-free view-model, attachment rules/cache helpers, presigned S3 transfer worker, session-bus notifications, preferences persistence, i18n seam and GTK widgets for the main chat, attachment chips, new chat and settings screens |
| `bindings/c/` | `translate-c` shims for libcurl (incl. native WebSocket API) and SQLite |
| `src/supportd_main.zig`, `src/app_main.zig`, `src/ctl_main.zig` | Binary roots |
| `src/support_tests.zig`, `src/app_viewmodel_tests.zig`, `src/app_aux_tests.zig` | Unit-test roots |
| `resources/`, `packaging/`, `tests/`, `docs/` | Asset, packaging, harness and documentation directories |
