# A FUSE driver for Lean — protocol core, model, and LeanIn adapter

Status: roadmap P1–P7 and dynamic-filesystem items N1–N4 landed and are tagged `v0.2.0`.
The dynamic-example delivery (E1–E2) added the dynamic cached-projection reference example and
its reader-facing integration guidance and shipped as `v0.3.0`. The notification-`ENOENT`
delivery (F1–F2) added benign libuv `ENOENT` suppression for valid FUSE notification writes in
the ordered writers and documented the refresh-concurrency and per-`UserScope` cache-root
guidance for `v0.3.1`. The write-support items U1 (LeanIn `v0.35.0` pin), G1 (easy library and
adapter gaps), A1 (async pump handler and single-runtime execution), W1–W5 (core write
protocol/session, writable pure provider and in-memory handler, adapter/device write path,
writable cached-projection example, and mounted writable verification), and D1 (documentation)
are landed. The extended-operations items X1 (protocol and session core), X2 (pure provider and
in-memory handler), X3 (adapter/device dispatch), X4 (writable-projection composition), X5
(mounted extended verification), and X7 (declarative alias-group helper) are landed with the X6
documentation refresh, and the combined tree pins every LeanIn-dependent package and test at
released tag `v0.35.0` (commit `919801f4aae2acb81992d727fce05d5dc84fe33e`).

The pure `Fuse` library provides wire/session codecs with read, core write, and extended
operations, the projection and provider model with symbolic links, hard links (`linkGroup`),
declarative alias groups (`setAliasGroup`), per-node xattrs, immutable per-scope dynamic
snapshots, writable virtual entries and namespaces, stable/retired node lifecycle, pinned handles
and directory streams, and the in-memory reference filesystem (`Fuse.Wire`, `Fuse.Op`,
`Fuse.Session`, `Fuse.Projection`, `Fuse.Provider`, `Fuse.Mem`); `packages/leanin-fuse` provides
the transport-neutral adapter with `Adapter.Config.sessionConfig`, fake device, and
`LeanInFuse.Dynamic` state cell/refresher/sink integration; `packages/leanin-fuse-device`
provides the native read-only/writable mount shim, async LeanIn `IoSource` pump with
`Pump.Config.sessionConfig`, extended-operation dispatch, dynamic invalidation emission and
zero-validity replies (`zeroValidityPolicy`), and kernel passthrough backing adapter for
read-intent and write-intent backing opens with extended `LeanInFuseDevice.Passthrough.Stats`
classification; `examples/cached-projection`, `examples/dynamic-projection`, and
`examples/writable-projection` are the read-only, dynamic-refresh, and writable consumer
reference compositions; `tests/mounted/` verifies the read-only unprivileged host blocker and
the privileged NixOS QEMU guest-root path; `tests/writable-mounted/` verifies the writable host
and privileged VM path, including kernel read and write passthrough; `tests/extended-mounted/`
verifies mounted extended operations (XM1–XM11) on the unprivileged host and the privileged VM
path; `tests/dynamic/` verifies deterministic dynamic contracts and the live mounted refresh path
(see `tests/dynamic/README.md`); `tests/dynamic-example/` verifies the dynamic example with 577
deterministic cases and 7 audit checks; and `tests/integration/run.sh` verifies the combined
tree with 38 integration cases (IN1–IN4) plus static pin and documentation/audit phases
(IN5–IN6). This note records what the Linux FUSE kernel interface requires, the pure model and
its verification, the LeanIn adapter shape, and the delivered roadmap.

Read and core write support: `WRITE` (overwrite, zero-filled extension, append), `SETATTR`
(size/truncate and timestamps), `CREATE`, `MKDIR`, `UNLINK`, `RMDIR`, `RENAME`, `RENAME2`,
`FLUSH`, `FSYNC`, write-intent `OPEN`, and write-mode kernel passthrough on writable backing
entries. Extended support: `LINK`, `SYMLINK`, `READLINK`, `MKNOD`, `FALLOCATE`,
`COPY_FILE_RANGE`, `SETXATTR`, `GETXATTR`, `LISTXATTR`, `REMOVEXATTR`, `FSYNCDIR`, `READDIRPLUS`,
`LSEEK`, and `STATX`, with `Fuse.setxattrExt` selecting the negotiated 16-byte SETXATTR layout
against the 8-byte compatibility layout (`Fuse.Op.decodeRequest` takes `negotiatedFlags`, and
`Fuse.Session.State.negotiatedFlags` records the negotiated `INIT` flags). The remaining
out-of-scope operations — `TMPFILE`, file locks (`GETLK`/`SETLK`/`SETLKW`), `IOCTL`/`POLL`,
`SYNCFS`, and setup/removemapping — decode as unknown opcodes and the session answers them
`ENOSYS`; a backing entry's userspace `READ` is also refused with `ENOSYS` where kernel backing is
not registered. Writeback cache is not implemented or negotiated. Kernel backing passthrough
(read and write) requires initial-namespace `CAP_SYS_ADMIN`; unprivileged hosts report the exact
`EPERM` blocker and serve userspace operations (including userspace writes, namespace mutations,
and extended operations).

End goal: a FUSE filesystem serving a user-scoped file cache, with dynamic permissions checked on
every open, over read-only and writable projections. One mount mixes backing files (which can use
kernel FUSE passthrough so reads and writes happen in-kernel), remapped or shadowed entries, and
synthetic virtual files generated from metadata (for example `.metadata.json`) that have no
corresponding file on disk. Each node has its own owner and permission attributes, and every
operation is handled as a LeanIn task while the root package remains FFI-free and backend-free.
The read-only cached projection was delivered by P1–P7; the follow-on write-support additions add
the core write operation surface across the pure model, adapter/device path, writable reference
composition, and mounted verification.

References measured against:

- LeanIn releases measured during exploration through `v0.29.2`; the delivered packages pin
  `v0.35.0` (commit `919801f4aae2acb81992d727fce05d5dc84fe33e`).
- Linux kernel header `linux/fuse.h` from version 6.18: `FUSE_KERNEL_VERSION 7`,
  `FUSE_KERNEL_MINOR_VERSION 45`, opcodes 1–53, and `FUSE_MIN_READ_BUFFER 8192`.
- A Linux 6.18.68 development host with `/dev/fuse` present and openable, `fusermount3` 3.18.2,
  unprivileged user namespaces enabled, and no `CAP_SYS_ADMIN`, so an unprivileged mount needs
  `fusermount3` (or a user namespace) rather than raw `mount(2)`.
- The locked nixpkgs input carries `libfuse3` and `fuse3` headers; the dev shell also carries
  `linuxHeaders` for `<linux/fuse.h>`.

## 1. Verdict

A pure FUSE protocol core and in-memory model are tractable Lean engineering, and LeanIn's task
model fits the request side: FUSE is a request/response protocol where each request has a
`unique` identifier, replies need not be ordered, `FORGET` has no reply, and file operations
naturally become concurrent tasks that await backing-store work.

The hard parts are not the task model:

1. **Device integration.** LeanIn `v0.35.0` provides generic `IoSource` support:
   carrier-loop readiness, one-shot read/write over `ByteArray`, exact-ticket
   withdrawal, close safety, and a `rawFd?` accessor. A FUSE adapter can therefore own one
   `IoSource` for `/dev/fuse` and one for the stop descriptor without dedicated reader/writer
   threads. Mount/open/`fusermount3`/`SCM_RIGHTS` and the passthrough ioctl remain in a small C
   shim; FUSE framing, interrupt semantics, and reply ordering remain in this repository.
1. **FUSE protocol breadth and kernel semantics.** The kernel ABI is fixed-layout binary
   structures; `INIT` capability negotiation, inode lookup refcounts, open handles, `READDIR`
   packing and offsets, `INTERRUPT` handling, and caching flags each need explicit treatment.
   A read-only in-memory slice is realistic first; a production-grade POSIX filesystem is much
   larger.

The pure model deliberately touches no backend and no device. `Fuse.Session`, the projection
provider model, and `Fuse.Mem` are checked through a fake kernel/transport that exchanges bytes.
All P1–P7 items and the dynamic-filesystem items N1–N4 have landed: the pure core (including
dynamic snapshots, node lifecycle, and invalidation framing), LeanIn adapter with
`LeanInFuse.Dynamic`, native device shim and `IoSource` pump with invalidation emission and
zero-validity staleness policy, kernel passthrough adapter, consumer reference composition,
mounted host/VM verification, dynamic deterministic/mounted verification, and the dynamic
reference example with its deterministic checks and audit. The v0.2.0 and v0.3.0 tags are cut;
the notification-`ENOENT` delivery (F1–F2) landed for v0.3.1; and the write-support additions
U1, G1, A1, W1–W5, and D1 have landed on the combined tree: the pure core with core write
operations, LeanIn adapter, native read-only/writable device shim and `IoSource` pump, kernel
passthrough backing adapter, read-only, dynamic, and writable consumer reference compositions,
and mounted read-only and writable host/VM verification.

## 2. What Linux FUSE requires

FUSE is one message-oriented character device, `/dev/fuse`. A read returns one complete request
(`fuse_in_header` plus opcode-specific body); a write returns one complete reply
(`fuse_out_header` plus payload, with a negative errno in `error` for failures). The kernel
correlates replies to requests by the `unique` field in the headers; reply order is not
significant.

Required protocol pieces:

- **Mounting.** Open `/dev/fuse` and mount the `fuse` filesystem. Unprivileged users normally go
  through `fusermount3` and its socketpair/SCM_RIGHTS descriptor handshake; `mount(2)` needs
  `CAP_SYS_ADMIN`. Unmounting must be explicit and must clean up on every exit path.
- **`INIT` handshake.** The kernel sends `FUSE_INIT` first. The reply negotiates the protocol
  minor version, `max_readahead`, `max_write`, `max_pages`, `max_background`,
  `congestion_threshold`, and the capability flags. A driver that advertises a capability
  (writeback cache, parallel dirops, readdirplus, async reads, POSIX locks) is claiming it
  implements the corresponding kernel behavior; start with a conservative flag set and a
  negotiated version the codec actually supports.
- **Request/reply framing.** `fuse_in_header` is fixed-size with `len`, `opcode`, `unique`,
  `nodeid`, `uid`, `gid`, `pid`, and padding. `fuse_out_header` is fixed-size with `len`,
  `error`, and `unique`. Every decoder decision must validate lengths before reading fields.
- **Operation subset.** Read-only goal: `INIT`, `LOOKUP`, `GETATTR`, `OPEN`, `READ`, `RELEASE`,
  `OPENDIR`, `READDIR`, `RELEASEDIR`, `FORGET`, `BATCH_FORGET`, `INTERRUPT`, `ACCESS`, `STATFS`,
  and `DESTROY`. `READ` is required for virtual files even when backing files use passthrough.
  The landed core write surface adds `WRITE`, `SETATTR` (size/truncate and timestamps), `CREATE`,
  `MKDIR`, `UNLINK`, `RMDIR`, `RENAME`, `RENAME2`, `FLUSH`, `FSYNC`, and write-intent `OPEN`.
  The extended surface adds `LINK`, `SYMLINK`, `READLINK`, `MKNOD`, `FALLOCATE`,
  `COPY_FILE_RANGE`, `SETXATTR`, `GETXATTR`, `LISTXATTR`, `REMOVEXATTR`, `FSYNCDIR`,
  `READDIRPLUS`, `LSEEK`, and `STATX`. `TMPFILE`, file locks (`GETLK`/`SETLK`/`SETLKW`),
  `IOCTL`/`POLL`, `SYNCFS`, and setup/removemapping remain out of scope; they decode as unknown
  opcodes and are answered `ENOSYS` at session level.
- **Names and inodes.** Node id `1` is the root. `LOOKUP` returns a `fuse_entry_out` with a node
  id, generation, validity times and `fuse_attr`; lookup counts are incremented and `FORGET` /
  `BATCH_FORGET` decrement them with **no reply**. Inode lifetime must not free a nodeid the
  kernel still holds a lookup reference to.
- **File and directory handles.** `OPEN`/`OPENDIR` return handles the kernel passes back on
  read/write/release; `READ`/`WRITE` carry offset and size; `WRITE` replies carry the number of
  bytes written. `READDIR` packs `fuse_dirent` records padded to 8-byte boundaries, each with
  `ino`, `off`, `namelen`, `type`, and the name bytes; the caller's buffer size bounds the reply
  and offsets are opaque cookies for resumption.
- **Attributes.** `fuse_attr` is fixed-layout: 64-bit `ino`, `size`, `blocks`, `atime`, `mtime`,
  `ctime`; nanoseconds, mode, link count, uid, gid, rdev, block size, and flags. Mode includes
  the file-type bits. Entry and attribute validity timeouts decide how long the kernel caches
  them.
- **Errors and interrupts.** Failures are negative Linux errno values in the reply header.
  `FUSE_INTERRUPT` names an earlier `unique`; if the request is no longer pending the driver
  replies `EAGAIN`, and cancellation semantics must not race the original reply.
