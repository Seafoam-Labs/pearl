# Optional skwd-wall-v2 background

Status: proposed.

Add an optional **Background provider** setting to Pearl. The default keeps
Pearl's built-in wallpaper renderer. Selecting **skwd-wall-v2** lets the
external `skwd-walld` daemon paint the desktop background while Pearl keeps its
bar, dock, popups, desktop icons and theme. Pearl's desktop wallpaper picker is
the only picker: selected items are passed to skwd through `wall.apply` rather
than launching `skwd-wall-v2`'s own picker. Pearl's lock screen and greeter also
show the current skwd wallpaper as a still image (taking a poster for video and
Wallpaper Engine items). `skwd-wall-v2` is an optional runtime dependency;
Pearl must build and run without it.

## Current pieces

- Pearl paints wallpaper, solid colors and gradients on `pearl:wallpaper`
  background-layer surfaces created in
  [manager.zig](../src/ui/surfaces/manager.zig). The same surface hosts desktop
  icons and wallpaper gestures; the config service decodes the shared texture
  for the shell and lock screen in [service.zig](../src/config/service.zig).
- Pearl's desktop picker is the bar **Wallpaper** pane in
  [wallpapers.zig](../src/desktop/wallpapers.zig): it pages through
  `wallpaper.slideshow.folder`, shows thumbnails and commits the chosen
  `wallpaper.path` through the preferences service (the slideshow uses the same
  folder/order logic). Settings → Appearance has the file chooser
  **Choose image…** in [preferences_view.zig](../src/settings/preferences_view.zig),
  which edits the draft and applies on save. Both are file-based and currently
  accept PNG/JPEG only so their data remains valid for Pearl's renderer and
  palette pipeline.
- `pearl-lock` runs in the user session, reads Pearl preferences and the
  published shell palette, and decodes the Pearl wallpaper/color for its lock
  surfaces. Its first frame must not wait on external daemons. `pearl-greeter`
  runs as the separate `pearl-greeter` account in its own compositor: it cannot
  read the user's home, runtime directory or skwd socket. Its only appearance
  path is the administrator-authenticated `pearl-greeter-sync` writer, which
  copies a bounded PNG image and palette into `/etc/pearl/greeter.json` and
  `/etc/pearl/greeter-assets/`. See
  [greeter_sync.zig](../src/settings/greeter_sync.zig),
  [appearance_sync.zig](../src/greeter/appearance_sync.zig) and
  [screen.zig](../src/greeter/screen.zig).
- `skwd-wall-v2` is the picker; `skwd-walld` is the wallpaper daemon; `skwd-helm`
  is its CLI control client. They are separate binaries. The installed user
  unit is `skwd-walld.service`, running `skwd-walld --wait-for-session`. Pearl
  uses only `skwd-walld` (the control socket); it does not launch or embed
  `skwd-wall-v2` or `skwd-helm`.
- `skwd-walld` listens on a newline-delimited JSON Unix socket at
  `$XDG_RUNTIME_DIR/skwd-wall-v2/wall.sock`, overridable with
  `SKWD_WALL_V2_SOCK`. The socket is same-UID (`0600`). Requests are
  `{"method","params","id"}`; replies are `{"id","result"}` or
  `{"id","error":{"code","message"}}`. Subscribed connections also receive
  `{"event","data"}` lines.
- `status` reports protocol name `skwd-wall`, protocol version `1`, component
  `skwd-walld` and capabilities. `wall.outputs` returns connected/remembered
  outputs with `name`, `target`, `connected`, `current`, `type`, `path`,
  `we_id`, `fill`, `mute`, `volume` and `paused`. `wall.apply` takes
  `type` (`static`, `video` or `we`), `path` or `we_id`, and `output` (`"*"` or
  an output name), with optional audio/transition overrides. A static image
  path must resolve to a regular file. `skwd-helm apply <path>` uses this same
  RPC; Pearl should not depend on the CLI binary.
