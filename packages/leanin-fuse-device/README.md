# leanin-fuse-device

The native Linux FUSE mount and device shim for the `leanin-fuse` package. It provides a read-only
`/dev/fuse` mount/unmount shim, a request pump that runs on LeanIn's carrier loop over the generic
`IoSource` API serving the pure `Fuse` library's `Fuse.Session` protocol state machine and the
in-memory `Fuse.Mem` provider, and the kernel passthrough backing path: header-derived
`FUSE_DEV_IOC_BACKING_OPEN`/`CLOSE` wrappers over the raw-fd ioctl hook, a per-node
reference-counted backing-id adapter, and a mixed backing/virtual request handler over `Fuse.Mem`.
There are no dedicated reader or writer threads: the C shim creates no threads and never enters
Lean from a foreign thread, and every concurrency step of the pump is a LeanIn task on the carrier
loop. Request handlers are asynchronous over `LeanIn.Task.Async` and awaited directly on the pump's
runtime: fast synchronous IO handlers adapt through `Pump.Handler.ofIO`, genuinely blocking
handlers or individual blocking calls run on a `LeanIn.Runtime.BlockingPool` through
`Pump.Handler.ofBlockingIO`/`Pump.runBlocking`, and `Pump.InterruptContext.awaitSignal` lets an
in-flight handler observe interruption or stop cooperatively.

The package requires the repository root `fuse` library by relative path and pins LeanIn to tag
`v0.32.1` (commit `69a9c3a6415751ff5d0b8751c2cfabe79671caa0`, which contains the `IoSource` and
blocking-pool primitives). The C shim is built by Lake as the `extern_lib fuse_device_shim` from
`c/fuse_device_shim.c` against the active `<linux/fuse.h>`, so its ioctl numbers, passthrough
flags, and ABI sizes — including `struct fuse_backing_map` and the `uint32_t` backing-close
argument — come from the header rather than hardcoded constants.

## Layout

| path | role |
| --- | --- |
| `LeanInFuseDevice.lean` | root module, importing every submodule below |
| `LeanInFuseDevice/Shim.lean` | lean bindings for the native mount, stop descriptor, owned descriptor, header-derived ABI facts, and native passthrough argument buffers |
| `LeanInFuseDevice/Source.lean` | generic pollable-descriptor boundary and its production adapter over LeanIn `IoSource` |
| `LeanInFuseDevice/Backing.lean` | raw-fd `FUSE_DEV_IOC_BACKING_OPEN`/`CLOSE` wrappers, injected `Platform`, passthrough session configuration, and the per-node backing-id `Adapter` |
| `LeanInFuseDevice/FakeSource.lean` | `ScriptedSource`, the deterministic in-memory `Source` for unmounted checks |
| `LeanInFuseDevice/Pump.lean` | the FUSE session pump over separate fuse and stop sources, async `Handler`/adapters, blocking runner, and cooperative interrupt context |
| `LeanInFuseDevice/Passthrough.lean` | async mixed backing/virtual request handler over `Fuse.Mem` and the backing adapter, with optional blocking runner, `FOPEN_PASSTHROUGH` open replies, and statistics |
| `LeanInFuseDevice/Device.lean` | mounted and raw-descriptor session entry points |
| `c/fuse_device_shim.c` | native mount/unmount, stop eventfd, descriptor and ioctl shim, header-derived passthrough ABI, `fuse_backing_map`/`uint32_t` argument buffers, and read-only path open |
| `tests/ShimCheck.lean`, `tests/shim_abi.c` | focused package check (`leanin-fuse-device-check`) and its header fixture |
| `../../tests/device/` | shim, pump, and mounted-smoke behavior contracts, check executables, and `run.sh` |
| `../../tests/passthrough/` | deterministic passthrough contract check and ABI fixture, mounted mixed-tree server and runners, and the scope audit script |

## Public API

All modules live under `LeanInFuseDevice`:

- **`Shim`** — `mountTool` (`"fusermount3"`), `mountToolVersion`, `mount`, `unmount`, and the
  typed `Error` (`invalidArgument`, `system`, `helperUnavailable`, `helperFailed`, `protocol`).
  `mount` opens a read-only mount through `fusermount3`'s `_FUSE_COMMFD` socketpair and
  `SCM_RIGHTS` descriptor handshake with `ro,nosuid,nodev,fsname=<fsname>` and returns a `Mounted`
  (`fd`, `mountpoint`, `tool`) whose descriptor is an `OwnedFd`. `unmount` closes a supplied owned
  descriptor first, runs the lazy `fusermount3` unmount helper, succeeds idempotently for an
  unmounted path, and falls back to a direct detaching `umount2` when the helper is unavailable.
  `OwnedFd` exposes `rawFd?`, `isOpen`, an idempotent `close`, and an `ioctl` hook returning a
  nonnegative result, a typed errno, or `EBADF` without a syscall after close. `StopDescriptor`
  creates a nonblocking close-on-exec eventfd separate from the fuse descriptor with `signal`,
  `read`, `rawFd?`, `close`, and `installSignalHandlers`; `uninstallStopSignalHandlers` restores
  the saved dispositions idempotently. `pipePair`, `socketPair`, `dupFd`, `closeFd`, `ioctlFd`,
  `fdIsCloexec`, and `fdIsNonblocking` cover the descriptor operations the checks use. `abi` and
  `Abi` report `kernelVersion`, `kernelMinorVersion`, `minReadBuffer`, `fuseDevIocMagic`, the
  `FUSE_DEV_IOC_*` requests (`iocClone`, `iocBackingOpen`, `iocBackingClose`, `iocSyncInit`), the
  relevant struct sizes, and the header-derived ABI and passthrough values (`fuseInitExt`,
  `fopenPassthrough`, `fopenDirectIo`, `fusePassthroughFlags2`, `fuseWritebackCache`).
  `backingMapNew`, `backingMapFd`, `backingMapFlags`, `backingMapPadding`, and `backingMapFree`,
  together with `backingU32New`, `backingU32Get`, and `backingU32Free`, build, read, and free
  native `struct fuse_backing_map` and `uint32_t` argument buffers; `openReadOnly` opens a path
  read-only with `FD_CLOEXEC` returning a raw descriptor or typed errno, and `closeFd` closes a raw
  descriptor.
- **`Source`** — the descriptor boundary the pump is written against: `waitReadyWithdrawable`,
  one-shot `read`, one `write`, idempotent `close`, `isClosed`, `rawFd?`, plus `Source.ioctl`.
  `Source.startWait` packages a withdrawable readiness wait as a `PendingWait` (`await`,
  `withdraw`), with a first-wins settle so a withdrawn wait never invokes its callback and a
  completed wait delivers once. `adoptIoSource`/`registerIoSource` (aliases `Source.adoptFd`/
  `Source.registerFd`) build a `Source` over LeanIn's `IoSource` on the calling computation's
  carrier loop. `adoptFuseSource`/`registerFuseSource` pair the primary registration (readiness,
  reads, `isClosed`, `rawFd?`) with an owned close-on-exec duplicate registration used for the
  single ordered writer, because one `IoSource` carries at most one outstanding wait, read, or
  write. `SourceFailure` distinguishes `closed`, `busy`, `invalidArgument`, and `io`.
- **`ScriptedSource`** (module `LeanInFuseDevice.FakeSource`) — a deterministic in-memory
  `Source` with an injectable `rawFd`, set/unset readiness, scripted read and write outcomes,
  LeanIn `Join`-cell rendezvous, and a `ScriptedSnapshot` of wait/read/write/close counters. It
  uses no clock, sleep, timeout, descriptor, or thread.