- **Caching and feature flags.** Page cache, `FOPEN_DIRECT_IO`, writeback cache, atomic
  `O_TRUNC`, parallel dirops, and `FUSE_MAX_PAGES` change ordering and invalidation obligations.
  The first implementation should avoid writeback cache and keep attribute/entry timeouts short
  or zero; direct I/O is a reasonable simplifying choice while semantics are settled.

## 3. Pure model — no backend, no device

The root `fuse` package contains no `LeanIn`, no `Std.Async`, no `IO`, no clock, and no device
operations. Proposed modules:

- **`Fuse.Wire`** — explicit little-endian codecs for the supported kernel structures and
  headers, including the read, core write, and extended request/reply structs, with fixed offsets
  and total checked decoders. A short or malformed buffer returns a typed error rather than
  indexing unchecked. (Landed; `DecodeError.malformed` covers structurally invalid framing,
  `Fuse.setxattrExt` is the `FUSE_SETXATTR_EXT` init flag bit 29, and the kernel ABI fixture binds
  every added struct layout.)
- **`Fuse.Op`** — typed requests and replies for the supported operation subset, plus the
  negative-errno representation. Wire codecs translate between these values and `ByteArray`.
  (Landed; read, core write, and extended typed requests/replies, write-intent open flags, total
  checked `decodeRequest` with `negotiatedFlags` selecting the 16-byte extended or 8-byte
  compatibility SETXATTR layout with no fallback, canonical `encodeRequest`, and `encodeReply`;
  out-of-scope opcodes decode as unknown and are answered `ENOSYS` at session level.)
- **`Fuse.Session`** — pure protocol state machine. It starts uninitialized, negotiates `INIT`
  parameters once, tracks pending request ids for `INTERRUPT` and reply correlation, emits typed
  actions (dispatch an operation, encode a reply, close), handles `FORGET` with no reply, answers
  unknown opcodes with `ENOSYS`, and moves to destroyed after `DESTROY`. (Landed; `Fuse.Session`
  exports `Config`, `Phase`, `State`, `Action`, `StepResult`, `init`, `onMessage`, `onReply`, and
  state observations, records `State.negotiatedFlags` for request layout selection, and dispatches
  the read, core write, and extended operation subsets.)
- **Projection model** — mixed node kinds in one tree: directory, backing file (passthrough
  eligible), and virtual file (served by userspace `READ`; for example generated `.metadata.json`).
  Each node carries `uid`, `gid`, `mode`, timestamps, validity, and writability. Symbolic links
  carry `symlinkTarget`; hard links (`linkGroup`) share content, attributes, open policy, xattrs,
  and writability updates with `nlink` derived from effective members; `setAliasGroup`
  declaratively sets or replaces alias-group membership while rejecting directory members and
  retiring the shared node id when the last alias leaves. `OPEN` is the authorization and routing
  decision point: allow as passthrough, allow as a read-only snapshot or writable virtual handle,
  or deny. Read-only virtual handles pin a snapshot so `GETATTR` size and `READ` offsets agree;
  writable virtual handles see live content and record `O_APPEND` state. (Landed.)
- **`Fuse.Mem`** — pure in-memory reference filesystem and provider over explicit state: inode
  table, directory entries, backing and virtual nodes, file bytes, open handles, offsets, policy
  decisions, and lookup counts. It performs no real filesystem access. (Landed; writable virtual
  files and directories support `WRITE`, `SETATTR` truncate/timestamps, `CREATE`, `MKDIR`,
  `UNLINK`, `RMDIR`, `RENAME`, `RENAME2`, `FLUSH`, `FSYNC`, and the extended operations `LINK`,
  `SYMLINK`, `READLINK`, `MKNOD`, `FALLOCATE`, `COPY_FILE_RANGE`, xattrs (`SETXATTR`/`GETXATTR`/
  `LISTXATTR`/`REMOVEXATTR`), `FSYNCDIR`, `READDIRPLUS`, `LSEEK`, and `STATX`, with write-intent
  authorization and per-operation permission refusals; non-writable and backing entries refuse
  writes with `EROFS`.)
- **Fake kernel harness** — a deterministic driver that sends encoded requests into the session
  and asserts on the captured reply bytes. It drives `Session` plus `Mem` and the projection
  provider without `/dev/fuse` and without a mount. (Landed: `fuse-session-check`,
  `FuseProjectionCheck`, and `FuseMemCheck` under `tests/`, including the write-model scenarios.)

### ABI oracle

Byte-layout correctness cannot be established by encoding with Lean and decoding with the same
Lean codecs: that can agree on a wrong layout. The independent oracle is a C fixture compiled
against the pinned `<linux/fuse.h>` that prints `sizeof` and every field `offsetof` for each
supported structure, and emits request bytes for fixed field values. Lean codec constants and
decoded values are checked against that fixture. Lean round-trip and malformed-input property
checks are separate evidence on top of it.

### Proof scope

Useful kernel-checked invariants for the pure layers:

- decode is total on `ByteArray` and never reads past the declared length; encode/decode
  round-trips on canonical values for each supported structure;
- reply header `len` equals header size plus payload size, and a reply carries the requesting
  `unique`;
- `INIT` is dispatched at most once and only before other operations; `DESTROY` is terminal;
- `FORGET` never produces a reply; an interrupt for an unknown or already-settled id yields
  `EAGAIN`;
- `Mem` invariants: lookup counts stay non-negative, directory entries reference live inodes,
  reads/writes stay within declared file sizes, and rename does not orphan or duplicate entries.

The kernel device, mount helper, C shim and actual kernel behavior remain the trusted boundary;
those are covered by conformance fixtures and mounted checks, not theorems about the kernel.

## 4. LeanIn adapter with generic IoSource support

The adapter package (`packages/leanin-fuse`) turns dispatched operations into LeanIn tasks and
moves bytes between the runtime and a message device. It stays transport-neutral and runs against
a fake device in its contract checks. The real device package (`packages/leanin-fuse-device`)
mounts `/dev/fuse`, pumps it on the carrier loop over LeanIn's generic `IoSource` API, and
provides the kernel passthrough backing adapter.

### Device boundary

LeanIn `v0.35.0` provides the generic IoSource support: owned/borrowed
adopt/register, carrier-loop readiness, one-shot read/write over `ByteArray`, exact-ticket
withdrawal, close safety, and a `rawFd?` accessor; it contains no writev and no FUSE protocol
knowledge. Its contract determines the FUSE pump:

- one `IoSource.read size` is one nonblocking syscall returning `none` or the exact bytes read,
  with no coalescing; the adapter supplies a buffer at least `FUSE_MIN_READ_BUFFER` (8192) and
  the negotiated request size so one `/dev/fuse` request arrives whole;
- a loop holds up to 256 independent IoSource slots; fuse readiness and stop readiness are
  separate sources, raced as non-consuming waits. Stop is an explicit source (pipe/eventfd), never
  inferred from fuse readiness; withdraw the losing wait only, never an in-flight read that could
  drop a consumed request;
- `IoSource.write bytes` copies at submission, performs one write, and returns the accepted count;
  header and payload are concatenated into one `ByteArray` until writev exists, and a count below
  the buffer size aborts/closes the connection rather than sending a remainder;
- withdrawal and close are idempotent and safe for pending waits/reads; `rawFd?` is available while
  open and not closing and covers passthrough `FUSE_DEV_IOC_BACKING_OPEN`.

The C shim, compiled as an `extern_lib` by `packages/leanin-fuse-device`, owns only what
`IoSource` does not: open `/dev/fuse`, mount/unmount through `fusermount3` and its
`SCM_RIGHTS` handshake (or privileged `mount(2)`), create the stop descriptor, signal handling,
and the passthrough ioctl wrapper. It adopts the received descriptor into the IoSource. A
`FakeDevice` with the same message-level `readMessage`/`writeReply`/`close` contract drives the
transport-neutral adapter in checks without a mount.

### Carrier-loop pump and tasks

1. **Readiness.** The pump registers the `/dev/fuse` IoSource and a stop IoSource on the carrier
   loop. It races their one-shot readiness waits and withdraws the loser; a stop wake never
   resumes a fuse read. In-flight reads are issued only after fuse readiness is observed.
1. **Request tasks.** Each request becomes a LeanIn task on the carrier loop: decode, dispatch
   through `Fuse.Session`, run the handler against the projection provider, encode the reply, and
   enqueue it. A bounded in-flight count stops issuing reads when full, applying back-pressure to
   the kernel; the stop source remains independently wakeable.
1. **Replies.** Replies carry the request `unique` and may be written out of order. Each reply is
   one `IoSource.write` of the concatenated out-header plus payload; a short write aborts the
   connection. `FORGET`/`BATCH_FORGET` never enqueue a reply.
1. **Shutdown and lifecycle.** On `DESTROY`, unmount, or termination: stop admitting requests,
   cancel or drain in-flight tasks, flush queued replies, close the IoSource(s), unmount, and
   return from the runtime carrier run. The adapter owns the mount and descriptors; `BlockingPool`
   is used only for finite genuinely blocking backing operations, not for the device loop.

`FakeDevice` checks cover concurrent requests, interrupt handling, bounded in-flight work, and
shutdown drain without `/dev/fuse`; the mounted checks cover mount/unmount, `ls`/`cat`, concurrent
readers, userspace writes and namespace mutations, and passthrough data paths. The mount shim
reports the mount tool and negotiated protocol version. FUSE framing, passthrough ioctl, the
`fusermount3` handshake, and interrupt semantics stay in this repository either way.

## 5. End-to-end roadmap: user-scoped cached read-only projection

The target workload is a read-only FUSE filesystem over a per-user cache. A directory combines
backing files, remapped or shadowed entries, and synthetic virtual files (for example a generated
`.metadata.json` backed by a metadata database, with no corresponding file on disk). Each node
carries its own `uid`/`gid`/`mode`; authorization is evaluated on every `OPEN` against the caller's
current permissions. Backing files may use kernel passthrough so reads bypass userspace; virtual
files are served by userspace `READ`; both kinds coexist on one mount. All operations run as
LeanIn tasks; the root package stays FFI-free and backend-free.

Delivered foundations: the pure core (`Fuse.Wire`, `Fuse.Op`, `Fuse.Session`, `Fuse.Projection`,
`Fuse.Provider`, `Fuse.Mem`), `packages/leanin-fuse` (adapter core, fake device, and
`LeanInFuse.Dynamic` state cell/refresher/sink), `packages/leanin-fuse-device` (mount shim,
`IoSource` pump, passthrough, dynamic invalidation emission, zero-validity replies),
`examples/cached-projection` (static reference composition), `examples/dynamic-projection`
(dynamic refresh reference composition with `tests/dynamic-example/` checks and audit),
`tests/mounted/` (host blocker and privileged VM verification), and `tests/dynamic/`
(deterministic contracts and live mounted dynamic refresh verification). The
dependency-ordered items below are the delivery record.

1. **P1 — Pure projection and authorization model.** Add mixed `Directory`/`Backing`/`Virtual`
   nodes with per-node attributes; virtual content snapshots or versioned sizes; `OpenOutcome`
   (`Passthrough`, `Virtual`, denied) and handle state; `ACCESS`; `INIT` `flags2` negotiation for
   `FUSE_PASSTHROUGH`; `OpenOut.backingId`; and `InitOut.maxStackDepth`. Record the credential
   rule: request headers carry `uid`/`gid`/`pid`, not supplementary groups, so group-sensitive
   policy needs a documented source or `default_permissions` with fresh attrs. Pure tests and a
   fake-kernel contract only; no backend or mount.
1. **P2 — Provider, cache, and policy contract.** Define the projection provider interface
   (resolve/list/open metadata and backing or virtual content), path remapping/shadowing, user
   scopes, dynamic permission policy, virtual metadata generation, cache-miss actions, and
   invalidation/validity rules. Implement an in-memory provider and pure model harness, including
   `.metadata.json` synthetic files beside real and shadowed entries.
1. **P3 — Transport-neutral LeanIn adapter core with fake device.** Add the message-level device
   interface (`readMessage`, `writeReply`/writev, close/stop), fake device, per-request LeanIn
   tasks, bounded request/reply queues, handle table, shutdown drain, and reply correlation. This
   item contains no `/dev/fuse`, mount, or dedicated reader/writer thread code.
1. **P4 — Native mount/device shim and LeanIn IoSource pump.** Add the `/dev/fuse` mount shim
   (`/dev/fuse` open, `fusermount3`/`SCM_RIGHTS`, unmount, stop descriptor, raw-fd ioctl hook) and
   the carrier-loop pump over LeanIn's generic IoSource API (pinned at LeanIn v0.35.0 commit
   `919801f4aae2acb81992d727fce05d5dc84fe33e`): one request per read, one complete reply per write with short-write abort, separate
   fuse and stop readiness waits, bounded in-flight requests, per-request tasks, reply
   correlation, and shutdown drain. Run a mounted read-only smoke over the in-memory provider
   (`ls`, `cat`, concurrent readers, clean unmount); no dedicated reader/writer threads.
