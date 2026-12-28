# Plan — Accessibility settings in Pearl

Status: proposed.

## Goal

Give Pearl Settings one accessible, top-level **Accessibility** page for the
session's visual, input, screen-reader and speech settings. Move the existing
colorblind-filter controls out of the Aqueous editor and the on-screen keyboard
(OSK) out of the System page, then add screen-reader policy/status and
speech-synthesis controls in the same page design used by the other Pearl
settings pages.

Aqueous remains the owner of compositor accessibility (keyboard monitor,
pointer locator, AT-SPI resolver, Orca lifecycle and color filtering). Pearl
remains the owner of the shell OSK. This plan changes where settings live in
the UI and adds the missing status/control boundaries; it does not move the
accessibility engine into Pearl.

## Scope

In scope:

- a new non-compact top-level `accessibility` route in Pearl Settings;
- moving the global `accessibility.color_filter` and
  `accessibility.color_filter_strength` controls from Aqueous → Window
  appearance to Accessibility;
- moving the existing `osk` section from System to Accessibility;
- adding a screen-reader policy control and live status from Aqueous shell
  state;
- adding speech-synthesis defaults and a bounded test action using
  Speech Dispatcher;
- search/navigation/CLI/probe integration, accessible semantics, tests and
  documentation.

Out of scope:

- new compositor assistive input features (magnifier, sticky/slow/bounce keys,
  mouse keys);
- moving the Aqueous D-Bus accessibility manager or Orca process owner into
  Pearl;
- duplicating Orca's full preferences UI (per-application overrides,
  pronunciation dictionaries, verbosity grids, braille, keybindings). Orca
  keeps its own preferences window; the screen-reader card may link to it;
- per-output color-filter editor work beyond a link/hint to the existing
  Display/Aqueous configuration;
- multi-seat or per-device accessibility routing;
- translation catalog (`.pot`) changes in the feature branch.

## Current state and ownership

| Area | Canonical storage / runtime | Current UI | Integration notes |
| --- | --- | --- | --- |
| Colorblind filter | Aqueous `wm.toml` `[accessibility] color_filter` / `color_filter_strength` (and per-output overrides in `outputs.toml`) through the canonical helper | Pearl Settings → **Window appearance** (Aqueous section), via `aqueous_presentation.Group.accessibility` | Aqueous helper schema fields `accessibility.color_filter*`; labels in `src/i18n/aqueous_fields.zig`; documented in `Aqueous/docs/colorblind-filter.md` and `compositor/doc/accessibility.md`. |
| On-screen keyboard | Pearl preferences `osk` block (`src/config/preferences.zig`, `src/ui/surfaces/osk_policy.zig`) | Pearl Settings → **System → Onscreen keyboard** (`preferences_view.zig` `osk_host`, mounted in `window.zig`) | Tray/triggers are implemented by `src/ui/surfaces/osk.zig` and `src/platform/wayland/{virtual_keyboard,input_method}.zig`; docs in `docs/PREFERENCES.md` and `docs/DESKTOP.md`. |
| Screen reader policy | Aqueous `wm.toml` `[accessibility] screen_reader` plus runtime policy file `$XDG_RUNTIME_DIR/<instance>/a11y-screen-reader-policy`; lifecycle owned by `aqueous-a11y-session` | Not exposed in Pearl Settings; greeter has its own optional Orca launcher | Aqueous compositor exposes `a11y_manager`, `a11y_monitoring_enabled`, `a11y_grab_active`, `a11y_watcher_count`, `a11y_pointer_requester_count`, `a11y_screen_reader` and `a11y_screen_reader_owner` in the shell session entity. The Aqueous helper schema does not yet include `accessibility.screen_reader`, and Pearl `src/aqueous/entities.zig` does not yet decode the `a11y_*` session fields. |
| Speech synthesis | Speech Dispatcher user/system defaults; Orca uses it as its speech server | No session settings UI | Speech Dispatcher reads `speechd.conf` (user XDG config and system fallback) and supports `spd-say` for a bounded test utterance. Orca's own profile/GSettings voice layout is internal and version-dependent; do not write it directly. |

## Page design

