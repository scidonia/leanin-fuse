# `tests/extended-mounted`

Nested Lake package and mounted end-to-end verification suite for the extended filesystem
operations of the mounted servers: symlink and readlink, hard links, mknod, extended attributes
(set/get/list/remove with create/replace flags, size queries, `ERANGE`, and mounted name
validation), fallocate, copy_file_range, fsyncdir, readdirplus, lseek, and statx. The suite runs
real FUSE mounts through the LeanIn `IoSource` pump and native shim
(`packages/leanin-fuse-device`) and has two mounted server modes:

- `projection`: mounts `WritableProjection.Service` through `Device.runMountedAsync` with
  `MountOptions` (`fsname := "leanin-fuse-extended-mounted"`, `writable := true`) and a single
  LeanIn `IoSource` pump, serving the extended-operation fixture over the writable-projection
  example and file-backed storage. Read-only opens of backing entry `data/backing.bin` request
  kernel read passthrough from the per-user persistent cached file opened through
  `Shim.openReadOnly`; an unprivileged host records the exact `CAP_SYS_ADMIN`/`EPERM`
  registration blocker without masking or stopping while continuing to serve userspace extended
  operations.
- `passthrough`: mounts a writable mixed `Fuse.Mem` tree over a per-session `Backing.Adapter`
  and `Passthrough.handlerWithStats`, with `backing.txt` opened writable through
  `Shim.openWritable`. In the privileged NixOS QEMU guest root a write-intent open registers a
  kernel backing descriptor and kernel-mapped writes change the host backing file bytes exactly;
  on the unprivileged host the same open records the exact blocker while the host backing bytes
  stay unchanged and virtual extended operations continue in the same mount.

Each server creates one explicit entry `LeanIn.Sched.Executor`, installs signal handlers on the
stop descriptor, builds its handler and resources before mounting, and drives
`Device.runMountedAsync` with `MountOptions` inside one caller-owned
`LeanIn.Runtime.withCarrierLoop` / `LeanIn.Runtime.runOn` block (with `LeanIn.Runtime.Io.stop`
immediately after); the device owns closing the stop descriptor and unmounting once. Both servers
run one LeanIn `IoSource` pump on that carrier loop. No dedicated reader/writer threads, extra
executors, carrier sets, or process spawns exist in the server code; bootstrapping work runs on
the pump's existing `Pump.BlockingRunner` blocking pool. Extended namespace and metadata
operations are served through the userspace handlers in both modes.

## Layout

- `lakefile.lean`, `lean-toolchain`, `lake-manifest.json`: nested package `«extended-mounted»`;
  requires root `fuse` (`../..`), `leanin-fuse` (`../../packages/leanin-fuse`),
  `writable-projection` (`../../examples/writable-projection`), `leanin-fuse-device`
  (`../../packages/leanin-fuse-device`), and LeanIn git tag `v0.34.2`; toolchain
  `leanprover/lean4:v4.35.0`; builds library `ExtendedMounted` and executable
  `leanin-fuse-extended-mounted` with the LeanIn/netuv link arguments
  (`.lake/packages/leanin/.lake/build/lib`, `.lake/packages/leanin/leanin-core/.lake/build/lib`,
  `-lnetuv`, `-luv`).
- `ServerMain.lean`: CLI entry point:
  `leanin-fuse-extended-mounted projection <mountpoint> <state-root> <report-path>` and
  `leanin-fuse-extended-mounted passthrough <mountpoint> <backing-path> <report-path>`. Invalid
  invocations print the matching usage line and exit `2`.
- `ExtendedMounted.lean`: library root importing the modules below.
- `ExtendedMounted/Report.lean`: append-only stdout/report-file line writer (`READY`, `BLOCKED`,
  `STATS`, `DONE`, `ERROR`, `ERROR-DETAIL`) and `/proc/self/mountinfo` mountpoint-absence check.
- `ExtendedMounted/Fixture.lean`: deterministic extended-operation fixture trees for both modes,
  file-backed `RemoteStorage`/`MetadataSource` under the projection state root, and fixture setup
  through `WritableProjection.Service.putBaseEntry` / `Fuse.Mem.putBaseEntry`.