1. **P5 — Kernel passthrough path.** Implement `FUSE_DEV_IOC_BACKING_OPEN` through the raw-fd
   ioctl hook, backing fd/id mapping and cleanup, `FOPEN_PASSTHROUGH`, and `backing_id` replies;
   verify mixed backing/virtual trees and that backing-file data reads stay in kernel while
   virtual files still dispatch `READ`.
1. **P6 — Reference cached-projection composition using library primitives.** Build a consumer
   example under `examples/cached-projection/` over the public `Fuse.Provider`, `Fuse.Mem`,
   `Fuse.Session`, and LeanIn primitives: download on miss into a persistent per-user cache
   through the blocking pool, metadata records rendered as virtual `.metadata.json` files, and a
   changing permission policy evaluated on every open. Do not add cache, download, metadata, or
   permission backend APIs to the library; the example and its checks prove the primitives
   suffice, and any missing primitive is recorded as a library gap.
1. **P7 — End-to-end goal verification and hardening.** Run mounted multi-user contracts: changing
   permissions between opens, mixed passthrough and virtual files, `.metadata.json`, shadowed and
   remapped paths, cache misses, concurrent opens, error paths, graceful shutdown/unmount, and
   latency/throughput measurement.

Dependency shape: P1 is foundational; P2 and P3 can run in parallel after P1; P4 follows P2 and
P3; P5 follows P1, P2, and P4; P6 follows P2; P7 follows P4, P5, and P6. This original goal left
write operations, full POSIX ACLs, and cache writeback outside scope; the follow-on write-support
items add the core write surface described above, and the extended-operations delivery adds the
named extended FUSE operations and the declarative alias-group helper. Full POSIX ACLs and cache
writeback remain out of scope separately from the named unsupported operations `TMPFILE`, file
locks, `IOCTL`/`POLL`, `SYNCFS`, and setup/removemapping.

Dynamic-follow-on delivery: N1 added immutable per-scope `Fuse.Provider.Snapshot` values,
indexed lookup/listing, refresh reports, generation-checked cache fills, `Fuse.Mem` snapshot
reconciliation with stable and never-reused retired node ids, pinned open handles, and pinned
directory streams; N2 added validated `FUSE_NOTIFY_INVAL_ENTRY`/`FUSE_NOTIFY_INVAL_INODE`
encoding, session gating (minor ≥ 12), and the zero-validity staleness policy; N3 added
`LeanInFuse.Dynamic` state cell/invalidation derivation/blocking-pool refresher, adapter and pump
emission with typed suppressions and active-emitter shutdown flushing, and the deterministic and
live mounted tests/dynamic verification suite; N4 documents the dynamic snapshot provider,
per-mount scope model, invalidation and staleness policy, node-id/open-handle semantics, and
check commands/counts for the v0.2.0 cut without adding write support.

Dynamic-example follow-on delivery: E1 added `examples/dynamic-projection/` (one shared
`Std.Mutex Fuse.Mem.State` wrapped by `LeanInFuse.Dynamic.StateCell.ofMutex`, per-scope layout
install/refresh, `RefreshReport` mapping onto external backing specs, metadata specs,
content-cache keys, pending fill targets, open-handle retirement, and exactly-once backing
resource retirement, layout-generated `.metadata.json` paths rendered as versioned synthetic
metadata files, and `Pump.Hooks.onPump`/`Pump.toSink` wiring) together with
`tests/dynamic-example/` (deterministic groups DP1–DP8, 577 cases, and read-only audit A1–A7)
without adding any `Fuse` or adapter API. E2 documented the example and the three integration
patterns (shared request-handler mutex, refresh-report mapping to external invalidation and
open-handle retirement, and layout metadata versus synthetic `.metadata.json`) across the root
and package/test READMEs, with exact build and check commands for the v0.3.0 release.

Notification-ENOENT follow-on delivery: F1 made the ordered writers in `LeanInFuse.Adapter` and
`LeanInFuseDevice.Pump` treat a write failure with libuv `ENOENT` (errno 2) for a valid unique-0
FUSE notification frame as a benign suppression (frame dropped, capacity released, no abort,
later queued frames continue in FIFO order), while non-notification replies (including `ENOENT`),
non-`ENOENT` notification failures, short or over-accepted writes, malformed/non-notification
framing, and protocol errors remain fatal; `SourceFailure` gained additive `ioErrno` and
`enoent?`. On the combined tree the device pump contract is 811 cases across PUMP1–PUMP27, where
PUMP23 has the 14 notification-`ENOENT` suppression cases, PUMP24 has the 39 fatal-regression
cases, PUMP25 covers zero-validity `READDIRPLUS`/`STATX` replies, and PUMP26 covers extended
request dispatch, and PUMP27 covers the shared-runtime Device entries on caller-owned runtimes; the passthrough adapter contract is 1706 cases across PASS1–PASS4,
PASS8–PASS16, and PASS23–PASS25, where PASS23 has 18 suppression cases, PASS24 has 32
fatal-regression cases, and PASS25 covers extended statistics and mixed-tree behavior. F2
documented the suppression, the shared
busy-flag pattern for concurrent synchronous and asynchronous refresh across channels, and the
per-`UserScope` provider-state versus coarser consumer cache-root guidance, targeting v0.3.1.

## 6. Risks and open questions

- **ABI drift and layout errors.** Mitigated by building the header fixture into checks and
  pinning the supported FUSE protocol minor version.
- **Kernel caching expectations.** Page cache, writeback, `O_TRUNC`, mmap and cache invalidation
  are subtle; start with conservative flags and direct I/O, then add caching only with checks.
- **Interrupt and cancellation races.** FUSE interrupt semantics and LeanIn cooperative
  cancellation differ; initial behavior can answer `EAGAIN` for unknown/uninterruptible requests
  and constrain task cancellation to await-safe handlers.
- **Shared state across carriers.** Per-request tasks run on multiple carriers; mutable state
  needs LeanIn's awaitable mutexes or an owner-lane actor, not a plain `IO.Ref`.
- **Mount availability in checks.** A mounted check needs `/dev/fuse` and `fusermount3`; the
  deterministic protocol and adapter checks must not depend on a mount, and the mounted check
  must report the mount tool and negotiated protocol version.
- **Linux-only scope.** LeanIn targets Linux; macOS/Windows FUSE is out of scope.
- **LeanIn version pin.** All LeanIn-dependent packages and tests pin released LeanIn tag
  `v0.35.0` (commit `919801f4aae2acb81992d727fce05d5dc84fe33e`) rather than depending on `main`.
- **Write scope boundaries.** The pure model supports writable virtual entries and directories;
  backing entries stay read-only in `Fuse.Mem` and are writable only through the device package's
  kernel passthrough path. The named extended operations are served in userspace, while
  `TMPFILE`, file locks (`GETLK`/`SETLK`/`SETLKW`), `IOCTL`/`POLL`, `SYNCFS`, and
  setup/removemapping remain `ENOSYS` as unknown opcodes, and write passthrough on a writable
  backing entry requires initial-namespace `CAP_SYS_ADMIN` (the unprivileged host keeps the exact
  `EPERM` blocker and serves userspace writes and extended operations).

## 7. Work-DAG manifests

This manifest covers the whole path from the pure model through the mounted user-scoped cached
projection and dynamic-filesystem verification; all items P1–P7 and N1–N4 have landed, the
dynamic-example E1–E2 delivery shipped as v0.3.0, and the JSON block below is the follow-up
`dag/notify-enoent` manifest (F1–F2, target v0.3.1) whose F1 has landed. The real
device pump uses LeanIn's generic `IoSource` support pinned at `v0.35.0` rather than a
dedicated reader/writer-thread workaround. This block is a historical manifest and is kept as
plain text; the active manifest is in section 8:

```text
{
 "version": 2,
 "collector": "dag/notify-enoent",
 "base": "main",
 "merge": "merge",
 "delivery": "branch",
 "ci": "advisory",
 "gate": "nix develop \"path:$PWD\" -c bash -c 'set -e; lake build; lake build fuse-check; lake exe fuse-check; lake build fuse-session-check; lake exe fuse-session-check; for f in tests/FuseProjectionCheck.lean tests/FuseMemCheck.lean tests/FuseDynamicCheck.lean; do if [ -f \"$f\" ]; then lake env lean --run \"$f\"; fi; done; if [ -d packages/leanin-fuse ]; then (cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check); fi; if [ -d packages/leanin-fuse-device ]; then (cd packages/leanin-fuse-device && lake build); fi; if [ -d examples/cached-projection ]; then (cd examples/cached-projection && lake build); fi; if [ -f tests/example/run.sh ]; then bash tests/example/run.sh; fi; if [ -d tests/mounted ]; then (cd tests/mounted && lake build); fi; if [ -f tests/dynamic/run.sh ]; then bash tests/dynamic/run.sh; fi'",
 "interfaces": [],
 "items": [
  {
   "id": "F1",
   "title": "Suppress kernel ENOENT on notification writes",
   "outcome": "An ordered writer (LeanInFuseDevice.Pump and LeanInFuse.Adapter) that writes a FUSE notification frame (unique 0) and receives kernel ENOENT (errno 2) drops that frame as a benign suppression and continues writing later queued reply and notification frames without aborting the connection; non-notification reply write failures, notification failures other than ENOENT, short writes, and protocol/framing errors still abort as before. Deterministic contracts in tests/device and tests/passthrough prove continuation after notification ENOENT and unchanged fatal behavior for other failures.",
   "dependsOn": [],
   "ownedPaths": [
    "packages/leanin-fuse/LeanInFuse/Adapter.lean",
    "packages/leanin-fuse-device/LeanInFuseDevice/Pump.lean",
    "packages/leanin-fuse-device/LeanInFuseDevice/Source.lean",
    "tests/device/",
    "tests/passthrough/"
   ],
   "profile": "Standard",
   "workflow": "build-first",
   "delivery": "branch",
   "branch": "wi/f1",
   "evidence": [
    "red-before-green contract showing a notification write ENOENT no longer aborts the ordered writer and later frames are written",
    "regression checks proving non-ENOENT and non-notification write failures still abort",
    "device and passthrough deterministic suites green"
   ],
   "commit": "Treat notification write ENOENT as suppression"
  },
  {
   "id": "F2",
   "title": "Document notification ENOENT, refresh concurrency, and cache scope",
   "outcome": "Documentation describes the benign ENOENT notification-write suppression and what remains fatal, the shared busy-flag pattern for concurrent sync/async refresh across channels, and that provider snapshots/metadata are per UserScope while consumer cache keys may need separate roots per UserScope when per-uid content differs; documented commands and counts match the verified tree.",
   "dependsOn": [
    "F1"
   ],
   "ownedPaths": [
    "README.md",
    "AGENTS.md",
    "ROADMAP.md",
    "tests/dynamic/README.md",
    "examples/dynamic-projection/README.md",
    "packages/leanin-fuse-device/README.md"
   ],
   "profile": "Focused",
   "workflow": "build-first",
   "delivery": "branch",
   "branch": "wi/f2",
   "evidence": [
    "every documented command and count matches the final tree"
   ],
   "commit": "Document notification suppression and refresh patterns"
  }
 ]
}
```

The projection foundation items P1–P7 and the follow-on write-support items have landed on
`dag/write-support` and the collector: U1 (LeanIn v0.35.0 pin across packages), G1 (easy
library/adapter gaps), A1 (async pump handler and single-runtime bridge removal), W1–W5 (core
write protocol/session, writable pure provider and in-memory handler, adapter/device write path,
reference writable cached-projection composition, and mounted writable verification), and D1
(reader-facing documentation). The real device pump uses LeanIn's generic `IoSource` support
rather than a dedicated reader/writer-thread workaround. This block is the historical write-support
manifest and is kept as plain text; the active manifest is in section 8:

```text
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#user",
      "reason": "P6 must not ship an application-shaped cache/download backend as library API; replace it with a reference composition example over existing library primitives, and update P7 accordingly",
      "changes": [
        {
          "item": "P6",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "packages/cache-backend",
            "tests/backend"
          ],
          "to": [
            "examples/cached-projection",
            "tests/example"
          ],
          "basis": "boundary"
        },
        {
          "item": "P6",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "backend contract tests for per-user cache isolation, download-on-miss, .metadata.json content stability, policy changes between opens, and invalidation",
            "integration tests over the P2 provider interface without a mount",
            "the cache remains read-only and never exposes cached data across user scopes without policy authorization"
          ],
          "to": [
            "composition checks over the public library primitives for per-user cache isolation, download-on-miss, .metadata.json content stability, policy changes between opens, invalidation, and read-only errors",
            "no new cache/download/metadata/permission backend API is added to the Fuse library; any missing primitive is recorded as a library gap rather than implemented in the example",
            "the example remains read-only and never exposes cached data across user scopes without policy authorization"
          ]
        },
        {
          "item": "P6",
          "field": "outcome",
          "kind": "criterion",
          "from": "A separate packages/cache-backend package implements the user-scoped read-only projection behind the P2 provider: download-on-miss into a persistent per-user cache through the LeanIn blocking pool, metadata database records rendered as virtual .metadata.json files with stable per-open content, and a changing permission store evaluated on every OPEN; cache locks, invalidation on policy change, and read-only errors are defined and tested.",
          "to": "A consumer example package under examples/cached-projection builds the user-scoped read-only projection on the existing library primitives without adding cache/download/metadata/permission backend APIs: it composes Fuse.Provider, Fuse.Mem, and LeanIn tasks, BlockingPool, and keyed locks to implement download-on-miss into a persistent per-user cache, metadata records rendered as virtual .metadata.json files with stable per-open content, and a changing permission policy evaluated on every OPEN; composition checks show the primitives suffice for this shape."
        },
        {
          "item": "P7",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "mounted multi-user end-to-end suite covering permission changes between opens, mixed passthrough/virtual/shadowed entries, .metadata.json, cache misses, concurrent opens, errors, and clean unmount",
            "measured control-plane latency and throughput with the LeanIn IoSource pump and passthrough path",
            "reported mount tool, negotiated FUSE protocol version, and no dedicated reader/writer or foreign-thread workaround"
          ],
          "to": [
            "mounted multi-user end-to-end suite covering permission changes between opens, mixed passthrough/virtual/shadowed entries, .metadata.json, cache misses through the reference composition, concurrent opens, errors, and clean unmount",
            "measured control-plane latency and throughput with the LeanIn IoSource pump and passthrough path",
            "reported mount tool, negotiated FUSE protocol version, and no dedicated reader/writer or foreign-thread workaround"
          ]
        },
        {
          "item": "P7",
          "field": "outcome",
          "kind": "criterion",
          "from": "The complete user-scoped cached read-only projection is verified on a mounted FUSE filesystem: multiple users observe changing permissions on reopen, backing files use kernel passthrough while virtual .metadata.json and shadowed/remapped entries stay in userspace, cache misses over the real backend work, concurrent opens and error paths behave, shutdown/unmount is clean, and control-plane latency/throughput is measured; no fallback device workaround remains.",
          "to": "The complete user-scoped cached read-only projection is verified on a mounted FUSE filesystem: multiple users observe changing permissions on reopen, backing files use kernel passthrough while virtual .metadata.json and shadowed/remapped entries stay in userspace, cache misses through the reference composition work, concurrent opens and error paths behave, shutdown/unmount is clean, and control-plane latency/throughput is measured; no fallback device workaround remains."
        }
      ]
    },
    {
      "revision": 3,
      "source": "#proposal",
      "reason": "D1 docs must cover ROADMAP status and module descriptions for write support",
      "changes": [
        {
          "item": "D1",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "README.md",
            "AGENTS.md",
            "examples/cached-projection/README.md",
            "packages/leanin-fuse-device/README.md",
            "tests/mounted/README.md"
          ],
          "to": [
            "README.md",
            "AGENTS.md",
            "ROADMAP.md",
            "examples/cached-projection/README.md",
            "packages/leanin-fuse-device/README.md",
            "tests/mounted/README.md"
          ]
        }
      ]
    }
  ],
  "collector": "dag/write-support",
  "base": "main",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash -c 'set -e; lake build; lake build fuse-check; lake exe fuse-check; lake build fuse-session-check; lake exe fuse-session-check; for f in tests/FuseProjectionCheck.lean tests/FuseMemCheck.lean tests/FuseWriteCheck.lean; do if [ -f \"$f\" ]; then lake env lean --run \"$f\"; fi; done; if [ -d packages/leanin-fuse ]; then (cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check); fi; if [ -d packages/leanin-fuse-device ]; then (cd packages/leanin-fuse-device && lake build); fi; if [ -f tests/device/run.sh ]; then bash tests/device/run.sh; fi; if [ -f tests/passthrough/run.sh ]; then bash tests/passthrough/run.sh; fi; if [ -d examples/cached-projection ]; then (cd examples/cached-projection && lake build); fi; if [ -f tests/example/run.sh ]; then bash tests/example/run.sh; fi; if [ -f tests/mounted/run.sh ]; then bash tests/mounted/run.sh; fi; if [ -d examples/writable-projection ]; then (cd examples/writable-projection && lake build); fi; if [ -f tests/writable-example/run.sh ]; then bash tests/writable-example/run.sh; fi; if [ -f tests/writable-mounted/run.sh ]; then bash tests/writable-mounted/run.sh; fi'",
  "interfaces": [
    {
      "id": "PRJ",
      "name": "pure projection and authorization model",
      "owner": "P1",
      "surface": [
        "Fuse/Projection.lean",
        "Fuse/Op.lean",
        "Fuse/Session.lean"
      ]
    }
  ],
  "items": [
    {
      "id": "P1",
      "title": "Pure projection and authorization model",
      "outcome": "The pure core exposes a transport-neutral projection and authorization model: Directory, Backing, and Virtual node kinds with per-node attributes, credential and open-policy values, virtual content snapshot/version semantics, and OpenOutcome (passthrough, virtual, or denied); the wire, operation, and session layers dispatch ACCESS, negotiate FUSE_PASSTHROUGH in flags2, and carry OpenOut.backingId and InitOut.maxStackDepth without any backend, LeanIn, IO, or mount.",
      "dependsOn": [],
      "ownedPaths": [
        "Fuse/Projection.lean",
        "Fuse/Wire.lean",
        "Fuse/Op.lean",
        "Fuse/Session.lean",
        "Fuse.lean",
        "tests/FuseCheck.lean",
        "tests/FuseSessionCheck.lean",
        "tests/session.contract.md",
        "tests/abi/fuse_abi.c",
        "tests/FuseProjectionCheck.lean",
        "tests/projection.contract.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "pure fake-kernel contract tests for mixed node kinds, open authorization outcomes, virtual content snapshots, ACCESS, and passthrough negotiation",
        "existing wire and session checks pass and cover the extended opcode and flags",
        "a pinned behavioral contract or a recorded new-surface/focused-alternative classification for each ledger outcome"
      ],
      "commit": "Add pure projection and authorization model"
    },
    {
      "id": "P2",
      "title": "In-memory provider, cache, and policy model",
      "outcome": "A pure projection provider contract and in-memory reference provider exist: path resolution with remapping and shadowing, user-scoped metadata, synthetic virtual files such as .metadata.json generated from metadata with stable per-open content, cache-miss actions and invalidation rules, and per-open credential policy evaluated for every open; fake-kernel checks drive Session plus Mem without a backend or mount.",
      "dependsOn": [
        "P1"
      ],
      "consumes": [
        "PRJ"
      ],
      "ownedPaths": [
        "Fuse/Provider.lean",
        "Fuse/Mem.lean",
        "tests/FuseMemCheck.lean",
        "tests/mem.contract.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "pure fake-kernel contract for projection resolution, shadowing, .metadata.json virtual files, cache-miss and invalidation behavior, and per-open authorization",
        "the pure library still imports no LeanIn, Std.Async, or IO and opens no device",
        "a pinned behavioral contract or a recorded new-surface/focused-alternative classification for each ledger outcome"
      ],
      "commit": "Add in-memory projection provider and policy model"
    },
    {
      "id": "P3",
      "title": "Transport-neutral LeanIn adapter core and fake device",
      "outcome": "A separate packages/leanin-fuse package provides a transport-neutral message device boundary, deterministic fake device, per-request LeanIn task dispatch over Fuse.Session actions, pending/handle/reply correlation, bounded in-flight request and reply semantics, and shutdown drain, with no /dev/fuse, mount, or dedicated reader/writer threads; its fake-device check proves concurrent requests, interrupt handling, and clean drain.",
      "dependsOn": [
        "P1"
      ],
      "consumes": [
        "PRJ"
      ],
      "ownedPaths": [
        "packages/leanin-fuse/"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "fake-device check over LeanIn tasks covering concurrent requests, interrupt handling, bounded in-flight work, and shutdown drain",
        "the nested adapter package builds against a pinned LeanIn release and links the native runtime libraries it uses",
        "no /dev/fuse, mount, or dedicated reader/writer thread implementation is present in this item"
      ],
      "commit": "Add transport-neutral LeanIn adapter core and fake device"
    },
    {
      "id": "P4",
      "title": "Native mount and device shim with LeanIn IoSource pump",
      "outcome": "A separate packages/leanin-fuse-device package mounts and unmounts a read-only FUSE filesystem through /dev/fuse (using fusermount3 and its SCM_RIGHTS handshake when unprivileged), provides the stop descriptor and raw-fd/ioctl hooks, and pumps requests and replies on LeanIn's carrier loop through the generic IoSource API at LeanIn v0.35.0 (commit 919801f4aae2acb81992d727fce05d5dc84fe33e); the pump preserves one request per read, one complete reply per write with short-write abort, bounded in-flight requests, per-request tasks, reply correlation, and shutdown drain without dedicated reader/writer threads; a mounted smoke check over the in-memory provider exercises ls, cat, concurrent readers, and clean unmount.",
      "dependsOn": [
        "P2",
        "P3"
      ],
      "ownedPaths": [
        "packages/leanin-fuse-device/",
        "tests/device/"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "mounted smoke check over the in-memory provider (ls, cat, concurrent readers, clean unmount) reporting the mount tool and negotiated FUSE protocol version",
        "device-pump contract tests for one-request reads, complete-reply writes with short-write abort, separate fuse and stop readiness, bounded in-flight work, interrupt handling, and shutdown drain",
        "no dedicated reader/writer thread or foreign-thread workaround remains; the real pump uses LeanIn IoSource at the pinned LeanIn v0.35.0 commit 919801f4aae2acb81992d727fce05d5dc84fe33e"
      ],
      "commit": "Add native FUSE mount shim and LeanIn device pump"
    },
    {
      "id": "P5",
      "title": "Kernel passthrough backing path",
      "outcome": "Backing nodes can be opened as kernel FUSE passthrough: the adapter registers a backing file descriptor with FUSE_DEV_IOC_BACKING_OPEN through the raw-fd ioctl hook, maps backing ids across open/release, returns FOPEN_PASSTHROUGH with a backing_id on allowed opens, and cleans up ids on release/unmount; mixed trees verify backing data reads stay in kernel while virtual files continue to dispatch READ.",
      "dependsOn": [
        "P1",
        "P2",
        "P4"
      ],
      "ownedPaths": [
        "packages/leanin-fuse-device/",
        "tests/passthrough/"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "mounted passthrough contract proving backing reads bypass userspace while virtual files and metadata still dispatch READ/OPEN",
        "backing id lifecycle tests across open, release, errors, and unmount",
        "raw-fd ioctl path uses the pinned LeanIn IoSource interface and keeps all FUSE-specific knowledge in this repository"
      ],
      "commit": "Add kernel FUSE passthrough backing path"
    },
    {
      "id": "P6",
      "title": "Reference cached-projection composition using library primitives",
      "outcome": "A consumer example package under examples/cached-projection builds the user-scoped read-only projection on the existing library primitives without adding cache/download/metadata/permission backend APIs: it composes Fuse.Provider, Fuse.Mem, and LeanIn tasks, BlockingPool, and keyed locks to implement download-on-miss into a persistent per-user cache, metadata records rendered as virtual .metadata.json files with stable per-open content, and a changing permission policy evaluated on every OPEN; composition checks show the primitives suffice for this shape.",
      "dependsOn": [
        "P2"
      ],
      "ownedPaths": [
        "examples/cached-projection",
        "tests/example"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "composition checks over the public library primitives for per-user cache isolation, download-on-miss, .metadata.json content stability, policy changes between opens, invalidation, and read-only errors",
        "no new cache/download/metadata/permission backend API is added to the Fuse library; any missing primitive is recorded as a library gap rather than implemented in the example",
        "the example remains read-only and never exposes cached data across user scopes without policy authorization"
      ],
      "commit": "Add reference cached projection composition example"
    },
    {
      "id": "P7",
      "title": "End-to-end mounted projection verification and hardening",
      "outcome": "The complete user-scoped cached read-only projection is verified on a mounted FUSE filesystem: multiple users observe changing permissions on reopen, backing files use kernel passthrough while virtual .metadata.json and shadowed/remapped entries stay in userspace, cache misses through the reference composition work, concurrent opens and error paths behave, shutdown/unmount is clean, and control-plane latency/throughput is measured; no fallback device workaround remains.",
      "dependsOn": [
        "P4",
        "P5",
        "P6"
      ],
      "ownedPaths": [
        "tests/mounted/"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "mounted multi-user end-to-end suite covering permission changes between opens, mixed passthrough/virtual/shadowed entries, .metadata.json, cache misses through the reference composition, concurrent opens, errors, and clean unmount",
        "measured control-plane latency and throughput with the LeanIn IoSource pump and passthrough path",
        "reported mount tool, negotiated FUSE protocol version, and no dedicated reader/writer or foreign-thread workaround"
      ],
      "commit": "Verify mounted cached projection end to end"
    },
    {
      "id": "U1",
      "title": "Upgrade LeanIn pins to v0.35.0",
      "outcome": "Every LeanIn-dependent package in the repository (packages/leanin-fuse, packages/leanin-fuse-device, examples/cached-projection, and tests/mounted) pins and resolves LeanIn v0.35.0, the version-pinned example audit and contract agree with that pin, and the full root, nested-package, example, and mounted build/check suite passes without changing the IoSource API.",
      "dependsOn": [
        "P3",
        "P4",
        "P5",
        "P6",
        "P7"
      ],
      "ownedPaths": [
        "packages/leanin-fuse/lakefile.lean",
        "packages/leanin-fuse/lake-manifest.json",
        "packages/leanin-fuse-device/lakefile.lean",
        "packages/leanin-fuse-device/lake-manifest.json",
        "examples/cached-projection/lakefile.lean",
        "examples/cached-projection/lake-manifest.json",
        "tests/mounted/lakefile.lean",
        "tests/mounted/lake-manifest.json",
        "tests/example/audit.sh",
        "tests/example/cached-projection.contract.md"
      ],
      "profile": "Focused",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "all LeanIn-dependent packages and their manifests resolve LeanIn tag v0.35.0 (commit 919801f4aae2acb81992d727fce05d5dc84fe33e), including the writable-projection and writable-mounted packages added later, and no earlier LeanIn pin remains",
        "the version-pinned example audit and its contract agree with the new pin",
        "root and nested builds plus the existing checks pass against the upgraded pin without public API or FUSE behavior changes"
      ],
      "commit": "Pin LeanIn v0.35.0 across packages"
    },
    {
      "id": "G1",
      "title": "Close the easy library and adapter gaps",
      "outcome": "The read-only library closes its mechanical gaps without a hard adapter redesign: Fuse.Mem rejects write-intent file opens with EROFS while preserving read opens, Fuse.Provider exposes removal operations for policy, metadata, and remap records with invalidation, the device shim exposes a header-derived FOPEN_DIRECT_IO accessor, and passthrough documentation states the kernel one-active-backing-handle-per-inode rule and its EIO behavior; no cache, download, metadata, or permission backend API is added.",
      "dependsOn": [
        "P1",
        "P2",
        "P4",
        "P5"
      ],
      "ownedPaths": [
        "Fuse/Mem.lean",
        "Fuse/Provider.lean",
        "Fuse/Projection.lean",
        "tests/FuseMemCheck.lean",
        "tests/FuseProjectionCheck.lean",
        "tests/mem.contract.md",
        "tests/projection.contract.md",
        "packages/leanin-fuse-device/LeanInFuseDevice/Shim.lean",
        "packages/leanin-fuse-device/c/fuse_device_shim.c",
        "packages/leanin-fuse-device/tests/",
        "packages/leanin-fuse-device/README.md",
        "tests/device/"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "behavior contracts for Fuse.Mem write-intent open refusal, Fuse.Provider policy/metadata/remap removal and invalidation, and the header-derived FOPEN_DIRECT_IO accessor matching <linux/fuse.h>",
        "existing device, projection, and memory checks pass; kernel per-inode backing rule and EIO behavior are documented in the adapter surface",
        "no hard generic-handler, user-scope backing-id, or one-handle policy redesign is included"
      ],
      "commit": "Close easy FUSE library and adapter gaps"
    },
    {
      "id": "A1",
      "title": "Async pump handler and single-runtime execution",
      "outcome": "Pump.Handler is asynchronous over LeanIn Task.Async: the IoSource pump awaits handlers directly on its own carrier loop instead of calling synchronous IO on a carrier, Mem and Passthrough expose async handlers (with explicit sync/blocking adapters such as Handler.ofIO and Handler.ofBlockingIO for handlers that need them), CachedProjection.Bridge and its second executor and carrier set are removed, the cached-projection example and mounted server compose the async Service handler directly, interrupt and stop propagation reaches in-flight handlers, and true blocking file, network, and ioctl work remains on BlockingPool; existing read-only mounted behavior and checks pass with no dedicated reader/writer thread, foreign-thread workaround, or nested bridge runtime.",
      "dependsOn": [
        "P3",
        "P4",
        "P5",
        "P6",
        "P7",
        "U1",
        "G1"
      ],
      "ownedPaths": [
        "packages/leanin-fuse-device/LeanInFuseDevice/",
        "packages/leanin-fuse-device/README.md",
        "packages/leanin-fuse-device/tests/",
        "examples/cached-projection/",
        "tests/example/",
        "tests/device/",
        "tests/passthrough/",
        "tests/mounted/"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "deterministic pump and device contracts showing async handlers awaited on the pump runtime with bounded in-flight work, interrupts, and clean shutdown",
        "no CachedProjection.Bridge, second executor/carrier set, or synchronous handler blocked on a pump carrier remains in the example, mounted server, or adapter",
        "blocking filesystem, network, and ioctl work is confined to BlockingPool or explicit blocking handler adapters, and read-only mounted host and VM checks pass unchanged in behavior"
      ],
      "commit": "Make the pump handler asynchronous and remove the bridge"
    },
    {
      "id": "W1",
      "title": "Write protocol and session core",
      "outcome": "The pure Fuse wire, operation, and session layers support the core write surface: WRITE, SETATTR (size/truncate and timestamps), CREATE, MKDIR, UNLINK, RMDIR, RENAME, RENAME2, FLUSH, FSYNC, write-intent OPEN flags, and the corresponding replies and error values; the kernel ABI fixture binds every added struct layout, session dispatch handles the new operations, and the pure library still performs no IO and imports no LeanIn or Std.Async; extended POSIX operations remain out of scope.",
      "dependsOn": [
        "P1"
      ],
      "ownedPaths": [
        "Fuse/Wire.lean",
        "Fuse/Op.lean",
        "Fuse/Session.lean",
        "Fuse.lean",
        "lakefile.lean",
        "tests/FuseCheck.lean",
        "tests/FuseSessionCheck.lean",
        "tests/abi/",
        "tests/session.contract.md",
        "tests/wire.contract.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "independent <linux/fuse.h> fixture and deterministic wire checks for every added request/reply struct and opcode layout",
        "fake-kernel session contracts for write op dispatch, replies, and malformed/unknown handling",
        "the pure Fuse library imports no LeanIn, Std.Async, or IO and contains no backend or mount",
        "each ledger outcome carries a pinned behavioral contract or a recorded new-surface/focused-alternative classification"
      ],
      "commit": "Add core write protocol and session support"
    },
    {
      "id": "W2",
      "title": "Writable pure provider and in-memory handler",
      "outcome": "The pure projection provider and in-memory reference handler model the core write surface without IO: mutable virtual content and handle write/truncate/append behavior, create/mkdir/unlink/rmdir/rename/rename2 namespace mutations, write-intent authorization, per-operation permission and read-only policy enforcement, flush/fsync semantics, and invalidation/version behavior; non-writable or backing nodes follow the defined typed refusal rather than silently serving data, and existing read-only projection behavior remains intact.",
      "dependsOn": [
        "W1",
        "G1",
        "P2"
      ],
      "ownedPaths": [
        "Fuse/Projection.lean",
        "Fuse/Provider.lean",
        "Fuse/Mem.lean",
        "tests/FuseProjectionCheck.lean",
        "tests/FuseMemCheck.lean",
        "tests/projection.contract.md",
        "tests/mem.contract.md",
        "tests/write-model.contract.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "deterministic fake-kernel contracts for writable virtual content, truncate/append, create/mkdir/unlink/rmdir/rename, flush/fsync, permissions, and errors",
        "per-open and per-operation policy checks preserve existing read-only behavior and refuse unauthorized mutations",
        "the pure library imports no LeanIn, Std.Async, or IO and performs no backend or mount work"
      ],
      "commit": "Add writable pure provider and in-memory handler"
    },
    {
      "id": "W3",
      "title": "Adapter and device write path",
      "outcome": "The LeanIn adapter and native device package dispatch the core write operations as Lean tasks through the existing message/device boundary: userspace write, truncate, create/mkdir/unlink/rmdir/rename, flush, fsync, and write-intent open replies are routed through Pump.Handler and the shim; write-mode kernel passthrough is supported when negotiated and backed by an initial-namespace CAP_SYS_ADMIN mount, while the unprivileged host reports the exact EPERM blocker; the IoSource pump preserves bounded in-flight work, interrupts, framing, and clean shutdown without dedicated reader/writer threads.",
      "dependsOn": [
        "W1",
        "W2",
        "A1",
        "U1",
        "G1",
        "P3",
        "P4",
        "P5"
      ],
      "ownedPaths": [
        "packages/leanin-fuse/LeanInFuse.lean",
        "packages/leanin-fuse/LeanInFuse/",
        "packages/leanin-fuse/tests/",
        "packages/leanin-fuse-device/LeanInFuseDevice.lean",
        "packages/leanin-fuse-device/LeanInFuseDevice/",
        "packages/leanin-fuse-device/c/",
        "packages/leanin-fuse-device/tests/",
        "tests/device/",
        "tests/passthrough/"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "adapter/device write contracts and mounted write smoke over the reference handler, including userspace writes and privileged NixOS VM write passthrough",
        "the unprivileged host reports the exact EPERM blocker without masking it; writes that cannot use kernel passthrough stay on the userspace path",
        "no dedicated reader/writer thread or foreign-thread workaround remains; the pump uses LeanIn IoSource"
      ],
      "commit": "Add adapter and device write path"
    },
    {
      "id": "W4",
      "title": "Reference writable cached-projection composition",
      "outcome": "A consumer example under examples/writable-projection composes the public Fuse and LeanIn primitives into a user-scoped writable cached projection without adding cache, download, metadata, or permission backend APIs to the library: virtual .metadata.json records, per-open permission policy, a fake remote-storage download-on-miss and write-through cache flow, and the core write operations are demonstrated; deterministic composition checks run with fake storage and metadata sources and no network, clock, sleep, or mount.",
      "dependsOn": [
        "W2",
        "A1",
        "U1"
      ],
      "ownedPaths": [
        "examples/writable-projection/",
        "tests/writable-example/"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "composition checks over public primitives for user-scoped cache isolation, write-through/download-on-miss, .metadata.json, per-open permissions, core write operations, invalidation, and error paths",
        "no cache/download/metadata/permission backend API is added to the Fuse library; any missing primitive is recorded as a library gap",
        "the example checks run without network, clock, sleep, or a mount"
      ],
      "commit": "Add writable cached projection reference composition"
    },
    {
      "id": "W5",
      "title": "Mounted writable end-to-end verification",
      "outcome": "The writable cached-projection composition is verified on a mounted FUSE filesystem through the LeanIn IoSource pump and device shim: userspace writes, truncate/append, fsync, create/mkdir/unlink/rmdir/rename, changing permissions on reopen, virtual .metadata.json, cache-miss/write composition, concurrent writers, errors, and clean unmount behave; kernel write passthrough is verified in a privileged NixOS QEMU guest-root run while an unprivileged host reports the exact CAP_SYS_ADMIN blocker and still serves userspace writes; the suite reports the mount tool, protocol version, and latency/throughput without dedicated threads.",
      "dependsOn": [
        "W3",
        "W4",
        "P7"
      ],
      "ownedPaths": [
        "tests/writable-mounted/"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "mounted host and privileged NixOS VM suites covering userspace writes, passthrough writes, namespace mutations, permissions, concurrency, errors, and clean unmount",
        "the unprivileged host reports the exact EPERM blocker without masking it, and the privileged VM proves kernel write passthrough where negotiated",
        "measured write-path latency/throughput with the LeanIn IoSource pump and no dedicated reader/writer threads"
      ],
      "commit": "Verify mounted writable projection end to end"
    },
    {
      "id": "D1",
      "title": "Document LeanIn upgrade and write-capable FUSE support",
      "outcome": "Reader-facing root documentation and the stale package, example, and mounted status pages accurately describe the upgraded LeanIn pin, the core write-operation support, the remaining out-of-scope extended POSIX operations, and the privilege requirements for write passthrough; documented check commands and counts match the final tree.",
      "dependsOn": [
        "U1",
        "G1",
        "W1",
        "W2",
        "W3",
        "W4",
        "W5"
      ],
      "ownedPaths": [
        "README.md",
        "AGENTS.md",
        "ROADMAP.md",
        "examples/cached-projection/README.md",
        "packages/leanin-fuse-device/README.md",
        "tests/mounted/README.md"
      ],
      "profile": "Focused",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "every documented LeanIn pin, check command, count, and write-support status sentence matches the final tree",
        "no documentation advertises an out-of-scope operation or passthrough capability that the tests do not verify"
      ],
      "commit": "Document write-capable FUSE support and LeanIn v0.35.0"
    }
  ]
}
```