- skwd owns its own configuration at
  `$XDG_CONFIG_HOME/skwd-wall-v2/config.json` (overridable with
  `SKWD_WALL_V2_CONFIG`), including library profiles, per-display fill modes,
  fit/background modes, playlists, schedules, transitions, audio and restore on
  boot.
- `wall.list` returns library items with `key`, `name`, `type`, `path`,
  `preview`, `thumb`, `thumb_sm`, `video_file`, `we_id` and metadata. skwd's
  own lock-screen integration (`lockscreen.set`) targets Plasma, Hyprlock,
  Swaylock, DMS, Noctalia and SDDM only; it has no Pearl target and writes skwd
  configuration and other lockers' files. Pearl must not call it or edit skwd's
  config. skwd exports a still PNG at
  `$XDG_DATA_HOME/skwd-wall-v2/lockscreens/wallpaper.png` when its own lock
  screen support is enabled, using the static path or a video/WE poster; that
  path is not guaranteed to exist and is not required by Pearl.
- skwd has no live still-renderer interface for another login screen. Pearl
  resolves its own still: static images use the original file; video uses the
  matching `wall.list` item's `preview` (fallback `thumb`); Wallpaper Engine
  uses the matching item's `thumb`; otherwise resolution fails and Pearl falls
  back.

## Preference model

Add a global preference in [preferences.zig](../src/config/preferences.zig):

```json
"background": {
  "provider": "skwd_wall_v2",
  "item": { "kind": "static", "path": "/absolute/image.png", "we_id": "" }
}
```

`background.provider` accepts `pearl` (default) and `skwd_wall_v2`. `item` is
optional (`null`/omitted by default) and records the last Pearl picker item
passed to skwd: `kind` is `static`, `video` or `we`; `path` is required for
`static`/`video` and must be an absolute local media path; `we_id` is required
for `we` and must satisfy the same safe identifier rules as other external IDs.
Keep preference version 1 and supply defaults for documents that omit the
object. Reject unknown providers/kinds and incompatible item fields. Recovering
parse drops only the bad provider/item while preserving siblings. `item` is
preserved when switching providers so switching back to `skwd_wall_v2` restores
the last picker selection; `pearl` ignores it. The provider is global, not part
of `wallpaper` or per-output overrides: per-display wallpaper overrides keep
working for Pearl's fallback, and appearance bundles remain Pearl-renderer
bundles and do not carry the provider or skwd item. Older strict Pearl binaries
reject the new fields; document that in [PREFERENCES.md](PREFERENCES.md).

## Behavior

### Provider `pearl`

Unchanged, and exclusively Pearl-resolved: texture/gradient/solid rendering,
per-display overrides, crops, slideshows, transitions, the bar Wallpaper pane,
lock screen and greeter sync all behave as today. With this provider Pearl does
not probe or connect to the skwd socket, does not resolve skwd stills, ignores
any stale skwd runtime manifest, and does not use skwd paths in greeter sync,
even if `skwd-walld` is running. The skwd paths below are enabled only when
`background.provider` is `skwd_wall_v2`.

### Provider `skwd_wall_v2`

- Only with this provider selected, the shell first checks `skwd-walld` using
  the socket path above and the `status` handshake. A wrong protocol/version,
  malformed reply or unreachable socket is not a crash; it is an unavailable
  state.
- When the daemon is usable, skwd is the background renderer; Pearl remains
  the owner of selection. Pearl stops drawing its wallpaper pictures,
  color/gradient CSS and wallpaper transitions, while the Pearl picker and
  slideshow continue to select items. skwd owns fit/placement, transitions,
  video/Wallpaper Engine rendering and wallpaper audio; Pearl's slideshow
  timing/order still drives which picker item is selected.
- **Pearl picker passes items to skwd.** When the provider is `skwd_wall_v2`,
  committing a picker selection (bar Wallpaper pane click, Settings Apply &
  save, or a slideshow rotation) records `background.item` and sends
  `wall.apply` with the item mapped as follows: static image →
  `{type: "static", path: "<absolute>"}`; video file →
  `{type: "video", path: "<absolute>"}`; Wallpaper Engine item →
  `{type: "we", we_id: "<id>"}`. The output is `"*"` for the global picker; a
  per-display static selection or matching `outputs[].wallpaper` override is
  sent to that connector when supported. Coalesce rapid picker/slideshow
  changes so only the newest item wins and ignore stale apply results. Report
  RPC errors in Settings/status and keep the Pearl fallback visible until an
  apply succeeds. No `skwd-wall-v2` picker process is started.
