# leanin-fuse-device

The native Linux FUSE mount and device shim for the `leanin-fuse` package. It provides read-only
and writable `/dev/fuse` mount/unmount shims (`mount`/`mountWritable`), a request pump that runs on
LeanIn's carrier loop over the generic `IoSource` API serving the pure `Fuse` library's
`Fuse.Session` protocol state machine and the in-memory `Fuse.Mem` provider (including the core
write operations and the extended operations `LINK`, `SYMLINK`, `READLINK`, `MKNOD`, `FALLOCATE`,
`COPY_FILE_RANGE`, `SETXATTR`, `GETXATTR`, `LISTXATTR`, `REMOVEXATTR`, `FSYNCDIR`, `READDIRPLUS`,
`LSEEK`, and `STATX`), and the kernel passthrough backing path: header-derived
`FUSE_DEV_IOC_BACKING_OPEN`/`CLOSE` wrappers over the raw-fd ioctl hook, a per-node
reference-counted backing-id adapter, a mixed backing/virtual request handler over `Fuse.Mem`,
and dynamic snapshot invalidation emission with zero-validity reply bounding over
`LeanInFuse.Dynamic`. Extended requests dispatch through `Pump` and `Passthrough` over `Fuse.Mem`
and remain on the userspace path in both read-only and writable modes. `Pump.Config.sessionConfig`
(and `LeanInFuse.Adapter.Config.sessionConfig` in `packages/leanin-fuse`) supplies the
`Fuse.Session.Config` handed to `Fuse.Session.init`; negotiated `SETXATTR` uses `Fuse.setxattrExt`
and the session's `negotiatedFlags` to select the extended 16-byte layout rather than the 8-byte
compatibility layout, and reply encoding applies zero validity to entries, attributes, and the
embedded `DirentPlus.entry` and `StatxOut` validity fields. `Passthrough.Stats` classifies
extended mutations in `writeRequests` and extended read-side requests in `metadataRequests`. It
also provides write-intent and write-mode backing opens over the same passthrough path:
`mountWritable` and the writable backing-open helper (`openWritable`) support privileged kernel
write passthrough, while writable virtual writes and namespace mutations stay on the userspace
`Fuse.Mem` path.
There are no dedicated reader or writer threads: the C shim creates no threads and never enters
Lean from a foreign thread, and every concurrency step of the pump is a LeanIn task on the carrier
loop. Request handlers are asynchronous over `LeanIn.Task.Async` and awaited directly on the pump's
runtime: fast synchronous IO handlers adapt through `Pump.Handler.ofIO`, genuinely blocking
handlers or individual blocking calls run on a `LeanIn.Runtime.BlockingPool` through
`Pump.Handler.ofBlockingIO`/`Pump.runBlocking`, and `Pump.InterruptContext.awaitSignal` lets an
in-flight handler observe interruption or stop cooperatively.

The package requires the repository root `fuse` library by relative path and pins LeanIn to tag
`v0.34.2` (commit `10af664b9d93b25d63bb23b7f5d16472c01a5964`, which contains the `IoSource` and
blocking-pool primitives). The C shim is built by Lake as the `extern_lib fuse_device_shim` from
`c/fuse_device_shim.c` against the active `<linux/fuse.h>`, so its ioctl numbers, passthrough
flags, and ABI sizes — including `struct fuse_backing_map` and the `uint32_t` backing-close
argument — come from the header rather than hardcoded constants.

## Layout

| path | role |
| --- | --- |
| `LeanInFuseDevice.lean` | root module, importing every submodule below |
| `LeanInFuseDevice/Shim.lean` | lean bindings for the read-only and writable native mounts, stop descriptor, owned descriptor, header-derived ABI facts, and native passthrough argument buffers |
| `LeanInFuseDevice/Source.lean` | generic pollable-descriptor boundary and its production adapter over LeanIn `IoSource` |
| `LeanInFuseDevice/Backing.lean` | raw-fd `FUSE_DEV_IOC_BACKING_OPEN`/`CLOSE` wrappers, injected `Platform` (read-only and writable backing open), passthrough session configuration, and the per-node backing-id `Adapter` |
| `LeanInFuseDevice/FakeSource.lean` | `ScriptedSource`, the deterministic in-memory `Source` for unmounted checks |
| `LeanInFuseDevice/Pump.lean` | the FUSE session pump over separate fuse and stop sources, async `Handler`/adapters, blocking runner, cooperative interrupt context, extended request dispatch and negotiated SETXATTR decoding via `Config.sessionConfig`, zero-validity entry/attribute/`DirentPlus.entry`/`StatxOut` replies, and write-request routing |
| `LeanInFuseDevice/Passthrough.lean` | async mixed backing/virtual request handler over `Fuse.Mem` and the backing adapter, with optional blocking runner, read and writable `FOPEN_PASSTHROUGH` open replies, writable-backing interception, refusal taxonomy, extended-operation userspace dispatch, and statistics classifying extended mutations in `writeRequests` and extended read-side operations in `metadataRequests` |
| `LeanInFuseDevice/Device.lean` | shared-runtime session entry points (`MountOptions`, `runSourcesAsync`, `runDescriptorsAsync`, `runMountedAsync`) for read-only and writable mounts |
| `c/fuse_device_shim.c` | native read-only and writable mount/unmount, stop eventfd, descriptor and ioctl shim, header-derived passthrough ABI, `fuse_backing_map`/`uint32_t` argument buffers, and read-only and writable path open |
| `tests/ShimCheck.lean`, `tests/shim_abi.c` | focused package check (`leanin-fuse-device-check`) and its header fixture |
| `../../tests/device/` | shim, pump, and mounted read-only/writable smoke behavior contracts, check executables, and `run.sh` |
| `../../tests/passthrough/` | deterministic passthrough contract check and ABI fixture, mounted read-only and writable mixed-tree servers and runners (host and privileged VM), and the scope audit script |
| `../../tests/dynamic/` | deterministic dynamic contract checks, live mounted dynamic server and driver, blocker probe, and `README.md` describing dynamic snapshots, scope model, invalidation/staleness policy, and check commands/counts |
| `../../tests/writable-mounted/` | mounted writable production-composition suite over the writable example, with host and privileged NixOS VM evidence |
| `../../tests/extended-mounted/` | mounted extended-operation suite over the writable-projection and mixed passthrough trees, with host blocker evidence, privileged NixOS VM evidence, behavior contracts XM1–XM11, and a static/runtime scope audit |