- `ExtendedMounted/Platform.lean`: per-`UserScope` `Backing.Adapter` registry for projection
  mode; captures the live fuse `Source` for ioctls, opens the scope's persistent cache file
  through `Shim.openReadOnly`, propagates the negotiated protocol, closes every live kernel id
  in `onBeforeClose`, and aggregates adapter snapshots for `STATS`.
- `ExtendedMounted/ProjectionHandler.lean`: thin async `Pump.Handler` awaiting
  `WritableProjection.Service.handleRequestAsync`, with `FATTR_LOCKOWNER` normalization, backing
  open registration and `FOPEN_PASSTHROUGH` rewrite, exact nonterminal `EPERM` blocker reporting
  with service-handle rollback, virtual direct-I/O open rewrite, release routing, and per-opcode
  extended-operation counters. A backing `.read` is refused with `ENOSYS` and counted as
  `readsBacking`; no backing bytes are served in userspace.
- `ExtendedMounted/ProjectionServer.lean`: projection mode lifecycle with explicit entry executor
  and caller-owned carrier loop, pre-mount resource/handler creation, mount through
  `Device.runMountedAsync`/`MountOptions`, negotiation and `READY`, device-owned stop
  close/unmount once, `STATS`/`DONE`, and exit status.
- `ExtendedMounted/PassthroughServer.lean`: passthrough mode mixed `Fuse.Mem` tree over
  `Backing.Adapter` and `Passthrough.handlerWithStats` with opcode counters, the same explicit
  entry runtime and mount options, report lifecycle, exact nonterminal `EPERM` blocker, and
  rollback-free continuation.
- `client_driver.py`: stdlib and ctypes mounted client driver for the projection, passthrough,
  and credentials sessions. It starts the server, waits boundedly for `READY`, drives every
  extended operation, permission and error check through the mountpoint, verifies exact
  bytes/sizes/inodes/modes/errnos, report lines, `STATS`, `DONE`, clean unmount and mountpoint
  absence, emits `METRIC` lines, runs the VM owner/group/other credential phase, and supports
  `--loader`/`--lib-dir` for the guest. Failures print `FAIL` and exit nonzero.
- `host_suite.sh`: unprivileged host wrapper; self-wraps in `unshare -Urm` when the caller lacks
  root/`CAP_SYS_ADMIN` in the initial namespace, runs the projection and passthrough sessions,
  asserts the relayed evidence and report invariants, copies host reports when
  `LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR` is set, and cleans every mount/temp tree on every
  exit path. Its final output lines are `ok extended-mounted-host: passthrough evidence verified`
  followed by `ok extended-mounted-host: projection evidence verified`.
- `run.sh`: default gate; self-wraps through `nix develop "path:<root>"` when `lake` is absent;
  builds the example, device package, and this package; runs host projection evidence, host
  passthrough evidence, the privileged VM step, and the scope audit (static plus `--runtime`
  over the current host/guest logs and five server reports); prints `ok <step>`/`FAIL <step>`
  and `ok tests/extended-mounted/run.sh` only when every step passes.
- `scope_audit.sh`: read-only static and `--runtime` scope and evidence audit (see below).
- `vm/flake.nix`, `vm/flake.lock`, `vm/guest_test.sh`: privileged NixOS QEMU VM harness (see
  below).
- `extended-mounted.contract.md`, `contracts/xm1_*.sh` ... `contracts/xm11_*.sh`: behavior
  scenario records over the public script, mount, report, and audit boundaries.
- `README.md`: this file.

## Fixture tree and constants

Projection fixture entries (root owner `0:0` unless noted):

- writable root `/` mode `0o755`; `ext/` mode `0o755`;
- `ext/mutable.txt` writable, mode `0o644`, initial bytes `"extended mutable initial\n"` (25
  bytes);
- `ext/readonly.txt` non-writable, mode `0o444`, bytes `"extended readonly initial\n"` (26 bytes);
- `ext/perm-0444.txt` writable model entry, mode `0o444`, bytes
  `"extended permission 0444\n"` (25 bytes);
- `ext/dir-0555/` writable directory, mode `0o555`;
- `ext/deny.txt` writable, mode `0o666`, bytes `"extended policy deny entry\n"` (27 bytes),
  `.deny .perm` policy;
