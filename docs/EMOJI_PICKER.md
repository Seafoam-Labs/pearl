# Emoji picker

The **Emoji** bar widget opens a searchable, categorized emoji picker. Selecting
an emoji publishes it through the shared clipboard service and closes the popup;
pasting stays an action in the destination application, exactly like the
[clipboard history](CLIPBOARD_CAPTURE.md). It is a native GTK pane — no GLArea or
external picker — so it works on the software/cairo renderer too.

Add **Emoji** through Settings → Bar & dock → Add widget. Existing layouts stay
as saved until it is added. Open it from the `emoji` bar item, with
`pearlctl emoji show` or `emoji toggle`, or with an Aqueous keybinding that runs
`pearlctl emoji toggle` (for example Super+`.`). Pearl never grabs key
combinations itself.

The picker opens screen-centered like the launcher and clipboard, with focus in
the search entry. A second `emoji toggle`, Escape or a backdrop click closes it.
Opening it while another pane is shown replaces that pane.

## Navigation

| Input | Effect |
| --- | --- |
| Typing | Case-insensitive substring filter over names and keywords, across every category; Enter copies the first match |
| Down | Move focus from the search entry into the grid |
| Enter, or one click on an emoji | Copy that emoji and close the picker |
| Category pill | Browse that category's base emoji; **Recent** lists copied emoji |
| Skin-tone swatch | Prefer a tone while browsing; base emoji without a variant stay unchanged |
| Escape | Dismiss the picker |

An empty filter result keeps state and says so in place of the grid. A copy that
cannot start (clipboard locked or unavailable) reports a message and keeps the
picker open for retry; it never optimistically closes.

## Categories and skin tones

Categories follow the Unicode CLDR order: Smileys & Emotion, People & Body,
Animals & Nature, Food & Drink, Travel & Places, Activities, Objects, Symbols and
Flags. The category strip wraps so every category stays visible and clickable.

Browsing a category lists its **base** (tone-less) emoji by default. A row of six
swatches (default plus the five Unicode skin tones) sets a preferred tone: each
base emoji is then substituted by its single-tone variant when one exists, and
left unchanged otherwise (for example a smiley stays tone-less). The generated
table retains every fully-qualified variant, and search spans them all, so
"thumbs up medium" also finds the medium-tone form directly. Multi-tone emoji
(such as a two-person handshake) are not driven by the single-tone selector and
remain reachable through search.

## Recently used

Copied emoji are promoted to a bounded, deduplicated most-recently-used list
(32 entries) shown under **Recent**. The list is owned by the shell, so it
survives closing and reopening the picker, and it is persisted to
`$XDG_STATE_HOME/pearl/emoji-recents.ini` so it survives a restart. Sequences
(not table indices) are stored, so regenerating the data cannot misresolve them;
unknown sequences are skipped on load. Writes use the same no-follow, ownership
checked, locked atomic replacement as the file chooser's private state.

## Data provenance

The emoji table is generated from vendored Unicode data under `resources/emoji/`:

- `emoji-test.txt` (Unicode 16.0) — sequences, CLDR order, groups and names.
- `annotations-<locale>.json` and `annotations-derived-<locale>.json` (CLDR) —
  names and search keywords for base emoji, flags and skin-tone variants,
  currently for `en` and `de` (the shipped language packs).
- `LICENSE.txt` — Unicode License V3, installed to
  `share/licenses/pearl/Unicode-Emoji-LICENSE.txt`.

Regenerate the committed tables with `zig build emoji-data`; it writes
`src/desktop/emoji_data.zig` (3781 fully-qualified entries, 9 groups, plus a
base→tone-variant lookup) and one table per shipped locale such as
`emoji_data_de.zig`. Names keep their display case; keywords are stored
lowercased and search folds the query. Do not hand-edit the generated tables.

At startup the shell selects the annotation table for the UI language
(`i18n.effectiveLanguage()`); German uses the `de` names and keywords, and any
language without a shipped table falls back to English. Adding a locale means
vendoring its CLDR annotations and generating its table. Interface chrome (title,
search placeholder, category labels, tone names, hints) is translatable through
the `pearl` domain.

## CLI

```sh
pearlctl emoji show [--output OUTPUT_ID]
pearlctl emoji toggle [--output OUTPUT_ID]
```

## Validation

```sh
zig build test            # emoji model + recents persistence unit tests
zig build test-emoji-state
zig build test-emoji-picker
```

`test-emoji-picker` runs on a private Aqueous session and checks the centered
panel, search + Enter copying through the real selection (verified with
`wl-paste`), recents persistence to private state, cross-category search, Recent
promotion, pointer category browsing and emoji clicks, the skin-tone selector,
the empty-search hint, Escape, and toggle arbitration. Evidence lives in
`artifacts/emoji-picker/latest`. Locale selection is covered by the model unit
tests; a full German session additionally needs the `de` language pack installed.

## Boundaries

No GL rendering and no primary-selection history. Copying respects the clipboard
lock and privacy state; a copied emoji enters clipboard history like any other
copied text. Older Pearl binaries reject the `emoji` bar token — remove the
widget before downgrading.

**Auto-paste is deliberately not implemented.** Inserting the emoji into the
focused application would require synthetic input (a virtual-keyboard or
input-method protocol), which the clipboard contract explicitly forbids for
the picker ("no synthetic typing"); copy-then-paste keeps that boundary intact.
Revisiting it means a deliberate contract change, not a picker tweak.

The shell's onscreen keyboard is a separate, deliberate input device: Pearl
binds `zwp_virtual_keyboard_v1` for it, and its emoji page inserts through that
injector rather than the clipboard (see
[ONSCREEN_KEYBOARD_IMPLEMENTATION_PLAN.md](ONSCREEN_KEYBOARD_IMPLEMENTATION_PLAN.md)).
The picker itself remains clipboard-only; the two surfaces do not share an
insertion path.