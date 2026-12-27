# `tests/writable-mounted`

Nested Lake package and mounted verification suite for the writable cached projection
(`examples/writable-projection`) running over the LeanIn `IoSource` pump and the native FUSE
device shim (`packages/leanin-fuse-device`). It has two mounted server modes:

- `projection`: mounts `WritableProjection.Service` through `Device.runMountedAsync` with
  `MountOptions` (`fsname := "leanin-fuse-writable-mounted"`, `writable := true`) and a single
  LeanIn `IoSource` pump, serving userspace writes, namespace mutations, virtual
  `.metadata.json`, per-open permissions, cache-miss + write-through, concurrency, and injected
  faults; read-only opens of backing entries request kernel read passthrough from the per-user
  cached file, and an unprivileged host records the exact `CAP_SYS_ADMIN`/`EPERM` registration
  blocker without stopping or masking while continuing to serve userspace writes.
- `passthrough`: mounts a writable mixed tree over `Fuse.Mem` with a writable backing entry
  (`backing.txt`) and virtual files through `LeanInFuseDevice.Passthrough.handlerWithStats`,
  `Backing.Adapter`, and `Shim.openWritable`; in the privileged NixOS QEMU guest root a
  write-intent open registers a kernel backing descriptor and kernel-mapped writes change the
  host-visible backing file bytes exactly, while the unprivileged host reports the exact
  `BLOCKED phase=backing-open errno=1` line and continues serving virtual writes.

Each server creates one explicit entry `LeanIn.Sched.Executor`, installs signal handlers on the
stop descriptor, builds its handler and resources before mounting, and drives
`Device.runMountedAsync` with `MountOptions` inside one caller-owned
`LeanIn.Runtime.withCarrierLoop` / `LeanIn.Runtime.runOn` block (with `LeanIn.Runtime.Io.stop`
immediately after); the device owns closing the stop descriptor and unmounting once. Both modes
run on that single LeanIn carrier loop/`IoSource` pump; no dedicated reader/writer threads,
extra executors, carrier sets, or process spawns exist in the server code (see
`packages/leanin-fuse-device/README.md`). Blocking cache/remote/metadata/control/adapter work runs
only on the pump `BlockingRunner`/documented blocking pool.

## Layout

- `lakefile.lean`, `lean-toolchain`, `lake-manifest.json` — nested package `«writable-mounted»`;
  requires root `fuse` (`../..`), `leanin-fuse` (`../../packages/leanin-fuse`),
  `writable-projection` (`../../examples/writable-projection`), and `leanin-fuse-device`
  (`../../packages/leanin-fuse-device`), and pins LeanIn git tag `v0.35.0`;
  Lean toolchain `leanprover/lean4:v4.35.0`; builds the `WritableMounted` library and the
  `leanin-fuse-writable-mounted` executable (`ServerMain.lean`).
- `ServerMain.lean` — CLI entry point:
  `leanin-fuse-writable-mounted projection <mountpoint> <state-root> <control-file> <report-path>`
  or `leanin-fuse-writable-mounted passthrough <mountpoint> <backing-path> <report-path>`;
  any other argument list prints usage and exits `2`.
- `WritableMounted.lean` — library root importing the modules below.
- `WritableMounted/Report.lean` — append-only stdout/report-file `Reporter` (`READY`, `CONTROL`,
  `COUNTERS`, `BLOCKED`, `STATS`, `DONE`, `ERROR-DETAIL`) and `/proc/self/mountinfo` absence check.
- `WritableMounted/Fixture.lean` — deterministic writable-projection fixture entries and logical
  backing-id map, file-backed `RemoteStorage`/`MetadataSource` under `<state-root>/remote` and
  `<state-root>/metadata`, and injectable fault state.
- `WritableMounted/Control.lean` — control-file channel driven through a root lookup of
  `.control-apply-<seq>` for policy allow/deny/mode, entry permission changes, metadata version,
  invalidation, fault set/clear, and counter snapshots.