- **Apply on connect and provider switch.** If a saved picker item exists, the
  shell applies it when the provider becomes `skwd_wall_v2`, when the daemon
  becomes reachable/reconnects, and after a later picker change. If no item is
  saved yet, initialize from the current Pearl static wallpaper when valid
  (global or matching per-display overrides). skwd's own restored wallpaper is
  not authoritative over a saved Pearl picker item. `background.provider =
  pearl` never applies anything to skwd.
- **Fallback:** while the provider is `skwd_wall_v2` but the daemon is
  unreachable or incompatible, Pearl keeps painting its configured Pearl
  wallpaper (including solid/gradient fallback). This avoids a blank desktop.
  When the daemon becomes reachable, Pearl applies the saved picker item and
  switches to external painting; when the daemon drops, Pearl restores the
  fallback. The effective mode is a runtime state, not a second saved
  preference.
- **Theme colors stay Pearl-owned.** Dynamic colors and matugen application
  colors continue to use Pearl's `theme` and `wallpaper.path`/seed rules.
  skwd picker video/WE items do not drive Pearl palettes in this version. For
  static items, the picker also updates Pearl's `wallpaper.path`/fit as today
  when valid, so the fallback, lock fallback and color source stay aligned;
  video/WE items leave Pearl's fallback image/color untouched.
  `wallpaper.mode`, `path`, `color`, `crops` and `slideshow` stay stored and
  validated as today.
- skwd's own picker UI, library browser, schedules and playlists are not part
  of this selection path. Pearl does not launch them or rely on them to choose
  the desktop item; any externally configured skwd schedule/playlist remains
  skwd-owned and outside Pearl's picker contract.
- The existing config service still decodes the Pearl image for dynamic colors,
  matugen and the lock screen's fallback texture. Keep that path unchanged in
  this version; the shell ignores the shared wallpaper texture while external
  painting is active. The lock screen and greeter use the skwd stills described
  below when available.

## Lock screen and greeter

Lock screen and greeter support is part of this plan. Both must keep working
without skwd, and both show a still derived from the current skwd wallpaper
when the provider is `skwd_wall_v2`:

- **Gated by the provider.** All skwd still resolution, manifest publication,
  lock manifest consumption and greeter skwd sync are gated solely by
  saved/active `background.provider == "skwd_wall_v2"`. With `pearl`, lock and
  greeter resolve through Pearl's existing wallpaper/color logic only, even if
  skwd is installed/running or a stale manifest exists. If provider is
  `skwd_wall_v2` but still resolution fails, fall back to Pearl resolution too.
- **Stills, not live playback.** Static images use the original file. Video
  and Wallpaper Engine use skwd's poster (`preview` for video when present,
  otherwise `thumb`; `thumb` for WE) from the matching `wall.list` item; for a
  picker-selected local video (or a current WE output) not present in skwd's
  library, use an existing skwd-generated poster/thumb if resolvable, otherwise
  fall back to Pearl.
  Live video/WE playback on the lock screen or greeter is not attempted: the
  lock screen must remain self-contained and never block on a user service, and
  the greeter runs in a separate account/compositor before login without access
  to the user's skwd daemon or library. skwd's own lock-screen exporter also
  exports a still for external lockers.
- **Shared resolution.** Add a reusable still resolver (for example
  `src/config/skwd_wall_still.zig` or `src/services/skwd_still.zig`) that takes
  `wall.outputs` plus a bounded `wall.list` lookup, matches static items by
  path, video items by `video_file`/path, and WE items by `we_id`, and picks
  the still source. It validates absolute regular local files, size/dimension
  bounds and image decoding; posters are WebP, so verify the build's
  GdkPixbuf/Glycin image path handles WebP or add a bounded decoder wrapper
  using the existing image dependency. Failure falls back to Pearl's
  wallpaper/color, never to a blank or attacker-chosen path. `wall.list` can be
  large; keep it off the GTK thread, bound its response, and cache resolutions
  by current path/we_id rather than reloading the full list per frame.