- `data/` mode `0o755` and `data/backing.bin` backing entry, logical backing id `1`, declared
  size `262144` bytes (256 KiB), mode `0o666`;
- `cred/` directory mode `0o755`, owner `1000:100`, containing `cred/owned.txt` writable
  `0o644` (26 bytes), `cred/policy.txt` writable `0o666` with `.deny .perm` policy (27 bytes),
  and `cred/dir/` writable directory mode `0o755`, all owned `1000:100`.

Passthrough fixture entries: the same writable root, `ext/`, and `cred/` entries, plus
`backing.txt` (writable backing entry, logical backing id `1`, declared size equal to the
client-created host backing file, mode `0o666`) and `sub/` (writable directory mode `0o755`).

File-backed projection storage under `<state-root>`:

- remote records at `<state-root>/remote/<uid>/<gid>/<encoded storage path>`;
- metadata records at `<state-root>/metadata/<uid>/<gid>/<encoded directory>/.metadata.json`;
- persistent cache files under `<state-root>/cache/users/<uid>/<gid>/<encoded storage path>`.

The client seeds `data/backing.bin` remote and cache records with the deterministic 262144-byte
backing payload before starting the projection server, and creates the 262144-byte deterministic
host backing file for passthrough mode (`(index * 7 + 3) % 251`).

`Fuse.Provider.list` appends the synthetic `.metadata.json` entry to every directory listing in
both modes. Both modes therefore include `.metadata.json` in their exact listing sets; the client
does not stat or assert attributes/content for that entry in either mode (passthrough has no
metadata source). Mutable client-created names are prefixed `xe-`/`xt-` and cleaned before
session stop; the client sets `umask(0)` so mknod mode checks are deterministic.

Shared constants: backing size `262144` bytes (256 KiB); metric chunk `4096` bytes; latency
iterations `64`; copy_file_range throughput `1 MiB` (`256` x `4096` bytes); getxattr latency `64`
calls over a 9-byte `user.metric` value (`576` bytes); xattr fixture name `user.a` with values
`value-one` (9 bytes) and `value-two-longer` (16 bytes); mounted name tests use a 255-byte name
(`user.` + 250 `x`) and a 256-byte name (`user.` + 251 `x`); kernel backing read/write metrics use
`64` x `4096` bytes (`262144` bytes).

## Report protocol and evidence labels

Server report files contain one line per event, mirrored to stdout:

- `READY pid=<n> mountTool=fusermount3 mountToolVersion=<dotted> protocol=7.<minor>
  flags=<n> flags2=<n> maxStackDepth=1 passthrough=negotiated mode=writable
  pump=leanin-iosource mountpoint=<path>` (emitted once after negotiation confirms
  `Backing.passthroughEnabled`; the session configuration advertises `FUSE_DO_READDIRPLUS`,
  `FUSE_ATOMIC_O_TRUNC`, and extended setxattr layout).
- `BLOCKED phase=backing-open errno=1 detail=registering backing file for logical id 1 failed:
  errno 1 mountTool=fusermount3 protocol=<7.x> mountpoint=<path>`: exactly one line on an
  unprivileged host backing-registration refusal; it is nonterminal and the same mount keeps
  serving userspace extended operations.
- `BLOCKED phase=mount ...` or `BLOCKED phase=negotiate ...` on a mount or passthrough
  negotiation failure followed by nonzero exit; `ERROR phase=state-root|stop-create|
  signal-install|startup|handler-create|backing-file ...` for startup failures; `ERROR-DETAIL`
  only on an actual server failure (never on the expected unprivileged host blocker).
- `STATS pid=<n> ...`: per-opcode extended-operation counts (`readdirplus`, `readlink`,
  `getxattr`, `listxattr`, `statx`, `lseek`, `fsyncdir`, `symlink`, `link`, `mknod`, `setxattr`,
  `removexattr`, `fallocate`, `copy_file_range`) plus handler/service/adapter counters. Both
  modes include `opensBacking`, `opensBackingWritable`, `opensVirtual`, `readsBacking`,
  `readsVirtual`, `metadataRequests`, `releases`, `deniedOpens`, `registerFailures`,
  `releaseFailures`, `activeEntries`, `activeHandles`, `adapterRegisterFailures`, and
  `kernelOpens`/`kernelCloses`; projection adds the service counters (`fetches`, `cacheHits`,
  `fetchFailures`, `writeThroughs`, `writeThroughFailures`, `metadataLoads`, `metadataPersists`,
  `invalidations`, `permissionRefusals`, `metadataRefusals`) and `openHandles`, while passthrough
  adds `writeRequests`, `userspaceWrites`, and `backingWriteRefusals`.