- `WritableMounted/Platform.lean` — per-`UserScope` `Backing.Adapter` registry; opens each
  scope's persistent cached file read-only for kernel backing registration through
  `Shim.openReadOnly`, propagates negotiation, and closes adapters on `onBeforeClose`.
- `WritableMounted/ProjectionHandler.lean` — thin async `Pump.Handler` awaiting
  `WritableProjection.Service.handleRequestAsync`, control interception, `FATTR_LOCKOWNER`
  normalization, virtual direct-I/O open rewrite, kernel backing registration/rollback with
  nonterminal exact `EPERM` `BLOCKED` reporting, backing `.read` refusal (`ENOSYS`, counted as
  `readsBacking`, no userspace fallback), release routing, and handler counters.
- `WritableMounted/ProjectionServer.lean` — projection mode lifecycle: explicit entry executor
  and caller-owned carrier loop, pre-mount resource/handler creation, mount through
  `Device.runMountedAsync`/`MountOptions`, passthrough session configuration, and device-owned
  stop close/unmount once with `STATS`/`DONE` reporting.
- `WritableMounted/PassthroughServer.lean` — passthrough mode lifecycle over the writable
  mixed `Fuse.Mem` tree, same explicit entry runtime and mount options, handler/binding
  composition, and cleanup.
- `client_driver.py` — mounted client driver for both modes and phases
  (`main`, `faults`, `backing`, `passthrough`, `credentials`, `all`); drives operations through
  the real mountpoint, verifies exact remote/cache/backing bytes and counters, emits `METRIC`
  evidence, stops the server with SIGTERM, and verifies DONE/STATS/clean unmount. Supports
  `--loader`/`--lib-dir` for the guest environment.
- `host_suite.sh` — unprivileged host wrapper; self-wraps in `unshare -Urm` when the caller lacks
  initial-namespace root/`CAP_SYS_ADMIN`, runs the projection (main, faults, backing) and
  passthrough suites, asserts the host blocker/continuation/STATS/DONE/METRIC evidence, and
  cleans its temporary tree on every exit path.