- **Published lock background.** Only while the provider is `skwd_wall_v2`, the
  shell supervisor resolves connected outputs' stills and writes an atomic,
  user-private manifest in `$XDG_RUNTIME_DIR/pearl/` (for example
  `skwd-background.json`) plus normalized PNG stills under a matching
  directory. The manifest maps connector names to still path, wallpaper kind,
  source identity and content fingerprint, with a default/primary entry. It is
  updated on apply/subscribe/output events and cleared or marked unavailable
  when skwd drops or the provider returns to Pearl. When the provider is
  `pearl`, no resolution runs and the manifest is removed (or otherwise
  ignored by all readers); keep current and at most one previous still per
  output and remove stale files on switch.
- **Lock screen (`pearl-lock`).** First check the saved provider. If it is
  `pearl`, use only the existing Pearl wallpaper/color path and ignore any skwd
  manifest. Only if it is `skwd_wall_v2`, read the published manifest
  synchronously alongside the published palette; do not query skwd or wait for
  a service before acquiring the lock. When a connector has a valid manifest
  still, decode it per monitor and use it as that output's lock/background
  texture (per-output skwd wallpapers are honored). Missing, unreadable or
  undecodable stills fall back to the existing Pearl wallpaper/color path.
  Refresh on monitor hotplug and coalesced manifest changes without
  introducing a continuous timer or touching PAM/unlock state. Keep the lock
  acquisition security boundary unchanged. Lock palette/theme remains Pearl's
  published theme.
- **Greeter (`pearl-greeter`).** The greeter never contacts skwd. When the
  saved provider is `pearl`, appearance sync keeps using the existing Pearl
  wallpaper/color path only and ignores skwd manifests/provenance. When the
  saved provider is `skwd_wall_v2`, extend the authenticated appearance sync in
  [greeter_sync.zig](../src/settings/greeter_sync.zig)
  and [appearance_sync.zig](../src/greeter/appearance_sync.zig) so it resolves the
  current skwd still in the user session (from the published manifest or an
  off-thread bounded lookup), scales/re-encodes it to the existing 3840x2160 PNG
  cap, and transfers it through the existing privileged writer. Video and WE transfers therefore
  become their poster still. Greeter config keeps its single wallpaper asset:
  use the primary/default connected output when skwd outputs differ, and map
  `wallpaper_fit` to `cover` unless skwd's fill modes are fit/center (then
  `contain`). Palette/theme remains Pearl-owned. Existing **Choose image and
  sync…** remains an explicit override. Add a **Sync current background**
  action for skwd; all no-picker sync paths (such as the 12-hour clock toggle /
  `syncNow`) must also resolve the skwd still instead of silently reverting the
  greeter to Pearl's old wallpaper path. If resolution fails, fall back to the
  Pearl wallpaper/color and report it; do not install an invalid image. Store
  optional wallpaper provenance/fingerprint/source-kind fields in greeter
  configuration (backward-compatible optional fields, version still 1) and/or
  Settings state so the UI can show what was synced and when a later skwd
  wallpaper differs. Syncing remains explicit because each privileged sync
  requires administrator authentication; automatic re-sync on every skwd
  change is out of scope.

## Runtime integration

1. **Pure policy and validation.** Add `src/config/background_policy.zig` with
   the provider type, picker item type/validation (`background.item`), item →
   `wall.apply` parameter mapping, default/JSON helpers, effective renderer
   selection (`pearl` vs `skwd` vs `fallback`) and a helper for whether the
   shell should create a wallpaper or desktop-icon surface. Register it in
   [tests.zig](../src/tests.zig). Extend preferences validation/recovery and
   update the prefs round-trip tests.