- `DONE pid=<n> status=ok|error cleanUnmount=ok|failed mountTool=fusermount3
  mountToolVersion=<dotted> protocol=7.<minor> mountpoint=<path>`, followed by `ERROR-DETAIL`
  only on actual failure. The server exits `0` only when the unmount is clean and only the
  expected nonfatal host `EPERM` refusal was recorded.

Client evidence lines begin `ok <label>:`. Host sessions use `extended-mounted-host-projection`
and `extended-mounted-host-passthrough`; guest sessions use `extended-vm-projection`,
`extended-vm-passthrough`, and `extended-vm-credentials`. Key lines per session:

- `READY mountTool=... mountToolVersion=... protocol=... flags=... flags2=... maxStackDepth=1
  passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=...`;
- `fixture ...` and `readdirplus path=... exact=1 attrs=exact` for the exact listings;
- `statx path=... mask=0x7ff blksize=4096 type=S_IFREG attrs=exact`, symlink nofollow statx, and
  missing-path `errno=2`;
- `backing-read-open path=data/backing.bin mode=blocked|privileged ...` or
  `backing-write-open path=backing.txt mode=blocked|privileged ...`;
- `blocker phase=backing-open errno=1 detail=registering backing file for logical id 1 failed:
  errno 1 mountTool=fusermount3 protocol=<READY protocol> mountpoint=<READY mountpoint>
  blocked-lines=1` on the blocked branch;
- `perm-readonly`, `perm-mode`, `perm-policy`, `perm-dir`, and `refusal-state` with exact
  errnos and unchanged state;
- `symlink`, `hardlink`, `mknod`, `fsyncdir`, `xattr`, `xattr-link`, `fallocate`,
  `copy-file-range`, and `lseek` with exact user-visible results, bytes, sizes, and observed
  kernel-filtered errnos;
- `STATS ...`, `DONE status=ok cleanUnmount=ok ...`, `clean-unmount mountpoint=<path> gone=1`,
  and `suite complete`;
- `METRIC ...` lines (see below).

Guest credentials lines are `cred-owner`, `cred-policy`, `cred-owner-namespace`, `cred-group`,
`cred-other`, `cred-denied`, and `cred-owner-xattr-remove`. Raw `BLOCKED`/`ERROR` lines are not
echoed into client logs; host/guest wrappers and the scope audit inspect the saved report files.

## Host blocker versus privileged VM evidence

On the unprivileged host (`unshare -Urm`, single mapped credential):

- projection read-open of `data/backing.bin` fails with `EPERM` (errno 1) at the backing
  registration ioctl. The server emits exactly one raw `BLOCKED phase=backing-open errno=1
  detail=registering backing file for logical id 1 failed: errno 1 mountTool=fusermount3
  protocol=<READY protocol> mountpoint=<READY mountpoint>` line, rolls back the projection
  service handle, reports `registerFailures>=1`, `opensBacking=0`, `opensBackingWritable=0`,
  `kernelOpens=0`, `kernelCloses=0`, `readsBacking=0`, and no `ERROR`/`ERROR-DETAIL`, then keeps
  serving extended operations (symlink, xattr, fallocate, copy_file_range, and the rest) before a
  clean unmount.
- passthrough write-open of `backing.txt` fails with the same exact blocker line, the host
  backing file bytes stay unchanged, `registerFailures>=1`, `opensBackingWritable=0`,
  `kernelOpens=0`, and virtual extended operations continue in the same mount before clean
  unmount.
- Neither blocked host session emits a `kernel-backing-read` or `kernel-backing-write` metric.

In the privileged NixOS QEMU guest root (`CONFIG_FUSE_FS=(m|y)`, `CONFIG_FUSE_PASSTHROUGH=y`,
`/dev/fuse` character device and `fuse` module asserted first):

