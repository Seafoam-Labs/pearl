# Plugin process control (start / stop / poll)

Status: implemented (pure contract/policy and GTK shell verified by build/tests;
WASM helper, SDK regeneration and the example component are tool-gated — see
[Implementation record](#implementation-record)). Plan to extend the
`pearl:plugin@0.2.0` contract so a plugin can start, stop and poll a **named,
pre-declared** system process. This is a deliberate expansion of the plugin trust
boundary, which today forbids process launch; it ships behind an explicit
capability, a manifest allowlist and a user grant, and warrants security review
before release.

## Outcome

A plugin declares the processes it may control in `plugin.json` (by name, mapped
to a host-owned executable and fixed argv). At runtime the guest can:

- `process-start(name)` → a handle for a newly launched instance of that declared
  process,
- `process-stop(handle)` → request termination (graceful then forced),
- `process-poll(handle)` → bounded status: running / exited(code) / killed /
  failed, plus a bounded tail of captured stdout/stderr.

The guest can only reference **declared names**. It cannot choose an executable,
inject a shell, pass arbitrary argv, set environment, or reach any process it did
not start. All children die with the plugin instance and on lock/session loss.

## Verified starting point

- **Contract** `plugins/wit-v2/plugin.wit` (`pearl:plugin@0.2.0`): host imports
  `publish`, `log`, `set-timer`, `input-activity`, `display-state`. The host
  dual-links `host@0.1.0`/`host@0.2.0` (`src/plugins/runtime.zig`); the manifest
  `interface` selects the guest export. Adding imports to `host@0.2.0` is additive.
- **Trust model** `src/plugins/model.zig`: `Grants` (`input_activity`, `overlay`,
  `display_info`), manifest `capabilities`, package approval by digest, saved
  per-plugin grant, enabled/live instance. `docs/PLUGINS.md` states no process
  launch, network, filesystem, environment or system-service interfaces reach the
  guest. This feature changes that statement and must update it.
- **Helper** `src/plugin_host_main.zig`: a private supervised process, fd 3 is a
  connected socket, **blocking** `c.read`/`c.send`, `PR_SET_PDEATHSIG` +
  `PR_SET_NO_NEW_PRIVS`, `RLIMIT_AS` 512 MiB, empty environment. Host imports run
  as Wasmtime C callbacks in `runtime.zig` and are serviced locally (no supervisor
  round-trip today).
- **Supervisor** `src/plugins/manager.zig`: all mutation/IPC on the GLib main
  context; one outstanding callback per slot; spawns the helper with
  `gio.Subprocess`; `Slot.received` parses helper `Reply` frames; `stop`/`fail`
  force-exit the helper and clear views. Budgets: 100 ms callback deadline,
  1M fuel, ≤64 host calls, view events ≤10/s.
- **Transport** `src/aqueous/transport.zig`: main-context nonblocking Unix stream,
  LF-framed JSON, `send` is single-outstanding (`error.Busy` while a write is
  pending). While a callback is inflight the supervisor is idle and can service
  incoming frames.
- **Wire** `src/plugins/protocol.zig` v3: `Request{state, display, event}` →
  `Reply{scene, timer, activity/display intent}`. One request/reply per callback.

## Key decisions

1. **Names are declared in the manifest; argv is host-owned.** `plugin.json`
   gains a `processes` list. Each entry maps a guest-visible `name` to an exact
   `exec` path and a fixed `args` list, plus bounds (timeout, output cap). The
   guest passes only `name`; it never supplies an executable or argv. This is the
   core safety property: the allowlist is approved with the package digest and
   reviewed by the user. Guest-supplied argument templating is explicitly out of
   scope for v1 (future, separately reviewed extension).

2. **Supervisor owns the processes; the helper stays pure.** Children are spawned
   and supervised by `manager.zig` with `gio.Subprocess` (the supervisor already
   spawns the helper). The helper does **not** gain fork/exec. This keeps the
   sandbox minimal and ties child lifecycle to the session/lock/plugin-stop gates
   that already live on the main context.

3. **Synchronous host-call side-channel (wire v4).** Guest host imports are
   synchronous, so `process-start/stop/poll` need a supervisor round-trip *during*
   a callback. Add a nested request/response inside the outstanding callback:
   - helper → supervisor: `HostCall{call_seq, op, name|handle}` (blocking write on
     fd 3, then blocking read of the reply),
   - supervisor → helper: `HostReply{call_seq, result}`.
   The supervisor's `Slot.received` distinguishes `HostCall` from the final
   `Reply` while `callback_inflight`. Each call is bounded and fast (spawn,
   signal, nonblocking status). The final `Reply` still ends the callback. The
   ≤64 host-call budget and 100 ms deadline bound the number/latency of calls.
   *Alternative considered:* helper-local fork/exec (no protocol change) — rejected
   because it expands the helper sandbox and complicates lifecycle cleanup; the
   supervisor already owns process supervision.

4. **New capability + grant `process_control`.** Mirror `display_info` end to end:
   manifest capability, saved grant, Settings toggle + permission-review checkbox,
   availability vocabulary. Default off. Without the grant, calls fail with
   `permission-denied`. High-sensitivity: the review copy must state exactly which
   executables the package may run.

5. **Bounded, non-sensitive output.** Poll returns a small ring-buffer tail of
   stdout/stderr (cap per stream, e.g. 4 KiB) and an exit code. No environment,
   no full logs, no PID leakage beyond an opaque instance-scoped handle. Handles
   are `u32` IDs valid only for the current instance generation.

6. **Hard lifecycle and resource bounds.** Per-plugin caps: declared processes
   (e.g. ≤8), concurrently running children (e.g. ≤4), per-child wall-clock
   timeout (forced kill), `RLIMIT_AS`/`RLIMIT_CPU` on children, no new privileges,
   empty/fixed environment, `PDEATHSIG` so a child dies if its parent dies. On
   plugin stop/fail/lock/session-loss the supervisor kills all its children
   (process group) and reaps them. A child outliving its instance is a bug.

## Contract

### WIT (`plugins/wit-v2/plugin.wit`, additive to 0.2.0)

```wit
interface types {
    // ... existing ...
    enum process-state { running, exited, killed, failed }
    record process-status {
        state: process-state,
        exit-code: i32,        // valid when exited; 0 otherwise
        stdout: string,        // bounded tail
        stderr: string,        // bounded tail
    }
}
interface host {
    // ... existing ...
    /// Launch a declared process by name. Returns an instance-scoped handle.
    process-start: func(name: string) -> result<u32, string>;
    /// Request termination of a started process (graceful, then forced).
    process-stop: func(handle: u32) -> result<_, string>;
    /// Nonblocking status + bounded output tail for a started process.
    process-poll: func(handle: u32) -> result<process-status, string>;
}
```

Errors are bounded strings: `permission-denied`, `unknown-process`,
`not-started`, `limit-reached`, `spawn-failed`, `invalid-handle`, `unsupported`.

### Manifest (`plugin.json`)

```json
{
  "id": "pearl.example-runner",
  "interface": "pearl:plugin/guest@0.2.0",
  "capabilities": { "process_control": true },
  "processes": [
    { "name": "hello", "exec": "/usr/bin/hello", "args": ["--brief"],
      "timeout_ms": 5000, "max_output_bytes": 4096 }
  ]
}
```

`model.zig` adds `ProcessSpec` and `Manifest.processes`, with validation:
`name` is an identifier and unique; `exec` is an absolute path (no `..`, no
shell metacharacters) that the supervisor resolves and checks at approve/start;
`args` is a bounded list of bounded plain strings; `timeout_ms` and
`max_output_bytes` are bounded. `Grants.process_control` gates usage; a grant
without a declared capability is `UndeclaredPluginCapability` (existing pattern).

### Wire (v4)

`Request`/`Reply` keep their shape; add a mid-callback frame pair:

```
HostCall  { version:4, generation, sequence, call_seq, op:"start"|"stop"|"poll",
            name?:string, handle?:u32 }
HostReply { version:4, generation, sequence, call_seq,
            ok:bool, handle?:u32, status?:process-status, error?:string }
```

`Slot.received` routes `HostCall` to a synchronous main-context handler and sends
`HostReply`; the final `Reply` ends the callback as today. Mixed versions fail
with a clear mismatch (existing convention).

## Implementation stages

### Stage 1 — Contract + pure model (testable without WASM)
Files: `plugins/wit-v2/plugin.wit`, `src/plugins/model.zig`,
`src/plugins/process_policy.zig` (new pure), `src/plugins/protocol.zig` (v4),
`src/tests.zig`.
- `ProcessSpec`, `Manifest.processes`, `Grants.process_control`, validation +
  tests (allowlist bounds, exec path rules, duplicate names, grant gating).
- Pure `process_policy.zig`: handle table, state machine
  (running→exited/killed/failed), output ring-buffer tails, caps, timeout/staleness
  decisions. Unit tests.
- Wire v4 `HostCall`/`HostReply` parse/serialize + version-mismatch tests.
Exit: `zig build test-plugin-unit` passes.

### Stage 2 — Supervisor process ownership
Files: `src/plugins/manager.zig`, new `src/plugins/process_supervisor.zig`.
- Per-slot child table backed by `gio.Subprocess` (pipes for stdout/stderr,
  `PDEATHSIG`, rlimits, empty env, fixed argv from the manifest).
- Spawn on `start` (validate name against manifest + grant + caps), graceful
  stop then forced kill, nonblocking `poll` (exit status + bounded tails),
  timeout reaper, reaping on exit.
- Kill-all on `Slot.stop`/`fail`, `setLocked`, session loss; integrate with
  `refreshDemand`/`changed`.
- `HostCall` routing in `Slot.received` + `HostReply` transmit; respect the
  single-outstanding-write transport.
Exit: full `zig build` (GTK shell) passes; pure supervisor policy tests pass.

### Stage 3 — Helper round-trip + runtime host imports (tool-gated)
Files: `src/plugin_host_main.zig`, `src/plugins/runtime.zig`.
- Give `Runtime` a host-call seam (fn pointer + context) implemented by the helper
  main as a blocking fd-3 `HostCall` write + `HostReply` read, bounded by the
  callback deadline.
- Implement `process-start/stop/poll` Wasmtime callbacks gated on
  `grants.process_control and manifest.capabilities.process_control`; map results
  to the WIT records; count against the host-call budget.
- Pass `PEARL_PLUGIN_PROCESS` grant env at `startSlot`.
Exit: builds with `-Dwasm-plugins=true -Dwasmtime-prefix=…` (needs Wasmtime).

### Stage 4 — Settings UI + status
Files: `src/settings/plugins_view.zig`, `src/settings/live_protocol.zig`,
`src/settings/live_backend.zig`, `src/plugins/manager.zig` (report).
- "Allow running declared processes" grant toggle + permission-review checkbox
  listing the declared executables; `process_control` availability in diagnostics
  and `pearlctl plugins list`.
Exit: full `zig build` passes.

### Stage 5 — Example plugin + SDK (tool-gated)
Files: `plugins/examples/process-runner-zig/` (new), 0.2.0 SDK regeneration.
- A minimal guest that starts a declared process on click, polls on a timer,
  renders state, and stops on deactivate.
Exit: needs wit-bindgen 0.62.0 + wasm-tools to generate the SDK and componentize.

### Stage 6 — Tests, docs, security review
- Helper/host integration (`test-plugin-host`): allowlist enforcement, grant
  denial, caps, timeout kill, cleanup on stop/crash/lock, invalid handles,
  host-call budget exhaustion.
- Desktop suite (`test-plugins`): private headless session, Settings grant +
  Apply, child cleanup on session loss, failure isolation.
- Update `docs/PLUGINS.md` trust boundary, `docs/PLUGIN_DEVELOPMENT.md`,
  `plugins/README.md`; add `docs/AQUEOUS_PLUGIN_PROCESS.md`. No `.pot` on the
  feature branch (CI regenerates on `main`).
- **Security review gate:** this expands the sandbox to process launch; require
  review of the allowlist/approval/grant path, argv/exec validation, env/privilege
  bounds, and lifecycle cleanup before release. The plugin system is not a
  completed third-party audit.

## Security and trust bounds (summary)

| Concern | Bound |
| --- | --- |
| What can run | Only manifest-declared `name`→`exec`+fixed `args`; approved by digest |
| Guest input | Name/handle only; no exec, argv, shell, env or cwd from the guest |
| Privilege | `no_new_privs`, empty/fixed env, child rlimits, same UID, no escalation |
| Concurrency | ≤8 declared, ≤4 running per plugin; global enabled-instance cap applies |
| Lifetime | Per-child timeout + forced kill; kill-all on stop/fail/lock/session loss |
| Output | Bounded ring tails (≤4 KiB/stream); no env, no full logs, opaque handles |
| Authorization | `process_control` capability + saved grant + approval; default off |
| Isolation | Children owned by supervisor; helper stays fork/exec-free |

## Risks and open questions

- **Nested RPC complexity:** the mid-callback `HostCall`/`HostReply` channel is the
  riskiest part; it must not deadlock the single-outstanding transport or exceed
  the 100 ms callback deadline. Bound calls and measure latency.
- **Executable resolution:** absolute-path allowlist vs. name→PATH search. v1 uses
  exact absolute paths validated at approve/start; PATH search is a later,
  separately reviewed convenience.
- **Output sensitivity:** declared processes may print sensitive data; the bounded
  tail is still guest-visible. Review copy must warn; consider per-process
  "no output capture" option.
- **Zombie/reap correctness:** ensure every child is reaped and none outlive the
  instance across crash/lock/hotplug paths.
- **WIT churn:** adding to 0.2.0 is additive but the SDK must be regenerated;
  keep 0.1.0 and display-only 0.2.0 packages regression-tested.
- **Scope creep:** guest-supplied args, signals other than stop, stdin writes,
  process groups/network are out of scope for v1.

## Acceptance criteria

- A granted, approved plugin can start/stop/poll only its declared processes;
  unknown names, missing grants and over-cap requests fail with bounded errors.
- Poll reports running/exited(code)/killed/failed and bounded output tails.
- All children are killed and reaped on plugin stop, crash, lock and session loss;
  none outlive the instance.
- Existing 0.1.0 and display-only 0.2.0 packages and all current plugin tests pass.
- The trust-boundary docs are updated; security review recorded; no `.pot` changes
  on the feature branch.
- WASM helper/host tests, SDK/component build and physical acceptance are either
  passed with evidence or explicitly left open (toolchain/hardware gated).

## Implementation record

Implemented in `pearl`, driven by the first concrete plugin: a **GPU screen
recorder** (`plugins/examples/gpu-screen-recorder-zig`). The recorder pulled
bounded **templated arguments**, **graceful stop + finalize**, and a `stopping`
state into the 0.2.0 contract (they are not a separate contract version).

### Landed and verified

- **Pure contract/policy** (`zig build test-plugin-unit` passes):
  `plugins/model.zig` (`ProcessSpec`, `ArgSpec`/`ArgKind`, `StopSignal`,
  `ProcessState`/`ProcessStatus`, `Grants.process_control`, `Manifest.processes`
  + `findProcess`, exec-path/filename validation, limits),
  `plugins/process_policy.zig` (arg validation, host-owned argv substitution, no
  shell, bounded output `Ring`), `plugins/protocol.zig` (**wire v4** with
  `HostCall`/`HostReply` + `isHostCall` discriminator).
- **GTK shell** (full `zig build -Doptimize=safe` passes):
  `plugins/process_supervisor.zig` (ref-counted child table, `gio.Subprocess`
  spawn with pipes, async bounded capture, graceful stop signal + finalize
  timeout, hard timeout, force-kill + reap, kill-all),
  `plugins/manager.zig` (per-slot grant + table, `HostCall` routing in
  `Slot.received`, `serviceHostCall`, lifecycle cleanup in `stop`, recordings
  directory, `PEARL_PLUGIN_PROCESS`, report field),
  `settings/plugins_view.zig` ("Allow running declared processes" toggle + review
  checkbox), `settings/live_protocol.zig` + `live_backend.zig` (`process_control`),
  `core/log_events.zig` (`plugin-process-exited`).
- **Contract** `plugins/wit-v2/plugin.wit`: `process-start(name, args)`,
  `process-stop(handle)`, `process-poll(handle)`, `process-state` (incl.
  `stopping`), `process-status`, `process-arg`.

### Tool-gated (written, not compiled here)

- `plugins/runtime.zig` (process host-import callbacks + `HostCallFn` seam,
  result marshalling) and `plugin_host_main.zig` (`HostCtx` blocking fd-3
  round-trip, v4) require Wasmtime 48.0.2 (`-Dwasmtime-prefix`), not installed.
  The Wasmtime result-value ownership (`okU32`/`okStatus`/`errResult` payload
  allocation) must be validated against the C API when the toolchain is present.
- `plugins/examples/gpu-screen-recorder-zig/` source is written against the
  expected generated 0.2.0 C API; SDK regeneration + componentization need
  wit-bindgen 0.62.0 + wasm-tools, not installed.

### Recorder-specific decisions

- **Backend:** targets gpu-screen-recorder's **unprivileged wlroots/screencopy**
  capture (Aqueous implements `zwlr_screencopy_manager_v1`). The KMS mode that
  needs the suid `gsr-kms-server` helper is **excluded** — a plugin must not spawn
  a privileged suid binary; that belongs in a separate compositor-owned service.
- **Argv template is illustrative:** gpu-screen-recorder flags vary by version and
  backend; the manifest template must be verified against the installed binary.
- **Graceful stop:** SIGINT + 10 s finalize so the container closes correctly.
- **Output path:** host-owned recordings dir (`XDG_VIDEOS_DIR/Pearl/Recordings`),
  filename constrained by the arg schema.

### Open gates

- WASM helper/host tests (`test-plugin-host`, `test-plugins`) — need Wasmtime;
  especially the nested `HostCall`/`HostReply` channel (deadlock/deadline) and
  child reap/cleanup across stop/crash/lock.
- 0.2.0 SDK regeneration + component build — need wit-bindgen/wasm-tools.
- Physical recording acceptance (valid file, graceful finalize, lock cleanup) and
  the **security review** of the process-launch trust boundary — open.
