# Tutorial: a Pearl plugin in Zig

Build a clickable counter for Pearl's bar in Zig. The Zig path reuses the
generated **C bindings**: `translate-c` turns the wit-bindgen header into a Zig
module, and your code calls it with C calling conventions. This is exactly how
the tested [counter-zig example](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/examples/counter-zig/plugin.zig)
works. Targets the experimental `pearl:plugin@0.1.0` interface.

New to the concepts? Read the [tutorial index](README.md) first.

## 1. Prepare your tools

You need a Pearl checkout, a running Pearl build with plugins enabled
([runtime setup](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGINS.md#build)),
and:

- **Zig 0.17.1**
- [**wit-bindgen 0.62.0**](https://github.com/bytecodealliance/wit-bindgen/releases/tag/v0.62.0)
- [**wasm-tools 1.259.0**](https://github.com/bytecodealliance/wasm-tools/releases/tag/v1.259.0)

From the root of your Pearl checkout, in one terminal:

```sh
export WIT_BINDGEN=/absolute/path/to/wit-bindgen
export WASM_TOOLS=/absolute/path/to/wasm-tools
export ZIG_GLOBAL_CACHE_DIR="$PWD/.cache/zig"

zig version
"$WIT_BINDGEN" --version
"$WASM_TOOLS" --version

plugin_work="$PWD/.cache/plugin-tutorial-zig"
mkdir -p "$plugin_work/source" "$plugin_work/bindings" "$plugin_work/package"
```

## 2. Generate the C bindings

```sh
"$WIT_BINDGEN" c plugins/wit --world plugin --out-dir "$plugin_work/bindings"
```

You need `plugin.h` (translated into Zig below), `plugin.c` (canonical ABI glue)
and `plugin_component_type.o` (component metadata). All three are linked into
the final module.

## 3. Create the project files

The project has three files: a dependency manifest, a build script and the
plugin source.

`build.zig.zon` pins `translate_c`, which performs the header translation at
build time:

```sh
cat > "$plugin_work/source/build.zig.zon" <<'ZON'
.{
    .name = .pearl_counter_example,
    .fingerprint = 0x8a8f2ebb53affdef,
    .version = "1.0.0",
    .minimum_zig_version = "0.17.1",
    .dependencies = .{
        .translate_c = .{
            .url = "https://codeberg.org/ziglang/translate-c/archive/2.0.2.tar.gz",
            .hash = "translate_c-2.0.2-Q_BUWvBNBwBgPKQJPblip6M7AHNK_IPNPmyv4rSIQMQc",
        },
    },
    .paths = .{""},
}
ZON
```

This copies the example's identity so the pinned hash resolves immediately.
For your own published project, pick a new `.name`; Zig will then report the
fingerprint value to use.

`build.zig` translates the generated header for the Wasm target and compiles
your source into an object file:

```sh
cat > "$plugin_work/source/build.zig" <<'ZIG'
const std = @import("std");

pub fn build(b: *std.Build) void {
    const sdk = b.option([]const u8, "sdk-dir", "Generated WIT C bindings directory") orelse @panic("provide -Dsdk-dir");
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const translated: @import("translate_c").Translator = .init(b.dependency("translate_c", .{}), .{
        .name = "plugin_c",
        .c_source_file = .{ .cwd_relative = b.pathJoin(&.{ sdk, "plugin.h" }) },
        .target = target,
        .optimize = .small,
    });
    const root = b.createModule(.{ .root_source_file = b.path("plugin.zig"), .target = target, .optimize = .small, .link_libc = true });
    root.addImport("plugin_c", translated.mod);
    const object = b.addObject(.{ .name = "hello-zig", .root_module = root });
    b.getInstallStep().dependOn(&b.addInstallFile(object.getEmittedBin(), "hello-zig.o").step);
}
ZIG
```

Note `.link_libc = true`: compiler-generated memory routines such as `memcpy`
come from the target's bundled static libc, not from WASI host imports.

`plugin.zig` is the whole plugin:

```sh
cat > "$plugin_work/source/plugin.zig" <<'ZIG'
const std = @import("std");
const c = @import("plugin_c");
var count: u32 = 0;
pub export fn abort() callconv(.c) noreturn {
    @trap();
}
pub export fn exports_pearl_plugin_guest_handle_event(event: *c.exports_pearl_plugin_guest_event_t, err: *c.plugin_string_t) callconv(.c) bool {
    if (event.kind == c.PEARL_PLUGIN_TYPES_EVENT_KIND_CLICK) count +%= 1;
    var buffer: [64]u8 = undefined;
    const label = std.mem.printSentinel(&buffer, "Zig clicks: {d}", .{count}, 0) catch unreachable;
    var node = std.mem.zeroes(c.pearl_plugin_types_node_t);
    node.id = 1;
    node.kind = c.PEARL_PLUGIN_TYPES_NODE_KIND_BUTTON;
    c.plugin_string_set(&node.text, label.ptr);
    var scene = c.pearl_plugin_host_scene_t{ .nodes = .{ .ptr = @ptrCast(&node), .len = 1 } };
    return c.pearl_plugin_host_publish(&scene, err);
}
ZIG
```

Key points:

- The exported handler keeps the generated C name and uses `callconv(.c)`.
- `abort` is exported as a trap: the guest has no process-exit API.
- `count +%=` wraps deliberately instead of panicking on overflow.
- `printSentinel` writes a NUL-terminated label into a stack buffer;
  `plugin_string_set` copies it into the node. Locals stay valid through the
  synchronous `publish` call.
- Publish at most once per event; each publication replaces the whole scene.

## 4. Build the object file

```sh
zig build --build-file "$plugin_work/source/build.zig" \
  -Dsdk-dir="$plugin_work/bindings" \
  --prefix "$plugin_work" --system "$PWD/zig-pkg"
```

`--system "$PWD/zig-pkg"` uses the checkout's vendored, hash-pinned packages, so
nothing is fetched. Outside the Pearl checkout, drop `--system` and Zig fetches
`translate_c` from the URL in `build.zig.zon` instead. The result is
`$plugin_work/hello-zig.o`.

## 5. Link, componentize and package

Link your object with the generated glue, exactly as the example builder does:

```sh
zig cc -O2 -mexec-model=reactor "$plugin_work/hello-zig.o" \
  -target wasm32-wasi -I "$plugin_work/bindings" \
  "$plugin_work/bindings/plugin.c" \
  "$plugin_work/bindings/plugin_component_type.o" \
  -o "$plugin_work/hello-zig.core.wasm"

"$WASM_TOOLS" component new "$plugin_work/hello-zig.core.wasm" \
  -o "$plugin_work/package/plugin.wasm"
"$WASM_TOOLS" validate "$plugin_work/package/plugin.wasm"
```

`-mexec-model=reactor` builds a callback library, not a command. Ship the final
component, never `hello-zig.core.wasm`.

Create the manifest and copy it beside the component:

```sh
cat > "$plugin_work/package/plugin.json" <<'JSON'
{
  "id": "example.hello-zig",
  "name": "Hello counter (Zig)",
  "version": "0.1.0",
  "interface": "pearl:plugin/guest@0.1.0",
  "component": "plugin.wasm"
}
JSON
```

Give your own plugin a unique `id` and keep it stable across updates.

## 6. Install and try it

```sh
plugin_install="${XDG_DATA_HOME:-$HOME/.local/share}/pearl/plugins/hello-zig"
install -Dm644 "$plugin_work/package/plugin.json" "$plugin_install/plugin.json"
install -Dm644 "$plugin_work/package/plugin.wasm" "$plugin_install/plugin.wasm"
```

Then in main **Settings → Plugins** (`pearl-settings --page plugins`):

1. **Refresh plugins** if the package has not appeared.
2. Review the fingerprint and **Approve package**.
3. Turn on **Enabled**, select **Add to bar**.
4. **Apply & save**, then click the button in the bar: `Zig clicks: 1`, `2`, …

After each rebuild, copy the new files, refresh, approve the new fingerprint and
apply again. Changed bytes cannot reuse an old approval.

## 7. Where to go next

- Settings, timers, images and overlays work exactly as in the
  [C tutorial](c.md) — the host calls are the same C functions
  (`pearl_plugin_host_set_timer`, …) through the translated module.
- The repository also builds its examples with
  [build-examples.py](https://github.com/Seafoam-Labs/pearl/blob/main/plugins/build-examples.py);
  the Zig steps above mirror what it runs for `counter-zig`.
- For debugging, use `pearlctl plugins inspect --path example.hello-zig` and the
  Settings diagnostics; the guest `log` API discards messages. Limits and the
  full troubleshooting table: [reference](https://github.com/Seafoam-Labs/pearl/blob/main/docs/PLUGINS.md#limits-and-trust-boundary).

Next: [C](c.md) · [Rust](rust.md) · [Other languages](other-languages.md)