Add a top-level route `Route.accessibility` with title **Accessibility** and a
non-compact settings page (`isCompact()` false). Put it in the **System**
navigation group with an explicit icon (`pearl-screen-reader-symbolic` already
exists) and search keywords covering colorblind/daltonization, color filter,
screen reader/Orca, speech/speech-dispatcher, speech synthesis, onscreen
keyboard, OSK, and keyboard accessibility.

The page uses the existing Settings shell unchanged:

- the same sidebar row, narrow Sections popover entry, header, subtitle, scroll
  viewport, cards, disclosure sections, form rows, control sizes, spacing,
  theme tokens and footer placement as the other pages;
- `src/settings/accessibility_view.zig` supplies only page content and control
  bindings; it does not create a second window, notebook or custom chrome;
- standard `libpearl` widgets and existing accessible row/name/relationship
  conventions are used for every control;
- the page is available through `pearl-settings --page accessibility`,
  `pearlctl settings show --page accessibility`, Settings search, and the
  Overview category grid.

Suggested card order (matching the requested grouping):

1. **Colorblind filter**
2. **On-screen keyboard**
3. **Screen reader**
4. **Speech**

Each card has a stable section heading and summary. Unavailable or unsupported
states remain visible with an explanation rather than silently disappearing:
helper missing the field, older Aqueous compositor without accessibility
status, Orca missing, or Speech Dispatcher missing.

## 1. Colorblind filters — move from Aqueous Window appearance

Keep Aqueous and the helper as the canonical owners of the filter and its
draft/transaction semantics. Move only the presentation.

- In Pearl `src/config/aqueous_presentation.zig`, map the `.accessibility`
  group (all `accessibility.*` fields) to the new `accessibility` presentation
  page instead of `appearance`, and give the group a title/description suitable
  for its own card. Update its unit tests.
- Add a way for the Aqueous editor view to render a set of fields into an
  external page host, analogous to the existing `advanced_host` used for the
  shared Advanced page. The Accessibility page passes a dedicated host to the
  Aqueous view. The Aqueous `View` continues to own the field editors, draft
  mutations, validation, receipt/review behavior and source-of-truth handling.
- Change `src/desktop/aqueous_layout.zig` so fields are grouped by their
  presentation page rather than raw helper category for this external host;
  ensure `accessibility.*` fields no longer render in the Aqueous Window
  appearance page. Keep unknown future categories reaching Advanced.
- Wire validation issues for these fields: `issueClicked` / `revealIssue` /
  `focusIssue` must navigate to `Route.accessibility`, expand/scroll to the
  right card and focus the offending control. Search results for these fields
  must use route `accessibility` with an Accessibility breadcrumb rather than
  an Aqueous section breadcrumb.
- Preserve `Raw configuration` and Advanced raw TOML editing; no new storage
  key and no migration of existing `wm.toml` values.
- The card shows the existing mode choices (`off`, `protanopia`,
  `deuteranopia`, `tritanopia`, `monochrome`), the strength control, the
  display-only/non-screenshot explanation, and a short hint/link that
  per-display overrides remain with the output configuration (Displays /
  Advanced). Per-output controls are not duplicated in this first version.
- If the helper does not expose these fields, render an unavailable card with
  a short explanation rather than hiding the section.

## 2. On-screen keyboard — move from System

Move the existing `osk_host` disclosure from the System page to the
Accessibility page without changing the preference schema or OSK behavior.

- `src/settings/preferences_view.zig` continues to own the OSK widgets and
  bindings (`osk.enabled`, `auto_show`, `size`, `number_row`, `follow_layout`);
  remove its assumption that the host lives on System.
- Mount `preferences_view.osk_host` in the Accessibility view instead of
  `window.zig`'s System body. Remove the OSK wording from the System page
  subtitle and navigation keywords.
- Keep the existing descriptions, including the input-method slot warning for
  auto-show, and keep the same shared Pearl draft / Apply & save / Discard
  behavior as the current OSK section.
- Update the Settings probe/test hook identifiers from
  `system.section.osk` to an accessibility-page identifier, and keep the
  control names (`osk_enabled`, `osk_auto_show`, `osk_size`, `osk_number_row`,
  `osk_follow_layout`) stable for tests.
- Update `src/settings/search_index.zig` Pearl manifest entries for OSK to
  route to `accessibility` with breadcrumbs under Accessibility.
