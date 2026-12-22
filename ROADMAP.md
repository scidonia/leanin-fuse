# A FUSE driver for Lean — protocol core, model, and LeanIn adapter

Status: exploration and partial implementation. `Fuse.Wire` wire codecs and the C kernel-ABI
fixture have landed, along with the typed read-only operation and reply codecs (`Fuse.Op`) and the
pure protocol session state machine (`Fuse.Session`) driven by the `fuse-session-check` fake-kernel
executable. The in-memory reference filesystem (`Fuse.Mem`), adapter package, backend/mount
support, and mounted checks remain. This note records what the Linux FUSE kernel interface
requires, the pure model and its verification, the LeanIn adapter shape that needs no generic fd
support in LeanIn, and a proposed order of work.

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
   A generic fd-watch capability is an optimization to consider only if measurements justify it.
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
- **Operation subset.** Read-only first: `LOOKUP`, `GETATTR`, `OPEN`, `READ`, `RELEASE`,
  `OPENDIR`, `READDIR`, `RELEASEDIR`, `FORGET`, `STATFS`, `DESTROY`, and `INIT`. Read-write adds
  `CREATE`, `MKDIR`, `WRITE`, `UNLINK`, `RMDIR`, `RENAME2`, `SETATTR`, `FLUSH`, `FSYNC`,
  `ACCESS`, and eventually `READDIRPLUS`, `STATX`, and others.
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
- **`Fuse.Mem`** — pure in-memory reference filesystem over explicit state: inode table,
  directory entries, chunked file bytes, open handles, offsets, and lookup counts. It is the only
  filesystem implementation in the model and performs no real filesystem access. (Planned.)
- **Fake kernel harness** — a deterministic driver that sends encoded requests into the session
  and asserts on the captured reply bytes. It drives `Session` plus `Mem` without `/dev/fuse`
  and without a mount. (The session-only `fuse-session-check` executable has landed under `tests/`;
  the combined `Session` plus `Mem` harness is planned.)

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

### Later LeanIn fd support

If measurements later show the reader/dispatcher handoff or the two device threads are the
bottleneck, the natural upstream addition is a generic pollable-descriptor capability in LeanIn
so a carrier loop's idle step can drive `/dev/fuse` directly. libuv is a building block for
readiness (`uv_poll` on Linux character devices) and async file operations, but it does not
speak FUSE or mount filesystems, and LeanIn's current shim exposes no generic descriptor handle.
None of this is required for the first mounted driver.

## 5. Proposed order of work

1. **Scaffold.** Package, flake, docs, empty `Fuse` root. (Landed.)
1. **Wire codecs.** `Fuse.Wire` plus the independent C layout fixture for the read-only struct
   subset; checked decode/encode checks and malformed-input checks. (Landed, together with the
   typed `Fuse.Op` codecs in step 3.)
1. **Session core.** `Fuse.Session` with `INIT` negotiation, request/reply correlation,
   `FORGET`, unknown-opcode `ENOSYS`, `INTERRUPT`, and `DESTROY`, driven by a fake kernel
   harness. (Landed; `fuse-session-check` runs 168 cases.)
1. **In-memory model.** `Fuse.Mem` with lookup counts, attributes, directories, file data and
   offsets; read-only session checks over the fake kernel.
1. **LeanIn adapter with fake device.** Per-request tasks, bounded queues, dispatcher, writer
   thread, shutdown drain; deterministic checks without a mount.
1. **Real device and mount.** C shim, `fusermount3` mount/unmount, read-only mounted check
   (`ls`, `cat`, concurrent readers, clean unmount).
1. **Read-write semantics.** Create/mkdir/write/unlink/rmdir/rename/setattr/flush/fsync/access,
   locking and ordering, error mapping.
1. **Hardening and measurement.** Interrupt/cancellation behavior, `READDIRPLUS`/`STATX`,
   capability updates, back-pressure behavior, per-operation latency and throughput compared
   against a libfuse baseline, then decide whether generic fd support in LeanIn is warranted.

### Future direction (planned, not implemented)

These are stated directions for later slices; nothing in the current tree implements them:

- **Read-only cached user-scoped file projection.** A read-only filesystem projecting files scoped
  to a user, with caching, and dynamic per-open permission enforcement evaluated when a handle is
  opened rather than only at mount time.
- **Kernel FUSE passthrough.** Once a mounted adapter exists, a passthrough slice using
  `FOPEN_PASSTHROUGH`, `backing_id`, and `FUSE_DEV_IOC_BACKING_OPEN` so opened files can be backed
  by kernel-side file descriptors. This is a future slice and is not implemented.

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
