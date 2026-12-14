# Refresh Tracker (Zig)

A Pearl `pearl:plugin@0.2.0` example that shows an output's live refresh rate and
adaptive-sync state in the bar or as a desktop floating overlay. Click cycles
outputs; settings select the output, decimal precision (0–2), update cadence
(250–2000 ms) and whether to show the VRR tag. It declares the `display_info` and
`overlay` capabilities and needs the matching user grants. As a desktop overlay,
turning off **Hide over fullscreen windows** keeps it visible above fullscreen
applications (at the cost of direct scan-out on that output).

## Build requirements

This example cannot be componentized with the stock Zig toolchain alone. It needs
the same tools as the other examples (see `../../README.md` and
`../../../docs/PLUGIN_DEVELOPMENT.md`):

- `wit-bindgen` 0.62.0 to generate the **0.2.0** C SDK from
  `../../wit-v2/plugin.wit` (the checked-in `../../sdk/c` is the 0.1.0 output).
- `wasm-tools` to componentize the emitted object into `plugin.wasm`.
- Zig 0.17.1 and the pinned `translate-c` dependency.

Generate the 0.2.0 SDK into a directory, then:

```sh
zig build -Dsdk-dir=/path/to/generated-0.2.0-sdk
# componentize refresh-tracker-zig.o into plugin.wasm with wasm-tools, then
# assemble plugin.json + plugin.wasm into a package directory and install it.
```

The Zig source imports the generated C header as `plugin_c`, mirroring
`../counter-zig`. Until the 0.2.0 SDK is generated the object will not compile;
the host-side contract and runtime are implemented in Pearl regardless.