Combined dynamic and write-support delivery: the write-support branch was integrated with the
main dynamic-filesystem and notification-`ENOENT` work on one tree, keeping both feature surfaces
and test suites. Shared Provider, Mem, Projection, Wire/Op/Session, Pump, and Passthrough models
reconcile snapshot-pinned reads with live writable mutations, write protocol requests and replies
with notification framing, the async pump handler with dynamic emission and benign notification
`ENOENT` suppression, and read passthrough with write-intent backing opens and userspace writes.
Every LeanIn-dependent package and test pins `v0.35.0` (commit
`919801f4aae2acb81992d727fce05d5dc84fe33e`). The combined documented check commands and counts on
the extended-operations tree are the observed runs: root `fuse-check` 1220 (including `XW1–XW9`),
`fuse-session-check` 964 (including `XS1–XS5`), `FuseProjectionCheck` 752, `FuseMemCheck` 14936
(including `ALIAS1–ALIAS3`, `ALIAS5`, and `ALIAS7–ALIAS9`), `FuseDynamicCheck` 1675
(including `ALIAS4` and `ALIAS6`), `FuseNotificationCheck` 136;
`leanin-fuse-check` 562 (including `ADP19`/`ADP20`); device checks 79, shim contract 101, pump
contract 811 across `PUMP1–PUMP27` (`PUMP25`/`PUMP26`/`PUMP27`); passthrough contract 1706 across
`PASS1–PASS4`, `PASS8–PASS16`, `PASS23–PASS25` (`PASS25`); cached-projection example 866;
writable-projection example 1489 across `WP1–WP19` plus audit; dynamic-projection example 577
plus 7 audit checks; combined integration runner 38 cases (IN1 10, IN2 10, IN3 9, IN4 9) plus
IN5–IN6 static audit phases; and the mounted extended suite `tests/extended-mounted/` with
`XM1–XM11` and its static scope audit. The unprivileged-host `EPERM` blocker for kernel backing
registration remains reported exactly, while privileged read and write passthrough are verified in
the NixOS QEMU guest-root runs.

