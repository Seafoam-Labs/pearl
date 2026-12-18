# Tutorial: a Pearl plugin in C

Build a clickable counter for Pearl's bar from a single C file, then extend it
with a user setting and a timer. No GTK code and no changes to Pearl itself.
Targets the experimental `pearl:plugin@0.1.0` interface.

New to the concepts? Read the [tutorial index](README.md) first. For the
narrative walkthrough see the
[plugin development guide](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGIN_DEVELOPMENT.md).

## 1. Prepare your tools

You need a Pearl checkout, a running Pearl build with plugins enabled
([runtime setup](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGINS.md#build)),
and:

- **Zig 0.17.1** — provides the C compiler used below.
- [**wit-bindgen 0.62.0**](https://github.com/bytecodealliance/wit-bindgen/releases/tag/v0.62.0) — generates the interface bindings.
- [**wasm-tools 1.259.0**](https://github.com/bytecodealliance/wasm-tools/releases/tag/v1.259.0) — creates and validates components.

From the root of your Pearl checkout, in one terminal:

```sh
export WIT_BINDGEN=/absolute/path/to/wit-bindgen
export WASM_TOOLS=/absolute/path/to/wasm-tools
export ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig"

zig version
"$WIT_BINDGEN" --version
"$WASM_TOOLS" --version

plugin_work="$PWD/.cache/plugin-tutorial-c"
mkdir -p "$plugin_work/source" "$plugin_work/bindings" "$plugin_work/package"
```

Check the versions match the list above.

## 2. Generate the C bindings

The contract lives in [plugins/wit/plugin.wit](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/wit/plugin.wit).
Generate bindings for the `plugin` world:

```sh
"$WIT_BINDGEN" c plugins/wit --world plugin --out-dir "$plugin_work/bindings"
```

This writes `plugin.h`, `plugin.c` and `plugin_component_type.o`. The header
declares the event/node/scene structs and the host calls; the object file
carries the component-type metadata that `wasm-tools` needs later. The
checked-in [SDK](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/sdk/c/plugin.h)
is byte-identical unmodified wit-bindgen output, if you want to read ahead.

## 3. Describe your plugin

Create the manifest:

```sh
cat > "$plugin_work/source/plugin.json" <<'JSON'
{
  "id": "example.hello-c",
  "name": "Hello counter",
  "version": "0.1.0",
  "interface": "pearl:plugin/guest@0.1.0",
  "component": "plugin.wasm"
}
JSON
```

`id` is the stable identity for saved settings and bar placement: letters,
digits, dots, underscores and hyphens, starting with a letter or digit, at most
64 characters. Keep it unchanged across updates. `name` is the title shown in
Settings. A basic bar widget needs no optional permissions.

## 4. Write the counter

```sh
cat > "$plugin_work/source/hello.c" <<'C'
#include "plugin.h"
#include <stdio.h>

static unsigned clicks = 0;

// Turn a C abort into a Wasm trap; the guest has no process-exit API.
void abort(void) { __builtin_trap(); }

bool exports_pearl_plugin_guest_handle_event(
    exports_pearl_plugin_guest_event_t *event,
    plugin_string_t *err)
{
    if (event->kind == PEARL_PLUGIN_TYPES_EVENT_KIND_DEACTIVATE)
        return true;

    if (event->kind == PEARL_PLUGIN_TYPES_EVENT_KIND_CLICK && event->node == 1)
        ++clicks;

    char label[64];
    snprintf(label, sizeof(label), "Clicks: %u", clicks);

    pearl_plugin_types_node_t button = {0};
    button.id = 1;
    button.kind = PEARL_PLUGIN_TYPES_NODE_KIND_BUTTON;
    plugin_string_set(&button.text, label);

    pearl_plugin_host_scene_t scene = {
        .nodes = {.ptr = &button, .len = 1}
    };
    return pearl_plugin_host_publish(&scene, err);
}
C
```

Key points:

- The long function name comes from the generated bindings; keep it as written.
  Pearl calls it for every event.
- On activation it publishes `Clicks: 0`; a click on node `1` increments and
  republishes. Every node needs a unique ID, and each publication replaces the
  whole scene.
- Publish at most once per event and return promptly. Local strings and nodes
  stay valid through the synchronous `publish` call; Pearl copies the scene.
- The counter lives in guest memory and resets whenever the helper restarts.

## 5. Compile a component

Run this block after each source change:

```sh
zig cc -target wasm32-wasi -O2 -mexec-model=reactor \
  -I "$plugin_work/bindings" \
  "$plugin_work/source/hello.c" \
  "$plugin_work/bindings/plugin.c" \
  "$plugin_work/bindings/plugin_component_type.o" \
  -o "$plugin_work/hello.core.wasm"

"$WASM_TOOLS" component new "$plugin_work/hello.core.wasm" \
  -o "$plugin_work/package/plugin.wasm"
"$WASM_TOOLS" validate "$plugin_work/package/plugin.wasm"
cp "$plugin_work/source/plugin.json" "$plugin_work/package/plugin.json"
```

`-mexec-model=reactor` matters: a plugin is a library of callbacks, not a
command with a `_start` entry point. The compiler produces an intermediate core
module; `component new` turns it into the component Pearl loads. Ship
`package/plugin.wasm`, never `hello.core.wasm`. Successful validation normally
prints nothing.

## 6. Install and try it

```sh
plugin_install="${XDG_DATA_HOME:-$HOME/.local/share}/pearl/plugins/hello-c"
install -Dm644 "$plugin_work/package/plugin.json" "$plugin_install/plugin.json"
install -Dm644 "$plugin_work/package/plugin.wasm" "$plugin_install/plugin.wasm"
```

Use regular files; Pearl rejects symlinked package members. Then:

1. Open main **Pearl Settings → Plugins** (`pearl-settings --page plugins`;
   `pearl-settings-git` on Git installations). Select **Refresh plugins** if the
   package has not appeared.
2. Find **Hello counter**, review the fingerprint and select **Approve package**.
3. Turn on **Enabled** and select **Add to bar**.
4. Select **Apply & save**.
5. Click the new button in the bar; its label counts upward.

**Add to bar** updates the default right bar group. If an output uses custom bar
groups, also add `plugin:example.hello-c/main` to that output's group in
**Bar & dock**.

After any rebuild, copy the updated files, **Refresh plugins**, review the new
fingerprint (permission switches default off for changed content), approve and
apply. Unchanged plugins keep running.

## 7. Add a user setting

Declare settings in `plugin.json`; Pearl renders the controls in the plugin's
Settings card and passes validated values in the activation event. Add inside
the manifest object:

```json
"settings": [
  {
    "key": "step",
    "label": "Click step",
    "kind": "number",
    "default": "1",
    "min": 1,
    "max": 100
  }
]
```

Supported kinds are `text`, `number` and `toggle`. Defaults and event values
are **strings**, including numbers and `"true"`/`"false"`. Read them from the
event's `settings` list, as the
[countdown example](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/examples/timer-c/plugin.c)
does:

```c
if (event->kind == PEARL_PLUGIN_TYPES_EVENT_KIND_ACTIVATE ||
    event->kind == PEARL_PLUGIN_TYPES_EVENT_KIND_SETTINGS) {
    for (size_t i = 0; i < event->settings.len; ++i) {
        pearl_plugin_types_setting_t *s = &event->settings.ptr[i];
        if (s->key.len == 4 && !memcmp(s->key.ptr, "step", 4)) {
            char value[32] = {0};
            size_t n = s->value.len < 31 ? s->value.len : 31;
            memcpy(value, s->value.ptr, n);
            step = (unsigned)atoi(value);
        }
    }
}
```

Saving settings restarts the plugin and sends a fresh activation event; guest
memory does not survive.

## 8. Add a timer

Call `pearl_plugin_host_set_timer(milliseconds)` to request a later `timer`
event, and check its result like `publish`:

```c
if (!pearl_plugin_host_set_timer(running ? 1000 : 0, err)) return false;
```

Timers are one-shot: schedule the next one inside each `timer` event to keep
ticking. Valid delays are 100 ms to one day; `0` cancels. Never sleep or loop
inside the handler. The
[countdown example](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/examples/timer-c/plugin.c)
combines settings, clicks and one-second ticks into a complete pause/resume
timer — a good next read.

For images, sprite animation and desktop overlays, follow the companion
sections of the [development guide](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGIN_DEVELOPMENT.md)
and [Pearl Cat](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/examples/companion-c/plugin.c).

## Troubleshooting

Inspect status and error codes with:

```sh
pearlctl plugins inspect --path example.hello-c
```

(`pearlctl-git` on Git installations.) The guest `log` API discards messages, so
do not rely on it. Common failures:

| Symptom | Check |
| --- | --- |
| Missing from Settings | Install path, valid JSON, regular files; **Refresh plugins** |
| `PluginRuntimeNotBuilt` | Pearl built without `-Dwasm-plugins=true` |
| `PluginApprovalRequired` | Approve the new fingerprint after replacing files |
| Active but absent from bar | `plugin:example.hello-c/main` in the active bar group |
| Failed during loading | Final component, not core Wasm; no WASI/system imports |
| Failed after a click | Unique node IDs, host-call results, one publish per event |

The full table and runtime budgets are in the
[development guide](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGIN_DEVELOPMENT.md)
and [reference](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGINS.md#limits-and-trust-boundary).

Next: [Zig](zig.md) · [Rust](rust.md) · [Other languages](other-languages.md)