2. **Direct skwd client.** Add a small Zig Unix-socket client (for example
   `src/config/skwd_wall_client.zig` or under `src/services/`): socket path
   resolution (`SKWD_WALL_V2_SOCK`, else `$XDG_RUNTIME_DIR/skwd-wall-v2/wall.sock`),
   bounded request/response line sizes, connect/read/write deadlines, request
   id matching, error mapping, and pure encode/decode helpers. Expose `status`,
   `wall.outputs`, `wall.apply` and a bounded/streamed `wall.list` lookup plus
   handshake validation for `skwd-wall` protocol version 1. Never invoke
   `skwd-helm` or a shell for RPC.

3. **Availability/state supervision.** In the shell, supervise the selected
   provider without blocking the GTK main loop. On `skwd_wall_v2`, connect and
   subscribe on a worker/non-blocking connection; treat `skwd.wall.applied`,
   `skwd.wall.apply_result`, `skwd.wall.outputs_changed` and
   `skwd.wall.config_changed` as triggers to refresh `wall.outputs`, and treat
   socket close as unavailable. On initial connection, reconnect and provider
   switch, apply the saved `background.item` (or initialize it from the current
   Pearl static wallpaper when valid) so the Pearl picker remains authoritative;
   coalesce with picker-triggered applies and ignore stale results. Retry
   connection with capped backoff while the provider is selected, stopping all
   timers/work when it returns to `pearl`. Probe at shell startup, on provider
   apply, on output changes and on an explicit Settings retry. Expose state/
   version/last error/current outputs to Settings and test diagnostics. Do not
   act on update notifications at idle in `pearl` mode.

4. **Still resolver and lock background publication.** Implement the shared
   skwd still resolver above (static path, video/WE poster lookup, format and
   decodability validation, fingerprints, bounded off-thread `wall.list`
   handling). Run it only while the provider is `skwd_wall_v2`: extend the shell
   supervisor to publish the per-connector manifest and normalized stills
   atomically under `$XDG_RUNTIME_DIR/pearl/`, update it on skwd events/output
   changes, prune stale assets and clear/remove it on provider change or daemon
   loss. With provider `pearl`, do not call the resolver or probe skwd; keep
   publication bounded and independent of the wallpaper surface lifecycle.

5. **Lock screen integration.** Update [lock/screen.zig](../src/lock/screen.zig)
   and its boot path to branch on the saved provider: `pearl` uses the existing
   Pearl wallpaper/color path and never reads a skwd manifest; `skwd_wall_v2`
   reads the published manifest synchronously, decodes per-monitor stills into
   per-output textures, and falls back to Pearl's existing wallpaper/color when
   the manifest is missing or unusable. Preserve the existing first-frame
   readiness gate, lock acquisition ordering, PAM/unlock behavior, theme
   publication and monitor hotplug handling. Add coalesced manifest-change
   refresh without a recurring timer or any skwd socket access from the locker.

6. **Greeter sync integration.** Extend
   [settings/greeter_sync.zig](../src/settings/greeter_sync.zig),
   [greeter/appearance_sync.zig](../src/greeter/appearance_sync.zig),
   [greeter/config.zig](../src/greeter/config.zig),
   [greeter/screen.zig](../src/greeter/screen.zig) and
   [greeter_sync_main.zig](../src/greeter_sync_main.zig) for skwd still sync:
   gate that resolution on the saved provider: `pearl` keeps the existing
   Pearl image path only; `skwd_wall_v2` resolves the current primary/default
   skwd still in the user session, transfers it through the existing privileged
   request/image pipeline, preserves the single-image greeter schema, adds the
   **Sync current background** action and source provenance/status, keeps manual
   **Choose image and sync…** as an override, and makes no-picker syncs use the
   skwd still with Pearl fallback. No skwd socket or user path is ever passed to
   the greeter writer; only validated image bytes and bounded metadata cross the
   privilege boundary.