- `run.sh` — top-level gate: self-wraps through `nix develop "path:<repo-root>"` when `lake` is absent;
  builds the prerequisites and package; runs host projection evidence, host passthrough
  evidence, the privileged NixOS QEMU VM step, and finally `scope audit` (static plus runtime
  audit against the current run's host log, guest log, and server reports); prints
  `ok <step>`/`FAIL <step>` and `ok tests/writable-mounted/run.sh` only when all steps pass.
- `scope_audit.sh` — read-only static and `--runtime` audit (see below).
- `vm/flake.nix`, `vm/flake.lock`, `vm/guest_test.sh` — privileged NixOS QEMU VM harness pinned
  to nixpkgs `151fa4e8ddfdd8dd25d945ad94ed54a13de9f6e4` with KVM acceleration (`forceAccel`),
  kernel `CONFIG_FUSE_PASSTHROUGH=y` checks, and a guest-root runner executing both modes,
  multi-credential permission transitions, and kernel read/write passthrough proofs.
- `writable-mounted.contract.md`, `contracts/*.sh` — behavior scenario scripts over the public
  script/mount/report boundaries.

## Running

From the worktree root inside the flake dev shell:

```sh
nix develop "path:$PWD" -c bash tests/writable-mounted/run.sh
```

The VM build/boot step is the only heavy step; a caller may serialize it externally with its own
host lock, and the committed scripts contain no host-specific lock helper or path. Light package
builds do not need a lock:

```sh
nix develop "path:$PWD" -c bash -c 'cd tests/writable-mounted && lake build'
```

The host suite can be run directly (it self-wraps in `unshare -Urm` when unprivileged):

```sh
nix develop "path:$PWD" -c bash tests/writable-mounted/host_suite.sh
```

The scope audit can be run alone in static mode or against a completed run's artifacts:

```sh
nix develop "path:$PWD" -c bash tests/writable-mounted/scope_audit.sh
nix develop "path:$PWD" -c bash tests/writable-mounted/scope_audit.sh \
  --runtime <host-log> <guest-log> <report>...
```

`--runtime` expects the host client log, the guest log, and the server report files produced by
the current run; the gate invokes it with the host log, the guest log, the four host server
reports (`report`, `report.faults`, `report.backing`, `report.passthrough`), and all five guest
server reports.

## Report protocol and session labels

Server report files contain one line per event, mirrored to stdout:

- `READY pid=<n> mountTool=fusermount3 mountToolVersion=<dotted> protocol=7.<minor> flags=<n>
  flags2=<n> maxStackDepth=1 passthrough=negotiated mode=writable mountpoint=<path>
  pump=leanin-iosource`
- `BLOCKED phase=backing-open errno=1 detail=<described error> mountTool=fusermount3
  protocol=<7.x> mountpoint=<path>` — exactly one line on an unprivileged host backing-open
  registration refusal; the failed open returns its mapped errno and the server keeps serving.
- `CONTROL seq=<n> status=ok|error detail=<token>` / `COUNTERS seq=<n> ...` — control channel.
- `STATS pid=<n> ...` and `DONE pid=<n> status=ok cleanUnmount=ok mountTool=fusermount3
  mountToolVersion=<dotted> protocol=7.<minor> mountpoint=<path>` when the server stops on
  SIGTERM.
- `BLOCKED phase=mount ...` or `BLOCKED phase=negotiate ...` on a mount or passthrough-negotiation
  failure, followed by a nonzero exit; `ERROR phase=<...> ...` for startup/teardown diagnostics
  and `ERROR-DETAIL ...` only on an actual server failure (never on the expected unprivileged host
  blocker path).

Client evidence lines begin `ok <label>:`. Host sessions use `writable-mounted-host`,
`writable-mounted-host-faults`, `writable-mounted-host-backing`, and
`writable-mounted-host-passthrough`. Guest sessions use `writable-vm`, `writable-vm-faults`,
`writable-vm-backing`, `writable-vm-passthrough`, and `writable-vm-credentials`. The VM
`credentials` phase runs as guest root and switches per-thread `fsuid`/`fsgid` to verify
owner/group/other read/write transitions on reopen, pinned handles, and deny/allow policy.

## Host blocker versus privileged VM evidence

On the unprivileged host (`unshare -Urm`, uid 1000, `CapEff=0`):

- projection read-open of backing entry `data/blob` fails with `EPERM` (`errno=1`) at
  `FUSE_DEV_IOC_BACKING_OPEN`; the server emits exactly one exact `BLOCKED` line, rolls back the
  service handle, keeps `opensBacking=0`, `registerFailures>=1`, `kernelOpens=0`, and continues
  serving userspace writes (write-intent promotion, namespace, metadata, invalidation) before a
  clean unmount;
- passthrough write-open of `backing.txt` fails with the same exact blocker line, the host backing
  file bytes stay unchanged, and virtual userspace writes/namespace operations continue in the
  same mount.

In the privileged NixOS QEMU guest root, `CONFIG_FUSE_FS=(m|y)`, `CONFIG_FUSE_PASSTHROUGH=y`,
`/dev/fuse`, and the fuse module are asserted first; projection read-open passes with
`opensBacking>=1`, `kernelOpens>=1`, `kernelCloses=kernelOpens`, `registerFailures=0`,
`readsBacking=0`, while passthrough write-open registers a writable backing descriptor
(`opensBackingWritable>=1`), writes change the host-visible backing file to the exact expected
patched bytes (mounted read-back matches), and `STATS` shows no registration failures or backing
read fallback. Privileged reports contain no `BLOCKED` or `ERROR-DETAIL` line.

## Metrics (`METRIC`)

`client_driver.py` measures write-path latency and throughput at the mounted path boundary with
`time.monotonic_ns()` and emits one line per scope/phase:

```
ok <label>: METRIC mountTool=fusermount3 mountToolVersion=<dotted> protocol=7.<minor>
  pump=leanin-iosource scope=<scope> op=write phase=latency count=<n> bytes=<n> elapsedNs=<n>
  minNs=<n> p50Ns=<n> p95Ns=<n> p99Ns=<n> maxNs=<n>
ok <label>: METRIC ... phase=throughput count=<n> bytes=<n> elapsedNs=<n> rateMiBps=<d>.<ddd>
```

(on a single line; the continuation above is only for readability). Scopes:

- `projection-userspace` — host (`writable-mounted-host`) and VM (`writable-vm`): 64 sequential
  4 KiB writes for latency; 2 MiB in 4 KiB writes plus `fsync` for throughput.
- `passthrough-virtual` — host (`writable-mounted-host-passthrough`) and VM
  (`writable-vm-passthrough`): same fresh-file 64 × 4 KiB latency and 2 MiB throughput writes.
- `kernel-passthrough` — emitted only when the privileged passthrough write-open succeeds (VM
  guest root, and a privileged host branch if applicable); writes repeat the identical expected
  backing bytes at offset 0 on the kernel-mapped handle so the final backing bytes remain exactly
  the expected patched bytes. The unprivileged blocked host path emits no `kernel-passthrough`
  metric and no fabricated kernel throughput.

Latency quantiles are ordered (`minNs <= p50Ns <= p95Ns <= p99Ns <= maxNs`), `maxNs` does not
exceed total `elapsedNs`, and `rateMiBps` is `bytes / elapsedNs` in MiB/s printed with three
decimals. Metrics are structural evidence only: no absolute latency or throughput threshold is
asserted. `host_suite.sh` and `run.sh` assert METRIC line presence and shape per required
scope/branch; `scope_audit.sh` additionally parses the METRIC lines, validates schema, quantile
ordering, READY bindings (`mountTool`, version, `protocol`, `pump`), and rate arithmetic.

## Scope audit

`scope_audit.sh` is read-only relative to base revision
`6f29202a51a36c50854e838c79f494f60e66fe84` (the main v0.3.1 integration base); temporary files
live outside the repository and are removed on every exit path. It checks:

- all changed/untracked paths are confined to `tests/writable-mounted/` or the combined dynamic
  and write-support surfaces (`README.md`, `AGENTS.md`, `ROADMAP.md`, the package and example
  READMEs, the core `Fuse/` modules, `packages/`, `examples/`, all of `tests/dynamic/`, mounted
  extended-operation verification in `tests/extended-mounted/`, the shared
  `tests/dynamic.contract.md` and `tests/projection.contract.md` contracts, and the
  write-support, integration, and documentation test surfaces), and the remaining shared files
  (`LICENSE`, `NOTICE`, root flake/lock/toolchain files, and unchanged paths) are byte-unchanged
  relative to the base;
- package requires and pins (root `fuse`, `leanin-fuse`, `writable-projection` example,
  `leanin-fuse-device`, LeanIn `v0.35.0`, Lean `v4.35.0`) and the VM flake/lock nixpkgs pin;
- absence of forbidden server thread/process and hidden-runtime tokens (`pthread_create`,
  `std::thread`, `Std.Thread`, `Thread.create`, `IO.Process.spawn`, `Control.Executor`,
  `Runtime.Handle.submit`, `startCarriers`) in owned Lean/C sources, with an affirmative
  synthetic-hit control per token, a clean-snippet negative control, and runtime-assembled
  positive/clean detectors for removed old entry points and direct shim mount/unmount names;
- per-server entry-runtime anchors for both server files: exactly one
  `LeanIn.Sched.Executor.new`, `withCarrierLoop`, `LeanIn.Runtime.runOn`,
  `LeanIn.Runtime.Io.stop`, `Device.runMountedAsync`, `Device.MountOptions`, and
  `stop.installSignalHandlers`, with no post-run stop close and no extra executor/carrier set;
- presence of required composition calls (`Device.runMountedAsync`, `MountOptions`,
  `LeanIn.Sched.Executor.new`, `withCarrierLoop`, `runOn`, `Io.stop`,
  `WritableProjection.Service.handleRequestAsync`, `Passthrough.handlerWithStats`,
  `Shim.openWritable`) with positive/negative detector controls;
- no userspace backing read/write fallback (the handler backing `.read` branch counts
  `readsBacking` and returns `ENOSYS`; `Shim.openReadOnly` is used only in `Platform.lean` for
  kernel backing registration; passthrough uses `Shim.openWritable`), with a synthetic fallback
  control;
- runner/VM/metrics/audit wiring, no silent-exit dialect, no `|| true` masking of critical
  commands, no external lock helper or host lock path in owned files, explicit nonzero failure
  anchors, and owned README content anchors;
- in `--runtime` mode: METRIC schema/arithmetic/quantile ordering/READY binding and required
  scope counts; host session READY/STATS/DONE/clean-unmount and blocked evidence; guest markers,
  `GUEST-PASS`, `GUEST-EXIT rc=0 status=0`, privileged kernel read/write evidence and STATS
  invariants; report READY/STATS/DONE bindings, flags2 passthrough bit, exact unprivileged
  `BLOCKED` line bound to READY protocol/mountpoint, no `BLOCKED`/`ERROR-DETAIL` in guest
  reports; and no `FAIL`/`ERROR`/silent-exit lines in logs.

## Prerequisite failures and limits

Every missing prerequisite is an explicit nonzero `FAIL`, never a silent pass: missing both
`lake` and `nix` (when `lake` is absent the gate re-executes through `nix develop`), missing
`python3`, `fusermount3`, `/dev/fuse`, or `unshare` on the unprivileged host path, missing `nix`
or inaccessible `/dev/kvm` for the VM step (no TCG fallback), a missing nested flake/lock or guest
runner, failed builds, guest nonzero or timeout under the 300s watchdog, missing status/log/report,
or a malformed/missing evidence line all fail the gate. Temp trees and mounts are cleaned on
every exit path.

Limits and known boundaries:

- The unprivileged host suite runs in `unshare -Urm` with a single mapped credential, so host
  permission checks exercise mode/policy transitions for the current scope; multi-credential
  owner/group/other transitions and `setfsuid`/`setfsgid` behavior are verified in the privileged
  VM guest root.
- Cross-scope kernel backing reads on the same inode are not exercised (the existing mounted
  suite documents the kernel's refusal of a second scope's different backing id on a held inode);
  projection permission scenarios use the current scope and distinct paths.
- W4 write-through is non-transactional by design: on a failed remote/cache write-through the
  mounted error is typed and the service stays alive/cleanly unmountable, while the model
  mutation is not rolled back. Error scenarios assert typed errno, counters, recovery, and clean
  unmount rather than rollback.
- Host kernel write passthrough cannot succeed without initial-namespace `CAP_SYS_ADMIN`, so the
  host path verifies the exact `EPERM` blocker and continued userspace service; privileged kernel
  read and write passthrough are proved in the NixOS QEMU VM.
- The suite's own change surface is `tests/writable-mounted/`; the combined integration scope
  audit also permits the documented combined dynamic and write-support surfaces (including
  mounted extended-operation verification in `tests/extended-mounted/` and the shared
  `tests/dynamic.contract.md` and `tests/projection.contract.md` contracts) while rejecting
  out-of-scope changes relative to the integration base. Extended operations are exercised over
  the same mounted projection and passthrough modes in `tests/extended-mounted/`, with the same
  unprivileged `EPERM` blocker and privileged NixOS QEMU guest-root evidence.
