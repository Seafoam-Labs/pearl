# User accounts in Pearl Settings

Status: U1–U4 implemented and U5 automated acceptance passed, December 7, 2026.
The Users page, accounts service, administrator mutations and the session-owned
password conversation are implemented in Zig. `zig build test-settings-users`
passes nine private-session checks; `test`, `test-settings-app`,
`test-settings-field-search` and `test-settings-services` pass. Physical-desktop
and Orca checks remain pending (below). Final user review is pending.

- [Interactive mockup](mockups/users/index.html)
- [Users page, administrator](mockups/users/desktop.png),
  [Add user dialog](mockups/users/dialogs.png),
  [authorization preview](mockups/users/locked.png),
  [light](mockups/users/light.png) and [narrow](mockups/users/narrow.png)

![Users page proposal](mockups/users/desktop.png)

## Implementation review checkpoints

- **U1 complete:** `.users` route (System group), `src/services/accounts.zig`
  (bounded AccountsService discovery + signal watch + read-only passwd fallback),
  `src/settings/users_view.zig`, window/search wiring and fixture preview.
- **U2 complete:** own full name (`SetRealName`) and profile picture (color
  initials via cairo, or a bounded re-encoded image via the file chooser and
  `SetIconFile`).
- **U3 complete:** add/remove/type/disable/password-reset dialogs with
  last-administrator, self and logged-in guard rails; on-demand polkit
  authorization; serialized mutations with stale-reply rejection.
- **U4 complete:** `users.password` frontend capability; shell-owned PAM
  `chauthtok` in the unprivileged `pearl-passwd` subprocess behind the
  input-activity privacy gate; frontend start/cancel/status only. The
  conversation is a normal focused toplevel in the shell (not layer-shell) so it
  behaves like other Settings dialogs; the frontend also exposes a Cancel
  affordance while running.
- **U5 complete (automated):** `tests/integration/test_settings_users.py` +
  `zig build test-settings-users` (private system bus, mutable AccountsService
  fixture, private PAM stack); translation templates regenerated.

### Pending physical-desktop / manual verification

- Typed password-change success and the shell conversation's presentation,
  focus and Escape handling on a real seat (the headless private session does
  not grant the input-activity inhibitor, so the conversation UI cannot be
  driven there; automated coverage asserts start/state and the transport).
- Avatar image-picker and color-swatch visual parity, large text, Orca.
- `test-security`'s managed-compositor harness requires the default
  `.cache/aqueous` fixture, absent in this environment (pre-existing); the
  manager privacy-gate change is exercised by `test-settings-services` and
  `test-settings-users` instead.

## Goal

Add a **Users** page to the standalone Settings application (route `users`,
System group). A person can see the local accounts on this computer, edit their
own profile (full name and profile picture), change their own password, and —
after administrator authorization — add or remove accounts, change account
types, reset passwords and disable accounts.

The greeter keeps authenticating every login. This page manages account data
through the system's accounts service; it does not change PAM stacks, greetd
configuration or login policy, and it never becomes an authentication decision.

## Scope

| In scope | Out of scope |
| --- | --- |
| Read-only inventory of local human accounts, current user highlighted | Fingerprint enrollment. [Fingerprint login](FINGERPRINT_LOGIN.md) keeps Pearl away from readers, templates and enrollment data |
| Own full name and profile picture (self-service polkit action) | Automatic login. greetd's `initial_session` is administrator-owned configuration; the AccountsService `AutomaticLoginUser` toggle does not drive greetd, so exposing it would misrepresent behavior |
| Own password change through the session's PAM conversation (U4) | Remote/enterprise directories (SSSD, systemd-homed), group membership editing, parental controls |
| Administrator: add/remove users, account type, password reset, disable/enable | Username, home directory, shell and UID edits (`usermod` territory; Advanced terminal use remains possible) |
| Navigation, CLI, field search, fixture preview, tests, translations | Any greeter, locker or PAM configuration change |

## Architecture

### A frontend-local system service, not a shell live page

AccountsService (`org.freedesktop.Accounts` on the system bus) is a system
daemon, independent of the running Pearl session. The page therefore follows
the existing frontend-local service precedent — `src/services/scheduling.zig`,
`src/services/autostart.zig`, `src/services/default_apps.zig` — rather than the
shell-leased live pages (`live_view.zig` / `view_ownership.zig`):

