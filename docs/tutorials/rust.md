# Tutorial: a Pearl plugin in Rust

Build a clickable counter for Pearl's bar as a freestanding `no_std` Rust
component. The `wit-bindgen` crate's macros generate the bindings directly from
the WIT contract, so no CLI binding generator is needed. This mirrors the tested
[counter-rust example](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/examples/counter-rust/src/lib.rs).
Targets the experimental `pearl:plugin@0.1.0` interface.

New to the concepts? Read the [tutorial index](README.md) first.

## 1. Prepare your tools

You need a Pearl checkout, a running Pearl build with plugins enabled
([runtime setup](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGINS.md#build)),
and:

- A **Rust toolchain** with the `wasm32-wasip2` target. The compiler used for
  the initial tests was **Rust 1.96.0**; the example uses edition 2024.
  With rustup: `rustup target add wasm32-wasip2`.
- [**wasm-tools 1.259.0**](https://github.com/bytecodealliance/wasm-tools/releases/tag/v1.259.0) — validates the component.

From the root of your Pearl checkout, in one terminal:

```sh
export WASM_TOOLS=/absolute/path/to/wasm-tools
"$WASM_TOOLS" --version
rustc --version

plugin_work="$PWD/.cache/plugin-tutorial-rust"
mkdir -p "$plugin_work/package"
cargo new --lib "$plugin_work/source/hello-rust"
cp -r plugins/wit "$plugin_work/source/hello-rust/wit"
```

The copied [wit](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/wit/plugin.wit)
directory lets the macros find the contract inside your own project.

## 2. Configure the crate

Replace `Cargo.toml`:

```sh
cat > "$plugin_work/source/hello-rust/Cargo.toml" <<'TOML'
[package]
name = "hello-rust"
version = "0.1.0"
edition = "2024"
[lib]
crate-type = ["cdylib"]
[dependencies]
wit-bindgen = { version = "=0.62.0", default-features = false, features = ["macros", "realloc"] }
dlmalloc = { version = "=0.2.14", features = ["global"] }
[profile.release]
panic = "abort"
lto = true
opt-level = "s"
TOML

mkdir -p "$plugin_work/source/hello-rust/.cargo"
cat > "$plugin_work/source/hello-rust/.cargo/config.toml" <<'TOML'
[build]
target = "wasm32-wasip2"
TOML
```

The non-obvious choices, all required:

- `default-features = false` on `wit-bindgen`: its default `std` feature pulls
  in standard-library WASI imports, which Pearl rejects.
- `dlmalloc` with the `global` feature: a freestanding guest needs its own
  allocator.
- `panic = "abort"`: no unwinding runtime in the guest.
- The `.cargo/config.toml` target applies when you run cargo from inside the
  project directory; the build command below also passes `--target` explicitly.

## 3. Write the plugin

Replace `src/lib.rs`:

```sh
cat > "$plugin_work/source/hello-rust/src/lib.rs" <<'RS'
#![no_std]
extern crate alloc;
// no_std does not link WASI's libc automatically. LLVM can lower copies to
// memcpy (and other memory routines), depending on the toolchain's target
// features. Use the target's bundled static archive; only referenced routines
// are linked, so these memory operations do not require WASI host imports.
#[link(name = "c", kind = "static")]
unsafe extern "C" {}

#[global_allocator]
static ALLOCATOR: dlmalloc::GlobalDlmalloc = dlmalloc::GlobalDlmalloc;
#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! { core::arch::wasm32::unreachable() }
use alloc::{string::String, format, vec};
use core::sync::atomic::{AtomicU32, Ordering};
wit_bindgen::generate!({ path: "wit", world: "plugin" });
struct Counter;
static COUNT: AtomicU32 = AtomicU32::new(0);
impl exports::pearl::plugin::guest::Guest for Counter {
    fn handle_event(event: pearl::plugin::types::Event) -> Result<(), String> {
        use pearl::plugin::{host, types::{Node, NodeKind, Scene, EventKind}};
        if event.kind == EventKind::Click { COUNT.fetch_add(1, Ordering::Relaxed); }
        host::publish(&Scene { nodes: vec![Node { id: 1, kind: NodeKind::Button,
            text: format!("Rust clicks: {}", COUNT.load(Ordering::Relaxed)), asset: String::new(), clip: String::new() }] })
    }
}
export!(Counter);
// wasm32-wasip2 normally gets this export from std. A freestanding guest
// provides it explicitly using the same global allocator as generated bindings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cabi_realloc(old: *mut u8, old_len: usize, align: usize, new_len: usize) -> *mut u8 {
    use alloc::alloc::{Layout, alloc, realloc, dealloc, handle_alloc_error};
    let layout = Layout::from_size_align(old_len.max(new_len), align).unwrap();
    if new_len == 0 {
        if old_len != 0 { unsafe { dealloc(old, Layout::from_size_align(old_len, align).unwrap()) }; }
        return align as *mut u8;
    }
    let result = if old_len == 0 { unsafe { alloc(layout) } }
        else { unsafe { realloc(old, Layout::from_size_align(old_len, align).unwrap(), new_len) } };
    if result.is_null() { handle_alloc_error(layout) }
    result
}
RS
```

Key points:

- `wit_bindgen::generate!` reads `wit/plugin.wit` relative to the crate root
  and generates the `pearl::plugin` modules, the `Guest` trait and `export!`.
- `handle_event` returns `Result<(), String>`: `Err` fails the instance, so
  propagate host-call results (as `host::publish` is returned here).
- Publish at most once per event; each publication replaces the whole scene.
  Node IDs must be unique.
- The explicit static `c` link and `cabi_realloc` export are what make the
  component freestanding. Keep both when adapting this code; see
  [pitfalls](#6-pitfalls-that-break-freestanding-rust-guests).
- The counter lives in guest memory and resets whenever the helper restarts.

## 4. Build and validate

```sh
cargo build --release --target wasm32-wasip2 \
  --manifest-path "$plugin_work/source/hello-rust/Cargo.toml"

"$WASM_TOOLS" validate \
  "$plugin_work/source/hello-rust/target/wasm32-wasip2/release/hello_rust.wasm"
```

Unlike the C and Zig paths, the cargo output for `wasm32-wasip2` is **already a
component** — there is no `component new` step. Successful validation normally
prints nothing. After the first build a `Cargo.lock` exists; you can then use
`--locked --offline` for reproducible, network-free rebuilds.

## 5. Package, install and try it

```sh
cp "$plugin_work/source/hello-rust/target/wasm32-wasip2/release/hello_rust.wasm" \
  "$plugin_work/package/plugin.wasm"
cat > "$plugin_work/package/plugin.json" <<'JSON'
{
  "id": "example.hello-rust",
  "name": "Hello counter (Rust)",
  "version": "0.1.0",
  "interface": "pearl:plugin/guest@0.1.0",
  "component": "plugin.wasm"
}
JSON

plugin_install="${XDG_DATA_HOME:-$HOME/.local/share}/pearl/plugins/hello-rust"
install -Dm644 "$plugin_work/package/plugin.json" "$plugin_install/plugin.json"
install -Dm644 "$plugin_work/package/plugin.wasm" "$plugin_install/plugin.wasm"
```

Then in main **Settings → Plugins** (`pearl-settings --page plugins`):

1. **Refresh plugins** if the package has not appeared.
2. Review the fingerprint and **Approve package**.
3. Turn on **Enabled**, select **Add to bar**.
4. **Apply & save**, then click the button in the bar: `Rust clicks: 1`, `2`, …

After each rebuild, copy the new component, refresh, approve the new fingerprint
and apply again.

## 6. Pitfalls that break freestanding Rust guests

| Mistake | Result |
| --- | --- |
| Using `std` (or wit-bindgen's default `std` feature) | WASI imports appear; Pearl rejects the component at load time |
| Missing `cabi_realloc` export | Canonical ABI string/list transfers fail |
| Missing `#[link(name = "c", kind = "static")]` | `undefined symbol: memcpy` on toolchains that lower copies to function calls instead of bulk-memory instructions |
| Missing allocator / panic handler | Link failures, or unwinding imports the host does not provide |
| Importing system APIs from any crate | Rejected: only the Pearl host interface and its types may be imported |

`no_std` alone is not sufficient — the allocator, realloc export and static libc
link are all part of the contract. The memory routines are linked into the
component and need no WASI host imports.

## 7. Where to go next

- Settings, timers, images and overlays use the same generated host module
  (`host::set_timer`, …); the feature walkthroughs in the [C tutorial](c.md)
  and [development guide](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGIN_DEVELOPMENT.md)
  apply unchanged.
- Debug with `pearlctl plugins inspect --path example.hello-rust` and the
  Settings diagnostics; the guest `log` API discards messages. Limits:
  [reference](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGINS.md#limits-and-trust-boundary).

Next: [C](c.md) · [Zig](zig.md) · [Other languages](other-languages.md)