- No migration is required: saved `osk` fields keep their current names,
  defaults and validation.

## 3. Screen reader — policy and live status

The screen-reader card controls the Aqueous policy and reports the existing
owner state; it never starts, stops or kills Orca itself.

### Backend prerequisite

- Add `accessibility.screen_reader` to the Aqueous helper schema
  (`settingsApplication/src/backend/schema.zig`) as a select field for
  `wm.toml` section `accessibility`, key `screen_reader`, default `auto`,
  options `auto`, `enabled`, `disabled` (using the existing helper category
  convention so older helper/schema assumptions remain valid). Update helper
  capability/fixture metadata, the Aqueous field inventory and the helper
  schema tests/candidate fixtures required by Pearl's Aqueous tests.
- Keep `auto` semantics unchanged: follow the sampled session accessibility
  state; `enabled` monitors regardless of external status; `disabled` stops
  monitoring/grabs and disables the owned Orca process.
- In Pearl `src/aqueous/entities.zig`, decode the optional additive session
  fields `a11y_manager`, `a11y_monitoring_enabled`, `a11y_grab_active`,
  `a11y_watcher_count`, `a11y_pointer_requester_count`,
  `a11y_screen_reader` and `a11y_screen_reader_owner`; keep them optional for
  older compositors and validate enum/range values. Expose the status needed
  by Settings through the existing shell model/settings backend without
  polling a new bus or launching Orca from the Settings process.

### Card

- Show a policy selector backed by the Aqueous field:
  - **Automatic** — follow the session accessibility preference;
  - **On** — start and monitor the screen reader in this session;
  - **Off** — stop monitoring and the owned screen reader.
- Show a live status line from the shell session fields, mapping the owner
  states to plain language:
  - `running` → Orca running;
  - `starting` → Starting Orca;
  - `disabled` → Screen reader off / policy disabled;
  - `stopped` → Stopped;
  - `backoff` → Restarting after a failure;
  - `gave_up` → Stopped after repeated failures;
  - `unavailable` → Orca unavailable or not installed;
  and show manager/monitoring availability as secondary status. Do not expose
  key events or raw accessibility bus data.
- Explain that Aqueous owns the process lifecycle, uses `orca --replace` to
  hand off an existing reader, and stops only the process it started. When the
  policy is Off or Automatic resolves to disabled, status should not look
  like a failure.
- Provide an optional **Open Orca preferences…** action only when Orca is
  available in a real session, using the existing process-launch boundary;
  it launches Orca's own `--setup` UI and is not part of the policy lifecycle.
  Automated tests do not launch Orca here.
- Policy changes use the existing Aqueous draft/Apply flow; applying writes
  the policy through the helper and the compositor/owner publish the resulting
  state. If the helper lacks the new field on an older installation, show the
  status read-only with an upgrade hint.

## 4. Speech — Speech Dispatcher defaults

Define speech clearly to avoid duplicating Orca's internal settings:

- Speech controls the **system Speech Dispatcher defaults** used by Orca and
  other TTS clients.
- Orca-specific voice profiles, verbosity, punctuation and per-application
  speech remain in Orca Preferences; the screen-reader card links to Orca
  Preferences rather than reimplementing them.

### Service boundary

- Add a bounded Pearl speech adapter (`src/services/speech.zig`, with a pure
  policy/config module under `src/config/`) that:
  - resolves the active user Speech Dispatcher config path through its XDG
    config rules (normally `$XDG_CONFIG_HOME/speech-dispatcher/speechd.conf`,
    falling back to `~/.config/speech-dispatcher/speechd.conf`) and reads
    `/etc/speech-dispatcher/speechd.conf` only as a read fallback for defaults;
  - parses and updates only known top-level directives:
    `DefaultModule`, `DefaultVoiceType`, `DefaultLanguage`, `DefaultRate`,
    `DefaultPitch`, `DefaultPitchRange` and `DefaultVolume` (bounded ranges,
    validated values);
  - preserves comments, unknown directives, includes and unrelated content;
    rejects symlinks and untrusted path components; creates the user config
    with private permissions and replaces it atomically;
  - never writes system files or module/client configs;
  - detects missing `speech-dispatcher`/`spd-say` and reports an unavailable
    snapshot without spawning the user service merely to view settings;
  - reloads the user Speech Dispatcher service after a successful write
    (`systemd --user` reload/restart or bounded `SIGHUP` to the user service,
    never a host/outside-session process) so new clients use the defaults;
  - exposes a long-running-test-safe command runner for `spd-say -O`/`-L`
    option queries and a bounded `spd-say -w` test utterance; command execution
    is asynchronous and timeout/exit-status bounded.
