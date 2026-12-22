# leanin-fuse-device

The native Linux FUSE mount and device shim for the `leanin-fuse` package. It provides a read-only
`/dev/fuse` mount/unmount shim and a request pump that runs on LeanIn's carrier loop over the
generic `IoSource` API, serving the pure `Fuse` library's `Fuse.Session` protocol state machine and
the in-memory `Fuse.Mem` provider. There are no dedicated reader or writer threads: the C shim
creates no threads and never enters Lean from a foreign thread, and every concurrency step of the
pump is a LeanIn task on the carrier loop.

The package requires the repository root `fuse` library by relative path and pins LeanIn to tag
`v0.31.0` (commit `3eac1a15a77ece901ddb66cbfc07e9f195114cba`, which contains the `IoSource`
primitive). The C shim is built by Lake as the `extern_lib fuse_device_shim` from
`c/fuse_device_shim.c` against the active `<linux/fuse.h>`, so its ioctl numbers and ABI sizes come
from the header rather than hardcoded constants.

## Layout

| path | role |
| --- | --- |
| `LeanInFuseDevice.lean` | root module, importing every submodule below |
| `LeanInFuseDevice/Shim.lean` | lean bindings for the native mount, stop descriptor, owned descriptor, and header-derived ABI facts |
| `LeanInFuseDevice/Source.lean` | generic pollable-descriptor boundary and its production adapter over LeanIn `IoSource` |
| `LeanInFuseDevice/FakeSource.lean` | `ScriptedSource`, the deterministic in-memory `Source` for unmounted checks |
| `LeanInFuseDevice/Pump.lean` | the FUSE session pump over separate fuse and stop sources |
| `LeanInFuseDevice/Device.lean` | mounted and raw-descriptor session entry points |
| `c/fuse_device_shim.c` | native mount/unmount, stop eventfd, descriptor, and ioctl shim |
| `tests/ShimCheck.lean`, `tests/shim_abi.c` | focused package check (`leanin-fuse-device-check`) and its header fixture |
| `../../tests/device/` | shim, pump, and mounted-smoke behavior contracts, check executables, and `run.sh` |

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
  `FUSE_DEV_IOC_*` requests (`iocClone`, `iocBackingOpen`, `iocBackingClose`, `iocSyncInit`), and
  the relevant struct sizes.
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
- **`Pump`** — `Config` (`maxInFlight` and `maxQueuedReplies`, both default `16` and required
  positive), `new`, `runAsync`, `run`, `snapshot`, `Error`, `Snapshot`, `Handler` (`handle` and
  `forget`), `InterruptContext` (`interrupted`, `signal`), `Hooks` (`onShutdown` once after drain
  and source close; `onNegotiated` on the negotiated `ProtocolVersion`), `readBufferSizeFor`, and
  `memHandler`/`newMemHandler` over `Fuse.Mem`. An invalid configuration is refused with
  `Error.invalidConfig` before any source operation. Each cycle races separate fuse and stop
  readiness waits, withdraws the losing wait, and issues one read for exactly one complete FUSE
  request frame; the read buffer is at least `max(8192, minReadBuffer)` and, after `INIT`, at
  least `maxWrite + Fuse.inHeaderSize + 4096`, capped at `IoSource.maxReadSize` (4 MiB). Each
  dispatched request runs as its own LeanIn task, replies are correlated by the requesting
  `unique`, and each reply is written as one complete concatenated frame; a short accepted count
  aborts with `Error.shortWrite` and no retry or remainder. A matched `INTERRUPT` marks the target
  context with no extra reply, while an absent or settled target is answered `EAGAIN` by the
  session. Stop, EOF, `DESTROY`, read/protocol error, or write failure drains pending work, flushes
  the complete reply queue, closes both sources once, and runs the shutdown hook once.
- **`Device`** — `LiveDevice` (`fuse`, `stop`, `rawFd?`, `ioctl`), `runSources`,
  `runDescriptors`, and `runMounted`. Each validates the configuration before touching a
  descriptor and drives the pump on a carrier loop that owns its sources. `runMounted` registers
  the mount's fuse descriptor and the separate stop descriptor on the driving carrier loop; after
  the pump drains and closes both sources, it closes the stop descriptor and unmounts through
  `Shim.unmount` once, then runs any additional `Hooks.onShutdown`.

