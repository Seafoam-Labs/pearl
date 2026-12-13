# Process control for Pearl plugins

Pearl plugins on the `pearl:plugin@0.2.0` contract can start, stop and poll a
**named, pre-declared** system process through three gated host imports:

```wit
process-start: func(name: string, args: list<process-arg>) -> result<u32, string>;
process-stop:  func(handle: u32) -> result<_, string>;
process-poll:  func(handle: u32) -> result<process-status, string>;
```

The first consumer is the **GPU Screen Recorder** example
(`plugins/examples/gpu-screen-recorder-zig`). This is a deliberate expansion of
the plugin trust boundary and requires security review before release.

## The safety model

- **Names are declared in the manifest.** `plugin.json` lists `processes`, each
  mapping a guest-visible `name` to a host-owned `exec` path and a fixed argv
  template with a typed `arg_schema`. The allowlist is approved with the package
  digest and reviewed by the user.
- **The guest supplies only declared arguments.** It passes a `name` and
  `{key, value}` args; the host validates each against its schema (text length,
  int range, enum membership, filename basename + extension) and substitutes it
  into the template. The guest can never choose an executable, inject a shell,
  supply free-form argv, set environment, or reach a process it did not start.
- **Capability + grant.** Usage requires the manifest `process_control`
  capability and a saved user grant ("Allow running declared processes"),
  default off. Without them, calls return `permission-denied`.
- **Supervisor owns the children.** The helper never forks. `manager.zig` spawns
  children with `gio.Subprocess` on the GLib main context, captures bounded output
  tails, and reaps every child. Children are force-killed on plugin stop, crash,
  lock and session loss; none outlive the instance.
- **Bounds.** ≤8 declared processes, ≤4 running per plugin, per-child hard
  timeout, output rings ≤16 KiB, `no_new_privs`, empty/fixed environment, same
  UID. Handles are opaque instance-scoped `u32`s.

## Graceful stop

`process-stop` sends the manifest `stop_signal` (SIGINT by default) and waits
`stop_timeout_ms` for the process to finalize before a forced kill. Poll reports
`stopping` during that window. This matters for recorders: an immediate kill
corrupts the video container.

`process-status` is `{ state: running|stopping|exited|killed|failed, exit-code,
stdout, stderr }`; the output fields are bounded ring tails, never full logs, and
no environment, PID or executable path is exposed.

## How a call reaches the supervisor

Guest host imports are synchronous, so process calls use a nested request/response
inside the outstanding callback (helper wire **v4**): the helper writes a
`HostCall` on fd 3 and blocks for a `HostReply`; the supervisor services it on the
main context (`Slot.serviceHostCall`) and replies. The final `Reply` still ends the
callback. Calls are bounded by the ≤64 host-call budget and 100 ms callback
deadline.

## GPU screen recorder specifics

- Targets gpu-screen-recorder's **unprivileged wlroots/screencopy** capture
  (Aqueous implements `zwlr_screencopy_manager_v1`). The KMS mode needing the suid
  `gsr-kms-server` helper is **out of scope**: a plugin must not spawn a privileged
  suid binary; KMS capture belongs in a separate compositor-owned service.
- The manifest argv template is illustrative and must be verified against the
  installed gpu-screen-recorder version and backend.
- Output files go to the host-owned recordings directory
  (`XDG_VIDEOS_DIR/Pearl/Recordings`); the filename is schema-constrained.
- Recording captures the screen; the grant review says so plainly, and children
  are gracefully stopped on lock/session loss.

See the [implementation plan](PLUGIN_PROCESS_CONTROL_IMPLEMENTATION_PLAN.md) for
stages, the trust-bound summary, and the open tool/hardware/security gates.