- **`Backing`** — `RawIoctl` (a request and argument pointer to a nonnegative ioctl result or typed
  errno) with `sourceIoctl`/`ownedFdIoctl`, and `Platform` (`abi`, `ioctl`, and defaulted
  `openBacking`/`closeBacking`) injected into every operation. `rawOpen` builds a
  `struct fuse_backing_map` with the backing descriptor and zero flags/padding, issues the
  header-derived `FUSE_DEV_IOC_BACKING_OPEN` request through the injected transport, frees the map
  on every path, and accepts only a positive backing id; `rawClose` passes a `uint32_t` backing id
  to `FUSE_DEV_IOC_BACKING_CLOSE` through the same transport, refuses zero with typed `EINVAL`,
  frees the argument on every path, and succeeds only on a zero result.
  `passthroughSessionConfig` returns a `Fuse.Session.Config` offering `FUSE_INIT_EXT`, the
  header-derived `FUSE_PASSTHROUGH` `flags2` bit, and `maxStackDepth = 1`, with the other fields at
  their defaults and no writeback cache; `passthroughEnabled` checks those negotiated
  `flags`/`flags2`/`maxStackDepth` fields and the absent `FUSE_WRITEBACK_CACHE`; `logicalIdKey`
  encodes a signed model logical id into its unsigned platform key. `Adapter` (`new`, `abi`,
  `setNegotiated`, `isNegotiated`, `setProtocol`, `snapshot`, `register`, `release`, `closeAll`)
  keys one reference-counted kernel backing id per FUSE node: the first open of a node opens the
  backing file once through `Platform.openBacking`, registers it through
  `FUSE_DEV_IOC_BACKING_OPEN`, closes the userspace descriptor on success and every error path,
  rolls back the kernel id when that close fails, and maps the handle; later opens of the same node
  reuse the same kernel id without another open or ioctl; the last release removes the mapping and
  entry before issuing `FUSE_DEV_IOC_BACKING_CLOSE` and never retries a stale id after a failure;
  a duplicate handle or conflicting logical id for a live node is refused; an unknown release is a
  no-op; and `closeAll` clears all entries and handles, closes each remaining id once, aggregates
  failures as `CloseFailure`, and succeeds idempotently on a second call. `Error` carries the typed
  constructors (`notNegotiated`, `duplicateHandle`, `nodeConflict`, `openBackingFailed`,
  `registerFailed`, `closeBackingFailed`, `closeFailed`, `closeAllFailed`) with `toErrno` and
  `describe`; `Entry`, `HandleBinding`, `Snapshot`, and the optional error callback expose live
  state and counters.
- **`Passthrough`** — `handler`/`handlerWithStats` return an async `Pump.Handler` over a shared
  `Fuse.Mem.State` and a `Backing.Adapter`, with a `StatsCell` exposed through `snapshot`. Both
  take an optional `blocking : Option Pump.BlockingRunner := none`; when supplied, adapter
  registration and release (platform file open/ioctl/close) run on that runner's pool, and when
  absent they run inline. Every request runs `Fuse.Mem.handleRequest` under the Mem state mutex on
  the pump's runtime. A successful `OPEN` whose newly allocated Mem handle carries a `passthrough`
  payload registers that handle with the adapter (which refuses before any file open or ioctl
  unless passthrough was negotiated) and rewrites the reply to `openFlags = FOPEN_PASSTHROUGH`
  with the kernel backing id as `backingId`; a registration failure removes the allocated Mem
  handle (the monotonic handle counter is not rolled back), records the failure, and replies with
  the mapped errno while leaving no adapter entry or descriptor behind. Virtual and denied opens
  keep the Mem reply unchanged, and virtual opens reply `openFlags = 0` and `backingId = 0`.
  `RELEASE` removes the Mem handle and then releases the adapter mapping, closing the kernel
  backing id when the node's last handle releases, and replies with a mapped error when that close
  fails while leaving the mapping and entry removed. Metadata, directory, and virtual read requests
  pass through unchanged; a backing `READ` keeps the Mem `ENOSYS` refusal and is counted rather
  than served in userspace. `errnoToFuse` maps `1` to `.perm`, `2` to `.noent`, `21` to `.isdir`,
  `22` to `.inval`, `95` to `.notsupp`, and every other errno to `.io`;
  `protocolPassthroughEnabled` applies the negotiated-passthrough predicate to a
  `Pump.ProtocolVersion`; `Stats` counts backing and virtual opens and reads, metadata requests,
  releases, denied opens, registration and release failures, and the most recent error.