- projection `data/backing.bin` read-open succeeds with the exact privileged evidence
  `backing-read-open path=data/backing.bin mode=privileged bytes=262144 exact=1 blocked-lines=0
  cache=exact remote=exact`; `STATS` shows `opensBacking>=1`, `kernelOpens>=1`,
  `kernelCloses==kernelOpens`, `registerFailures=0`, and `readsBacking=0`;
- passthrough `backing.txt` write-open succeeds with `backing-write-open path=backing.txt
  mode=privileged patch=12 host-exact=1 mounted-exact=1` (12-byte `KERNEL-PATCH` write) and
  `backing-write-final pattern=b host-exact=1 mounted-exact=1`; `STATS` shows
  `opensBackingWritable>=1`, `kernelOpens>=1`, `kernelCloses==kernelOpens`,
  `registerFailures=0`, `readsBacking=0`, and `backingWriteRefusals=0`;
- extended operations and the multi-credential permission phase continue through the
  userspace handlers in both sessions; privileged reports contain no `BLOCKED`, `ERROR`, or
  `ERROR-DETAIL` line.

Guest markers asserted by the VM step: `GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)`,
`GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y`, `GUEST-DEVICE /dev/fuse char=1`,
`GUEST-MODULE fuse loaded=1`, `GUEST-PREFLIGHT server-usage-rc=2`,
`GUEST-LIBS staged=<n> loader=/tmp/.../ld-linux-x86-64.so.2`, `GUEST-PASS extended-vm`, and
`GUEST-EXIT rc=0 status=0`.

## Metrics (`METRIC`)

`client_driver.py` measures latency and throughput at the mounted path with `time.monotonic_ns()`
and emits one line per scope/op/phase:

```
ok <label>: METRIC mountTool=fusermount3 mountToolVersion=<dotted> protocol=7.<minor> pump=leanin-iosource scope=<scope> op=<op> phase=latency count=<n> bytes=<n> elapsedNs=<n> minNs=<n> p50Ns=<n> p95Ns=<n> p99Ns=<n> maxNs=<n>
ok <label>: METRIC mountTool=fusermount3 mountToolVersion=<dotted> protocol=7.<minor> pump=leanin-iosource scope=<scope> op=<op> phase=throughput count=<n> bytes=<n> elapsedNs=<n> rateMiBps=<d>.<ddd>
```

(on single lines). Scopes and required lines:

- `extended-projection`: host projection (`extended-mounted-host-projection`) and VM
  projection (`extended-vm-projection`): `op=copy_file_range` latency (`count=64`, `bytes=262144`)
  and throughput (`count=256`, `bytes=1048576`), plus `op=getxattr` latency (`count=64`,
  `bytes=576`).
- `extended-virtual`: host passthrough (`extended-mounted-host-passthrough`) and VM passthrough
  (`extended-vm-passthrough`): the same three lines with the same counts and bytes.
- `kernel-backing-read`: emitted only when the privileged projection backing read-open registered
  a kernel backing id (`extended-vm-projection`, or a privileged host branch): `op=read` latency
  and throughput, each `count=64`, `bytes=262144` (256 KiB).
- `kernel-backing-write`: emitted only when the privileged passthrough writable backing open
  registered (`extended-vm-passthrough`, or a privileged host branch): `op=write` latency
  (`count=64`, `bytes=262144`) and throughput (`count=64`, `bytes=262144`).

The unprivileged blocked host sessions emit no `kernel-backing-read`/`kernel-backing-write`
metric and no fabricated kernel throughput.

Every `METRIC` line binds `mountTool`, `mountToolVersion`, `protocol`, and `pump=leanin-iosource`
to the session `READY` values. Latency quantiles use nearest-rank values and are ordered
(`minNs <= p50Ns <= p95Ns <= p99Ns <= maxNs`), `maxNs <= elapsedNs`, and throughput `rateMiBps`
is `bytes / elapsedNs` in MiB/s printed with three decimals. Metrics are structural evidence
only: no absolute latency or throughput threshold is asserted. `host_suite.sh`, `run.sh`, and
`vm/guest_test.sh` assert required line presence and exact counts/bytes; `scope_audit.sh
--runtime` additionally parses schema, ordered quantiles, `maxNs` bound, READY binding, and rate
arithmetic (within 0.002 MiB/s).

## VM harness reuse and cached image

