# A FUSE driver for Lean — protocol core, model, and LeanIn adapter

Status: roadmap P1–P7 and dynamic-filesystem items N1–N4 landed (v0.2.0 documentation cut; the
filesystem remains read-only with no write support). The pure `Fuse` library provides
wire/session codecs, the projection and provider model, immutable per-scope dynamic snapshots,
stable/retired node lifecycle, pinned handles and directory streams, and the in-memory reference
filesystem (`Fuse.Wire`, `Fuse.Op`, `Fuse.Session`, `Fuse.Projection`, `Fuse.Provider`,
`Fuse.Mem`); `packages/leanin-fuse` provides the transport-neutral adapter, fake device, and
`LeanInFuse.Dynamic` state cell/refresher/sink integration; `packages/leanin-fuse-device` provides
the native mount shim, LeanIn `IoSource` pump with dynamic invalidation emission and zero-validity
replies, and kernel passthrough backing adapter; `examples/cached-projection` is the consumer
reference composition; `tests/mounted/` verifies the unprivileged host blocker and the privileged
NixOS QEMU guest-root path; and `tests/dynamic/` verifies deterministic dynamic contracts and the
live mounted refresh path (see `tests/dynamic/README.md`). This note records what the Linux FUSE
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
  `v0.34.0` (upstream `v0.32.1` is available).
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
mounted host/VM verification, and dynamic deterministic/mounted verification. The repository is
ready for the v0.2.0 documentation tag and includes no write-support path.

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
`examples/cached-projection` (reference composition), `tests/mounted/` (host blocker and
privileged VM verification), and `tests/dynamic/` (deterministic contracts and live mounted
dynamic refresh verification). The dependency-ordered items below are the delivery record.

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
projection and dynamic-filesystem verification; all items P1–P7 and N1–N4 have landed. The real
device pump uses LeanIn's generic `IoSource` support pinned at release/0.31.0 rather than a
dedicated reader/writer-thread workaround. The JSON
block is the plan of record:

