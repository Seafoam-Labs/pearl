# Plan: drag-and-drop reordering for Aqueous window rules

Status: implemented and verified end-to-end in a private session (Pearl
model/UI/tests/docs and the sibling Aqueous helper backend). Reordering is
drag-only when the helper advertises `window_rule_move_index_v1`: no Move
earlier/later buttons are rendered; keyboard users focus a handle and press
Up/Down. Helpers without the capability keep the step buttons as their only
reorder path. Verified: a long drag (last rule to first, source below the fold)
auto-scrolls, stages one absolute move and applies once; release outside the
list stages nothing; the pinned older-helper fixture still passes the
button-only fallback suite. Implementation notes: the handle gesture stays
unclaimed (a claimed sequence stops delivering motion once the handle scrolls
out of view, and claiming lets the button click cancel the drag); a passive
motion controller on the list tracks the pointer in content coordinates; the
stage+rebuild is deferred to an idle callback because rebuilding inside the
release event frees the handle whose event is still propagating (GTK
segfault). The private-session integration checks are capability-aware: the
pinned `aqueous-master` fixture helper predates the capability, so the drag
assertions activate when the fixture pin is refreshed from the updated Aqueous
source; until then the tests assert the button-only fallback and the helper's
rejection of the new shape. `AQUEOUS_CAPABILITY_COVERAGE.md` is generated from
the pinned contract and is refreshed with the pin, not hand-edited. Supports
[Seafoam-Labs/pearl#112](https://github.com/Seafoam-Labs/pearl/issues/112).
Companion to `WINDOW_RULES_BUILDER_IMPLEMENTATION_PLAN.md`, which explicitly
deferred this work: "Future batched reorder needs generation-aware projection
and an extended mutation contract."

Paths below are relative to their checkout: `pearl/` (this repository) and the
sibling `Aqueous/` helper/compositor source. Inspect the helper paired with the
running compositor at implementation time; capability responses are
authoritative, not this prose.

## Problem

In **Pearl Settings → Aqueous → Rules**, reordering is only possible with the
per-card **Move earlier / Move later** buttons. Each click stages one
`{op: "move", id, direction: ±1}` change, and the helper contract requires that
move to be the *only* pending change. Moving rule 10 to position 1 therefore
costs nine separate Review → Apply cycles, with every other rule edit blocked
in between (`SaveRuleMoveFirst`).

## Current contract (verified evidence)

Pearl:

- `src/settings/window_rules_view.zig` renders ordered cards (paginated,
  `page_size = 40`). `move()` (L203) refuses any existing draft, stages a
  single ±1 move against an empty draft via `mutations.stage`, then
  `syncRequest()` + rebuild. While a move is pending, `blocked` (L134)
  disables Add/Edit and the move buttons.
- `src/config/aqueous_rule_editor.zig`: `project()` replays `move` as an
  adjacent swap (direction must be ±1); `checkMove()` requires exactly one
  change and no other non-metadata keys when a move is present.
- `src/config/aqueous_collections.zig`: `stage()` rejects mixing a move with
  any other staged change; `editPending()` only swaps unsaved additions with
  adjacent unsaved additions.
- `src/config/aqueous_contract.zig`: `Capabilities.read` gates collection
  editing on `collection_schema_v1` + `collection_preconditions_v1` +
  `collection_identity_v1`; `snapshot()` pins `collection_schema.version == 1`.
- `src/desktop/aqueous_collections.zig` (legacy form) shares the same model
  helpers and exposes Move up/down for rules.

Aqueous:

- `settingsApplication/src/backend/operations.zig::applyWindowRuleChanges`
  (L1410): a move must be the sole change (`ConflictingRuleOperations`),
  direction must be ±1 (`InvalidWindowRuleMove`), resolved via
  `adjacentWindowRuleTable` + `document.moveTable`.
- `compositor/aqueous/ConfigDocument.zig::moveTable` (L251) already moves a
  complete table block before/after **any** other table, preserving every byte
  inside both blocks. The arbitrary-distance primitive exists; only the
  protocol layer restricts moves to one step.
- Rule IDs are `rule:<document table index>` (`ruleTableFromId`, L1548),
  generation-scoped. Positions in the rule list are *not* table indices; the
  backend must enumerate repeated `[[window]]` tables to map position → table.
- Capabilities are advertised from `settingsApplication/src/backend/schema.zig`
  (`capabilities` array) and echoed in version/snapshot responses.
- `settingsApplication/docs/aqueous-config-additions-v1.schema.json` keeps
  `window_rule_changes` items as generic objects ("Mutation semantics are
  validated by the helper collection schema"); Pearl mirrors this file at
  `tests/fixtures/aqueous-master/helper.schema.json`.

Drag precedent in Pearl:

- `src/desktop/dock.zig` reorders **in process** with `gtk.GestureDrag` and
  pointer hit-testing. Its comment documents why: a Wayland data-source drag
  that ends outside a drop target crashes Aqueous (wlroots XWM use-after-free
  in `xwm_set_drag_focus`). The hazard is still present in the sibling wlroots
  checkout (`xwayland/selection/dnd.c` L255–277 dereferences `xwm->drag->source`
  without guarding `xwm->drag`).
- `src/settings/bar_view.zig` uses `gtk.DragSource`/`gtk.DropTarget` inside the
  settings window, exercised by real pointer drags in
  `tests/integration/bar_clocks.py::drag_row` via
  `wayland_test_input.pointer_drag`. This works in practice but still creates
  a Wayland data source; a drag released over an XWayland surface outside any
  drop target can hit the XWM path above.

## Design decisions

### D1 — Protocol: one absolute-position move per draft (recommended)

Extend the existing isolated `move` operation with an alternative to
`direction`:

```json
{ "op": "move", "id": "rule:12", "index": 0 }
```

- `index` is the **final 0-based position of the moved rule among saved
  rules** (the `[[window]]` source order), after the move. Unsaved additions
  are not part of this space; they remain appended after saved rules.
- Exactly one of `direction` / `index` may be present. `direction` keeps its
  current ±1 semantics unchanged.
- Isolation is unchanged: a move (either form) must be the only change in the
  draft and the only collection touched. One drag = one staged move = one
  Review → Apply, which is exactly what the issue asks for.
- `index == current position` is a successful no-op (candidate impact `none`).
  Out-of-range, non-integer, or combined `direction`+`index` →
  `InvalidWindowRuleMove`. Mixing with other operations keeps
  `ConflictingRuleOperations`.
- Negotiation: new additive capability string `window_rule_move_index_v1` in
  `schema.zig::capabilities`. `collection_schema` stays version 1 (Pearl pins
  it); optionally advertise the move shapes additively under
  `collection_schema.window_rules` in `writeCollectionSchema`. Older helpers
  simply lack the capability; Pearl then keeps the current button-only UI.
  Older Pearl against a newer helper keeps working via `direction`.

Alternatives considered:

- **Batch of ±1 moves in one draft** (relax isolation to N moves): replay
  ordering semantics become subtle in both projection and apply, for no
  benefit over a single absolute move. Rejected.
- **Full `reorder` op with an ordered ID list**: more expressive (multiple
  rules per transaction, future mixed add/delete/move), but a larger contract
  and UI change than the issue needs. Keep as a future extension; the
  capability-gated `index` move does not preclude it.
- **UI-only auto-apply of successive ±1 moves**: violates the explicit
  review/protected-apply model (candidate digest, preconditions, receipts)
  and reloads config nine times. Rejected.

### D2 — Drag mechanism: in-process gesture, dock pattern (recommended)

Implement reordering with `gtk.GestureDrag` on a dedicated drag handle per
card plus allocation hit-testing against the rule list — no `GtkDragSource`,
no Wayland data source, no XWM exposure. This follows `dock.zig` and its
documented compositor hazard, and keeps cancel/release-outside-window
behavior trivially safe (the gesture just ends; nothing is staged).

The bar editor's GTK DnD is the alternative if the compositor fix lands or
the paired build is verified safe; it would additionally require
`drag_cancel` handling and a drop target covering the whole section. Do not
choose it by default while the wlroots hazard is unpatched.

### D3 — Scope guards

- Drag is offered only when: the helper advertises `window_rule_move_index_v1`,
  `editable()` holds, there is **no pending draft** (`client.draft == null`),
  no raw `rules` edit is staged, and the rule is saved (`pending == null`).
  This mirrors the existing `move()` guard exactly.
- Unsaved additions keep their current behavior (edit/delete, adjacent swap
  via `editPending`); they are not drag sources and not drop targets in v1.
- Move earlier/later buttons remain for keyboard users, accessibility, and
  older helpers. Drag is an addition, not a replacement.
- Pagination: v1 drops target positions on the visible page only
  (`page * page_size + local`). The issue's scenario (10 rules) fits one page.
  Cross-page moves keep using the buttons; edge auto-flip is future polish.

## Implementation steps

### DR-01 — Aqueous: absolute move in the helper backend

- `settingsApplication/src/backend/schema.zig`: add
  `window_rule_move_index_v1` to `capabilities`.
- `settingsApplication/src/backend/operations.zig::applyWindowRuleChanges`:
  accept `index` as an alternative to `direction` (validate exactly one).
  Add a helper that enumerates repeated `[[window]]` tables in document order
  and resolves a rule-list position to a table index; compute
  before/after from source vs target position and call the existing
  `document.moveTable`. Same-position → no-op success. Keep the
  sole-change isolation check untouched.
- `writeCollectionSchema`: additive metadata describing the move shapes
  (optional; capability string is the gate).
- Verify `errorCode` mapping covers the reused errors; no new error codes
  expected.
- Schema JSON: `window_rule_changes` items are already generic objects;
  confirm no schema edit is needed, and keep
  `pearl/tests/fixtures/aqueous-master/helper.schema.json` byte-identical to
  the Aqueous doc schema if it changes.

### DR-02 — Aqueous: backend tests

- `tests/backend/test-config.sh`: extend the move round-trip (L305 ff.) with
  an `index` move across several positions, a no-op move, and rejection of
  out-of-range / `direction`+`index` / mixed-operation requests.
- `tests/backend/test-collection-impact.py`: index-move candidate impact and
  protected-apply round trip; assert untouched rule blocks keep their bytes
  and comments (moveTable preservation).
- `tests/backend/test-protected-collections.py`: index move through the
  protected request path (preconditions v2, candidate digest).

### DR-03 — Pearl: model and contract

- `src/config/aqueous_contract.zig`: `Capabilities` gains
  `rule_move_index: bool`, read as
  `collections and m.has(v, "window_rule_move_index_v1")`. Keep
  `collection_schema.version == 1` validation unchanged.
- `src/config/aqueous_rule_editor.zig`:
  - `project()`: handle `index` moves over the non-pending (saved) subsequence:
    remove the matched rule, insert at `index`; validate integer and bounds
    against the saved subsequence; reject `direction`+`index` combinations.
  - `checkMove()`: accept the new shape; isolation rules unchanged.
  - Unit tests: long-distance up/down projection, no-op, bounds, invalid
    shapes, isolation still enforced, pending additions unaffected.
- `src/config/aqueous_collections.zig::stage`: shape validation delegates to
  the rule editor; keep the existing move-mixing rejections. Add a stage test
  for an index move and for rejection when a draft already exists.
- Audit every `stage`/`checkMove`/`project` caller (settings view, legacy
  `src/desktop/aqueous_collections.zig` form, `pearlctl aqueous` CLI staging)
  so the new shape is accepted consistently and older shapes still work.

### DR-04 — Pearl: drag UI in the rules view

`src/settings/window_rules_view.zig`:

- Add a drag handle (grip icon) to each saved rule card when D3 guards hold;
  register it as a control `rules.drag.<id>` with an accessible name
  ("Reorder rule N") so the probe-based test harness can locate it.
- Attach `gtk.GestureDrag` to the handle (bindings note from `dock.zig` /
  `bar_view.zig`: connect gesture `begin`/`end` via
  `object.signalConnectClosureById` if the typed signals are unavailable).
  Track source position; on `drag_update`, hit-test saved-card allocations in
  the list (visual space, like the dock) and show an insertion indicator
  (CSS class on the target gap, e.g. `settings-rule-drop-indicator`; add
  styles to the settings stylesheet). On `drag_end`, compute the final
  saved-rule index and call a new `moveTo(rule, index)` that stages
  `{op: "move", id, index}` exactly like today's `move()` (empty draft,
  `mutations.stage`, `syncRequest`, rebuild). No-op drops stage nothing.
- The handle is a dedicated affordance, so no hold-debounce is needed (the
  dock's debounce exists because its icons are clickable). Keep card buttons
  click-safe: the gesture lives only on the handle.
- After staging, the existing `blocked` state and Review → Apply flow apply
  unchanged: one review, one apply, regardless of distance.
- Keep Move earlier/later buttons and their sensitivity rules as they are.
- Update the footnote/help text to mention drag reordering; all new user
  strings go through `@import("i18n").mark`/`dtr`.
- Lifetime audit: gesture bindings must live in the page arena like the
  existing `Action` bindings; rebuilds during an active drag must not free
  the binding (dock defers rebuilds while dragging — apply the same guard or
  cancel the drag on rebuild).

### DR-05 — Pearl: integration tests

- `tests/integration/test_window_rules.py`:
  - Real held-pointer drag (pattern: `bar_clocks.py::drag_row` using
    `wayland_test_input.pointer_drag`) from the last rule's handle to the
    first card; assert the draft is exactly
    `[dict(op='move', id=rid, index=0)]`, other controls blocked, then one
    validate/apply through `accept_aqueous_review` reorders `rules.toml`.
  - Drag cancel / release outside the list stages nothing and does not
    crash the compositor.
  - Keep the existing ±1 button assertions (fallback path).
- `tests/integration/test_aqueous_master.py`: CLI round trip staging an
  index move via `stage(s, ctl, window_rule_changes=[...])`.
- Older-helper fallback: run the rules view against the `aqueous-080` fixture
  (no new capability) and assert no drag handles are offered and buttons
  still work.
- Rebuild the `aqueous-master` fixture helper from the updated Aqueous pin
  per `AQUEOUS_MASTER_DEPENDENCIES.md`; refresh `helper.schema.json` and any
  capability inventory/provenance records.

### DR-06 — Docs, coverage, translations

- `docs/AQUEOUS_CAPABILITY_COVERAGE.md`: update the `window_rules.move`
  disposition and add the `window_rule_move_index_v1` capability row once
  implemented.
- `docs/AQUEOUS_SETTINGS.md` (and the builder plan's status note): describe
  one-drag/one-apply reordering and the older-helper fallback.
- Regenerate translation templates and verify (required by `AGENTS.md`):
  `zig build --build-file translations/build.zig extract` then
  `zig build --build-file translations/build.zig check-templates`.

## Edge cases and invariants

- **Stale generation / external edits**: unchanged — generation-scoped IDs,
  preconditions and rebase/conflict handling already cover moves; an index
  move is rejected like any stale draft (`StaleDraft`, `ExternalChange`).
- **Raw-file conflict**: `raw_files.rules` and structured moves stay mutually
  exclusive (`ConflictingEdits`), both directions.
- **Duplicate rules**: identity is the source ID, never matcher text; two
  identical rules remain distinct records (existing projection invariant).
- **Locked/suspended/disconnected**: `editable()`/`canPresent()` already gate
  the section; the handle must follow the same sensitivity.
- **Byte preservation**: `moveTable` moves whole blocks; comments and unknown
  keys inside untouched rules survive (assert in DR-02).
- **Accessibility**: keyboard reorder path (buttons) is preserved; the handle
  gets a name and the list keeps its position labels ("Move rule N …").

## Acceptance criteria

1. With 10 saved rules, dragging rule 10 onto position 1 stages a single
   move; one Review → Apply persists the new order. No intermediate applies.
2. While that move is pending, all other rule edits stay blocked with the
   existing explanation; Discard restores the original order.
3. Against a helper without `window_rule_move_index_v1`, the UI is exactly
   today's button-based behavior (no drag handles, no errors).
4. Drag release outside the list, Escape/cancel, and rebuild-during-drag
   never stage a change and never crash the compositor.
5. `direction` moves (buttons, CLI, older Pearl) keep working against the
   updated helper; mixed move+edit drafts are still rejected.
6. Pearl unit tests, the touched integration tests, and the Aqueous backend
   tests pass; `check-templates` passes.

## Out of scope / future

- Multiple independent drags batched into one draft (needs relaxing move
  isolation and ordered replay semantics).
- A full `reorder` operation with an ordered ID list, and mixed
  add/delete/move transactions (the builder plan's long-term contract).
- Dragging unsaved additions to arbitrary positions; cross-page drag with
  edge auto-flip; live sliding animation of cards during drag.
- Fixing the wlroots XWM drag-focus use-after-free itself (tracked in the
  wlroots/Aqueous patch set; would make GTK DnD safe shell-wide).
