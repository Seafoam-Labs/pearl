# Writing a Pearl component

Start with the [step-by-step plugin development guide](../docs/PLUGIN_DEVELOPMENT.md)
to build a clickable widget. See the [runtime and API reference](../docs/PLUGINS.md)
for setup, limits and verification.
The public contract is `wit/plugin.wit`; `sdk/c/plugin.{c,h}` are unmodified
output from wit-bindgen 0.62.0. `wit-v2/plugin.wit` is the additive
`pearl:plugin@0.2.0` contract (gated `display-state` refresh-rate facts); the host
links both interface versions so 0.1.0 packages keep working. The 0.2.0 host also
gains gated `process-start`/`process-stop`/`process-poll` imports (manifest-declared
executables, host-owned argv, `process_control` capability + grant); see
`../docs/AQUEOUS_PLUGIN_PROCESS.md`. `build-examples.py` regenerates both binding
versions, checks the 0.1.0 bindings against `sdk/c`, and builds the
`gpu-screen-recorder-zig` and `refresh-tracker-zig` examples against the 0.2.0 SDK.
The Rust example uses wit-bindgen's Rust macros and a locked freestanding
allocator. The Zig example imports the generated C header and links its glue.
No handwritten language-specific protocol exists in the Pearl host.

Installed packages are discovered live. Use main Settings → Plugins →
**Refresh plugins** or `pearlctl plugins refresh` for a manual scan. A changed
manifest, component or PNG needs fresh approval and permission review; unchanged
packages keep running. Build outside the discovery tree and move complete packages
into place. Keep one package per ID in each root. See the development guide for
update and removal behavior.

A package is a directory containing `plugin.json`, `plugin.wasm` and declared
PNG assets. The component must export `pearl:plugin/guest@0.1.0.handle-event`.
It may import the matching Pearl host interface and its type definitions only;
standard WASI imports are deliberately unavailable. For Rust, `no_std` alone
is insufficient: disable wit-bindgen's default `std` feature and provide an
allocator/reallocation export, as in the example. Standard-library WASI output
is rejected instead of receiving implicit system access.

The Rust example also explicitly links the target's bundled static `libc` for
compiler-generated memory operations such as `memcpy`. Keep that link when
copying the example: `no_std` does not supply those routines, and a toolchain
that emits WebAssembly bulk-memory instructions can hide the missing dependency.
The memory routines are linked into the component and need no WASI host imports.

`handle-event` receives activation with validated effective settings, button
clicks, timers, explicit previews and granted coarse activity. One guest instance serves all its views.
Settings/permission changes restart that instance; no guest state survives a
restart unless represented in host settings. There are no output/window handles.

- `publish(scene)` submits one complete scene per callback. Node IDs must be
  unique. Labels/buttons use plain text; images reference assets or clips from
  this package. The scene commits only if the guest callback succeeds.
- `set-timer(ms)` sets the next one-shot timer after the callback. Zero cancels;
  valid nonzero delays are 100–86,400,000 ms. Set it again on each timer event to
  repeat. A callback that does not change the timer preserves its existing deadline.
- `input-activity(subscribe)` commits subscription intent after a successful
  callback and returns current availability: `available`, `permission-denied`,
  `unsupported` or `suspended`. Delivery requires a manifest capability, a saved
  grant and an authorized Aqueous session. Activity `count=1` means one coalesced
  notification, never a press count. `false` unsubscribes. Preview remains
  synthetic. See [activity setup](../docs/AQUEOUS_PLUGIN_ACTIVITY.md).
- `log(text)` validates bounded diagnostic text; the current host discards it
  rather than writing arbitrary guest content to the desktop journal.

Call failures are fatal to the current instance. Publication, timers and
capability availability are synchronous bounded imports. A plugin cannot provide
GTK markup, CSS, scripts, arbitrary images/URLs or native UI pointers. Asset
loading, clipping, display scaling and animation belong to Pearl.

See `src/plugins/model.zig` for manifest/schema limits, `docs/PLUGINS.md` for
runtime budgets and the original roadmap for future contract extensions. The API
is experimental; incompatible changes will require a new WIT package version.

The original companion SVG and resulting PNG are CC0-1.0; its asset license is
packaged beside the example. Generated bindings come from the upstream
wit-bindgen project (Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT).