## 8. Extended operations work-DAG manifest

The extended-operations DAG (`dag/extended-ops`) adds the remaining widely used FUSE operation
surface — `LINK`, `SYMLINK`, `READLINK`, `MKNOD`, `FALLOCATE`, `COPY_FILE_RANGE`, xattrs
(`SETXATTR`, `GETXATTR`, `LISTXATTR`, `REMOVEXATTR`), `FSYNCDIR`, `READDIRPLUS`, `LSEEK`, and
`STATX` — across the pure protocol and model, adapter/device path, reference composition, mounted
verification, and documentation. Operations left out of this DAG are `TMPFILE`, file locks
(`GETLK`/`SETLK`/`SETLKW`), `IOCTL`, `POLL`, `SYNCFS`, and setup/removemapping. The chain
X1 -> X2 -> X3 and the join X5 -> X6 are genuine consumption edges — each layer consumes the
preceding layer's API and the mounted suite consumes adapter and example behavior — so the
frontier is width 1 there by design; X3 (adapter/device dispatch), X4 (reference composition),
and X7 (declarative alias-group helper for tv-fuse hard-linked paths) run in parallel once X2
lands. The JSON manifest below records the manifest and item outcomes as history:

```text
{
  "version": 2,
  "collector": "dag/extended-ops",
  "base": "main",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash -c 'set -e; lake build; lake build fuse-check; lake exe fuse-check; lake build fuse-session-check; lake exe fuse-session-check; for f in tests/FuseProjectionCheck.lean tests/FuseMemCheck.lean tests/FuseDynamicCheck.lean tests/FuseNotificationCheck.lean; do if [ -f \"$f\" ]; then lake env lean --run \"$f\"; fi; done; if [ -d packages/leanin-fuse ]; then (cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check); fi; if [ -d packages/leanin-fuse-device ]; then (cd packages/leanin-fuse-device && lake build); fi; if [ -f tests/device/run.sh ]; then bash tests/device/run.sh --deterministic-only; fi; if [ -f tests/passthrough/run.sh ]; then bash tests/passthrough/run.sh --deterministic-only; fi; if [ -d examples/writable-projection ]; then (cd examples/writable-projection && lake build); fi; if [ -f tests/writable-example/run.sh ]; then bash tests/writable-example/run.sh; fi; if [ -f tests/extended-mounted/run.sh ]; then bash tests/extended-mounted/run.sh; fi'",
  "interfaces": [
    {
      "id": "FOP",
      "name": "extended wire, operation, and session API",
      "owner": "X1",
      "surface": [
        "Fuse/Wire.lean",
        "Fuse/Op.lean",
        "Fuse/Session.lean"
      ]
    },
    {
      "id": "PMODEL",
      "name": "extended pure projection and handler API",
      "owner": "X2",
      "surface": [
        "Fuse/Projection.lean",
        "Fuse/Provider.lean",
        "Fuse/Mem.lean"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "X1",
      "title": "Extended operation protocol and session core",
      "outcome": "The pure Fuse wire, operation, and session layers support the extended operation surface: LINK, SYMLINK, READLINK, MKNOD, FALLOCATE, COPY_FILE_RANGE, SETXATTR, GETXATTR, LISTXATTR, REMOVEXATTR, FSYNCDIR, READDIRPLUS, LSEEK, and STATX requests and their reply payloads; the Linux errno set gains the codes the surface needs (including ENODATA, ERANGE, ELOOP, and EOPNOTSUPP); the kernel ABI fixture binds every added struct layout and sample bytes against <linux/fuse.h>; session dispatch dispatches the new operations, rejects malformed bodies, and still answers unknown opcodes ENOSYS; the pure library performs no IO and imports no LeanIn or Std.Async.",
      "dependsOn": [],
      "ownedPaths": [
        "Fuse/Wire.lean",
        "Fuse/Op.lean",
        "Fuse/Session.lean",
        "Fuse.lean",
        "lakefile.lean",
        "tests/FuseCheck.lean",
        "tests/FuseSessionCheck.lean",
        "tests/abi/",
        "tests/wire.contract.md",
        "tests/session.contract.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "independent <linux/fuse.h> fixture and deterministic wire checks for every added request/reply struct and opcode layout, including variable-length names and xattr payloads",
        "fake-kernel session contracts for dispatch, replies, malformed bodies, and unchanged ENOSYS for unknown opcodes",
        "the pure Fuse library imports no LeanIn, Std.Async, or IO and contains no backend or mount",
        "each ledger outcome carries a pinned behavioral contract or a recorded new-surface/focused-alternative classification"
      ],
      "commit": "Add extended FUSE protocol and session support"
    },
    {
      "id": "X2",
      "title": "Extended pure provider and in-memory handler",
      "outcome": "The pure projection provider and in-memory reference handler model the extended operations without IO: symbolic links with target storage and READLINK, hard links with shared node identity and nlink lifecycle, MKNOD creating regular virtual files with typed refusal for unsupported special types, per-node extended attributes (SETXATTR with create/replace flags, GETXATTR, LISTXATTR, REMOVEXATTR including ENODATA and ERANGE size queries), FALLOCATE on writable virtual content with allocate, keep-size, and punch-hole/zero-range semantics and typed refusal of unsupported modes, COPY_FILE_RANGE between open handles, FSYNCDIR, READDIRPLUS returning entries with attributes and handles, LSEEK for SEEK_SET/SEEK_CUR/SEEK_END/SEEK_DATA/SEEK_HOLE, and STATX attributes; every operation enforces per-node permissions and writable policy and preserves dynamic snapshot, retired-node, and open-handle semantics; the pure library performs no IO and imports no LeanIn or Std.Async.",
      "dependsOn": [
        "X1"
      ],
      "consumes": [
        "FOP"
      ],
      "ownedPaths": [
        "Fuse/Projection.lean",
        "Fuse/Provider.lean",
        "Fuse/Mem.lean",
        "tests/FuseProjectionCheck.lean",
        "tests/FuseMemCheck.lean",
        "tests/FuseDynamicCheck.lean",
        "tests/projection.contract.md",
        "tests/mem.contract.md",
        "tests/write-model.contract.md",
        "tests/dynamic.contract.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "deterministic fake-kernel contracts for symlink/readlink, hard links, mknod, xattr set/get/list/remove, fallocate, copy_file_range, fsyncdir, readdirplus, lseek, and statx including permissions, error paths, and open-handle interactions",
        "per-open and per-operation policy checks preserve existing read-only, dynamic-snapshot, and writable behavior",
        "the pure library imports no LeanIn, Std.Async, or IO and performs no backend or mount work"
      ],
      "commit": "Add extended operations to the pure provider and memory handler"
    },
    {
      "id": "X3",
      "title": "Adapter and device dispatch for extended operations",
      "outcome": "The LeanIn adapter and native device package dispatch the extended operations as Lean tasks through the existing async Pump.Handler and IoSource pump: LINK, SYMLINK, READLINK, MKNOD, FALLOCATE, COPY_FILE_RANGE, xattr, FSYNCDIR, READDIRPLUS, LSEEK, and STATX requests reach the pure handler and their replies are encoded and written with bounded in-flight work, interrupts, framing, dynamic invalidation emission, notification-ENOENT suppression, and clean shutdown; kernel backing passthrough continues to cover read and write data while extended metadata and namespace operations are served by the userspace handler; deterministic adapter/device contracts and a mounted host smoke verify the extended operations; the unprivileged host keeps the exact EPERM backing blocker and the privileged NixOS VM passthrough path remains valid; no dedicated reader/writer threads are introduced.",
      "dependsOn": [
        "X1",
        "X2"
      ],
      "consumes": [
        "FOP",
        "PMODEL"
      ],
      "ownedPaths": [
        "packages/leanin-fuse/LeanInFuse.lean",
        "packages/leanin-fuse/LeanInFuse/",
        "packages/leanin-fuse/tests/",
        "packages/leanin-fuse-device/LeanInFuseDevice.lean",
        "packages/leanin-fuse-device/LeanInFuseDevice/",
        "packages/leanin-fuse-device/c/",
        "packages/leanin-fuse-device/tests/",
        "tests/device/",
        "tests/passthrough/"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "adapter/device deterministic contracts and mounted host smoke covering the extended operations through Pump.Handler and the native shim",
        "read/write kernel passthrough remains green; the unprivileged host reports the exact EPERM backing blocker without masking it",
        "no dedicated reader/writer thread or foreign-thread workaround remains; the pump uses LeanIn IoSource"
      ],
      "commit": "Dispatch extended operations through the LeanIn adapter and device pump"
    },
    {
      "id": "X4",
      "title": "Extended writable-projection reference composition",
      "outcome": "The writable cached-projection reference example and its deterministic checks exercise the extended operation surface over the public Fuse.Provider, Fuse.Mem, and Fuse.Projection primitives: symlink and readlink, hard links, mknod, per-node xattrs, fallocate, copy_file_range, fsyncdir, readdirplus, lseek, and statx compose with cache write-through, synthetic .metadata.json, and per-open permission policy without adding any cache, metadata, permission, or extended-operation backend API to the library; the composition checks run with fake storage and metadata sources and no network, clock, sleep, or mount.",
      "dependsOn": [
        "X2"
      ],
      "consumes": [
        "PMODEL"
      ],
      "ownedPaths": [
        "examples/writable-projection/",
        "tests/writable-example/"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "composition checks over public primitives for each extended operation, including interactions with cache write-through, metadata virtual files, and per-open permissions",
        "no cache/download/metadata/permission/extended-operation backend API is added to the Fuse library; any missing primitive is recorded as a library gap",
        "the example checks run without network, clock, sleep, or a mount"
      ],
      "commit": "Exercise extended operations in the writable projection example"
    },
    {
      "id": "X5",
      "title": "Mounted extended-operation end-to-end verification",
      "outcome": "A mounted end-to-end suite verifies the extended operations through the LeanIn IoSource pump and native shim: symlink creation and readlink, hard links, mknod, xattr set/get/list/remove with create/replace and ERANGE behavior, fallocate, copy_file_range, fsyncdir, readdirplus, lseek, and statx behave on a mounted filesystem; the unprivileged host run reports the exact backing-registration EPERM blocker while serving userspace operations, and a privileged NixOS QEMU guest-root run verifies the path with kernel backing passthrough; the suite reports the mount tool, negotiated protocol version, and latency/throughput metrics and unmounts cleanly on every path.",
      "dependsOn": [
        "X3",
        "X4"
      ],
      "ownedPaths": [
        "tests/extended-mounted/"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "mounted host and privileged NixOS VM suites covering each extended operation, permissions, error paths, and clean unmount",
        "the unprivileged host reports the exact EPERM blocker without masking it, and the privileged VM proves the passthrough path stays valid",
        "measured latency/throughput with the LeanIn IoSource pump and no dedicated reader/writer threads"
      ],
      "commit": "Verify extended FUSE operations mounted end to end"
    },
    {
      "id": "X7",
      "title": "Declarative alias-group helper for hard-linked file paths",
      "outcome": "The pure provider exposes a declarative alias-group helper on top of Entry.linkGroup for read-only projected file leaves: membership can be set or replaced so aliases resolve to one canonical file node with st_nlink derived from the effective member count on each snapshot refresh, including adding and removing aliases; content, attribute, extended-attribute, and metadata changes propagate to all effective members; the helper rejects directory members and directories are never bound as shared nodes even when a raw entry carries a linkGroup; read-only entries continue to refuse LINK, UNLINK, RENAME, and write operations; existing snapshot reconciliation keeps a shared node id live while any alias survives and retires it only when the last alias drops; and single-path behavior without a link group is unchanged. Deterministic checks cover nlink recount on add/remove, last-alias retirement, content and xattr propagation, cross-directory and remapped aliases, directory-linkGroup rejection, and read-only refusals.",
      "dependsOn": [
        "X2"
      ],
      "consumes": [
        "PMODEL"
      ],
      "ownedPaths": [
        "Fuse/Provider.lean",
        "Fuse/Mem.lean",
        "tests/FuseProjectionCheck.lean",
        "tests/FuseMemCheck.lean",
        "tests/FuseDynamicCheck.lean",
        "tests/projection.contract.md",
        "tests/mem.contract.md",
        "tests/dynamic.contract.md"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "deterministic fake-kernel contracts for alias-group membership set/replace, nlink derived from effective member count at refresh, add/remove alias recount, and last-alias node retirement",
        "content, attribute, xattr, and metadata propagation across aliases and rejection of directory members and directory-linkGroup sharing",
        "read-only refusals for LINK, UNLINK, RENAME, and write operations remain; single-path behavior is unchanged; the pure library imports no LeanIn, Std.Async, or IO"
      ],
      "commit": "Add declarative alias groups and nlink recount to the pure provider"
    },
    {
      "id": "X6",
      "title": "Document extended operation support and remaining boundaries",
      "outcome": "Reader-facing root, package, example, and mounted documentation accurately describe the extended operation support (LINK, SYMLINK, READLINK, MKNOD, FALLOCATE, COPY_FILE_RANGE, SETXATTR, GETXATTR, LISTXATTR, REMOVEXATTR, FSYNCDIR, READDIRPLUS, LSEEK, STATX), the declarative alias-group helper and hard-link semantics for projected paths, the operations still out of scope (TMPFILE, file locks, IOCTL/POLL, SYNCFS, setup/removemapping), the documented check commands and counts matching the final tree, and the unchanged passthrough privilege requirements; the stale audit expectations and allowlists for the combined tree are refreshed with their detectors intact.",
      "dependsOn": [
        "X1",
        "X2",
        "X3",
        "X4",
        "X5",
        "X7"
      ],
      "ownedPaths": [
        "README.md",
        "AGENTS.md",
        "ROADMAP.md",
        "examples/writable-projection/README.md",
        "packages/leanin-fuse-device/README.md",
        "tests/mounted/README.md",
        "tests/writable-mounted/README.md",
        "tests/device/docs_audit.sh",
        "tests/example/audit.sh",
        "tests/dynamic-example/audit.sh",
        "tests/mounted/scope_audit.sh",
        "tests/writable-example/audit.sh",
        "tests/writable-mounted/scope_audit.sh",
        "tests/passthrough/PassthroughScopeCheck.sh",
        "tests/extended-mounted/scope_audit.sh"
      ],
      "profile": "Focused",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "every documented operation list, out-of-scope list, check command, count, and status sentence matches the final tree",
        "no documentation advertises an operation or capability the tests do not verify",
        "all documented and refreshed audits pass on the final tree"
      ],
      "commit": "Document extended FUSE operation support and remaining boundaries"
    }
  ]
}
```