7. **Picker integration.** Keep Pearl's picker as the sole picker and pass its
   items to skwd:
   - Add a shared picker-item commit/apply helper used by the bar Wallpaper pane
     (`desktop/wallpapers.zig`), Settings Appearance's chooser/draft save
     (`settings/preferences_view.zig`), the compact settings form and the
     slideshow rotation engine. When provider is `pearl`, behavior is unchanged.
     When provider is `skwd_wall_v2`, map the chosen item to `background.item`
     and `wall.apply` (`static`/`video`/`we`, global `*` or connector) and
     coalesce concurrent applies.
   - Extend the picker's item eligibility/thumbnail path only as needed for
     skwd local video items: when provider is `skwd_wall_v2`, folder scanning
     and the Settings chooser may accept local video files supported by skwd
     (in addition to PNG/JPEG images), using the existing preview pipeline or
     skwd poster for thumbnails and a generic tile when unavailable. Keep
     Pearl's `wallpaper.path` validation for Pearl fallback/palette images;
     video/WE items live in `background.item` so they never enter Pearl's
     PNG/JPEG decode path. Wallpaper Engine items require a skwd library/item
     source; because skwd's own picker/library UI is not used, WE selection
     through Pearl's file picker is not added in this version (rendering and
     stills still handle a current WE output if one is present).
   - Picker selection marking follows the current skwd item/output when in
     skwd mode (or the saved `background.item`), not only Pearl's fallback
     `wallpaper.path`. Slideshow rotation continues to commit each item and
     passes it to skwd; crop stays disabled in skwd mode because skwd owns
     placement.
   - Remove any `skwd-wall-v2` picker launch: no Settings button, no bar-pane
     redirect, no subprocess spawn; the picker remains in-process UI and only
     the daemon control socket is used.

8. **Surface handoff.** Add an effective-background field to the shell state.
   When it changes, rebuild the affected background surfaces because a
   layer-shell layer cannot change after mapping:
   - Pearl/fallback: keep the current `pearl:wallpaper` background surface,
     texture stack, per-output overrides, crop gesture and transitions.
   - External skwd painting with desktop icons enabled: create a transparent
     desktop-icon surface on the `bottom` layer (for example
     `pearl:desktop`), below normal windows and above skwd's background layer.
     Host the existing icon overlay, selection, menus and focus/arrange
     behavior there. Give it no wallpaper pictures, no color override and no
     crop gesture; use a high-priority scoped transparent CSS provider (and a
     matching base rule) so theme gradients/solid color CSS cannot show through.
   - External painting with desktop icons disabled: create no background/desktop
     surface at all.
   - Skip `overrideWallpaperTexture`, `styleWallpaperBackground`, wallpaper
     stack transitions and the wallpaper crop editor while external. Close any
     open crop window on the switch. Keep desktop icons, popup dismissal input
     regions, desktop focus/arrange control and menu behavior working.
   - Keep the bar **Wallpaper** widget/pane as Pearl's picker in both modes;
     in external mode its selections go through the picker commit helper above
     rather than opening or launching skwd's picker.

9. **Settings and configuration surface.**
   - In [preferences_view.zig](../src/settings/preferences_view.zig), add a
     **Background provider** dropdown near the top of the Appearance wallpaper
     card (`Pearl` / `skwd-wall-v2`). Saving the form writes
     `background.provider`; draft changes never alter the live renderer until
     **Apply & save**. The existing picker/chooser fields edit `background.item`
     when skwd is selected and apply through the picker helper above.
   - When the applied provider is pearl, hide the skwd status/actions and do
     not probe the daemon or use skwd stills. When the applied provider is skwd,
     show a skwd status row (checking, connected + protocol/version, unavailable
     with the `systemctl --user enable --now skwd-walld.service` hint, or
     unsupported protocol), a **Check again** button and the current picker
     item/apply status. Keep probes/RPC off the GTK thread and marshal results
     back to the main loop. Do not show an **Open skwd-wall-v2** or one-off
     **Apply Pearl image** action; selection always comes from Pearl's picker.
     Show current skwd wallpaper summary (from `wall.outputs`) or explain that
     it is unavailable.
   - Explain in the card that skwd controls fit, placement, transitions, video/
     WE rendering and audio, while Pearl's picker and slideshow choose items;
     Pearl's fit/crop controls apply only to Pearl's renderer/fallback. Disable
     the crop and fit controls while skwd is applied, keep picker/slideshow
     controls active for item selection, and update wallpaper/image summaries
     and preview caption so the schematic preview does not imply Pearl is
     painting the desktop.
   - Add a Settings navigation/search manifest entry (label, description,
     keywords `skwd`, `skwd-wall-v2`, `background`, `video`, `animated`) and
     expose the new controls/status in [window.zig](../src/settings/window.zig)
     diagnostics and tests.
   - In the Login section / shared greeter-sync view, show the skwd still sync
     action/status only when the provider is `skwd_wall_v2`: source kind
     (static/video still/WE still or Pearl fallback), last synced state, and the
     manual image picker override. With provider `pearl`, show only the existing
     Pearl image sync behavior and no skwd controls/probes. Keep this available
     in both the standalone Settings window and the compact settings flyout.
   - Audit the compact settings form in
     [desktop/settings.zig](../src/desktop/settings.zig) and give it the same
     provider selector and skwd status/action or a direct link to the standalone
     Appearance card. Do not leave a compact form that can silently mismatch the
     provider.
   - New user-visible strings use `i18n.dtr`; do not hand-edit `.pot`/`.po`
     catalogs (the translation workflow regenerates them).