- New `src/services/accounts.zig`: watches the system bus, enumerates cached
  users, tracks `UserAdded`/`UserDeleted`/`PropertiesChanged`, and serializes
  mutations. It runs inside `pearl-settings` like the scheduler service; the
  shell does not own account state and no frontend-API lease is required.
- The page is usable while Pearl is not running, exactly like Startup
  applications and the scheduler page. Operations that need the session (own
  password change, U4) are disabled with an explanation while offline.
- Discovery reuses the greeter's bounded approach in `src/greeter/accounts.zig`:
  `ListCachedUsers` + per-user `GetAll`, `SystemAccount` filter, at most 256
  users, short per-call deadlines, `no_auto_start` so opening Settings never
  activates the daemon. When the service is absent or empty, fall back to the
  pure `/etc/passwd` + `login.defs` parser `src/greeter/local_accounts.zig`
  (read-only inventory; mutations then report unavailable). Importing a pure
  greeter module from Settings has precedent in `src/settings/greeter_sync.zig`.
- New `src/settings/users_view.zig` follows `scheduler_view.zig` /
  `autostart_view.zig`: `create`/`destroy`, update-in-place without rebuilding
  focused controls, and probe fields for the integration harness.

### Privilege boundary

- Mutations are AccountsService D-Bus methods (`CreateUser`, `DeleteUser`,
  `SetRealName`, `SetIconFile`, `SetAccountType`, `SetPassword`, `SetLocked`).
  Authorization is enforced **by the daemon's polkit policy**, not by Settings.
  The session's registered polkit agent — the shell's `src/services/polkit.zig`
  conversation — presents the authentication dialog. No `pkexec` wrapper is
  needed for D-Bus methods (unlike the scheduler's `scxcli` path).
- The standalone build deliberately excludes polkit-agent and PAM
  (`build.zig`, settings module comment). That stays true: the frontend never
  links them and never runs its own authentication conversation. If no agent is
  registered (Pearl offline, other desktop), admin requests fail or time out
  through polkit and the page shows the mapped error honestly.
- Being connected to a verified Pearl session grants **no** account privileges.
  Same-UID transport authentication and polkit authorization remain separate
  decisions, per [Settings frontend API](SETTINGS_FRONTEND_API.md).
- Self-service edits (own name/avatar) use the daemon's
  `change-own-user-data` action; administrator operations use
  `user-administration`. Pearl ships no new polkit rules and no permissive
  overrides.
- While the session is locked, mutations are disabled (scheduler precedent:
  `enabled` only while unlocked and ready); the inventory stays readable.

### Own password change (U4)

Changing one's own password requires a PAM `chauthtok` conversation. PAM is
linked only by the shell/locker/greeter, and the input privacy gate lives in
the session ([Session security](SESSION_SECURITY.md)). Therefore:

- The shell exposes one new frontend operation, advertised as optional
  capability `user_password`, through the existing authenticated
  `settings.sock` envelope. The shell runs the PAM conversation in a private
  dialog behind the privacy gate; the frontend only requests, cancels and
  observes result codes.
- Password text never travels to the frontend, never enters snapshots, probes,
  logs or focus-restoration data. The frontend sends a start request and
  receives success/failure/cancelled; the conversation UI is shell-owned.
- Offline or capability absent: the row is disabled with "Connect to a Pearl
  session to change your password." Administrator password *resets* for other
  users do not need PAM and stay in U3 (`SetPassword`, daemon-side hashing).

### Profile picture boundary

Reuse the bounded image discipline of `src/settings/greeter_sync.zig` /
`src/greeter/appearance_sync.zig`: the chooser accepts a bounded source image,
gdkpixbuf decodes and re-encodes a small square PNG (for example 512×512,
hard byte cap), written to a user-owned XDG path. Only that re-encoded file is
passed to `SetIconFile`; arbitrary user paths never cross the privileged
boundary, and the daemon copies the icon into its own storage.

### Mutation lifecycle (house rules)

One pending account mutation at a time, with operation IDs and receipts;
identical retries return the existing receipt. Page departure, window close,
lock and disconnect cancel the pending operation, disconnect view callbacks
and clear secret entries. Async results are rejected by service generation and
object path, so a late `CreateUser` reply cannot mutate a stale list. Secret
values (passwords) never appear in `probe()` output or status text.

## User-facing behavior

### Page layout

- Header **Users**, subtitle "Manage accounts and your profile."
- **Current user card**: avatar, full name, username, chips for account type
  and "Logged in".
- **Your account** card: Full name (inline entry + Save), Profile picture
  (preview + Change…), Password (Change… — U4).
- **Other users** card: one row per remaining human account (avatar, name,
  username, type, login state) opening a detail dialog with account type,
  password reset, disable toggle and Remove user….
- **Add user…** action below the list. Destructive actions use confirmation
  dialogs with explicit consequences (keep/delete files).
- Footer matches the immediate-service pages: "Changes on this page take
  effect immediately." plus a note that account management is system-wide and
  not part of Pearl preferences. No Apply/save draft footer belongs here.

### States

| State | Presentation |
| --- | --- |
| Standard user, no admin authorization yet | Inventory and own-profile rows usable; admin actions show a lock affordance and request authorization on demand |
| Authorization requested | The session polkit agent presents its conversation; Settings shows a bounded pending state and keeps Cancel available |
| Authorization denied/cancelled/timed out | Neutral mapped error, no mutation, action available again; no retry loop |
| AccountsService absent | Read-only fallback inventory from passwd with a notice; mutations disabled with explanation |
| Neither service nor readable passwd | Honest empty/unavailable card with Retry; no fabricated accounts |
| Pearl offline | Page usable; own-password row disabled with explanation (U4) |
| Session locked | All mutations disabled; inventory readable |
| Busy mutation | Affected controls disabled with pending status; other rows stay readable |
| Validation failure | Inline field errors: username format/duplicate, empty name, password mismatch/length |
| Guard rails | Cannot remove yourself, the last administrator, or a logged-in user; cannot demote the last administrator; dialogs explain the block instead of failing silently |

### Navigation and discovery

- `src/desktop/settings_navigation.zig`: add `.users` to `Route`, `title()`
  ("Users"), `isCompact()` (false — app-only destination, no flyout page) and
  one `entries` row in the `system` group between Startup applications and
  Advanced, keywords `users accounts password avatar profile administrator
  login person`. The existing coverage tests then require the entry
  automatically. `parse` accepts `users` for `pearl-settings --page users` and
  `pearlctl settings show --page users` without CLI parser changes.
- `src/settings/window.zig`: `description()` and `icon()`
  (`pearl-user-available-symbolic` exists), fixture `sample()` content,
  `compose()` placeholder, view creation/destruction beside the
  scheduler/autostart blocks, `probe()` control fields (`users.*`) and
  `revealPearl()` reveal support.
- `src/settings/search_index.zig`: `pearl_manifest` entries such as
  `users.name`, `users.avatar`, `users.password`, `users.add`, `users.remove`,
  `users.type` with breadcrumbs "Users › …"; the uniqueness/route test applies.
- No compact flyout page, no bar icon and no Overview status card are required
  for the first release; Overview may link to Users like other app-only pages.

## Implementation sequence

### U1 — Route and read-only inventory

- [ ] Add the route, entry, title/icon/description and fixture sample.
- [ ] Implement `src/services/accounts.zig` discovery: bounded cached-user
      enumeration, signal watch, passwd fallback, test-hook fixture selection
      compiled only into `build_options.test_hooks` builds (never enumerate the
      developer's real accounts in tests).
- [ ] Implement `src/settings/users_view.zig` read-only: current-user card,
      other-users list, unavailable/empty/offline/locked states.
- [ ] Wire window creation/destruction, probe fields and navigation search.
- [ ] Pure tests: route coverage, parser reuse, bounds, state transitions.

### U2 — Own profile editing

- [ ] Full name inline edit with validation and `SetRealName`.
- [ ] Avatar chooser dialog: generated initials/color options plus image
      selection via the existing file chooser; bounded re-encode; `SetIconFile`.
- [ ] Pending/error mapping for `change-own-user-data`; stale-callback
      rejection; secret-free probes.
- [ ] Greeter consistency check: the greeter reads its user label/icon from
      AccountsService/passwd; verify the updated avatar appears at next login
      without any greeter code change (read-only verification only).

### U3 — Administrator operations

- [ ] Add user dialog (name, validated username suggestion, account type,
      password now or at next login). Verify the installed daemon's
      `PasswordMode` support by introspection during implementation; where
      unsupported, create with a locked password and say so.
- [ ] Remove user confirmation with keep/delete files; self/last-admin/
      logged-in guard rails.
- [ ] Detail dialog: account type, disable/enable (`SetLocked`), password
      reset (`SetPassword`, sensitive entries, admin-gated).
- [ ] On-demand authorization UX: pending state while the session agent runs,
      mapped denial/cancel/timeout, no stored "unlocked" flag in Settings.
- [ ] Mutation serialization, receipts, cancellation and cleanup on
      departure/close/lock/disconnect.

### U4 — Own password through the session

- [ ] Shell-side PAM `chauthtok` conversation behind the input privacy gate,
      exposed as the `user_password` frontend capability; document the request
      in [Settings frontend API](SETTINGS_FRONTEND_API.md).
- [ ] Frontend row: request/cancel/result only; disabled offline; no password
      text in the frontend process.
- [ ] Extend the session-security fixture coverage for the new conversation
      (scripted PAM, no host PAM changes).

### U5 — Verification, docs and acceptance

- [ ] `tests/integration/test_settings_users.py` + `zig build
      test-settings-users`, using a private system bus with a mock
      AccountsService (extend the pattern in `tests/fixtures/greetd/services.py`)
      and fixture passwd files; instrumented `pearl-settings-test` only.
- [ ] Re-run `test-settings-app`, `test-settings-field-search` and the pure
      navigation tests in ReleaseSafe; capture real GTK screenshots for the
      review artifacts, separate from the HTML mockup.
- [ ] Update CLI help, the standalone plan's page inventory reference and
      affected service docs; record the optional `accountsservice` runtime
      dependency in packaging metadata.
- [ ] Regenerate translation templates and pass `check-templates`.

## Acceptance

| Case | Acceptance |
| --- | --- |
| Sidebar, `--page users`, `pearlctl settings show --page users`, search "password" | Users page selected; field hits reveal and focus the right control |
| Standard user opens page | Inventory and own profile usable; admin actions gated, no silent privilege |
| Admin action → polkit conversation | Shell agent presents; success mutates once; cancel/deny/timeout mutate nothing and map to neutral errors |
| Own name/avatar edit | Daemon updated; bounded re-encoded icon; greeter shows it at next login without greeter changes |
| Add user | Validated username; duplicate/format rejected inline; created account appears via signal, not polling |
| Remove user | Confirmation with file choice; self/last-admin/logged-in blocked with explanation |
| Type/reset/disable | Last administrator cannot be demoted or removed; reset requires admin authorization; secrets never in probes/logs |
| Own password (U4) | Shell PAM conversation behind privacy gate; frontend never sees the password; offline row disabled |
| Service absent / passwd fallback / locked / offline | Honest states per the table; no fabricated accounts; mutations disabled where required |
| Page leave/close/lock mid-operation | Pending work cancelled, callbacks disconnected, secrets cleared; late replies rejected |
| Narrow window, large text, light/dark/native themes, reduced motion | Reachable controls, stacked rows, no overflow; keyboard and screen-reader labels complete |
| Fixture preview (`pearl-settings-test` sample mode) | Sample users render without touching real accounts |

## Validation commands

```sh
zig build test-settings-users -Doptimize=ReleaseSafe      # new, private fixtures
zig build test-settings-app test-settings-field-search -Doptimize=ReleaseSafe
zig build --build-file translations/build.zig extract
zig build --build-file translations/build.zig check-templates
```

All account testing uses private D-Bus fixtures and synthetic passwd files.
No test creates, modifies or enumerates real host accounts, and no host PAM,
polkit rule or greetd configuration is touched — the same boundary the greeter
and fingerprint work already keeps.

## Dependencies and boundaries

- Optional runtime dependency: `accountsservice` (present in the reference
  environment, `artifacts/aqueous-master/package/BUILDINFO`). Without it the
  page degrades to the read-only passwd inventory.
- The shell's polkit agent must be running for interactive authorization; the
  page does not register a second agent and does not fall back to storing
  credentials.
- No greeter, locker, PAM stack, greetd config or polkit rule changes. The
  greeter continues to treat account discovery as presentation only.
- Fingerprint enrollment and automatic login remain separate future work with
  their own plans; this page must not imply either capability.
