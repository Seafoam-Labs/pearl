# Tutorial: a Pearl plugin in any other language

Pearl's plugin runtime is **language-neutral**: it loads WebAssembly components,
not language-specific code. C, Zig and Rust have tested examples and
[tutorials](README.md), but any toolchain that can produce a valid component
implementing the WIT contract can write a Pearl plugin. This guide explains the
contract and the two routes to satisfy it from a language without a tested
example.

Everything here targets the experimental `pearl:plugin@0.1.0` interface. Only
the C, Zig and Rust paths are exercised by Pearl's tests; treat other languages
as supported-by-contract, not supported-by-test.

## 1. Understand the contract

The authoritative interface is
[plugins/wit/plugin.wit](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/wit/plugin.wit):

```wit
world plugin {
    import host;    // publish, log, set-timer, input-activity
    export guest;   // handle-event
}
```

Your component must:

- **Export** the guest interface's `handle-event` function.
- **Import only** the Pearl host interface and its type definitions. WASI
  imports, files, networking, environment, threads and system services are
  unavailable and cause rejection at load time.
- Be a **reactor**: a library of callbacks, with no `_start` command entry
  point.
- Provide a linear memory and a `cabi_realloc` export so the canonical ABI can
  move strings and lists across the boundary.

The data model is small:

- **Events** carry a kind (`activate`, `click`, `timer`, `settings`,
  `deactivate`, `activity`, `preview`), a node ID, a count, a list of
  key/value settings (all strings) and a `reduced-motion` flag.
- **Scenes** are flat lists of nodes: `label`, `button` or `image`, each with a
  unique `u32` ID, plain text, and optional asset/clip references.
- **Host calls**: `publish(scene)` replaces the whole scene; `set-timer(ms)`
  schedules one one-shot timer (100 ms–one day, `0` cancels);
  `input-activity(subscribe)` manages coarse activity notifications (separate
  capability and grant); `log(text)` currently discards its message.