`vm/flake.nix` and `vm/flake.lock` are byte-identical copies of
`tests/writable-mounted/vm/flake.nix` and `flake.lock`, pinning nixpkgs
`151fa4e8ddfdd8dd25d945ad94ed54a13de9f6e4`, KVM acceleration (`forceAccel = true`, 2 GiB, 2
cores), `CONFIG_FUSE_PASSTHROUGH=y`, the `fuse` module, python3/fuse3/coreutils/kmod/util-linux,
and a 300-second systemd service timeout. Because the flake files match, the cached VM image
derivation (`/nix/store/gwgld47wlw19lns7p9kbap0zvhsxbd38-nixos-vm`) stays valid. Any byte change
to the VM flake or lock invalidates that cache and triggers a heavy Nix rebuild, so those two
files are copied unchanged. `vm/guest_test.sh` is staged at runtime through `/tmp/shared` (the
flake service copies it to `/tmp/wm` and executes it with `WM_POWEROFF`), so the VM derivation
does not embed the guest runner.

The VM step requires `nix` and an accessible read/write `/dev/kvm` (no TCG fallback). It builds
`path:<script_dir>/vm`, stages the built server, `client_driver.py`, `vm/guest_test.sh`, and
shared libraries/loader into `$vm_root/s`, runs the generated VM runner with `LD_LIBRARY_PATH`
unset under a 300-second watchdog (`timeout --kill-after=15s 300s`), and asserts guest status
`0`, markers, session evidence, privileged kernel read/write evidence, credential evidence,
METRIC lines, STATS/DONE invariants, and privileged reports without `BLOCKED` or
`ERROR-DETAIL`. The cleanup trap kills stray VM/server processes, unmounts temp mountpoints, and
removes temp trees on every exit path. Committed scripts contain no lock helper or host-specific
lock path; a caller may serialize its own heavy VM build externally with its own external lock.

## Running

From the worktree root inside the flake dev shell:

```sh
nix develop "path:$PWD" -c bash tests/extended-mounted/run.sh
```

The default gate self-wraps through `nix develop "path:$PWD"` when `lake` is absent. It runs the
builds, host projection evidence, host passthrough evidence, the privileged VM step, and the
scope audit (static, then `--runtime` over `run_tmp/host.log`, `$vm_root/s/guest.log`,
`run_tmp/host-reports/report.projection`, `run_tmp/host-reports/report.passthrough`,
`$vm_root/s/report.projection`, `$vm_root/s/report.passthrough`, and
`$vm_root/s/report.credentials`). Temporary trees stay alive until the audit completes and are
removed by the exit trap. The final line is `ok tests/extended-mounted/run.sh`, and the gate exits
nonzero on any build, host, VM, audit, repository-status, or bytecode failure.

Light package build:

```sh
nix develop "path:$PWD" -c bash -c 'cd tests/extended-mounted && lake build'
```

The host suite can be run directly (it self-wraps in `unshare -Urm` when unprivileged):

```sh
nix develop "path:$PWD" -c bash tests/extended-mounted/host_suite.sh
```

The scope audit can be run alone in static mode or against a completed run's artifacts:

```sh
nix develop "path:$PWD" -c bash tests/extended-mounted/scope_audit.sh
nix develop "path:$PWD" -c bash tests/extended-mounted/scope_audit.sh \
  --runtime <host-log> <guest-log> <report>...
```

`--runtime` expects the host client log, the guest log, and the five server reports produced by
the current run (host `report.projection`, `report.passthrough`; guest `report.projection`,
`report.passthrough`, `report.credentials`). The audit uses bash, git, grep, sed, awk, and
coreutils only, writes only temporary files outside the repository, and removes them on every
exit path.

## Scope audit

`scope_audit.sh` is read-only relative to base revision
`3d59fabf5316d789837286c8fbbd9b61e8086fec`. Static mode checks:

- the base commit is reachable and all changed/untracked paths are confined to the combined
  extended-operation and documentation/audit surfaces that legitimately changed since the base:
  this suite under `tests/extended-mounted/`; the extended core modules and checks
  (`Fuse/Mem.lean`, `Fuse/Provider.lean`, `tests/FuseMemCheck.lean`,
  `tests/FuseDynamicCheck.lean`, `tests/mem.contract.md`,
  `tests/dynamic.contract.md`); the package adapter and device surfaces
  (`packages/leanin-fuse/LeanInFuse/Adapter.lean`, `packages/leanin-fuse/README.md`,
  the package-adapter test surface `packages/leanin-fuse/tests/*`,
  `packages/leanin-fuse-device/LeanInFuseDevice.lean`,
  `packages/leanin-fuse-device/LeanInFuseDevice/*`,
  `packages/leanin-fuse-device/README.md`, and the package-device test surface
  `packages/leanin-fuse-device/tests/*`); the root documentation (`README.md`, `AGENTS.md`,
  `ROADMAP.md`) and example READMEs (`examples/writable-projection/README.md`,
  `examples/cached-projection/README.md`); the device, passthrough, mounted, writable-mounted,
  extended-mounted, dynamic, dynamic-example, example check, and integration test surfaces
  (`tests/device/*`, `tests/passthrough/*`, `tests/mounted/*`, `tests/writable-mounted/*`,
  `tests/dynamic/*`, `tests/dynamic-example/*`, `tests/example/CachedProjectionCheck.lean`,
  `tests/integration/*`, `tests/integration.contract.md`); every path outside that combined set
  is byte-unchanged relative to the base and no untracked path exists outside it;
- package files, requires and pins (root `fuse`, `leanin-fuse`, `writable-projection`,
  `leanin-fuse-device`, LeanIn `v0.34.2` manifest pin, Lean `v4.35.0` toolchain), executable
  target and LeanIn/netuv link arguments;
- `vm/flake.nix` and `vm/flake.lock` are byte-identical to the `tests/writable-mounted/vm/`
  counterparts and pin nixpkgs `151fa4e8ddfdd8dd25d945ad94ed54a13de9f6e4`;
- forbidden server thread/process and hidden-runtime tokens (`pthread_create`, `std::thread`,
  `std::jthread`, `Std.Thread`, `Thread.create`, `IO.Process.spawn`, `Control.Executor`,
  `Runtime.Handle.submit`, `startCarriers`) are absent from owned Lean/C server sources, with an
  affirmative synthetic-hit control per token, a clean-snippet negative control, and
  runtime-assembled positive/clean detectors for removed old entry points, direct shim
  mount/unmount names, and post-run stop close;
- per-server entry-runtime anchors for both server files: exactly one
  `LeanIn.Sched.Executor.new`, `withCarrierLoop`, `LeanIn.Runtime.runOn`,
  `LeanIn.Runtime.Io.stop`, `Device.runMountedAsync`, `Device.MountOptions`, and
  `stop.installSignalHandlers`, with no post-run stop close and no extra executor/carrier set;
- required composition calls are present (`Device.runMountedAsync`, `MountOptions`,
  `LeanIn.Sched.Executor.new`, `withCarrierLoop`, `runOn`, `Io.stop`,
  `WritableProjection.Service.handleRequestAsync`, `Passthrough.handlerWithStats`,
  `Shim.openReadOnly`, `Shim.openWritable`) with positive and negative detector controls;
- no userspace backing read/write fallback: the handler backing `.read` branch counts
  `readsBacking` and returns `ENOSYS` without reading backing bytes, `Shim.openReadOnly` is used
  only in `Platform.lean` for kernel backing registration, and passthrough opens its backing file
  through `Shim.openWritable` (with synthetic fallback controls);
- runner/VM/metrics wiring (`run.sh` steps, KVM requirement without TCG, cleanup traps, guest
  markers/copy/poweroff/status, `PYTHONDONTWRITEBYTECODE=1`/`-B`, required METRIC scope/op
  coverage, report protocol strings, contract files parse);
- explicit nonzero failure anchors, no silent-exit dialect, no `|| true` masking of critical
  commands, no external lock token or host lock path in the suite files, no process vocabulary in
  the suite files, README content anchors, no Python bytecode under the suite tree, and unchanged
  repository status across the audit.