## Public API

All modules live under `LeanInFuseDevice`:

- **`Shim`** — `mountTool` (`"fusermount3"`), `mountToolVersion`, `mount`, `unmount`, and the
  typed `Error` (`invalidArgument`, `system`, `helperUnavailable`, `helperFailed`, `protocol`).
  `mount` opens a read-only mount through `fusermount3`'s `_FUSE_COMMFD` socketpair and
  `SCM_RIGHTS` descriptor handshake with `ro,nosuid,nodev,fsname=<fsname>`; `mountWritable` uses
  the same handshake and validation with `rw,nosuid,nodev,fsname=<fsname>`. Both return a `Mounted`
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
  read-only and `openWritable` opens a path read-write, both with `FD_CLOEXEC`, returning a raw
  descriptor or typed errno; `closeFd` closes a raw descriptor.
- **`Source`** — the descriptor boundary the pump is written against: `waitReadyWithdrawable`,
  one-shot `read`, one `write`, idempotent `close`, `isClosed`, `rawFd?`, plus `Source.ioctl`.
  `Source.startWait` packages a withdrawable readiness wait as a `PendingWait` (`await`,
  `withdraw`), with a first-wins settle so a withdrawn wait never invokes its callback and a
  completed wait delivers once. `adoptIoSource`/`registerIoSource` (aliases `Source.adoptFd`/
  `Source.registerFd`) build a `Source` over LeanIn's `IoSource` on the calling computation's
  carrier loop. `adoptFuseSource`/`registerFuseSource` pair the primary registration (readiness,
  reads, `isClosed`, `rawFd?`) with an owned close-on-exec duplicate registration used for the
  single ordered writer, because one `IoSource` carries at most one outstanding wait, read, or
  write. `SourceFailure` distinguishes `closed`, `busy`, `invalidArgument`, `io (message)`, and
  `ioErrno (errno : Int32) (message)`; `ofIOError` classifies the terminal libuv status report in
  a LeanIn `IoSource` OS-failure message as `ioErrno` (leaving any other error as `io`),
  `describe` renders the message, and `enoent?` is true only for `.ioErrno 2 _` (libuv `ENOENT`),
  never by inspecting `.io` text.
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
  encodes a signed model logical id into its unsigned platform key. The injected `Platform`
  opens read-only entries read-only (for example with `Shim.openReadOnly`) and writable entries
  read-write (for example with `Shim.openWritable`). `Adapter` (`new`, `abi`,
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
  the pump's runtime, except a write-intent `OPEN` on a freshly resolved writable backing entry:
  that is intercepted before Mem, where `O_TRUNC` replies `EROFS`, a write-policy denial replies
  the policy errno, and a grant binds the node and allocates a passthrough handle before
  registration; a refused open leaves state unchanged and makes no platform call. A successful
  `OPEN` whose newly allocated Mem handle carries a `passthrough` payload registers that handle
  with the adapter (which refuses before any file open or ioctl unless passthrough was negotiated)
  and rewrites the reply to `openFlags = FOPEN_PASSTHROUGH` with the kernel backing id as
  `backingId`; a registration failure removes the allocated Mem handle (the monotonic handle
  counter is not rolled back), records the failure, and replies with the mapped errno while
  leaving no adapter entry or descriptor behind. Non-writable backing opens, virtual opens, and
  directory opens keep the Mem path; virtual and denied opens keep the Mem reply unchanged, and
  virtual opens reply `openFlags = 0` and `backingId = 0`. Writable virtual writes and namespace
  mutations (`WRITE`, `SETATTR`, `CREATE`, `MKDIR`, `UNLINK`, `RMDIR`, `RENAME`, `RENAME2`,
  `FLUSH`, `FSYNC`) pass through to `Fuse.Mem` on the userspace path. `RELEASE` removes the Mem
  handle and then releases the adapter mapping, closing the kernel backing id when the node's last
  handle releases, and replies with a mapped error when that close fails while leaving the mapping
  and entry removed. Metadata, directory, and virtual read requests pass through unchanged, and
  extended requests dispatch through `Fuse.Mem` in userspace in both read-only and writable
  modes; a backing `READ` keeps the Mem `ENOSYS` refusal and is counted rather than served in
  userspace.
  `errnoToFuse` maps `1` to `.perm`, `2` to `.noent`, `21` to `.isdir`, `22` to `.inval`, `95` to
  `.notsupp`, and every other errno to `.io`; `protocolPassthroughEnabled` applies the
  negotiated-passthrough predicate to a `Pump.ProtocolVersion`; `Stats` counts `opensBacking`
  (including writable backing opens), `opensBackingWritable`, `opensVirtual`, `readsBacking`,
  `readsVirtual`, `writeRequests`, `userspaceWrites`, `backingWriteRefusals`, `metadataRequests`,
  `releases`, `deniedOpens`, `registerFailures`, `releaseFailures`, and the most recent error.
  `writeRequests` classifies write-category requests, including extended mutations `SYMLINK`,
  `LINK`, `MKNOD`, `SETXATTR`, `REMOVEXATTR`, `FSYNCDIR`, `FALLOCATE`, and `COPY_FILE_RANGE`;
  `metadataRequests` classifies the other read-side requests, including `READLINK`, `GETXATTR`,
  `LISTXATTR`, `READDIRPLUS`, `LSEEK`, and `STATX` alongside directory operations and no-reply
  forgets.
- **`Pump`** — `Config` (`maxInFlight` and `maxQueuedReplies`, both default `16` and required
  positive, plus `sessionConfig : Fuse.Session.Config := {}` handed to `Fuse.Session.init`, where a
  caller advertises negotiation flags such as `Fuse.setxattrExt`), `new`,
  `runAsync` (the only run entry; it runs on the caller's LeanIn runtime and creates no
  executor, carrier, or runtime stop), `snapshot`, `Error`, `Snapshot`, `Handler` (`handle` and
  `forget`),
  `InterruptContext` (`interrupted`, `signal`), `Hooks` (`onShutdown` once after drain and source
  close; `onNegotiated` on the negotiated `ProtocolVersion`; `onFuseSource` once after
  configuration validation and before the pump loop starts, receiving the live fuse `Source`;
  `onBeforeClose` once after drain and reply flush and before either source closes; `onPump` once
  after configuration validation and `onFuseSource`, receiving the live pump handle for dynamic
  refresh wiring), `ProtocolVersion` (`major`, `minor`, plus the negotiated `flags`, `flags2`, and
  `maxStackDepth` from the `INIT` reply, also exposed as `Snapshot.negotiatedProtocol`),
  `readBufferSizeFor`, `memHandler`/`newMemHandler` over `Fuse.Mem`, `emitInvalidations` (validates
  through the session and enqueues accepted complete unique-0 frames into the bounded ordered
  reply queue in input order, returning `LeanInFuse.Dynamic.EmissionSummary` with typed
  suppressions), and `toSink` (views the pump as a `LeanInFuse.Dynamic.Sink`). Entry and attribute
  replies are encoded with zero entry and attribute validity (`Fuse.Session.zeroValidityPolicy`),
  including the embedded `DirentPlus.entry` and `StatxOut` validity fields, while preserving every
  other field. Request decoding uses `Fuse.Op.decodeRequest` with the session's
  `negotiatedFlags` (`Fuse.Session.State.negotiatedFlags`), selecting the 16-byte extended
  SETXATTR layout when `Fuse.setxattrExt` was negotiated and the 8-byte compatibility layout
  otherwise. Every extended operation dispatches through the same async handler path as core
  requests. Shutdown drains admitted emitters and flushes their queued
  frames before closing both sources once; post-close emissions are suppressed as `unavailable`
  and write nothing. An invalid configuration is refused with
  `Error.invalidConfig` before any source operation. Each cycle races separate fuse and stop
  readiness waits, withdraws the losing wait, and issues one read for exactly one complete FUSE
  request frame; the read buffer is at least `max(8192, minReadBuffer)` and, after `INIT`, at
  least `maxWrite + Fuse.inHeaderSize + 4096`, capped at `IoSource.maxReadSize` (4 MiB). Each
  dispatched request runs as its own LeanIn task, replies are correlated by the requesting
  `unique`, and each reply is written as one complete concatenated frame; a short accepted count
  aborts with `Error.shortWrite` and no retry or remainder. A write failure of a valid kernel
  notification frame (unique `0`, accepted by `Fuse.decodeNotification`) that is classified as
  libuv `ENOENT` (errno `2` through `SourceFailure.enoent?`) is a benign suppression: only that
  head frame is dropped, its capacity permit is released, `Pump.Snapshot.abort` stays unset, and
  the writer continues with later queued replies and notifications in FIFO order. Every other
  write failure remains fatal and aborts the connection with later queued frames dropped: a
  non-notification reply even with `ENOENT`, a notification failure with any other errno or an
  unclassified `.io` failure, a short or over-accepted write, malformed or non-notification
  framing, and protocol errors. `LeanInFuse.Adapter`'s ordered writer applies the same
  notification-`ENOENT` suppression in its transport-neutral path. A matched `INTERRUPT` marks the
  target context with no extra reply, while an absent or settled target is answered `EAGAIN` by
  the session. Stop, EOF, `DESTROY`, read/protocol error, or write failure drains pending work, flushes
  the complete reply queue, runs `onBeforeClose`, closes both sources once, and runs the shutdown
  hook once; a hook failure is recorded as `Error.cleanupFailed` when no earlier failure exists.
  `runAsync`, `snapshot`, `Error` (including `startupFailed` for a failing `onStart`, and
  `mountFailed` for a mount failure returned by `Device.runMountedAsync`), `Snapshot`, `Handler` (`handle : Fuse.Request → InterruptContext →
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
  the driving LeanIn runtime; the caller creates and drives the executor, and the pump constructs
  no executor or carrier and never stops the runtime. Each cycle races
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
  failure is recorded as `Error.cleanupFailed` when no earlier failure exists (a startup
  failure is not overwritten). The pump routes write requests through the same async handler and
  ordered reply writer; each request, including write and namespace operations, runs as its own
  LeanIn task with bounded in-flight admission and cooperative interrupt/stop propagation.
- **`Device`** — `LiveDevice` (`fuse`, `stop`, `rawFd?`, `ioctl`), `MountOptions`
  (`mountpoint`, `fsname := "leanin-fuse"`, `writable := false`), `runSourcesAsync`,
  `runDescriptorsAsync`, and `runMountedAsync`. Every entry returns
  `LeanIn.Task.Async (Except Pump.Error Unit)` on the caller's LeanIn runtime, validates the
  configuration before touching any descriptor, mount, source, or hook, and creates no executor,
  carrier, carrier loop, or runtime `Io.stop`; descriptors are adopted or registered on the
  calling carrier. `runMountedAsync` selects `Shim.mount` or `Shim.mountWritable` from
  `MountOptions.writable` (passing `MountOptions.fsname`); a mount failure returns typed
  `Pump.Error.mountFailed` with the shim detail after closing the borrowed stop descriptor once,
  with no unmount and no hooks. If the mounted or stop descriptor is already closed or source
  registration fails after the mount, it runs the stop-close and `Shim.unmount` cleanup once and
  returns typed `Pump.Error.invalidDescriptor` with no pump and no hooks. After a successful mount
  it registers the mount's fuse descriptor and the separate stop descriptor on the calling
  carrier; after the pump drains, flushes replies,
  and runs `Hooks.onBeforeClose` while the fuse source is still live, the pump closes both sources
  once, then the shutdown step closes the stop descriptor and unmounts through `Shim.unmount`
  once, then runs any additional `Hooks.onShutdown`. Read-only and writable mounts use the same
  `runMountedAsync` drain/unmount path.

## Scope

The package serves read-only and writable `Fuse.Mem` filesystems through the mounted smokes and
unmounted checks and provides the kernel passthrough backing path:

- **Backing registration and writable mounts.** `LeanInFuseDevice.Backing` wraps the header-derived
  `FUSE_DEV_IOC_BACKING_OPEN` and `FUSE_DEV_IOC_BACKING_CLOSE` requests over the raw-fd
  `Source.ioctl` hook (`OwnedFd.ioctl` fallback), builds and frees native `struct fuse_backing_map`
  and `uint32_t` argument buffers through the C shim, keys one reference-counted kernel backing id
  per FUSE node, and cleans up ids on release and unmount. `Backing.passthroughSessionConfig`
  offers `FUSE_INIT_EXT`, the `FUSE_PASSTHROUGH` `flags2` bit, and `maxStackDepth = 1` without
  `FUSE_WRITEBACK_CACHE`, and the adapter refuses registration unless the negotiated `INIT` fields
  enable passthrough. `Shim.mountWritable` mounts a writable tree through `fusermount3` with
  `rw,nosuid,nodev,fsname=<fsname>`; the platform opens read-only entries read-only and writable
  entries read-write (`Shim.openReadOnly`/`Shim.openWritable`), so a write-intent open of a
  writable backing entry registers a writable kernel backing descriptor. On an unprivileged host
  that registration reports the exact `EPERM` blocker and the server continues serving userspace
  writes.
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
  userspace (never served by the handler). A write-intent `OPEN` on a writable backing entry is
  intercepted for write authorization (`O_TRUNC` and policy refusals make no platform call), and a
  granted open allocates a handle, registers the kernel backing id, and replies
  `FOPEN_PASSTHROUGH`. Writable virtual writes and namespace mutations remain on the userspace
  `Fuse.Mem` path, and the extended operations (`SYMLINK`, `LINK`, `MKNOD`, `SETXATTR`,
  `REMOVEXATTR`, `FSYNCDIR`, `FALLOCATE`, `COPY_FILE_RANGE`, `READLINK`, `GETXATTR`, `LISTXATTR`,
  `READDIRPLUS`, `LSEEK`, `STATX`) are served through the userspace `Fuse.Mem` path in both
  read-only and writable modes. `writeRequests` counts write-category requests including `SYMLINK`,
  `LINK`, `MKNOD`, `SETXATTR`, `REMOVEXATTR`, `FSYNCDIR`, `FALLOCATE`, and `COPY_FILE_RANGE`;
  `metadataRequests` counts read-side requests including `READLINK`, `GETXATTR`, `LISTXATTR`,
  `READDIRPLUS`, `LSEEK`, and `STATX`.
- **Mounted servers and runners.** `tests/passthrough/MountedPassthrough.lean` and its runner serve
  a read-only mixed tree (`backing.txt` bound to a host file, `virtual.txt` from `Fuse.Mem`,
  directory `sub`) and report `READY` with the mount tool, its version, the negotiated protocol,
  `flags2`, `maxStackDepth`, `passthrough=negotiated`, and mountpoint; the runner checks exact
  backing and virtual bytes, `readsBacking = 0`, virtual reads, metadata requests, releases,
  closed registrations, and a clean unmount. Its writable mode (`--writable`) serves a writable
  mixed tree with a writable backing entry and virtual files through the same handler: in the
  privileged NixOS QEMU guest root a write-intent open registers a writable kernel backing
  descriptor and kernel-mapped writes change the host-visible backing file bytes exactly, while
  the unprivileged host reports the exact `BLOCKED phase=backing-open errno=1` line and continues
  serving virtual writes. `tests/device/MountedSmoke.lean` creates its own
  `LeanIn.Sched.Executor` and drives `Device.runMountedAsync` with `Device.MountOptions`
  (read-only or writable, `fsname`) on the caller thread through
  `LeanIn.Runtime.runCarriersWait` with 3 carriers (no `LeanIn.Runtime.Io.stop`), so the explicit
  multi-carrier runtime exercises the cross-carrier `IoSource` owner wake on real `/dev/fuse`.
  `tests/passthrough/MountedPassthrough.lean` and the other mounted servers create their own
  `LeanIn.Sched.Executor`, drive `Device.runMountedAsync` with `Device.MountOptions` on one
  caller-owned carrier loop (`LeanIn.Runtime.withCarrierLoop`/`runOn`), and stop the runtime only
  at teardown (`LeanIn.Runtime.Io.stop`). The mounted smokes in
  `tests/device/mounted-smoke.sh --writable` cover writable `Fuse.Mem` create, overwrite, append,
  truncate, fsync, mkdir, rename, unlink, rmdir, concurrent writers, and clean unmount; SMOKE12
  and SMOKE13 cover the mounted extended operations in read-only and writable modes, and SMOKE14
  covers the explicit caller-owned multi-carrier runtime (`LeanIn.Runtime.runCarriersWait`) on
  both mounted smoke runs.
  `tests/extended-mounted/` is the mounted extended-operation suite over the
  writable-projection and mixed passthrough trees, with host blocker and privileged NixOS QEMU
  guest-root runs (XM1–XM11 behavior contracts), keeping the host backing bytes unchanged and
  continuing userspace extended operations on the unprivileged blocked path. The mounted
  passthrough server passes a handler-owned `Pump.BlockingRunner`
  to `Passthrough.handlerWithStats` so adapter open, ioctl, and release run on the blocking pool
  and shuts it down at teardown. `tests/passthrough/` also holds the deterministic contract check,
  its independent header fixture, and the scope audit script.
- **Dynamic refresh and invalidation.** `LeanInFuse.Dynamic` is not in this package; this package
  consumes `LeanInFuse.Dynamic` from `packages/leanin-fuse`. `Pump.Hooks.onPump` hands the live
  pump to a server that wires a `LeanInFuse.Dynamic.Refresher` over `Pump.toSink`. Each refresh
  installs a new per-scope provider snapshot through `Fuse.Mem`, derives the deterministic entry-
  then-inode invalidation list from old/new bindings, and emits validated unique-0 notification
  frames through the pump's complete-frame ordered write path when the session is initialized
  with negotiated protocol minor at least `12`; uninitialized/destroyed sessions, negotiated
  minors below `12`, and invalid requests are reported as typed suppressions rather than written.
  Every entry/attribute reply carries zero validity, so kernel caching is bounded even when a
  notification is unsupported, suppressed, or lost. The mounted dynamic server in
  `tests/dynamic/DynamicMounted/` exercises this path over a live mount without remount: added,
  changed, and removed paths, pinned open handles and directory streams, metadata versioning and
  per-scope retention, generation-checked cache fills, concurrent readers, notification emission,
  and clean shutdown/unmount. `tests/dynamic/README.md` is the reference for the dynamic snapshot
  provider, per-mount scope model, invalidation/staleness policy, node-id/open-handle semantics,
  the integration patterns for a dynamic cached projection, and exact check commands/counts. The
  application-shaped composition over `Pump.Hooks.onPump`/`Pump.toSink` and
  `LeanInFuse.Dynamic.StateCell.ofMutex` lives in `../../examples/dynamic-projection/`, with its
  deterministic check and audit in `../../tests/dynamic-example/`
  (`tests/dynamic-example/run.sh`, 577 cases plus 7 audit checks).

- **Host blocker semantics.** `FUSE_DEV_IOC_BACKING_OPEN` and `FUSE_DEV_IOC_BACKING_CLOSE`
  require `CAP_SYS_ADMIN` in the initial user namespace. An unprivileged host or user namespace
  therefore reports the exact `BLOCKED phase=backing-open errno=1 detail=...` line and exits
  nonzero without faking mounted success, while the deterministic checks stay green. On writable
  paths the same blocker is reported for a writable backing open, the host backing file bytes
  remain unchanged, and userspace writes and namespace mutations continue in the same mount. A
  privileged environment holding initial-namespace `CAP_SYS_ADMIN` mounts and serves the mixed
  tree with backing reads handled in the kernel (`readsBacking = 0`) and virtual files and
  metadata dispatched through `Fuse.Mem`; the writable mixed tree registers a writable backing
  descriptor and kernel-mapped writes change the host-visible backing bytes exactly. The mounted
  end-to-end suites `tests/mounted/`, `tests/writable-mounted/`, and `tests/extended-mounted/`
  verify these paths in a NixOS QEMU VM running as guest root; unprivileged hosts report the exact
  `EPERM` blocker without masking it. Extended operations remain served by the userspace handlers
  even when backing registration is blocked.

The user-scoped cached-projection compositions live in `examples/cached-projection` (read-only),
`examples/dynamic-projection` (dynamic refresh), and `examples/writable-projection` (writable); no
cache backend is part of this package.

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
check (`leanin-fuse-shim-contract-check`, 101 cases), the pump contract check
(`leanin-fuse-pump-contract-check`, 811 cases across groups PUMP1–PUMP27: PUMP23 has 14 cases
for benign notification-`ENOENT` suppression, PUMP24 has 39 for fatal write regressions, PUMP25
covers zero-validity READDIRPLUS/STATX replies, PUMP26 covers extended request dispatch with
bounded admission, interrupt, and drain, and PUMP27 covers the shared-runtime `Device` async
entries `runSourcesAsync`, `runDescriptorsAsync`, and `runMountedAsync`, `MountOptions`, and
`mountFailed` on caller-owned runtimes with `Pump.runAsync` as the only pump run entry), the
read-only mounted smoke (`leanin-fuse-mounted-smoke` driven by `tests/device/mounted-smoke.sh`),
and the writable mounted smoke (`mounted-smoke.sh --writable`, which covers create, overwrite,
append, truncate, fsync, mkdir, rename, unlink, rmdir, concurrent writers, and clean unmount).
Each step prints `ok <step>` or `FAIL <step>`, and the runner exits nonzero if any step fails. If
`lake` is not on `PATH`, `run.sh` re-executes itself through `nix develop "path:<root>"`.
`--deterministic-only` runs the build and three unmounted check steps and prints explicit skip
lines for both mounted smokes instead of reporting a mounted pass.

The passthrough runner builds the package and runs the deterministic passthrough contract check
and the mounted mixed-tree passthrough check:

```sh
nix develop "path:$PWD" -c tests/passthrough/run.sh
nix develop "path:$PWD" -c tests/passthrough/run.sh --deterministic-only
nix develop "path:$PWD" -c tests/passthrough/run.sh --mounted-only
nix develop "path:$PWD" -c tests/passthrough/run.sh --writable-only
nix develop "path:$PWD" -c tests/passthrough/run.sh --vm-only
```

The default runs the deterministic contract check, the mounted read-only host check, the mounted
writable host check, and the privileged writable VM harness, and exits nonzero if any step fails,
including the exact mounted blocker on a host that refuses backing registration.
`--deterministic-only` runs the contract check (1706 cases across PASS1–PASS4, PASS8–PASS16,
PASS23–PASS25: PASS23 has 18 cases, PASS24 has 32, and PASS25 covers passthrough statistics and
mixed-tree extended-operation behavior) and prints explicit skip lines for the mounted checks;
`--mounted-only` runs only the mounted read-only host step; `--writable-only` runs only the mounted
writable host step; `--vm-only` runs only the privileged writable VM harness. Like the device
runner, `run.sh` re-executes itself through `nix develop "path:<root>"` when `lake` is not on
`PATH`.

`tests/passthrough/mounted-passthrough.sh` starts `leanin-fuse-mounted-passthrough` over a
temporary mountpoint and host backing file, waits for the machine-readable `READY` report line,
checks the client-visible tree (`ls`, metadata, exact-byte `cat` of the virtual and backing files,
read-only write refusal in the read-only mode), stops the server, asserts the `STATS` and `DONE`
lines, and verifies the mountpoint is no longer listed in `/proc/self/mountinfo`; its cleanup trap
unmounts on every exit path. With `--writable` it serves the writable mixed tree, checks that an
unprivileged host reports the exact blocker while continuing virtual userspace writes, and in a
privileged environment verifies kernel-mapped writes change the host-visible backing file bytes.
When the caller is not root or lacks `CAP_SYS_ADMIN`, it re-executes the run inside
`unshare -Urm`. A host that refuses `FUSE_DEV_IOC_BACKING_OPEN` with `EPERM` reports the exact
`BLOCKED phase=backing-open errno=1 detail=...` line from the report and exits nonzero without
claiming mounted success (the writable host run checks the blocker and continuation);
`tests/passthrough/mounted-write-passthrough-vm.sh` runs the privileged writable VM harness in a
NixOS QEMU guest root, and a privileged environment with initial-namespace `CAP_SYS_ADMIN` mounts,
serves the mixed tree, and exits `0` with `READY`, `STATS`, and `DONE` reporting
`readsBacking=0` and the clean unmount.

`tests/passthrough/PassthroughScopeCheck.sh` is a deterministic host-only scope and absence audit
for the combined tree against the integration base `6f29202a51a36c50854e838c79f494f60e66fe84`, run
from the worktree root (`bash tests/passthrough/PassthroughScopeCheck.sh`). It verifies that
changed paths stay inside the permitted change prefixes relative to the audit base (including
`tests/passthrough/`, the package device writable-path files, the writable example, the writable
test suites, the integration runner, and the documentation surfaces), that no out-of-scope path
differs from base, that `passthrough_abi.c` remains byte-identical to base and
`passthrough.contract.md` keeps its scenario headings, that README changes stay inside allowed
README paths (with positive and negative controls), and that the scanned files contain no
forbidden thread primitives, Bridge/control-executor/second-executor tokens, proof holes,
container dependencies, or process vocabulary; it also checks
`tests/passthrough/MountedPassthrough.lean` for the explicit server runtime
(`LeanIn.Sched.Executor.new`), `Device.runMountedAsync`, and `MountOptions`, and for the absence of
the removed `Device.runMounted` call.

The dynamic runner builds `leanin-fuse`, `leanin-fuse-device`, and the nested `tests/dynamic`
mounted package, runs the deterministic dynamic contract check, and runs the live mounted dynamic
driver:

```sh
nix develop "path:$PWD" -c bash tests/dynamic/run.sh
nix develop "path:$PWD" -c bash tests/dynamic/BlockerCheck.sh   # after run.sh built the server
nix develop "path:$PWD" -c bash tests/dynamic-example/run.sh    # dynamic example: 577 cases + 7 audit checks
```

`tests/dynamic/run.sh` runs, in order: the three package builds, the deterministic
`leanin-fuse-dynamic-contract-check` (150 cases across groups `DYNS1`–`DYNS14`), and the live
mounted driver (which reports `READY`/`DONE`, exact bytes, refresh generation and invalidations,
pinned handles, metadata versioning, cache checks, concurrent listings, and clean unmount). The
five independent slice contract executables and their exact counts (72, 73, 13, 89, and 18 cases
for 265 total) are documented in `tests/dynamic/README.md`, along with the deterministic vs live
split and blocker semantics. Like the other runners, `run.sh` re-executes itself through
`nix develop` when `lake` is absent and self-wraps in `unshare -Urm` for unprivileged callers;
a refusal prints an exact `BLOCKED` line and exits nonzero rather than masking a mount failure.
`tests/dynamic-example/run.sh` builds `examples/dynamic-projection`, runs its deterministic but
unmounted `dynamic-projection-check` (groups DP1–DP8, 577 cases) with a temporary
`DYNAMIC_PROJECTION_CACHE_ROOT`, runs the read-only audit (A1–A7), and cleans up on every exit
path.

The behavior contracts live with their checks:

- `../../tests/device/shim.contract.md` — header-derived ABI agreement against a C fixture
  compiled from the active `<linux/fuse.h>`, stop descriptor lifecycle, raw-fd/ioctl hook error
  typing, mount tool identity/version and mount refusal paths, and the absence of thread or
  foreign-thread mechanisms in the shim source.
- `../../tests/device/pump.contract.md` — invalid-config refusal, one-request read sizing and
  `INIT` negotiation, complete reply per write and short-write abort, separate fuse/stop readiness
  with losing-wait withdrawal, bounded in-flight work, per-request tasks and reply correlation,
  interrupt handling, shutdown drain, the production `IoSource` bridge over real
  pipe/socketpair/eventfd descriptors without a mount, async handlers and blocking-runner
  adapters, `Pump.Hooks.onStart` startup lifecycle, write-request routing, zero-validity
  READDIRPLUS/STATX replies (PUMP25), extended request dispatch through `Pump.Handler` and
  `Pump.newMemHandler` (PUMP26), shared-runtime `Device` entries and
  `MountOptions`/`mountFailed` (PUMP27), notification-`ENOENT`
  suppression continuing later frames (PUMP23, 14 cases), and fatal write regressions dropping
  later queued frames (PUMP24, 39 cases).
- `../../tests/device/mounted-smoke.contract.md` — the live read-only and writable mounts through
  `/dev/fuse`, their `READY`/`DONE` report lines (mount tool `fusermount3`, its version, the
  negotiated FUSE protocol version, mountpoint, `mode=writable` in writable mode, clean-unmount
  status), `ls` and exact-byte `cat` over the `Fuse.Mem` trees, twelve concurrent readers,
  read-only write refusal, writable create/overwrite/append/truncate/fsync and namespace
  mutations (`mkdir`, `rename`, `unlink`, `rmdir`), eight concurrent writers, SIGTERM stop and
  clean unmount, the runner integration, the mounted extended-operation smokes SMOKE12 and
  SMOKE13, and the explicit caller-owned multi-carrier mounted runtime (SMOKE14).
- `../../tests/extended-mounted/extended-mounted.contract.md` — scenarios XM1–XM11 over the
  mounted extended-operation suite's host blocker, privileged VM, report, contract, and scope
  boundaries.
- `../../tests/passthrough/passthrough.contract.md` — scenarios PASS1–PASS4, PASS8–PASS16, and
  PASS23–PASS25
  over the passthrough surfaces: header-derived passthrough constants and raw-fd ioctl wrappers
  against an independent `<linux/fuse.h>` fixture (`tests/passthrough/passthrough_abi.c`),
  passthrough session configuration and `INIT` negotiation propagation, backing-id
  open/reuse/release/reopen lifecycle, adapter errors/rollback/`closeAll`/negotiation gating,
  mixed handler replies over `Fuse.Mem` (backing `FOPEN_PASSTHROUGH` with kernel id, virtual plain
  open, metadata and virtual read pass-through, backing read `ENOSYS`, rollback, release failure,
  statistics), the mounted mixed-tree passthrough run with exact bytes and `readsBacking = 0`, the
  exact unprivileged-host `BLOCKED phase=backing-open errno=1` path with deterministic checks
  green, the scope audit, transition write path and statistics (PASS10–PASS16), extended-operation
  statistics and mixed-tree behavior (PASS25), adapter
  notification-`ENOENT` suppression continuing later frames (PASS23, 18 cases), and fatal adapter
  write regressions dropping later queued frames (PASS24, 32 cases).
  `tests/passthrough/PassthroughContractCheck.lean` is the deterministic executable for these
  groups (1706 cases) with no mount, clock, sleep, timeout, or network dependence; the mounted
  server and runners live beside it.
- `../../tests/dynamic/adapter.contract.md` — DYNAD1–DYNAD10 behavioral scenarios for dynamic
  state-cell refresh, invalidation derivation, generation-checked fills, blocking-pool refresher,
  adapter/pump emission and suppressions, zero-validity replies, shutdown, and pinned directory
  handles.
- `../../tests/dynamic/pump.contract.md` — DYNPUMP1–DYNPUMP6 behavioral scenarios for `onPump`,
  pump emission through `Source.write`, zero-validity replies, active-emitter shutdown, and
  end-to-end refresh through `Pump.toSink`.
- `../../tests/dynamic/mounted.contract.md` — DYNMNT1–DYNMNT8 behavioral scenarios for the live
  mounted dynamic server, blocker lines, refresh without remount, open-handle pinning, metadata
  versioning, cache fills, concurrent listings, and notification emission.

The mounted smokes need `/dev/fuse` and `fusermount3`. `mounted-smoke.sh` re-executes the mount,
clients, and server inside `unshare -Urm` when the caller is not root or lacks `CAP_SYS_ADMIN`;
if mounting is still refused it reports the exact blocker (`BLOCKED phase=mount ...`) and exits
nonzero rather than claiming a mounted run. On a successful run the server reports one
machine-readable `READY` line and, after SIGTERM, a `DONE` line with `status=ok` and
`cleanUnmount=ok`; the protocol field is the version negotiated in the kernel `INIT` reply (the
Linux 6.18 `<linux/fuse.h>` carries kernel protocol `7.45`). The writable smoke uses
`Shim.mountWritable` and reports `mode=writable` in `READY`; both modes unmount through
`fusermount3` on every exit path and check that the mountpoint is no longer listed in
`/proc/self/mountinfo`.

The mounted passthrough checks need `/dev/fuse`, `fusermount3`, and initial-namespace
`CAP_SYS_ADMIN` for `FUSE_DEV_IOC_BACKING_OPEN`/`CLOSE`. On an unprivileged host the runner wraps
itself in `unshare -Urm` and reports the exact `BLOCKED phase=backing-open errno=1 detail=...`
line; the read-only host check exits nonzero rather than claiming a mounted pass, while the
writable host check verifies the exact blocker, unchanged host backing bytes, and continued
userspace writes. The deterministic contract check runs without a mount. On a privileged
environment the server reports one `READY` line before serving, then `STATS` and `DONE` lines
with `status=ok`, `cleanUnmount=ok`, and `readsBacking=0`; the privileged writable VM harness
additionally verifies a writable backing open registers a kernel backing descriptor and
kernel-mapped writes produce the exact expected host-visible backing bytes, and the runner exits
`0` after confirming the mountpoint is no longer listed.

The mounted extended-operation suite in `tests/extended-mounted/` verifies the extended
operations over both mounted modes with the same privilege semantics, and its static/runtime
audit checks the combined extended-operation surfaces:

```sh
nix develop "path:$PWD" -c bash tests/extended-mounted/run.sh
nix develop "path:$PWD" -c bash tests/extended-mounted/scope_audit.sh
```