```json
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
    }
  ],
  "collector": "dag/dynamic-directories",
  "base": "v0.1.0",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash -c 'set -e; lake build; lake build fuse-check; lake exe fuse-check; lake build fuse-session-check; lake exe fuse-session-check; for f in tests/FuseProjectionCheck.lean tests/FuseMemCheck.lean tests/FuseDynamicCheck.lean; do if [ -f \"$f\" ]; then lake env lean --run \"$f\"; fi; done; if [ -d packages/leanin-fuse ]; then (cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check); fi; if [ -d packages/leanin-fuse-device ]; then (cd packages/leanin-fuse-device && lake build); fi; if [ -d examples/cached-projection ]; then (cd examples/cached-projection && lake build); fi; if [ -f tests/example/run.sh ]; then bash tests/example/run.sh; fi; if [ -d tests/mounted ]; then (cd tests/mounted && lake build); fi; if [ -f tests/dynamic/run.sh ]; then bash tests/dynamic/run.sh; fi'",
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
    },
    {
      "id": "SNAP",
      "name": "dynamic snapshot provider and stable node lifecycle",
      "owner": "N1",
      "surface": [
        "Fuse/Provider.lean",
        "Fuse/Projection.lean",
        "Fuse/Mem.lean"
      ]
    },
    {
      "id": "KINVAL",
      "name": "kernel invalidation notification codec and session action",
      "owner": "N2",
      "surface": [
        "Fuse/Wire.lean",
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
      "outcome": "A separate packages/leanin-fuse-device package mounts and unmounts a read-only FUSE filesystem through /dev/fuse (using fusermount3 and its SCM_RIGHTS handshake when unprivileged), provides the stop descriptor and raw-fd/ioctl hooks, and pumps requests and replies on LeanIn's carrier loop through the generic IoSource API at release/0.31.0 commit eb4b065; the pump preserves one request per read, one complete reply per write with short-write abort, bounded in-flight requests, per-request tasks, reply correlation, and shutdown drain without dedicated reader/writer threads; a mounted smoke check over the in-memory provider exercises ls, cat, concurrent readers, and clean unmount.",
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
        "no dedicated reader/writer thread or foreign-thread workaround remains; the real pump uses LeanIn IoSource at the pinned release/0.31.0 commit"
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
      "id": "N1",
      "title": "Pure dynamic snapshots and stable node lifecycle",
      "outcome": "The pure Fuse.Provider and Fuse.Mem layers support long-lived read-only dynamic projections: an immutable per-scope snapshot with a generation and per-path content versions can be installed atomically while requests observe one snapshot; lookup and directory listing resolve from a per-directory index without scanning all entries, preserve deterministic sorted listings and synthetic .metadata.json, and do not copy the whole tree on an unchanged refresh; surviving unchanged paths keep stable node ids, changed or removed paths retire their ids without reuse, existing open handles keep their pinned content until release while removed paths fail new lookup/open, and per-path cache entries are invalidated only for changed or removed paths with generation-checked fills; static setup and read-only behavior remain intact, and the pure module imports no LeanIn, Std.Async, or IO.",
      "dependsOn": [
        "P2"
      ],
      "ownedPaths": [
        "Fuse.lean",
        "Fuse/Provider.lean",
        "Fuse/Projection.lean",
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
        "pure fake-kernel contracts for add/remove/content-version refresh, atomic snapshot observation, stable and never-reused node ids, removed-path open-handle semantics, per-path cache invalidation, generation-checked fills, and versioned .metadata.json content",
        "per-directory listing/lookup and scale checks over a large snapshot showing no whole-entry scan per lookup and no whole-tree copy on an unchanged refresh",
        "existing wire, session, projection, and mem checks pass; the pure library imports no LeanIn, Std.Async, or IO",
        "a pinned behavioral contract or a recorded new-surface/focused-alternative classification for each ledger outcome"
      ],
      "commit": "Add pure dynamic snapshots and stable node lifecycle"
    },
    {
      "id": "N2",
      "title": "Kernel invalidation notifications",
      "outcome": "The pure wire, operation, and session layers support outbound FUSE kernel invalidation notifications (FUSE_NOTIFY_INVAL_ENTRY and FUSE_NOTIFY_INVAL_INODE as applicable for the negotiated ABI) as unique-0 messages with ABI-conformant encoding verified against the independent C fixture; an adapter-facing notification API accepts validated invalidation requests (parent/name or ino/offset/length) and defines the kernel-visible staleness policy, using zero entry/attribute validity as the fallback bound; existing request/reply and session behavior remain intact.",
      "dependsOn": [
        "P1"
      ],
      "ownedPaths": [
        "Fuse/Wire.lean",
        "Fuse/Op.lean",
        "Fuse/Session.lean",
        "tests/FuseCheck.lean",
        "tests/FuseSessionCheck.lean",
        "tests/FuseNotificationCheck.lean",
        "tests/wire.contract.md",
        "tests/session.contract.md",
        "tests/notification.contract.md",
        "tests/abi/fuse_abi.c"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "independent C fixture layout and sample-byte checks plus pure codec round-trip and malformed-input checks for invalidation notification messages",
        "deterministic notification API/contract checks covering validated parent/name and ino/range requests, unique-0 framing, and the zero-validity staleness policy",
        "existing wire and session checks pass unchanged in behavior",
        "a pinned behavioral contract or a recorded new-surface/focused-alternative classification for each ledger outcome"
      ],
      "commit": "Add kernel invalidation notification support"
    },
    {
      "id": "N3",
      "title": "Dynamic refresh adapter and mounted verification",
      "outcome": "The LeanIn device adapter integrates dynamic snapshots and kernel invalidation: a refresh installs a new provider snapshot off the carrier loop, emits validated invalidation notifications through the IoSource write path, preserves bounded in-flight work and clean shutdown, and keeps existing open handles pinned; a mounted test suite under tests/dynamic verifies without remount that added paths appear, removed paths disappear and fail new opens while existing handles continue, changed content versions rebind to new node ids, per-path cache invalidation and generation-checked fills hold, metadata virtual files update on new opens, concurrent readers see no torn listing, and the unprivileged host reports any exact privilege blocker rather than masking it.",
      "dependsOn": [
        "N1",
        "N2",
        "P4"
      ],
      "consumes": [
        "SNAP",
        "KINVAL"
      ],
      "ownedPaths": [
        "packages/leanin-fuse/",
        "packages/leanin-fuse-device/",
        "tests/dynamic/",
        "tests/device/",
        "tests/passthrough/"
      ],
      "profile": "Assurance",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "deterministic adapter/pump contracts for snapshot refresh, invalidation notification writes, bounded in-flight work, concurrent requests, and clean shutdown",
        "mounted dynamic projection checks over a live mount for add/remove/content replacement, open-handle pinning, cache invalidation, generation-checked fills, .metadata.json versioning, and concurrent readers; report mount tool, protocol version, and any exact privilege blocker",
        "existing device, passthrough, and mounted package builds and checks remain green",
        "a pinned behavioral contract or a recorded new-surface/focused-alternative classification for each ledger outcome"
      ],
      "commit": "Add dynamic refresh adapter and mounted verification"
    },
    {
      "id": "N4",
      "title": "Document dynamic snapshot support for v0.2.0",
      "outcome": "Root documentation and the dynamic verification README accurately describe the dynamic snapshot provider, per-mount scope model, invalidation and staleness policy, node-id/open-handle semantics, and how to run the dynamic checks; documented commands and check counts match the final tree and the branch is ready to tag v0.2.0 without pulling in write-support work.",
      "dependsOn": [
        "N3"
      ],
      "ownedPaths": [
        "README.md",
        "AGENTS.md",
        "ROADMAP.md",
        "tests/dynamic/README.md",
        "packages/leanin-fuse-device/README.md"
      ],
      "profile": "Focused",
      "workflow": "build-first",
      "delivery": "branch",
      "evidence": [
        "every documented dynamic snapshot, staleness, scope, and check-command claim matches the final tree",
        "no documentation advertises behavior or a privilege path the dynamic checks do not verify"
      ],
      "commit": "Document dynamic snapshot support for v0.2.0"
    }
  ]
}
```