## Scope

The package currently serves a read-only `Fuse.Mem` filesystem through the mounted smoke and the
unmounted checks. Kernel passthrough data paths and the persistent cache backend are not part of
this package: the shim exposes the raw-fd `ioctl` hook and header-derived `FUSE_DEV_IOC_*`
requests as the hooks later passthrough work builds on, and `Fuse.Mem` answers passthrough reads
with `ENOSYS`.

## Build and checks

Run the toolchain through the flake dev shell from the repository root:

```sh
nix develop "path:$PWD" -c bash -c 'cd packages/leanin-fuse-device && lake build'
```

`lake build` in the package builds the `LeanInFuseDevice` library, the `fuse_device_shim` archive,
and the default check executable `leanin-fuse-device-check` (from `tests/ShimCheck.lean`). The
contract and mounted-smoke executables are separate targets over `tests/device/`.

The device runner builds the package and runs the deterministic checks and the mounted smoke:

```sh
nix develop "path:$PWD" -c tests/device/run.sh
nix develop "path:$PWD" -c tests/device/run.sh --deterministic-only
```

`run.sh` runs, in order: package build, `leanin-fuse-device-check`, the shim contract check
(`leanin-fuse-shim-contract-check`), the pump contract check (`leanin-fuse-pump-contract-check`),
and the mounted smoke (`leanin-fuse-mounted-smoke` driven by `tests/device/mounted-smoke.sh`).
Each step prints `ok <step>` or `FAIL <step>`, and the runner exits nonzero if any step fails. If
`lake` is not on `PATH`, `run.sh` re-executes itself through `nix develop "path:<root>"`.
`--deterministic-only` runs the four unmounted steps and prints an explicit skip line for the
mounted smoke instead of reporting a mounted pass.

The behavior contracts live with their checks:

- `../../tests/device/shim.contract.md` — header-derived ABI agreement against a C fixture
  compiled from the active `<linux/fuse.h>`, stop descriptor lifecycle, raw-fd/ioctl hook error
  typing, mount tool identity/version and mount refusal paths, and the absence of thread or
  foreign-thread mechanisms in the shim source.
- `../../tests/device/pump.contract.md` — invalid-config refusal, one-request read sizing and
  `INIT` negotiation, complete reply per write and short-write abort, separate fuse/stop readiness
  with losing-wait withdrawal, bounded in-flight work, per-request tasks and reply correlation,
  interrupt handling, shutdown drain, and the production `IoSource` bridge over real
  pipe/socketpair/eventfd descriptors without a mount.
- `../../tests/device/mounted-smoke.contract.md` — the live read-only mount through `/dev/fuse`,
  its `READY`/`DONE` report lines (mount tool `fusermount3`, its version, the negotiated FUSE
  protocol version, mountpoint, clean-unmount status), `ls` and exact-byte `cat` over the
  `Fuse.Mem` tree (`hello.txt`, `answer.txt`, `sub/nested.txt`), twelve concurrent readers,
  read-only write refusal, SIGTERM stop and clean unmount, and the runner integration.

The mounted smoke needs `/dev/fuse` and `fusermount3`. `mounted-smoke.sh` re-executes the mount,
clients, and server inside `unshare -Urm` when the caller is not root or lacks `CAP_SYS_ADMIN`;
if mounting is still refused it reports the exact blocker (`BLOCKED phase=mount ...`) and exits
nonzero rather than claiming a mounted run. On a successful run the server reports one
machine-readable `READY` line and, after SIGTERM, a `DONE` line with `status=ok` and
`cleanUnmount=ok`; the protocol field is the version negotiated in the kernel `INIT` reply (the
Linux 6.18 `<linux/fuse.h>` carries kernel protocol `7.45`). The shell script unmounts through
`fusermount3` on every exit path and checks that the mountpoint is no longer listed in
`/proc/self/mountinfo`.