- Add a settings backend snapshot/action contract with a revision/digest of the
  parsed config. If the file changed externally since the snapshot, reject the
  write with a conflict and require Reload rather than overwriting.

### Card

- Show availability and config path/status; when unavailable, show a short
  install hint and disable controls.
- Controls: output module, voice type, language, rate, pitch, pitch range and
  volume, using the same dropdown/slider/form-row components as other pages.
- **Test speech** runs a bounded `spd-say` test phrase and reports success or
  the captured error without blocking the UI.
- Speech edits commit through the speech service's serialized,
  revision-checked actions, similar to immediate service controls on Sound or
  Power & session. They are not stored in Aqueous config and are not mirrored
  in Pearl preferences, because Speech Dispatcher's user config is the shared
  source of truth.
- Tests use a private `XDG_CONFIG_HOME`/fixture config, a temporary user socket
  or a fake command runner installed on a private `PATH`; never touch the
  host Speech Dispatcher socket, service or audio output.

## Drafts, apply scopes and footers

The page deliberately contains settings with different existing authorities.
Do not hide partial application or merge unrelated transactions:

- **Pearl preferences** (OSK) keep the shared Pearl draft and the existing
  **Apply & save / Discard** flow.
- **Aqueous fields** (colorblind filter, screen-reader policy) keep the
  Aqueous draft, validation, review, receipt and display-preview rules through
  the existing Aqueous footer. Pearl never writes Aqueous TOML directly.
- **Speech defaults** live in Speech Dispatcher's user config and are applied
  by the bounded speech service with conflict detection; there is no silent
  Pearl-draft write.

On the Accessibility page, reuse the window's existing footer components with
clear scope labels. Show Pearl actions when a Pearl preference is edited and
the Aqueous footer when Aqueous fields are edited; if both have unsaved
changes, show both action rows without combining them into one implicit save.
A footer note explains that Pearl preferences and compositor accessibility
settings save independently. Switching pages, closing, suspending, or losing
the helper preserves the existing per-backend draft/recovery behavior. Page
focus invalidation on Aqueous rebuild includes the new page's Aqueous host;
navigation back to a field restores or expands its card and focuses a live
control.

## Implementation sequence

1. **Foundation**
   - Add optional `a11y_*` decoding/validation to Pearl's shell session entity
     and expose the read-only accessibility status to Settings.
   - Add `accessibility.screen_reader` to the Aqueous helper schema and update
     the Aqueous helper fixtures/inventory prerequisites.
2. **Page shell and navigation**
   - Add `Route.accessibility` to `src/desktop/settings_navigation.zig`, its
     entry under System, title/description/icon mapping in `window.zig`,
     options/usage text, sidebar/narrow tests and Overview/search behavior.
   - Create `src/settings/accessibility_view.zig` with the shared card/section
     structure and the four section hosts.
3. **Move OSK and colorblind controls**
   - Move `osk_host` mounting from System to Accessibility; update probe ids,
     search manifest, docs and tests.
   - Add the Aqueous external field host / presentation mapping and mount the
     colorblind fields on Accessibility; remove them from Aqueous Window
     appearance; update issue/reveal/search/focus paths and Aqueous field
     fixtures.
4. **Screen-reader card**
   - Render the policy field and shell-state status with all owner-state
     mappings, unavailable/upgrade states, and Orca Preferences action.
5. **Speech service and card**
   - Implement the pure config adapter first, then the service/reload/test
     runner, then the card controls and integration tests with private
     fixtures.
6. **Accessibility, docs and regression coverage**
   - Add page-level accessible name/role/state/focus/announcement coverage,
     large-text/narrow/theme checks, docs updates and full settings regression
     runs.

## Test plan

Unit tests:

- `settings_navigation`: route parsing, non-compact classification, sidebar
  entry/group/keywords and unique entry coverage.
- `aqueous_presentation`: accessibility fields map to the new page and no
  longer to Aqueous appearance; search/hit breadcrumbs.
- Aqueous session entity/session decoding tests for valid, missing, invalid and
  older-compositor `a11y_*` fields.
- Speech config parser/writer: preserve comments/unknown/include directives,
  update only known keys, validate ranges, reject symlinks/relative paths,
  atomic file replacement and conflict detection.

Private-session integration tests (new `tests/integration/test_settings_accessibility_page.py`
or an extension of the existing settings suite, registered in
`scripts/test-suites.json` and `build.zig` if a new target is added):

- Route is reachable from preview sidebar, narrow Sections popover, Overview
  card, search and both CLI spellings; header/subtitle match; compact
  control-center does not gain a new tab.
- **OSK**: System no longer exposes OSK controls; Accessibility exposes all
  five controls, expand/disable behavior and draft/apply persistence; search
  result lands on the OSK control.
- **Colorblind**: fields appear only on Accessibility; Aqueous Window
  appearance no longer contains them; editing uses the Aqueous draft, Validate
  and Apply; a rejected value focuses the Accessibility card/control; raw
  configuration still works; helper without the fields degrades cleanly.
- **Screen reader**: policy changes round-trip through the helper; live status
  reflects fixture/private shell values for running, starting, disabled,
  stopped, backoff, gave_up, unavailable and manager disabled/unavailable;
  opening the page never starts a process; older shell state without `a11y_*`
  shows a truthful unavailable state.
- **Speech**: private config fixture edits preserve unrelated content; missing
  `speech-dispatcher` disables controls with an install hint; conflict from an
  external edit requires Reload; test action uses the fixture command runner
  and does not contact the host daemon; failed writes retain the UI snapshot
  and report status.
- **Draft isolation**: Pearl-only, Aqueous-only and both-dirty states show the
  right footer actions; applying one domain never writes the other; switching
  pages and closing/reopening preserves drafts and focus/scroll snapshot.
- **Accessibility of the page**: private AT-SPI probe verifies heading, card
  labels/descriptions, switch/select/slider roles/states, status announcements,
  keyboard Tab/arrow/Return order, hidden-page absence, focus restoration,
  large text, narrow window, rotation and RTL; no real Orca or host bus is
  required for automated assertions.

Existing suites to update/rerun:

- `test-settings-navigation`, `test-settings-pages`,
  `test-settings-presentation` (add `accessibility` to page matrices),
  `test-settings-field-search`, `test-settings-integration`,
  `test-settings-accessibility`, `test-settings-assurance`/master settings
  regressions as applicable.
- Aqueous helper and compositor regressions for the schema addition and
  existing color-filter/screen-reader behavior, plus `scripts/test.py
  check-registry` after any test-suite registration.

Manual/real-session acceptance (record separately; no automated claim):

- Real Orca reads the Accessibility page and its controls without duplicate
  announcements; changing the policy starts/stops only the owned reader and
  the status matches reality.
- Real Speech Dispatcher speaks the test phrase after Apply; a pre-existing
  user `speechd.conf` with comments/extra directives survives a round trip.
- Colorblind filter changes apply on the display output and remain unfiltered
  in screen-sharing/capture paths as documented.

## Completion criteria

- Pearl Settings has one top-level Accessibility page using the same shell,
  cards, controls, navigation, search, focus and accessibility patterns as the
  other pages.
- OSK controls are only on Accessibility and keep their existing preference
  schema and behavior; System no longer lists them.
- Colorblind filter controls are on Accessibility, not in Aqueous Window
  appearance, and still use the Aqueous helper as the canonical authority.
- Screen-reader policy can be changed and its live owner/manager state is
  visible without Pearl managing Orca directly.
- Speech defaults can be read, safely edited, tested and reloaded through the
  Speech Dispatcher adapter, with graceful unavailable/conflict behavior.
- Draft scopes are explicit and independently applied; no cross-backend silent
  save or lost recovery state.
- Automated navigation, settings, speech, Aqueous-field and private AT-SPI
  tests pass; docs and capability/inventory records match delivered behavior;
  no `.pot` changes are committed on the feature branch.