`--runtime` adds: host and guest log presence; METRIC schema, READY binding, quantile ordering,
`maxNs <= elapsedNs`, rate arithmetic, exact required host/VM scope counts and blocked-host
kernel-metric absence; host READY/STATS/DONE/clean-unmount bindings, required extended-op and
permission/error evidence, exact blocked/privileged backing evidence and blocker line bound to
READY protocol/mountpoint; guest markers, `GUEST-PASS extended-vm`, `GUEST-EXIT rc=0 status=0`,
guest session lifecycle, extended-op evidence, privileged kernel read/write evidence and STATS
invariants, and credential evidence/STATS; all five server reports (READY/STATS/DONE bindings,
`flags2` passthrough bit, `activeEntries=0 activeHandles=0`, `kernelCloses==kernelOpens`,
`readsBacking=0`, exact unprivileged `BLOCKED` line bound to READY on blocked host reports, no
`BLOCKED`/`ERROR`/`ERROR-DETAIL` in privileged guest reports); and absence of `FAIL`/`ERROR`/
raw `BLOCKED`/silent-exit lines in host and guest logs.

## Prerequisite failures and limits

Every missing prerequisite is an explicit nonzero `FAIL`, never a silent success or omission:
missing both `lake` and `nix` (when `lake` is absent the gate re-executes through
`nix develop`), missing `python3`, `fusermount3`, `/dev/fuse`, or `unshare` on the unprivileged
host path, missing built server executable or LeanIn shared libraries, missing `nix` or
inaccessible `/dev/kvm` for the VM step (no TCG fallback), a missing nested VM flake/lock or
guest runner or client driver, failed builds, guest nonzero or timeout under the 300-second
watchdog, missing status/log/report files, repository status change, Python bytecode creation,
or a malformed/missing evidence or METRIC line all fail the gate. Temp trees and mounts are
cleaned on every exit path.

Limits and known boundaries:

- The unprivileged host suite runs in `unshare -Urm` with a single mapped credential, so host
  permission checks exercise mode and policy transitions for the current scope. Owner, group,
  and other transitions (including per-thread `fsuid`/`fsgid` changes) are verified in the
  privileged VM `extended-vm-credentials` session.
- Projection mode verifies kernel read passthrough and passthrough mode verifies kernel write
  passthrough in the privileged guest; extended namespace and metadata operations are served by
  the userspace handlers in both modes, and the passthrough handler serves no backing bytes in
  userspace.
- The blocked unprivileged host branch emits no kernel metrics and leaves the passthrough host
  backing bytes unchanged.
- Mounted Linux FUSE/VFS filtering is asserted as the observed user-visible behavior: empty
  symlink target returns `ENOENT` (kernel `getname`; wire-level Mem `EINVAL` remains covered by
  the core `Fuse.Mem` tests, not duplicated here); empty and 256-byte xattr names return `ERANGE`
  while a 255-byte name succeeds; embedded-NUL xattr names are truncated by the syscall layer
  before FUSE, so the Mem NUL-to-`EINVAL` branch is unreachable mounted and is not asserted
  mounted; zero-length fallocate returns `EINVAL` (22) with `kernel-filtered=1` and unchanged
  size/bytes; unsupported fallocate mode `0x8` returns `EOPNOTSUPP` (95); `copy_file_range` with
  non-zero flags (`flags=1`) returns `EINVAL` (22). `STATS` forwarding assertions apply only to
  operation forms that reach the handler.
- `statx` policy/mode denial is not claimed because `Fuse.Mem.handleStatx` performs no policy or
  mode authorization (the existing Mem semantics); policy denial is asserted on open, getxattr,
  setxattr, and removexattr where authorization exists.
- The synthetic `.metadata.json` entry appears in every directory listing in both modes due to
  `Fuse.Provider.list`; the client expects it in the listing sets and does not stat or assert its
  content, and passthrough mode has no metadata source.
- Metrics are structural evidence only (no absolute latency or throughput threshold), measured
  on a shared host/VM.
- Runtime checks write only temporary trees outside the repository and suppress Python bytecode
  (`PYTHONDONTWRITEBYTECODE=1` and `-B`) so no `__pycache__` or `.pyc` appears under
  `tests/extended-mounted/`; host, gate, and audit verify repository status is unchanged.
- Committed scripts contain no lock helper or host-specific lock path; heavy VM builds may be
  serialized externally by the caller. `scope_audit.sh` checks source/wiring and supplied runtime
  artifacts, does not pin contract file hashes (so later appended scenarios remain valid), and
  does not execute the behavior contract scripts.
