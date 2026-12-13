# GPU Screen Recorder (Zig)

A Pearl `pearl:plugin@0.2.0` process-control example. Click starts a recording,
click again stops it gracefully, and a timer polls status. It declares the
`process_control` capability and a single `record` process mapped to
`gpu-screen-recorder`; the host owns the executable and argv template, and the
guest supplies only declared arguments (source, framerate, codec, container,
output filename).

## Behavior

- `idle → recording → stopping (finalize) → stopped/failed`.
- Start: `process-start("record", args)` with validated args.
- Stop: `process-stop(handle)` sends SIGINT and allows a 10 s finalize window so
  the container is closed correctly (an immediate kill corrupts the video).
- Poll: `process-poll(handle)` every 500 ms while recording; bounded stderr tail
  is shown on failure.
- Output files are written to the host-owned recordings directory
  (`XDG_VIDEOS_DIR/Pearl/Recordings`), not an arbitrary guest path.

## Important caveats

- **Unprivileged backend only.** This example targets gpu-screen-recorder's
  unprivileged wlroots/screencopy capture (Aqueous implements
  `zwlr_screencopy_manager_v1`). gpu-screen-recorder's **KMS capture mode needs a
  suid helper (`gsr-kms-server`) / `cap_sys_admin`** and is explicitly **out of
  scope** for plugin process control. A plugin must not spawn a privileged suid
  binary; KMS capture belongs in a separate compositor-owned service with its own
  security model.
- **Verify the argv.** The `args` template in `plugin.json` is illustrative.
  gpu-screen-recorder's flags and capture-source syntax vary by version and
  backend; adjust the template to the installed binary before use. The host
  validates and substitutes only the declared placeholders.
- **Privacy.** Recording captures the screen. The grant review states this
  plainly, and the supervisor gracefully stops children on lock/session loss.

## Build requirements

Same tools as the other examples (see `../../README.md`): `wit-bindgen` 0.62.0 to
generate the **0.2.0** C SDK from `../../wit-v2/plugin.wit` (including the
process-control imports), `wasm-tools` to componentize, Zig 0.17.1 and the pinned
`translate-c`. Generate the SDK, then `zig build -Dsdk-dir=…`, componentize the
emitted object into `plugin.wasm`, and assemble `plugin.json` + `plugin.wasm` into
a package directory. Until the 0.2.0 SDK is generated the object will not compile;
the host-side contract, supervisor and runtime are implemented in Pearl regardless.