Behavioral rules: publish at most once per event, return promptly (100 ms
deadline plus an instruction budget), keep scenes to 32 nodes / 4 images, and
assume guest memory resets on every restart. Full numbers:
[limits and trust boundary](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGINS.md#limits-and-trust-boundary).

## 2. Route A: a binding generator for your language (recommended)

The [wit-bindgen](https://github.com/bytecodealliance/wit-bindgen) project
generates canonical-ABI bindings from WIT for several languages. Run
`wit-bindgen --help` on the pinned
[0.62.0 release](https://github.com/bytecodealliance/wit-bindgen/releases/tag/v0.62.0)
to see which generators your build offers; upstream ships more than the C
generator Pearl uses, but Pearl's tests only exercise C, Zig and Rust.

The workflow mirrors the [C tutorial](c.md):

1. **Generate bindings** for the `plugin` world from `plugins/wit`.
2. **Implement the guest trait/function** the generator defines: handle the
   event, build a scene, call the generated `publish` wrapper, return its
   result.
3. **Compile freestanding** to a core Wasm module (or directly to a component,
   if your toolchain supports that, as Rust's `wasm32-wasip2` does). Your
   language's standard library must not contribute OS imports — see the
   [checklist](#4-freestanding-checklist).
4. **Componentize and validate** if you produced a core module:

   ```sh
   "$WASM_TOOLS" component new hello.core.wasm -o package/plugin.wasm
   "$WASM_TOOLS" validate package/plugin.wasm
   ```

5. **Package and install**: write `plugin.json` (see below), copy both files
   into `${XDG_DATA_HOME:-$HOME/.local/share}/pearl/plugins/<dir>`, then
   approve, enable and apply in main **Settings → Plugins**.

If no generator exists for your language, community tooling may still produce
components from WIT; the requirement is always the same final artifact, checked
by `wasm-tools validate` and by Pearl's loader.

## 3. Route B: hand-written canonical ABI (advanced)

You can implement the ABI yourself. The checked-in, unmodified wit-bindgen
output in [plugins/sdk/c](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/sdk/c/plugin.c)
is the reference for exact names and layouts:

| Item | Name in the core module |
| --- | --- |
| Guest export | `pearl:plugin/guest@0.1.0#handle-event` |
| Realloc export | `cabi_realloc` |
| Post-return cleanup export | `cabi_post_pearl:plugin/guest@0.1.0#handle-event` |
| Host imports | module `pearl:plugin/host@0.1.0`, names `publish`, `log`, `set-timer`, `input-activity` |

At the flat ABI level, `handle-event` receives the event fields as scalars and
pointer/length pairs (kind, node, count, settings pointer + length,
reduced-motion) and returns a pointer to a `result<_, string>` — a discriminant
plus an optional string payload. Strings are UTF-8 pointer/length pairs; lists
are pointer/length pairs of records. The generated C wrapper in `sdk/c/plugin.c`
shows the exact lifting and lowering, including the post-return cleanup.

To turn a hand-built core module into a component, embed the WIT metadata and
wrap it (see `wasm-tools component embed --help` for the exact flags of the
pinned [1.259.0](https://github.com/bytecodealliance/wasm-tools/releases/tag/v1.259.0)):

```sh
"$WASM_TOOLS" component embed plugins/wit hello.core.wasm -o hello.embedded.wasm
"$WASM_TOOLS" component new hello.embedded.wasm -o package/plugin.wasm
"$WASM_TOOLS" validate package/plugin.wasm
```

Prefer Route A when possible: the canonical ABI has sharp edges (alignment,
realloc semantics, post-return cleanup), and generated bindings exist precisely
to handle them.

## 4. Freestanding checklist

Whatever the language, the guest must bring its own runtime:

- **Allocator + `cabi_realloc`**: string/list transfers call it. The
  [Rust tutorial](rust.md) shows a complete minimal implementation.
- **Trap on fatal errors**: there is no process-exit API. The C examples map
  `abort()` to a Wasm trap; Rust maps panics to `unreachable`.
- **No OS imports**: no WASI, no libc calls that lower to host imports, no
  threads, no async runtime expecting an executor. Compiler-generated memory
  routines (`memcpy`, …) must be linked statically into the module, as the Zig
  and Rust examples do.
- **No standard-library "hello world" output**: an ordinary WASI program is not
  a plugin and will be rejected instead of receiving implicit system access.
- **Small and fast**: callbacks have a 100 ms deadline and an instruction
  budget; avoid sleeping, looping or heavy allocation in handlers.

## 5. The manifest

Language-independent, same as every tutorial:

```json
{
  "id": "example.hello-lang",
  "name": "Hello counter (my language)",
  "version": "0.1.0",
  "interface": "pearl:plugin/guest@0.1.0",
  "component": "plugin.wasm"
}
```

`id` must be unique and stable across updates (letters, digits, dots,
underscores, hyphens; starts with a letter or digit; ≤ 64 characters). Optional
`settings`, `assets`, `clips` and `capabilities` behave identically for every
language; see the [C tutorial](c.md) and
[development guide](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGIN_DEVELOPMENT.md).

## 6. Verify against the real loader

`wasm-tools validate` checks Wasm structure only. Pearl additionally checks the
interface, imports, manifest and scenes. Iterate with:

```sh
pearlctl plugins inspect --path example.hello-lang
```

and the **Package details and diagnostics** section in Settings. Typical
rejections, all illustrated by the failure fixtures that
[build-examples.py](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/build-examples.py)
builds with `--fixtures`:

| Rejection | Cause |
| --- | --- |
| Not a component | You shipped a core `.wasm` module; run `component new` |
| Unknown import | Anything outside `pearl:plugin/host@0.1.0` and its types, including WASI |
| Missing export | `handle-event` (or `cabi_realloc`) absent or misnamed |
| Trap / timeout / malformed reply | Handler crashed, exceeded its budget, or returned an invalid scene |

A failed instance is stopped and its views cleared; other plugins keep running.
Retry is explicit — there is no automatic crash loop.

## 7. Where to go next

- Read the [C](c.md), [Zig](zig.md) and [Rust](rust.md) tutorials for complete
  worked builds; the host-side behavior is identical for every language.
- [Plugin reference](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGINS.md) — runtime setup, limits, CLI, verification.
- [Development guide](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGIN_DEVELOPMENT.md) — features, troubleshooting, sharing your plugin.

Next: [C](c.md) · [Zig](zig.md) · [Rust](rust.md) · [Index](README.md)
