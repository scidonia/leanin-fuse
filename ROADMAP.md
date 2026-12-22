# A FUSE driver for Lean — protocol core, model, and LeanIn adapter

Status: exploration and partial implementation. `Fuse.Wire` wire codecs and the C kernel-ABI
fixture have landed, along with the typed read-only operation and reply codecs (`Fuse.Op`) and the
pure protocol session state machine (`Fuse.Session`) driven by the `fuse-session-check` fake-kernel
executable. The in-memory reference filesystem (`Fuse.Mem`), adapter package, backend/mount
support, and mounted checks remain. This note records what the Linux FUSE kernel interface
requires, the pure model and its verification, the LeanIn adapter shape that needs no generic fd
support in LeanIn, and the end-to-end roadmap.

End goal: a read-only FUSE filesystem serving a user-scoped file cache, with dynamic permissions
checked on every open. One mount mixes backing files (which can use kernel FUSE passthrough so
reads happen in-kernel), remapped or shadowed entries, and synthetic virtual files generated from
metadata (for example `.metadata.json`) that have no corresponding file on disk. Each node has its
own owner and permission attributes, and every operation is handled as a LeanIn task while the
root package remains FFI-free and backend-free.

References measured against:

- LeanIn checkout `v0.20.0` (`b9ec88b`), with release tags through `v0.29.2`;
  `leanin-quic` pins `v0.29.0`.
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

1. **Device integration.** LeanIn's I/O layer is a libuv loop over sockets, pipes, processes and
   signals; it exposes no generic descriptor or `/dev/fuse` handle. A first adapter can hand-roll
   the device boundary with dedicated Lean threads and a small C shim, without changing LeanIn.
   That workaround is sufficient for correctness and for the first mounted goal, but it is real
   engineering we own (two threads per mount, a cross-thread handoff, and shutdown code); measure
   it before treating upstream generic fd support as unnecessary.
1. **FUSE protocol breadth and kernel semantics.** The kernel ABI is fixed-layout binary
   structures; `INIT` capability negotiation, inode lookup refcounts, open handles, `READDIR`
   packing and offsets, `INTERRUPT` handling, and caching flags each need explicit treatment.
   A read-only in-memory slice is realistic first; a production-grade POSIX filesystem is much
   larger.

The pure model deliberately touches no backend and no device. `Fuse.Session` and the in-memory
reference filesystem are tested through a fake kernel/transport that exchanges bytes.
Landing and checked today: `Fuse.Wire`, `Fuse.Op`, and `Fuse.Session`; `Fuse.Mem` and the full
model harness remain to be built. No backend, LeanIn adapter, mount, or passthrough path exists yet.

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
  snapshot or version generated content so `GETATTR` size and `READ` offsets agree. (Planned.)
- **`Fuse.Mem`** — pure in-memory reference filesystem and provider over explicit state: inode
  table, directory entries, backing and virtual nodes, file bytes, open handles, offsets, policy
  decisions, and lookup counts. It performs no real filesystem access. (Planned.)
- **Fake kernel harness** — a deterministic driver that sends encoded requests into the session
  and asserts on the captured reply bytes. It drives `Session` plus `Mem` and the projection
  provider without `/dev/fuse` and without a mount. (The session-only `fuse-session-check` executable
  has landed under `tests/`; the combined model harness is planned.)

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

## 4. LeanIn adapter without generic fd support

The adapter package (`packages/leanin-fuse`, planned) turns dispatched operations into LeanIn
tasks and moves bytes between the runtime and `/dev/fuse`. It can be built without modifying
LeanIn.

### Device boundary

A small C shim, compiled as an `extern_lib` by the adapter package, exposes message-level
operations only:

- open/mount and unmount (through `fusermount3` or a privileged `mount(2)` path);
- poll readiness on `/dev/fuse` plus a stop descriptor;
- one blocking read returning one request as `ByteArray`;
- one blocking `writev` of one complete reply (header plus payload as separate buffers);
- signal-to-stop-descriptor plumbing for clean shutdown.

The API stays message-oriented rather than a byte stream: `/dev/fuse` preserves request and reply
boundaries, and a generic stream abstraction would mis-model framing. A `FakeDevice` with the
same `readMessage`/`writeReply`/`close` contract drives the LeanIn adapter in checks without a
mount.