Extended-operations delivery: X1 added the extended wire/operation/session protocol surface and
`Fuse.setxattrExt`/`negotiatedFlags` SETXATTR layout selection, X2 added the pure provider and
in-memory handler support for symbolic links, hard links (`linkGroup`), per-node xattrs,
`MKNOD`, `FALLOCATE`, `COPY_FILE_RANGE`, `FSYNCDIR`, `READDIRPLUS`, `LSEEK`, and `STATX`, X3
dispatched the extended operations through the LeanIn adapter and native pump, X4 composed them in
`examples/writable-projection`, X5 added the mounted `tests/extended-mounted/` suite with
`XM1–XM11`, and X7 added the declarative `Fuse.Provider.setAliasGroup` helper over `linkGroup` with
nlink recount, propagation, read-only refusals, directory rejection, and last-alias retirement.
X6 refreshed the reader-facing root, package, example, and mounted documentation and the combined
scope/documentation audits, including the remaining unsupported boundary (`TMPFILE`, file locks
`GETLK`/`SETLK`/`SETLKW`, `IOCTL`/`POLL`, `SYNCFS`, setup/removemapping) and the unchanged
`CAP_SYS_ADMIN` privilege requirements, with extended operations continuing in userspace when
backing registration is blocked. Full POSIX ACLs and cache writeback remain out of scope
separately from the named unsupported operations.

## 9. Shared-runtime task entries work-DAG manifest

This DAG removes hidden runtime creation from the LeanIn adapter and FUSE device libraries and
moves every runtime owner to the caller: the libraries expose only runtime-agnostic
`LeanIn.Task.Async` entries (`Adapter.runAsync`, `Pump.runAsync`, and the README-described
`Device.runSourcesAsync`/`runDescriptorsAsync`/`runMountedAsync`), while mounted test servers and
the package checks create their own explicit runtime at their entry point. The single JSON block
below records the manifest for `dag/shared-runtime`:

```text
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#proposal",
      "reason": "R1 also updated the dynamic-example check for the removed Pump.run and the package root module docstring; record the authorized scope",
      "changes": [
        {
          "item": "R1",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "packages/leanin-fuse/LeanInFuse/Adapter.lean",
            "packages/leanin-fuse/tests",
            "packages/leanin-fuse-device/LeanInFuseDevice",
            "packages/leanin-fuse-device/tests",
            "tests/device",
            "tests/integration",
            "tests/passthrough",
            "README.md",
            "AGENTS.md",
            "packages/leanin-fuse-device/README.md"
          ],
          "to": [
            "packages/leanin-fuse/LeanInFuse/Adapter.lean",
            "packages/leanin-fuse/tests",
            "packages/leanin-fuse-device/LeanInFuseDevice.lean",
            "packages/leanin-fuse-device/LeanInFuseDevice",
            "packages/leanin-fuse-device/tests",
            "tests/device",
            "tests/integration",
            "tests/passthrough",
            "tests/dynamic-example",
            "README.md",
            "AGENTS.md",
            "packages/leanin-fuse-device/README.md"
          ]
        }
      ]
    }
  ],
  "collector": "dag/shared-runtime",
  "base": "main",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash -c 'set -e; lake build; lake build fuse-check fuse-session-check; lake exe fuse-check; lake exe fuse-session-check; for f in tests/FuseProjectionCheck.lean tests/FuseMemCheck.lean tests/FuseDynamicCheck.lean tests/FuseNotificationCheck.lean; do if [ -f \"$f\" ]; then lake env lean --run \"$f\"; fi; done; if [ -d packages/leanin-fuse ]; then (cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check); fi; if [ -d packages/leanin-fuse-device ]; then (cd packages/leanin-fuse-device && lake build && lake build leanin-fuse-device-check leanin-fuse-shim-contract-check leanin-fuse-pump-contract-check leanin-fuse-integration-check leanin-fuse-mounted-smoke leanin-fuse-dynamic-contract-check leanin-fuse-passthrough-contract-check leanin-fuse-mounted-passthrough); fi; if [ -f tests/device/run.sh ]; then bash tests/device/run.sh --deterministic-only; fi; if [ -f tests/passthrough/run.sh ]; then bash tests/passthrough/run.sh --deterministic-only; fi; for d in tests/mounted tests/writable-mounted tests/extended-mounted tests/dynamic; do if [ -f \"$d/lakefile.lean\" ]; then (cd \"$d\" && lake build); fi; done; if [ -f tests/device/docs_audit.sh ]; then bash tests/device/docs_audit.sh; fi'",
  "interfaces": [
    {
      "id": "SRT",
      "name": "shared-runtime task entries for pump, mount, and adapter",
      "owner": "R1",
      "surface": [
        "packages/leanin-fuse-device/LeanInFuseDevice/Device.lean",
        "packages/leanin-fuse-device/LeanInFuseDevice/Pump.lean",
        "packages/leanin-fuse/LeanInFuse/Adapter.lean"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "R1",
      "title": "Shared-runtime library entries and explicit-runtime checks",
      "outcome": "LeanInFuse.Adapter and LeanInFuseDevice expose only LeanIn.Task.Async entries on the caller's runtime (Adapter.runAsync, Pump.runAsync, Device.runSourcesAsync, Device.runDescriptorsAsync, Device.runMountedAsync) with no Executor or carrier creation and no LeanIn.Runtime.Io.stop; runMountedAsync validates config before contact, mounts inside the task from explicit MountOptions (read-only or writable, fsname), adopts/registers fuse and stop sources on the calling carrier, delivers the live pump to onPump, and closes the stop descriptor and unmounts once on every exit path; hidden-runtime Adapter.run, Pump.run, Device.runSources, Device.runDescriptors and Device.runMounted are removed; package/system checks, device checks, integration check, passthrough check and mounted-passthrough smoke, plus package/root documentation and device docs audit describe and exercise the shared-runtime entries.",
      "dependsOn": [],
      "ownedPaths": [
        "packages/leanin-fuse/LeanInFuse/Adapter.lean",
        "packages/leanin-fuse/tests",
        "packages/leanin-fuse-device/LeanInFuseDevice.lean",
        "packages/leanin-fuse-device/LeanInFuseDevice",
        "packages/leanin-fuse-device/tests",
        "tests/device",
        "tests/integration",
        "tests/passthrough",
        "tests/dynamic-example",
        "README.md",
        "AGENTS.md",
        "packages/leanin-fuse-device/README.md"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "Adapter.runAsync, Pump.runAsync and Device.runSourcesAsync/runDescriptorsAsync/runMountedAsync run on a caller-owned multi-carrier runtime with concurrent peer tasks; behavior contracts for invalid config, onPump delivery, source adoption on the calling carrier, and single cleanup/unmount",
        "static audit that the libraries contain no Executor.new, Runtime.run/runCarriers/runOn/withCarrierLoop or Runtime.Io.stop calls",
        "package device-check, shim-contract-check, pump-contract-check, passthrough-contract-check, integration-check and mounted-smoke pass on the item tree"
      ],
      "commit": "Expose shared-runtime pump and mount entries without implicit runtimes"
    },
    {
      "id": "R2",
      "title": "Mount servers on caller-owned runtimes",
      "outcome": "The mounted server executables and suites create their own explicit runtime at their entry point and drive the shared-runtime Device entries on it, with no hidden-runtime library calls; mounted read-only, writable, extended, dynamic, and passthrough verification builds and runs with updated READMEs, contract anchors, and scope audits matching the final tree.",
      "dependsOn": [
        "R1"
      ],
      "consumes": [
        "SRT"
      ],
      "ownedPaths": [
        "tests/mounted/",
        "tests/writable-mounted/",
        "tests/extended-mounted/",
        "tests/dynamic/"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "mounted server executables start one explicit Executor/runtime and call Device.runMountedAsync (or runDescriptorsAsync for pre-adopted descriptors), with signal handlers only signaling the registered stop source and cleanup once",
        "tests/mounted, tests/writable-mounted, tests/extended-mounted, tests/dynamic build and their host/static verification passes, including mounted read-only smoke on the host where available",
        "scope audits and READMEs match the final tree (allowlists and anchors updated for the shared-runtime API)"
      ],
      "commit": "Run mounted FUSE servers on explicit caller-owned runtimes"
    }
  ]
}
```

## 10. Shared-runtime task entries delivery

The shared-runtime work DAG (`dag/shared-runtime`, items R1 and R2) landed on the combined tree
for the v0.6.0 release. The `LeanInFuse` adapter and `LeanInFuseDevice` libraries now expose
only runtime-agnostic `LeanIn.Task.Async` entries on the caller's runtime: `Adapter.runAsync`,
`Pump.runAsync`, and the device entries `Device.runSourcesAsync`,
`Device.runDescriptorsAsync`, and `Device.runMountedAsync` with `Device.MountOptions`
(`mountpoint`, `fsname`, `writable`) and `Pump.Error.mountFailed`. The libraries no longer create
an executor, carriers, or a carrier loop and never call `LeanIn.Runtime.Io.stop` (the PUMP15
static audit guards both package libraries against reintroducing those tokens). The old
`Adapter.run`, `Pump.run`, `Device.runSources`, `Device.runDescriptors`, and
`Device.runMounted` entries are removed; `runMountedAsync` validates configuration before
contact, mounts inside the task, adopts/registers sources on the calling carrier, delivers the
live pump to `Pump.Hooks.onPump`, and closes the stop descriptor and unmounts once on every
exit path (mount failure closes the borrowed stop descriptor once, returns `mountFailed`, and
runs no unmount or hooks).