- **`Pump`** — `Config` (`maxInFlight` and `maxQueuedReplies`, both default `16` and required
  positive, plus `sessionConfig : Fuse.Session.Config := {}` handed to `Fuse.Session.init`), `new`,
  `runAsync`, `run`, `snapshot`, `Error` (including `startupFailed` for a failing `onStart`),
  `Snapshot`, `Handler` (`handle : Fuse.Request → InterruptContext →
  LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply)` and `forget : UInt64 → UInt64 →
  LeanIn.Task.Async Unit`), the adapters `Handler.ofIO` (fast synchronous IO with thrown errors
  mapped to `Fuse.Errno.io`) and `Handler.ofBlockingIO` (genuinely blocking handlers on a
  `BlockingPool`), `BlockingRunner` (`new`, `shutdown`, holding `pool` and `hooks`), and
  `runBlocking` for one off-loaded blocking action inside an async handler, `InterruptContext`
  (`interrupted`, `signal`, and the awaitable `awaitSignal`), `Hooks` (`onShutdown` once after
  drain and source close; `onNegotiated` on the negotiated `ProtocolVersion`; `onFuseSource` once
  after configuration validation and before the pump loop starts, receiving the live fuse
  `Source`; `onStart : LeanIn.Task.Async (Except String Unit)` once after `onFuseSource` and
  before the pump loop and reply writer start, whose failure is recorded as `Error.startupFailed`
  before the normal cleanup path; `onBeforeClose` once after drain and reply flush and before
  either source closes), `ProtocolVersion` (`major`, `minor`, plus the negotiated `flags`,
  `flags2`, and `maxStackDepth` from the `INIT` reply, also exposed as
  `Snapshot.negotiatedProtocol`), `readBufferSizeFor`, and `memHandler`/`newMemHandler` over
  `Fuse.Mem` as async handlers adapted through `Handler.ofIO`. An invalid configuration is refused
  with `Error.invalidConfig` before any source operation. `runAsync` awaits the handler directly on
  the driving LeanIn runtime; `run` creates a three-carrier executor for it. Each cycle races
  separate fuse and stop readiness waits, withdraws the losing wait, and issues one read for
  exactly one complete FUSE request frame; the read buffer is at least
  `max(8192, minReadBuffer)` and, after `INIT`, at least `maxWrite + Fuse.inHeaderSize + 4096`,
  capped at `IoSource.maxReadSize` (4 MiB). Each dispatched request runs as its own LeanIn task,
  replies are correlated by the requesting `unique`, and each reply is written as one complete
  concatenated frame; a short accepted count aborts with `Error.shortWrite` and no retry or
  remainder. A matched `INTERRUPT` marks and signals the target context with no extra reply, while
  an absent or settled target is answered `EAGAIN` by the session; every stop/abort/drain path
  signals pending contexts so in-flight async handlers can finish cooperatively. Stop, EOF,
  `DESTROY`, read/protocol error, or write failure drains pending work, flushes the complete reply
  queue, runs `onBeforeClose`, closes both sources once, and runs the shutdown hook once; a hook
  failure is recorded as `Error.cleanupFailed` when no earlier failure exists (a startup failure
  is not overwritten).
- **`Device`** — `LiveDevice` (`fuse`, `stop`, `rawFd?`, `ioctl`), `runSources`,
  `runDescriptors`, and `runMounted`. Each validates the configuration before touching a
  descriptor and drives the pump on a carrier loop that owns its sources. `runMounted` registers
  the mount's fuse descriptor and the separate stop descriptor on the driving carrier loop; after
  the pump drains, flushes replies, and runs `Hooks.onBeforeClose` while the fuse source is still
  live, it closes both sources, then closes the stop descriptor and unmounts through
  `Shim.unmount` once in the shutdown step, then runs any additional `Hooks.onShutdown`.

## Scope

The package serves a read-only `Fuse.Mem` filesystem through the mounted smoke and unmounted checks
and provides the kernel passthrough backing path:

- **Backing registration.** `LeanInFuseDevice.Backing` wraps the header-derived
  `FUSE_DEV_IOC_BACKING_OPEN` and `FUSE_DEV_IOC_BACKING_CLOSE` requests over the raw-fd
  `Source.ioctl` hook (`OwnedFd.ioctl` fallback), builds and frees native `struct fuse_backing_map`
  and `uint32_t` argument buffers through the C shim, keys one reference-counted kernel backing id
  per FUSE node, and cleans up ids on release and unmount. `Backing.passthroughSessionConfig`
  offers `FUSE_INIT_EXT`, the `FUSE_PASSTHROUGH` `flags2` bit, and `maxStackDepth = 1` without
  `FUSE_WRITEBACK_CACHE`, and the adapter refuses registration unless the negotiated `INIT` fields
  enable passthrough.
- **Kernel backing-handle rule.** The kernel FUSE passthrough path permits only one active
  backing handle (backing id) per FUSE inode at a time. A competing open of an inode that supplies
  a different backing handle or backing id while one is already active fails with `EIO` (errno 5),
  including cross-scope opens on the same node. Same-adapter opens on a node reuse the registered
  backing id, and a retry after the active handle closes can register anew. The adapter does not
  mask this behavior with a userspace fallback or lifetime serialization, and the mounted suite
  asserts this kernel behavior.
- **Mixed tree.** `LeanInFuseDevice.Passthrough` wraps `Fuse.Mem.handleRequest`: allowed backing
  `OPEN` replies carry `FOPEN_PASSTHROUGH` and the kernel backing id, while virtual files and
  metadata continue to dispatch through `Fuse.Mem` and a backing `READ` remains `ENOSYS` in
  userspace (never served by the handler).
- **Mounted server and runners.** `tests/passthrough/MountedPassthrough.lean` and its runner serve
  a read-only mixed tree (`backing.txt` bound to a host file, `virtual.txt` from `Fuse.Mem`,
  directory `sub`) and report `READY` with the mount tool, its version, the negotiated protocol,
  `flags2`, `maxStackDepth`, `passthrough=negotiated`, and mountpoint; the runner checks exact
  backing and virtual bytes, `readsBacking = 0`, virtual reads, metadata requests, releases,
  closed registrations, and a clean unmount. The server passes a handler-owned
  `Pump.BlockingRunner` to `Passthrough.handlerWithStats` so adapter open, ioctl, and release run
  on the blocking pool and shuts it down at teardown. `tests/passthrough/` also holds the
  deterministic contract check, its independent header fixture, and the scope audit script.
- **Host blocker semantics.** `FUSE_DEV_IOC_BACKING_OPEN` and `FUSE_DEV_IOC_BACKING_CLOSE`
  require `CAP_SYS_ADMIN` in the initial user namespace. An unprivileged host or user namespace
  therefore reports the exact `BLOCKED phase=backing-open errno=1 detail=...` line and exits
  nonzero without faking mounted success, while the deterministic checks stay green. A privileged
  environment holding initial-namespace `CAP_SYS_ADMIN` mounts and serves the mixed tree with
  backing reads handled in the kernel (`readsBacking = 0`) and virtual files and metadata
  dispatched through `Fuse.Mem`. The mounted end-to-end suite in `tests/mounted/` verifies the
  privileged passthrough path in a NixOS QEMU VM running as guest root; the unprivileged host
  reports the exact `EPERM` blocker without masking it.

The user-scoped cached-projection composition lives in `examples/cached-projection`; no cache
backend is part of this package.

## Build and checks

Run the toolchain through the flake dev shell from the repository root:

```sh
nix develop "path:$PWD" -c bash -c 'cd packages/leanin-fuse-device && lake build'
```

`lake build` in the package builds the `LeanInFuseDevice` library, the `fuse_device_shim` archive,
and the default check executable `leanin-fuse-device-check` (from `tests/ShimCheck.lean`). The
contract and mounted-smoke executables are separate targets over `tests/device/`. The passthrough
check and mounted-server executables are non-default targets: `leanin-fuse-passthrough-contract-check`
(from `tests/passthrough/PassthroughContractCheck.lean`) and `leanin-fuse-mounted-passthrough`
(from `tests/passthrough/MountedPassthrough.lean`).