10. **Docs and packaging.** Document the provider in
   [PREFERENCES.md](PREFERENCES.md) (schema default, fallback, ownership
   boundaries, socket/protocol, action semantics, lock/greeter still behavior,
   palette behavior and older-binary compatibility). Update
   [LOCK_SCREEN.md](LOCK_SCREEN.md) and [GREETER.md](GREETER.md) for skwd stills,
   per-output lock selection, explicit greeter sync, provenance/fallback and
   still-only video/WE behavior. Add the transparent desktop surface/layer and
   handoff to [SURFACES.md](SURFACES.md), and the Wallpaper widget/crop behavior
   to [DESKTOP.md](DESKTOP.md). Add an optional dependency hint for the skwd
   wallpaper package to the relevant packaging metadata (`packaging/arch`,
   `packaging/arch-git`, `packaging/Devario/pearl-git` using the distro's
   package name) without adding a build or required dependency.

## Tests and acceptance

- **Pure tests:** default provider `pearl`; `skwd_wall_v2` round trip; invalid
  provider/type rejection; recovering parse preserves sibling fields; old
  documents and bundles unchanged; socket path resolution and JSONL
  encode/decode/error/event parsing; bounded/malformed/oversized frames;
  handshake rejects wrong protocol/version; per-output apply parameter mapping.
- **Fallback/state tests:** fake Unix-socket daemon selected via
  `SKWD_WALL_V2_SOCK` verifies connect/subscribe, outputs parsing, provider
  switch, daemon loss restoring Pearl fallback, daemon reappearance switching
  back, no retries/timers in Pearl mode, and no GTK-thread blocking. Explicitly
  assert that with provider `pearl`, no skwd socket connection/probe, manifest
  publication, still resolution or greeter skwd sync occurs even while the fake
  daemon is running and a stale manifest exists.
- **Still-resolver and lock tests (`test-lock` plus pure helpers):** static,
  video (`preview`/`thumb` fallback) and WE poster resolution; missing/removed
  item, non-regular file, oversized/undecodable WebP and stale thumbnail
  fallback; manifest atomic publication/pruning and per-connector selection;
  provider `pearl` ignores any skwd manifest and uses Pearl wallpaper/color;
  provider `skwd_wall_v2` uses per-output stills, falls back when unavailable,
  still acquires and unlocks without any skwd socket or daemon, and refreshes on
  manifest changes and monitor hotplug without timers.
- **Greeter sync tests (`test-greeter-sync`, `test-greeter-sync-ui`,
  `test-greeter-unit`):** provider `pearl` uses only the existing Pearl sync
  path and never probes skwd; provider `skwd_wall_v2` with a fake skwd
  daemon/helper verifies static/video/WE still PNG transfer, fit/color mapping,
  no-picker sync uses skwd still, manual image override still wins, unavailable
  skwd falls back to Pearl, privilege boundary receives only validated
  bytes/metadata, optional provenance fields round-trip and greeter renders the
  synced poster.