Every mounted server under `tests/mounted/`, `tests/writable-mounted/`,
`tests/extended-mounted/`, and `tests/dynamic/`, together with the device and passthrough
mounted smokes, now creates its own explicit `LeanIn.Sched.Executor` at its entry point and
drives `Device.runMountedAsync`, passing mount options instead of pre-mounting. The device
mounted smoke drives `Device.runMountedAsync` on the caller thread through
`LeanIn.Runtime.runCarriersWait` with 3 carriers (no `LeanIn.Runtime.Io.stop`); the
`tests/passthrough/MountedPassthrough.lean` server and the other mounted servers remain on
their single caller-owned carrier loop (`LeanIn.Runtime.withCarrierLoop`/`runOn`, with
teardown in the server entry). Mounted READMEs, contracts, scope audits, and the
`tests/mounted/stale_api_census.sh` census match the final tree; the device pump contract is
811 cases across `PUMP1–PUMP27`, with PUMP27 covering the shared-runtime entries on
caller-owned runtimes. Pinned LeanIn `v0.35.0` carries the cross-carrier `IoSource` fixes
(`scidonia/leanin` issues #331 retained and #332 included); the device mounted smoke exercises multi-carrier
`LeanIn.Runtime.runCarriersWait` on real `/dev/fuse`, the other mounted servers remain on
their single caller-owned carrier loop, and the `runMountedAsync` API is unchanged.

## 11. LeanIn v0.35.0 pin and multi-carrier mounted verification DAG manifest

This DAG bumps the repository LeanIn pins to v0.35.0 (the cross-carrier IoSource own-wake
patch tracked as `scidonia/leanin` issue #331) and moves the device mounted smoke onto a caller-owned
multi-carrier runtime so real `/dev/fuse` reads exercise the fixed cross-carrier wake path. The single
JSON block below records the manifest for `dag/leanin-pin-0342`:

```text
{
  "version": 2,
  "collector": "dag/leanin-pin-0342",
  "base": "main",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash -c 'set -e; lake build; lake build fuse-check fuse-session-check; lake exe fuse-check; lake exe fuse-session-check; for f in tests/FuseProjectionCheck.lean tests/FuseMemCheck.lean tests/FuseDynamicCheck.lean tests/FuseNotificationCheck.lean; do if [ -f \"$f\" ]; then lake env lean --run \"$f\"; fi; done; (cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check); (cd packages/leanin-fuse-device && lake build && lake build leanin-fuse-device-check leanin-fuse-shim-contract-check leanin-fuse-pump-contract-check leanin-fuse-integration-check leanin-fuse-mounted-smoke leanin-fuse-dynamic-contract-check leanin-fuse-passthrough-contract-check leanin-fuse-mounted-passthrough); bash tests/device/run.sh; bash tests/passthrough/run.sh --deterministic-only; bash tests/passthrough/PassthroughScopeCheck.sh; bash tests/example/run.sh; bash tests/writable-example/run.sh; bash tests/dynamic-example/run.sh; for d in tests/mounted tests/writable-mounted tests/extended-mounted tests/dynamic examples/cached-projection examples/writable-projection examples/dynamic-projection; do if [ -f \"$d/lakefile.lean\" ]; then (cd \"$d\" && lake build); fi; done; bash tests/mounted/scope_audit.sh; bash tests/mounted/stale_api_census.sh; bash tests/writable-mounted/scope_audit.sh; bash tests/extended-mounted/scope_audit.sh; bash tests/integration/run.sh; bash tests/device/docs_audit.sh'",
  "interfaces": [],
  "settlements": [],
  "items": [
    {
      "id": "P1",
      "title": "Pin LeanIn v0.35.0 and verify multi-carrier mounted smoke",
      "outcome": "Every LeanIn-dependent package, example, and mounted/dynamic test package pins and resolves LeanIn v0.35.0 (tag v0.35.0, commit 919801f4aae2acb81992d727fce05d5dc84fe33e) in its lakefile, lake-manifest.json, audit/check assertions, contracts, and documentation; the device mounted smoke drives Device.runMountedAsync on a multi-carrier Runtime.runCarriersWait executor and passes the read-only and writable mounted smokes cleanly, confirming the v0.35.0 IoSource cross-carrier owner-wake fix on real /dev/fuse; ROADMAP, package/root/test docs, scope audits, docs audit, and integration pin checks agree with v0.35.0 and no earlier LeanIn pin assertion or stale single-loop requirement remains.",
      "dependsOn": [],
      "ownedPaths": [
        "packages/",
        "examples/",
        "tests/",
        "README.md",
        "AGENTS.md",
        "ROADMAP.md"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "all nine LeanIn-dependent packages resolve LeanIn v0.35.0 in lakefile and lake-manifest and pass their build/check suites, with no earlier LeanIn pin claim remaining",
        "device mounted smoke read-only and writable runs drive runMountedAsync on a caller-owned multi-carrier Runtime.runCarriersWait executor and finish cleanUnmount=ok under pinned LeanIn v0.35.0; documented base observation is the earlier cross-carrier IoSource hang",
        "root checks, package/device/passthrough/example/dynamic/mounted checks, scope audits, stale-API census, integration runner, and docs audit green on the final tree"
      ],
      "commit": "Pin LeanIn v0.35.0 and verify multi-carrier mounted pump"
    }
  ]
}
```

## 12. LeanIn v0.35.0 pin work-DAG manifest

This DAG bumps the repository LeanIn pins to v0.35.0 (additive Task.Local/TraceContext,
metered lifecycle counters, bounded owner-wait slice, carrying the #332 cross-carrier IoSource
fix) and re-verifies the multi-carrier mounted smoke. The single JSON block below records the
manifest for `dag/leanin-pin-0350`:

```text
{
  "version": 2,
  "collector": "dag/leanin-pin-0350",
  "base": "main",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash -c 'set -e; lake build; lake build fuse-check fuse-session-check; lake exe fuse-check; lake exe fuse-session-check; for f in tests/FuseProjectionCheck.lean tests/FuseMemCheck.lean tests/FuseDynamicCheck.lean tests/FuseNotificationCheck.lean; do if [ -f \"$f\" ]; then lake env lean --run \"$f\"; fi; done; (cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check); (cd packages/leanin-fuse-device && lake build && lake build leanin-fuse-device-check leanin-fuse-shim-contract-check leanin-fuse-pump-contract-check leanin-fuse-integration-check leanin-fuse-mounted-smoke leanin-fuse-dynamic-contract-check leanin-fuse-passthrough-contract-check leanin-fuse-mounted-passthrough); bash tests/device/run.sh; bash tests/passthrough/run.sh --deterministic-only; bash tests/passthrough/PassthroughScopeCheck.sh; bash tests/example/run.sh; bash tests/writable-example/run.sh; bash tests/dynamic-example/run.sh; for d in tests/mounted tests/writable-mounted tests/extended-mounted tests/dynamic examples/cached-projection examples/writable-projection examples/dynamic-projection; do if [ -f \"$d/lakefile.lean\" ]; then (cd \"$d\" && lake build); fi; done; bash tests/mounted/scope_audit.sh; bash tests/mounted/stale_api_census.sh; bash tests/writable-mounted/scope_audit.sh; bash tests/extended-mounted/scope_audit.sh; bash tests/integration/run.sh; bash tests/device/docs_audit.sh'",
  "interfaces": [],
  "settlements": [],
  "items": [
    {
      "id": "P2",
      "title": "Pin LeanIn v0.35.0",
      "outcome": "Every LeanIn-dependent package, example, and mounted/dynamic test package pins and resolves LeanIn v0.35.0 (tag v0.35.0, commit 919801f4aae2acb81992d727fce05d5dc84fe33e) in its lakefile, lake-manifest.json, audit/check assertions, contracts, and documentation; all root, package, device, passthrough, example, dynamic, mounted/dynamic, integration, scope-audit, stale-API-census, and docs-audit checks pass on the final tree under v0.35.0 with the multi-carrier mounted smoke still clean.",
      "dependsOn": [],
      "ownedPaths": [
        "packages/",
        "examples/",
        "tests/",
        "README.md",
        "AGENTS.md",
        "ROADMAP.md"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "all nine LeanIn-dependent packages resolve LeanIn v0.35.0 in lakefile and lake-manifest and pass their build/check suites, with no v0.34.2 pin assertion remaining",
        "device mounted smoke read-only and writable runs drive runMountedAsync on the caller-owned multi-carrier Runtime.runCarriersWait executor and finish protocol=7.45 cleanUnmount=ok under pinned LeanIn v0.35.0",
        "root checks, package/device/passthrough/example/dynamic/mounted checks, scope audits, stale-API census, integration runner, and docs audit green on the final tree"
      ],
      "commit": "Pin LeanIn v0.35.0"
    }
  ]
}
```

## 13. Provider refresh sort work-DAG manifest

This DAG removes the quadratic linear-insertion sorts in `Fuse.Provider.Snapshot.refresh`
(`sortPathsUnique` and `effectiveMetadata`) that stall the first large progressive publish,
replacing them with an O(n log n) path sort and adjacent dedupe while preserving ordering and
first-record-wins semantics. The single JSON block below records the manifest for
`dag/provider-refresh-sort`:

```json
{
  "version": 2,
  "collector": "dag/provider-refresh-sort",
  "base": "main",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash -c 'set -e; lake build; lake build fuse-check fuse-session-check; lake exe fuse-check; lake exe fuse-session-check; for f in tests/FuseProjectionCheck.lean tests/FuseMemCheck.lean tests/FuseDynamicCheck.lean tests/FuseNotificationCheck.lean; do if [ -f \"$f\" ]; then lake env lean --run \"$f\"; fi; done; (cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check); (cd packages/leanin-fuse-device && lake build && lake build leanin-fuse-device-check leanin-fuse-shim-contract-check leanin-fuse-pump-contract-check leanin-fuse-integration-check leanin-fuse-mounted-smoke leanin-fuse-dynamic-contract-check leanin-fuse-passthrough-contract-check leanin-fuse-mounted-passthrough); bash tests/device/run.sh; bash tests/passthrough/run.sh --deterministic-only; bash tests/passthrough/PassthroughScopeCheck.sh; bash tests/example/run.sh; bash tests/writable-example/run.sh; bash tests/dynamic-example/run.sh; for d in tests/mounted tests/writable-mounted tests/extended-mounted tests/dynamic examples/cached-projection examples/writable-projection examples/dynamic-projection; do if [ -f \"$d/lakefile.lean\" ]; then (cd \"$d\" && lake build); fi; done; bash tests/mounted/scope_audit.sh; bash tests/mounted/stale_api_census.sh; bash tests/writable-mounted/scope_audit.sh; bash tests/extended-mounted/scope_audit.sh; bash tests/integration/run.sh; bash tests/device/docs_audit.sh'",
  "interfaces": [],
  "settlements": [],
  "items": [
    {
      "id": "F1",
      "title": "Eliminate quadratic provider refresh sorting",
      "outcome": "Fuse.Provider Snapshot.refresh sorts changed/removed paths and effective metadata with an O(n log n) path sort and linear adjacent dedupe instead of linear insertion into a sorted list, preserving exact ordering and first-record-wins dedupe semantics; a large progressive publish (100k changed paths, ~4k metadata records) completes in linear-logarithmic time rather than pegging a carrier for minutes; Provider check coverage pins the ordering/dedup equivalence and large-input performance, and root/package/device/example/mounted/integration/docs checks stay green.",
      "dependsOn": [],
      "ownedPaths": [
        "Fuse/Provider.lean",
        "tests/",
        "README.md",
        "AGENTS.md",
        "ROADMAP.md"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "large-input Provider refresh check (100k changed paths and thousands of metadata records) completes within a small deterministic bound on the fixed tree while the base tree takes quadratic time/grows superlinearly; semantics check proves sorted unique order and first-metadata-wins equivalence with the old insertion behavior",
        "root checks and package leanin-fuse/device checks pass; full manifest gate green"
      ],
      "commit": "Sort provider snapshot paths and metadata in O(n log n)"
    }
  ]
}
```

## 14. Provider refresh sort delivery (v0.6.3)

`Fuse.Provider.Snapshot.refresh` replaces the quadratic linear-insertion sorts in
`effectiveMetadata` and `sortPathsUnique` with a stable comparator-parameterized merge sort
(O(n log n)) plus linear adjacent dedupe keeping the first `.metadata.json` record on duplicate
paths. Path ordering remains component-wise `String.compare`. `dedupeSorted` now uses the same
tail-recursive linear dedupe, and `insertChildSortedList` is unchanged (refresh inserts only
genuinely added children; the large publish's directories have moderate fan-out, and this is not
the quadratic path). The pure module still imports only `Fuse.Projection`.

The `FuseDynamicCheck` suite is 1675 cases; DYN18 adds 8 cases covering unsorted changed/removed
ordering and dedupe, first-record-wins duplicate metadata on initial and refreshed resolve, no-op
when only a shadowed duplicate changes, and a 100,000-leaf / 3,987-metadata refresh whose elapsed
bound is 30,000 ms. Measured performance: the fixed implementation completes that refresh in
~4.8 s on this host, while the prior linear-insertion implementation did not complete the same
100,000-leaf / 3,987-metadata input within 120 s and took ~35.4 s on a 12,000-leaf /
500-metadata probe against a 4 s bound (fixed ~0.8 s).
