# Pearl plugin tutorials

Step-by-step guides for building your first Pearl plugin, one per language.
Every tutorial builds the same small widget — a clickable counter in Pearl's
bar — so you can pick the language you already know and compare approaches.

| Tutorial | Language | What you build |
| --- | --- | --- |
| [C](c.md) | C | Counter, then settings and timer extensions |
| [Zig](zig.md) | Zig | Counter using translated C bindings |
| [Rust](rust.md) | Rust | Freestanding `no_std` counter component |
| [Other languages](other-languages.md) | Any | The component contract and how to satisfy it from a language without a tested example |

All tutorials target the experimental **`pearl:plugin@0.1.0`** interface. A
newer additive `0.2.0` contract exists (see
[plugins/README.md](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/README.md));
these tutorials stay on `0.1.0`, which every current example uses.

For the conceptual walkthrough and troubleshooting table, see the
[plugin development guide](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGIN_DEVELOPMENT.md).
For runtime setup, limits and verification, see the
[plugin reference](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGINS.md).

## How a plugin works

Pearl sends your plugin an **event** (`activate`, `click`, `timer`, `settings`,
`deactivate`, `activity`, `preview`). Your handler responds by publishing a
**scene**: a flat list of labels, buttons and images. Pearl draws them as native
widgets and routes future clicks back to you.

Your code runs as a **WebAssembly component** in a separate `pearl-plugin-host`
helper process. The contract is written in
[WIT](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/wit/plugin.wit):

- Your component **exports** `pearl:plugin/guest@0.1.0.handle-event`.
- It may **import** only `pearl:plugin/host@0.1.0` (`publish`, `log`,
  `set-timer`, `input-activity`) and the shared type definitions.
- WASI imports, files, networking, commands and GTK pointers are unavailable.

## What every package looks like

```text
hello-plugin/
  plugin.json    Manifest: id, name, version, optional settings/assets/capabilities
  plugin.wasm    Compiled WebAssembly component (not a core .wasm module)
  *.png          Declared image assets, if any
```

Install packages into `${XDG_DATA_HOME:-$HOME/.local/share}/pearl/plugins/<dir>`
using regular files (symlinks are rejected). Pearl discovers them live; then in
main **Settings → Plugins**: review and **Approve package**, enable, **Add to
bar**, and **Apply & save**. No shell restart is needed. Changed package bytes
need a fresh approval.

## Shared limits worth knowing before you start

- Scenes: at most 32 nodes, at most 4 images; node IDs unique; plain text only.
- Publish at most once per event and return promptly: callbacks get 100 ms
  (5 s at startup), one million fuel units and at most 64 host calls.
- Timers are one-shot, 100 ms to one day; `0` cancels. Reschedule to repeat.
- Guest memory does not survive restarts (settings changes, lock, updates).
  Persist user-visible state through manifest settings, not guest memory.
- The guest `log` API currently discards messages; debug with
  `pearlctl plugins inspect --path <id>` and the Settings diagnostics instead.

Full numbers: [limits and trust boundary](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGINS.md#limits-and-trust-boundary).

## Tools you need

| Tool | Version | Used for |
| --- | --- | --- |
| [Zig](https://ziglang.org/download/) | 0.17.1 | C compiler for the C/Zig paths; Pearl builds |
| [wit-bindgen](https://github.com/bytecodealliance/wit-bindgen/releases/tag/v0.62.0) | 0.62.0 | Generates C bindings from the WIT contract |
| [wasm-tools](https://github.com/bytecodealliance/wasm-tools/releases/tag/v1.259.0) | 1.259.0 | Wraps core Wasm into a component; validates it |
| Rust | 1.96.0 tested | Rust path only, with the `wasm32-wasip2` target |

You also need a running Pearl build with plugins enabled
(`-Dwasm-plugins=true`); see [runtime build instructions](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGINS.md#build).
The release/Git Arch packages enable the runtime and bundle the four examples.

Run all tutorial commands in Bash from the **root of your Pearl checkout**,
using the same terminal throughout. Each tutorial keeps its scratch files under
`.cache/` so nothing touches your installed packages until the install step.

## Reference examples

The tutorials are grounded in these tested examples:

- [timer-c](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/examples/timer-c/plugin.c) — labels, buttons, timers, a user setting
- [counter-zig](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/examples/counter-zig/plugin.zig) — translated C bindings from Zig
- [counter-rust](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/examples/counter-rust/src/lib.rs) — generated Rust bindings, freestanding component
- [companion-c](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/examples/companion-c/plugin.c) — images, animation clips, overlays, input activity
