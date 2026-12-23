# A FUSE driver for Lean — protocol core, model, and LeanIn adapter

Status: roadmap P1–P7 and dynamic-filesystem items N1–N4 landed and are tagged `v0.2.0` (the
filesystem remains read-only with no write support). Follow-up release DAG `dag/dynamic-example`
(items E1–E2) added the dynamic cached-projection reference example and its reader-facing
integration guidance and shipped as `v0.3.0`. The follow-up release DAG `dag/notify-enoent`
(F1 code and F2 documentation, target v0.3.1) adds benign libuv `ENOENT` suppression for valid
FUSE notification writes in the ordered writers and documents the refresh-concurrency and
per-`UserScope` cache-root guidance. The pure `Fuse` library provides
wire/session codecs, the projection and provider model, immutable per-scope dynamic snapshots,
stable/retired node lifecycle, pinned handles and directory streams, and the in-memory reference
filesystem (`Fuse.Wire`, `Fuse.Op`, `Fuse.Session`, `Fuse.Projection`, `Fuse.Provider`,
`Fuse.Mem`); `packages/leanin-fuse` provides the transport-neutral adapter, fake device, and
`LeanInFuse.Dynamic` state cell/refresher/sink integration; `packages/leanin-fuse-device` provides
the native mount shim, LeanIn `IoSource` pump with dynamic invalidation emission and zero-validity
replies, and kernel passthrough backing adapter; `examples/cached-projection` is the static
consumer reference composition; `examples/dynamic-projection` is the dynamic refresh reference
composition; `tests/mounted/` verifies the unprivileged host blocker and the privileged NixOS QEMU
guest-root path; `tests/dynamic/` verifies deterministic dynamic contracts and the live mounted
refresh path (see `tests/dynamic/README.md`); and `tests/dynamic-example/` verifies the dynamic
example with 577 deterministic cases and 7 audit checks. This note records what the Linux FUSE
kernel interface requires, the pure model and its verification, the LeanIn adapter shape, and the
delivered roadmap.

End goal: a read-only FUSE filesystem serving a user-scoped file cache, with dynamic permissions
checked on every open. One mount mixes backing files (which can use kernel FUSE passthrough so
reads happen in-kernel), remapped or shadowed entries, and synthetic virtual files generated from
metadata (for example `.metadata.json`) that have no corresponding file on disk. Each node has its
own owner and permission attributes, and every operation is handled as a LeanIn task while the
root package remains FFI-free and backend-free.

References measured against:

- LeanIn releases measured during exploration through `v0.29.2`; the delivered packages pin
  `v0.34.0`.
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

1. **Device integration.** LeanIn now has generic `IoSource` support on release/0.31.0 (commit
   `eb4b065`): carrier-loop readiness, one-shot read/write over `ByteArray`, exact-ticket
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
the follow-up `dag/notify-enoent` DAG (F1–F2) targets v0.3.1 and includes no write-support path.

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
  Read-write later adds `CREATE`, `MKDIR`, `WRITE`, `UNLINK`, `RMDIR`, `RENAME2`, `SETATTR`,
  `FLUSH`, `FSYNC`, and eventually `READDIRPLUS`, `STATX`, and others.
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
  headers, with fixed offsets and total checked decoders. A short or malformed buffer returns a
  typed error rather than indexing unchecked. (Landed; `DecodeError.malformed` covers structurally
  invalid framing.)
- **`Fuse.Op`** — typed requests and replies for the supported operation subset, plus the
  negative-errno representation. Wire codecs translate between these values and `ByteArray`.
  (Landed; read-only typed requests/replies, total checked `decodeRequest`, canonical
  `encodeRequest`, and `encodeReply`.)
- **`Fuse.Session`** — pure protocol state machine. It starts uninitialized, negotiates `INIT`
  parameters once, tracks pending request ids for `INTERRUPT` and reply correlation, emits typed
  actions (dispatch an operation, encode a reply, close), handles `FORGET` with no reply, answers
  unknown opcodes with `ENOSYS`, and moves to destroyed after `DESTROY`. (Landed; `Fuse.Session`
  exports `Config`, `Phase`, `State`, `Action`, `StepResult`, `init`, `onMessage`, `onReply`, and
  read-only state observations.)
- **Projection model** — mixed node kinds in one tree: directory, backing file (passthrough
  eligible), and virtual file (served by userspace `READ`; for example generated `.metadata.json`).
  Each node carries `uid`, `gid`, `mode`, timestamps, and validity. `OPEN` is the authorization and
  routing decision point: allow as passthrough, allow as virtual handle, or deny. Virtual handles
  snapshot or version generated content so `GETATTR` size and `READ` offsets agree. (Landed.)
- **`Fuse.Mem`** — pure in-memory reference filesystem and provider over explicit state: inode
  table, directory entries, backing and virtual nodes, file bytes, open handles, offsets, policy
  decisions, and lookup counts. It performs no real filesystem access. (Landed.)
- **Fake kernel harness** — a deterministic driver that sends encoded requests into the session
  and asserts on the captured reply bytes. It drives `Session` plus `Mem` and the projection
  provider without `/dev/fuse` and without a mount. (Landed: `fuse-session-check`,
  `FuseProjectionCheck`, and `FuseMemCheck` under `tests/`.)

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

LeanIn's release/0.31.0 IoSource work (commit `eb4b065`) provides owned/borrowed
adopt/register, carrier-loop readiness, one-shot read/write over `ByteArray`, exact-ticket
withdrawal, close safety, and a `rawFd?` accessor; it deliberately contains no writev and no FUSE
protocol knowledge. Its contract determines the FUSE pump:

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
readers, and passthrough data paths. The mount shim reports the mount tool and negotiated protocol
version. FUSE framing, passthrough ioctl, the `fusermount3` handshake, and interrupt semantics stay
in this repository either way.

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
   the carrier-loop pump over LeanIn's generic IoSource API (pinned at release/0.31.0 commit
   `eb4b065`): one request per read, one complete reply per write with short-write abort, separate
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
P3; P5 follows P1, P2, and P4; P6 follows P2; P7 follows P4, P5, and P6. Write operations, full
POSIX ACLs, and cache writeback are outside this goal unless they become a measured prerequisite.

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
`enoent?`. The device pump contract is 261 cases (PUMP10 14, PUMP11 39) and the passthrough
adapter contract is 649 cases (PASS9 18, PASS10 32). F2 documented the suppression, the shared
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
- **LeanIn version pin.** The adapter packages pin released LeanIn tag `v0.34.0` rather than
  depending on `main`; upstream `v0.32.1` is available for a later pin bump.

## 7. Work-DAG manifest for the projection foundation

This manifest covers the whole path from the pure model through the mounted user-scoped cached
projection and dynamic-filesystem verification; all items P1–P7 and N1–N4 have landed, the
dynamic-example E1–E2 delivery shipped as v0.3.0, and the JSON block below is the follow-up
`dag/notify-enoent` manifest (F1–F2, target v0.3.1) whose F1 has landed. The real
device pump uses LeanIn's generic `IoSource` support pinned at release/0.31.0 rather than a
dedicated reader/writer-thread workaround. The JSON
block is the plan of record:

```json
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