- **Surface tests (`test-surfaces`):** with a fake daemon, confirm Pearl
  wallpaper pictures/CSS/crops/transitions are absent, the desktop-icon surface
  is transparent on the bottom layer with icons/menus/focus still working,
  desktop-icons-disabled has no surface, slideshow keeps selecting items and
  passes rotations to skwd, per-output textures are not decoded, crop window
  closes on switch, returns to fallback restore Pearl painting, and output
  hotplug rebuilds the right surface.
- **Picker tests (`test-widgets`, `test-settings-appearance`,
  `test-settings-field-search`, `test-surfaces`):** with a fake skwd daemon,
  bar Wallpaper pane clicks, Settings apply, compact settings and slideshow
  rotations send exact `wall.apply` params for static/video items and selected
  outputs; no `skwd-wall-v2` process is launched; rapid selections coalesce to
  the newest item; selection persists in `background.item` and reapplies after
  daemon connect/restart; video eligibility/thumbnails and fallback work;
  provider `pearl` never sends RPCs. Settings provider edit is draft-only;
  Apply/Discard/restart persist correctly; status enablement, keyboard
  operation and compact settings parity; search finds the setting; errors are
  surfaced without changing Pearl preferences.
- **Manual smoke under Aqueous:** static image and video selected through
  Pearl's desktop picker/bar pane and Settings, per-output static application,
  daemon stop/start and cold boot restoration with saved picker item, lock/
  unlock (including per-output lock stills and fallback), greeter sync/login
  with picker-selected static and video/WE posters, desktop icons and popup
  input, and switching back to Pearl. Confirm no skwd picker process is
  launched. Record representative evidence under `artifacts/skwd-wall-v2/`.
- **Acceptance:** a user can choose **skwd-wall-v2** in Settings → Appearance,
  Apply & save, see Pearl stop painting its wallpaper and skwd paint the
  desktop, select items from Pearl's desktop picker/bar pane (or Settings/
  slideshow) and have those items applied by skwd with no skwd picker launch,
  see the lock screen show the current skwd still per output, sync and see the
  greeter show the current skwd still, survive daemon unavailability without a
  blank desktop or broken lock/greeter, and switch back to Pearl with all
  existing wallpaper, crops, slideshow, lock, greeter and theme resolution
  intact. When the provider is `pearl`, lock, greeter sync and shell must all
  resolve exclusively through Pearl even while skwd is running.
  `zig build test -Doptimize=ReleaseSafe` and the affected settings/surface/
  preferences/lock/greeter/picker test targets pass.

## Out of scope for this version

- Launching or embedding `skwd-wall-v2`'s own picker/library UI, or using
  skwd's schedules/playlists as the selection source. Pearl's picker remains
  the sole picker; skwd's daemon is the renderer/control target.
- Wallpaper Engine item selection through Pearl's file/folder picker (there is
  no Pearl library browser and skwd's picker is not used); current WE outputs
  still resolve stills and can be rendered if present. Per-output video/WE
  picker items are also out of scope; the global picker item is sent to `*`.
- Live video/Wallpaper Engine playback on the lock screen or greeter; both use a
  still image (original static or skwd video/WE poster). The lock screen must
  stay self-contained and the greeter is isolated before login.
- Per-output greeter wallpaper assets or greeter access to the user's skwd
  daemon/library; greeter keeps one synced still (primary/default output) and
  only receives images through the authenticated sync boundary.
- Automatically re-syncing the greeter on every skwd wallpaper change (each sync
  requires administrator authentication), and automatically mirroring skwd
  wallpapers into Pearl dynamic colors or matugen palettes.
- Mapping Pearl's cover/contain/crops/slideshow transitions into skwd's
  per-display fill, transitions or playlists, or editing skwd's
  `config.json`.
- Starting, stopping or enabling `skwd-walld.service` on the user's behalf.
  Settings reports availability and leaves daemon lifecycle to systemd/the user.