The device runner builds the package and runs the deterministic checks and the mounted smoke:

```sh
nix develop "path:$PWD" -c tests/device/run.sh
nix develop "path:$PWD" -c tests/device/run.sh --deterministic-only
```

`run.sh` runs, in order: package build, `leanin-fuse-device-check` (79 cases), the shim contract
check (`leanin-fuse-shim-contract-check`, 57 cases), the pump contract check
(`leanin-fuse-pump-contract-check`, 345 cases), and the mounted smoke (`leanin-fuse-mounted-smoke`
driven by `tests/device/mounted-smoke.sh`). Each step prints `ok <step>` or `FAIL <step>`, and the
runner exits nonzero if any step fails. If `lake` is not on `PATH`, `run.sh` re-executes itself
through `nix develop "path:<root>"`. `--deterministic-only` runs the four unmounted steps and
prints an explicit skip line for the mounted smoke instead of reporting a mounted pass.

The passthrough runner builds the package and runs the deterministic passthrough contract check
and the mounted mixed-tree passthrough check:

```sh
nix develop "path:$PWD" -c tests/passthrough/run.sh
nix develop "path:$PWD" -c tests/passthrough/run.sh --deterministic-only
nix develop "path:$PWD" -c tests/passthrough/run.sh --mounted-only
```

The default runs both steps and exits nonzero if either fails, including the exact mounted
blocker on a host that refuses backing registration. `--deterministic-only` runs the contract
check (666 cases: PASS1 92, PASS2 217, PASS3 67, PASS4 179, PASS8 44, PASS9 67) and prints an
explicit skip line for the mounted check; `--mounted-only` runs only the mounted step (building the
server target and running `mounted-passthrough.sh`). Like the device runner, `run.sh` re-executes
itself through `nix develop "path:<root>"` when `lake` is not on `PATH`.

`tests/passthrough/mounted-passthrough.sh` starts `leanin-fuse-mounted-passthrough` over a
temporary mountpoint and host backing file, waits for the machine-readable `READY` report line,
checks the client-visible tree (`ls`, metadata, exact-byte `cat` of the virtual and backing files,
read-only write refusal), stops the server, asserts the `STATS` and `DONE` lines, and verifies the
mountpoint is no longer listed in `/proc/self/mountinfo`; its cleanup trap unmounts on every exit
path. When the caller is not root or lacks `CAP_SYS_ADMIN`, it re-executes the run inside
`unshare -Urm`. A host that refuses `FUSE_DEV_IOC_BACKING_OPEN` with `EPERM` reports the exact
`BLOCKED phase=backing-open errno=1 detail=...` line from the report and exits nonzero without
claiming mounted success; a privileged environment with initial-namespace `CAP_SYS_ADMIN` mounts,
serves the mixed tree, and exits `0` with `READY`, `STATS`, and `DONE` reporting `readsBacking=0`
and the clean unmount.

`tests/passthrough/PassthroughScopeCheck.sh` is a deterministic host-only scope and absence audit
run from the worktree root (`bash tests/passthrough/PassthroughScopeCheck.sh`). It verifies that
changed paths stay inside the permitted change prefixes relative to base
`a4d164bd0813801ad49b166dcc1ce298289a488d`, that no out-of-scope path differs from base, that
`passthrough_abi.c` remains byte-identical to base and `passthrough.contract.md` keeps its
PASS1–PASS9 headings, that README changes stay inside allowed README paths (with positive
and negative controls), and that the scanned files contain no forbidden thread primitives,
Bridge/control-executor/second-executor tokens, proof holes, container dependencies, or process
vocabulary.

The behavior contracts live with their checks:

- `../../tests/device/shim.contract.md` — header-derived ABI agreement against a C fixture
  compiled from the active `<linux/fuse.h>`, stop descriptor lifecycle, raw-fd/ioctl hook error
  typing, mount tool identity/version and mount refusal paths, and the absence of thread or
  foreign-thread mechanisms in the shim source.