### Off-engine threads and tasks

1. **Reader thread.** A Lean-created dedicated thread (`IO.asTask … Task.Priority.dedicated`,
   the same mechanism LeanIn's `BlockingPool` uses) polls `[fuse_fd, stop_fd]`, reads one
   request, converts it to a `ByteArray`, and places it in a bounded request queue. A raw C
   thread is avoided because it must not touch Lean objects.
1. **Dispatcher.** Either the reader calls `Runtime.Handle.spawn` per request, or it pushes into
   a bounded locked queue and wakes one carrier-side dispatcher only when no dispatcher is
   active. The dispatcher drains a batch and spawns one LeanIn task per request using
   `LeanIn.Task.Async.spawn` on the carrier. A task decodes the request, calls the filesystem
   handler (`Fuse.Mem` first, an async backend later), encodes the reply, and enqueues it.
1. **Writer thread.** A second dedicated Lean thread pops replies from a bounded queue and
   performs one `writev(header, payload)` per reply. Each write to `/dev/fuse` must be one
   complete reply; a short or failed write aborts the connection rather than writing a remainder
   as a second message.
1. **Back-pressure.** Bound in-flight requests with a queue limit or credit count. Before the
   reader consumes more requests, a full queue makes it stop reading, which pushes back on the
   kernel. The stop descriptor must still wake the reader while it is parked or stopped.

Measured LeanIn costs that shape this design (recorded in LeanIn's `docs/PERFORMANCE.md`):

| LeanIn operation | Recorded cost | Implication |
| --- | --- | --- |
| task spawn + await round trip | 1.0–1.4 µs | per-request task overhead is small for non-trivial handlers |
| 10 000 tasks spawn + join | 7.7–11.1 ms | a task per request is affordable |
| `Handle.spawn` from a non-carrier thread | 7–13 µs, plus 2–3 µs wake | avoid one foreign spawn per request at high throughput; batch through a dispatcher |
| `BlockingPool` trivial spawn-and-await | 34.7–40.1 µs per job | do not route FUSE read/reply framing through the blocking pool |

`BlockingPool` remains the right route for finite, genuinely blocking backing operations (local
disk or synchronous client calls), not for the infinite reader loop: a pool job cannot be
cancelled and `shutdownAndWait` waits for its jobs. The dedicated reader uses an explicit stop
descriptor and is joined on shutdown.

### Shutdown and lifecycle

The adapter owns mounting, the device descriptors, the executor and both threads. On `DESTROY`,
unmount, or a termination signal: stop admitting requests, wake the reader through the stop
descriptor, cancel or drain in-flight tasks, flush queued replies, close/unmount, and join both
threads before the runtime run returns. The runtime can be driven with `Runtime.runCarriers` for
multiple carriers or `Runtime.run` for one; reader/writer threads reach the executor through a
`Runtime.Handle` built from the same executor.

### LeanIn upstream boundary

LeanIn currently exposes no public generic pollable-descriptor handle. The first adapter therefore
owns the `/dev/fuse` reader and writer boundary itself, using dedicated Lean threads, a bounded
queue, and the runtime's foreign-thread submission path. That is enough to reach the goal, but it
is not merely a performance detail: it adds two OS threads per mount, cross-thread handoff cost,
and queue/shutdown lifecycle code that lives in this repository.

Measure that boundary early (with the fake device and a second measurement under a real mount).
If the handoff or thread count is acceptable for the target workload, generic fd support can stay
optional. If it dominates latency or throughput, the shared, non-FUSE-specific improvement is a
generic pollable-descriptor capability in LeanIn so a carrier loop can drive `/dev/fuse` directly.
libuv can supply readiness (`uv_poll` on Linux character devices) and async file operations, but
it does not speak FUSE or mount filesystems, and LeanIn's current shim exposes no generic
descriptor handle. FUSE framing, passthrough ioctl, the `fusermount3` handshake, and interrupt
semantics stay in this repository either way.

## 5. End-to-end roadmap: user-scoped cached read-only projection

The target workload is a read-only FUSE filesystem over a per-user cache. A directory combines
backing files, remapped or shadowed entries, and synthetic virtual files (for example a generated
`.metadata.json` backed by a metadata database, with no corresponding file on disk). Each node
carries its own `uid`/`gid`/`mode`; authorization is evaluated on every `OPEN` against the caller's
current permissions. Backing files may use kernel passthrough so reads bypass userspace; virtual
files are served by userspace `READ`; both kinds coexist on one mount. All operations run as
LeanIn tasks; the root package stays FFI-free and backend-free.

Landed foundations: scaffold, `Fuse.Wire` with the C kernel-ABI fixture, `Fuse.Op` typed read-only
codecs, and `Fuse.Session` (the `fuse-session-check` executable runs 168 cases). The remaining
work is dependency-ordered below.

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
1. **P3 — LeanIn adapter with fake device.** Add the message-level device interface
   (`readMessage`, `writeReply`/writev, close/stop), fake device, per-request LeanIn tasks, bounded
   request/reply queues, dispatcher, handle table, shutdown drain, and reply correlation. Measure
   foreign-thread submission and batching early to validate the no-upstream-fd path.
1. **P4 — Native shim and mount lifecycle.** Add the `/dev/fuse` C shim (`poll`, one request per
   `read`, one complete `writev` reply, stop wake), `fusermount3` mount/unmount with `SCM_RIGHTS`,
   signal handling, and mounted read-only smoke over the in-memory provider (`ls`, `cat`, concurrent
   readers, clean unmount).
1. **P5 — Kernel passthrough path.** Implement `FUSE_DEV_IOC_BACKING_OPEN`, backing fd/id mapping
   and cleanup, `FOPEN_PASSTHROUGH`, and `backing_id` replies; verify mixed backing/virtual trees
   and that backing-file data reads stay in kernel while virtual files still dispatch `READ`.
1. **P6 — Real cache, metadata, and permission backend.** Implement the user-scoped cache/download
   store, download on miss through the blocking pool, metadata database to virtual
   `.metadata.json` generation, and the changing permission store checked on every open. Keep it
   read-only and isolate it behind the P2 provider interface; define locking and invalidation on
   policy change.
1. **P7 — End-to-end goal verification and hardening.** Run mounted multi-user contracts: changing
   permissions between opens, mixed passthrough and virtual files, `.metadata.json`, shadowed and
   remapped paths, cache misses, concurrent opens, error paths, graceful shutdown/unmount, and
   latency/throughput measurement. Decide whether the LeanIn generic pollable-fd path (P8) is
   warranted.
1. **P8 — Optional LeanIn pollable-fd adoption.** If measurements justify it, replace the
   hand-rolled device threads/queue with a generic carrier-loop fd capability in LeanIn and remove
   the fallback boundary. This is not a correctness prerequisite and does not change the FUSE
   protocol or projection model.

Dependency shape: P1 is foundational; P2 and P3 can run in parallel after P1; P4 follows P3; P5
follows P1 and P4; P6 follows P2; P7 follows P5 and P6. Write operations, full POSIX ACLs, cache
writeback, and generic fd support in LeanIn are outside this goal unless they become a measured
prerequisite.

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
- **LeanIn version pin.** The adapter package will pin a released LeanIn tag (the repository has
  tags through `v0.29.2`; `leanin-quic` pins `v0.29.0`) rather than depending on `main`.

## 7. Work-DAG manifest for the projection foundation

This blocked manifest covers the pure model, in-memory provider, and transport-neutral adapter
core up to the real-device pump fork. The JSON block is the plan of record for the conductor:

```json
{
  "version": 2,
  "collector": "dag/pure-projection",
  "base": "main",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop \"path:$PWD\" -c bash -c 'set -e; lake build; lake build fuse-check; lake exe fuse-check; lake build fuse-session-check; lake exe fuse-session-check; for f in tests/FuseProjectionCheck.lean tests/FuseMemCheck.lean; do if [ -f \"$f\" ]; then lake env lean --run \"$f\"; fi; done; if [ -d packages/leanin-fuse ]; then (cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check); fi'",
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
      "dependsOn": ["P1"],
      "consumes": ["PRJ"],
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
      "dependsOn": ["P1"],
      "consumes": ["PRJ"],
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
    }
  ]
}
```