- `../../tests/device/pump.contract.md` — invalid-config refusal, one-request read sizing and
  `INIT` negotiation, complete reply per write and short-write abort, separate fuse/stop readiness
  with losing-wait withdrawal, bounded in-flight work, per-request tasks and reply correlation,
  interrupt handling, shutdown drain, the production `IoSource` bridge over real
  pipe/socketpair/eventfd descriptors without a mount, async handlers awaited directly on the pump
  runtime, `Handler.ofIO`/`Handler.ofBlockingIO`/`BlockingRunner` adapters, per-operation
  `runBlocking`, cooperative `InterruptContext.awaitSignal`, the `v0.32.1` pin and no raw
  `LeanIn.Task.Cancel`/`#311` dependency, and `Pump.Hooks.onStart` startup ordering and
  `Error.startupFailed`.
- `../../tests/device/mounted-smoke.contract.md` — the live read-only mount through `/dev/fuse`,
  its `READY`/`DONE` report lines (mount tool `fusermount3`, its version, the negotiated FUSE
  protocol version, mountpoint, clean-unmount status), `ls` and exact-byte `cat` over the
  `Fuse.Mem` tree (`hello.txt`, `answer.txt`, `sub/nested.txt`), twelve concurrent readers,
  read-only write refusal, SIGTERM stop and clean unmount, and the runner integration.
- `../../tests/passthrough/passthrough.contract.md` — scenarios PASS1–PASS9 over the passthrough
  surfaces: header-derived passthrough constants and raw-fd ioctl wrappers against an independent
  `<linux/fuse.h>` fixture (`tests/passthrough/passthrough_abi.c`), passthrough session
  configuration and `INIT` negotiation propagation, backing-id open/reuse/release/reopen lifecycle,
  adapter errors/rollback/`closeAll`/negotiation gating, mixed handler replies over `Fuse.Mem`
  (backing `FOPEN_PASSTHROUGH` with kernel id, virtual plain open, metadata and virtual read
  pass-through, backing read `ENOSYS`, rollback, release failure, statistics), the mounted
  mixed-tree passthrough run with exact bytes and `readsBacking = 0`, the exact unprivileged-host
  `BLOCKED phase=backing-open errno=1` path with deterministic checks green, the scope audit, and
  optional `BlockingRunner` offload for adapter registration and release (PASS9). The mounted
  server and runners live beside the deterministic check. `tests/passthrough/PassthroughContractCheck.lean`
  is the deterministic executable for PASS1–PASS4, PASS3, PASS8, and PASS9 (666 cases) with no
  mount, clock, sleep, timeout, or network dependence.

The mounted smoke needs `/dev/fuse` and `fusermount3`. `mounted-smoke.sh` re-executes the mount,
clients, and server inside `unshare -Urm` when the caller is not root or lacks `CAP_SYS_ADMIN`;
if mounting is still refused it reports the exact blocker (`BLOCKED phase=mount ...`) and exits
nonzero rather than claiming a mounted run. On a successful run the server reports one
machine-readable `READY` line and, after SIGTERM, a `DONE` line with `status=ok` and
`cleanUnmount=ok`; the protocol field is the version negotiated in the kernel `INIT` reply (the
Linux 6.18 `<linux/fuse.h>` carries kernel protocol `7.45`). The shell script unmounts through
`fusermount3` on every exit path and checks that the mountpoint is no longer listed in
`/proc/self/mountinfo`.

The mounted passthrough check needs `/dev/fuse`, `fusermount3`, and initial-namespace
`CAP_SYS_ADMIN` for `FUSE_DEV_IOC_BACKING_OPEN`/`CLOSE`. On an unprivileged host the runner wraps
itself in `unshare -Urm` and then reports the exact `BLOCKED phase=backing-open errno=1 detail=...`
line and exits nonzero rather than claiming a mounted pass; the deterministic contract check runs
without a mount. On a privileged environment the server reports one `READY` line before serving,
then `STATS` and `DONE` lines with `status=ok`, `cleanUnmount=ok`, and `readsBacking=0`, and the
runner exits `0` after confirming the mountpoint is no longer listed.
