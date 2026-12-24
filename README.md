# leanin-fuse

A Lean 4 FUSE protocol core, pure projection model, and LeanIn adapter for Linux FUSE
filesystems, supporting read-only and writable projections. The root `fuse` package remains pure
and FFI-free; runtime adapters live in separate packages, and consumer examples demonstrate
user-scoped cached read-only and writable projections.

Status: roadmap items P1–P7 and dynamic-filesystem items N1–N4 are landed and tagged `v0.2.0`.
The follow-up `dag/dynamic-example` delivery (dynamic cached-projection reference example and
integration documentation) is landed and tagged `v0.3.0`. The follow-up DAG `dag/notify-enoent`
adds the benign libuv `ENOENT` notification-write suppression in the ordered writers and its
documentation, targeting `v0.3.1`. This remains a read-only filesystem; no write-support path is
included. The repository contains:

- the pure `Fuse` library (`Fuse.Wire`, `Fuse.Op`, `Fuse.Session`, `Fuse.Projection`,
  `Fuse.Provider`, and `Fuse.Mem`), with C kernel-ABI fixtures and deterministic fake-kernel
  checks, including immutable per-scope snapshots, stable/retired node ids, pinned handles and
  directory streams, versioned `.metadata.json`, and kernel invalidation notification framing;
- the transport-neutral `packages/leanin-fuse` adapter core, fake device, and
  `LeanInFuse.Dynamic` state cell/refresher/sink integration;
- the native `packages/leanin-fuse-device` mount shim, LeanIn `IoSource` pump (including dynamic
  invalidation emission and zero-validity replies), and kernel passthrough backing adapter;
- the `examples/cached-projection` reference composition showing how to build download-on-miss,
  per-user caching, virtual `.metadata.json` files, and per-open permission enforcement from the
  public `Fuse` and LeanIn primitives without adding cache/download APIs to the library;
- the `examples/dynamic-projection` reference composition showing per-scope installation and
  refresh over one shared request-handler mutex, external cache/backing invalidation and
  open-handle retirement mapped from `RefreshReport`, and versioned synthetic `.metadata.json`
  files generated from layout metadata paths without adding any `Fuse` or adapter API;
- mounted end-to-end verification under `tests/mounted/`, including unprivileged-host fallback
  evidence and a privileged NixOS QEMU guest-root passthrough run, dynamic projection
  verification under `tests/dynamic/` (deterministic contracts plus a live mounted refresh run),
  and deterministic verification and audit of the dynamic example under `tests/dynamic-example/`.

The runtime packages pin LeanIn at released tag `v0.34.0` (commit
`49e73fd50da0d53ab2f9dbf07b659b24ef84397d`, which provides the `IoSource` primitive).
`ROADMAP.md` records the exploration, design decisions, and the P1–P7, N1–N4, and dynamic-example
E1–E2 delivery history.
Status: roadmap items P1–P7 and the follow-on write-support items U1, G1, A1, W1–W5, and D1 are
landed. All LeanIn-dependent packages pin LeanIn `v0.34.0` (commit
`49e73fd50da0d53ab2f9dbf07b659b24ef84397d`). The repository contains:

- the pure `Fuse` library (`Fuse.Wire`, `Fuse.Op`, `Fuse.Session`, `Fuse.Projection`,
  `Fuse.Provider`, and `Fuse.Mem`), with read and core write protocol support, C kernel-ABI
  fixtures, and deterministic fake-kernel checks;
- the transport-neutral `packages/leanin-fuse` adapter core and fake device;
- the native `packages/leanin-fuse-device` mount shim (`mount` for read-only mounts and
  `mountWritable` for writable mounts), async LeanIn `IoSource` pump, and kernel passthrough
  backing adapter for read-intent and write-intent backing opens;
- the `examples/cached-projection` read-only reference composition showing how to build
  download-on-miss, per-user caching, virtual `.metadata.json` files, and per-open permission
  enforcement from the public `Fuse` and LeanIn primitives without adding cache/download APIs to
  the library;
- the `examples/writable-projection` writable reference composition built on the same public
  primitives: persistent per-user cache, download-on-miss and write-through flow, virtual
  `.metadata.json` files, per-open permission policy, and the core write operations; and
- mounted end-to-end verification under `tests/mounted/` (read-only) and `tests/writable-mounted/`
  (writable), including unprivileged-host fallback evidence and privileged NixOS QEMU guest-root
  passthrough runs.

Core write support covers `WRITE` (overwrite, zero-filled extension, append), `SETATTR`
(size/truncate and timestamps), `CREATE`, `MKDIR`, `UNLINK`, `RMDIR`, `RENAME`, `RENAME2`,
`FLUSH`, `FSYNC`, write-intent `OPEN`, and write-mode kernel passthrough on writable backing
entries. Extended POSIX operations — `LINK`, `SYMLINK`, `READLINK`, `MKNOD`, `FALLOCATE`,
`COPY_FILE_RANGE`, and xattrs — remain out of scope; they decode as unknown opcodes and the session
answers them `ENOSYS`. In the pure model, writable entries are writable virtual files and
directories; backing nodes are non-writable in `Fuse.Mem` and refuse write-intent opens and writes
with `EROFS`. Writeback cache is not implemented or negotiated.

`ROADMAP.md` records the exploration, design decisions, and the P1–P7 and write-support delivery
history.

## Repository shape

| piece | runtime | role |
| --- | --- | --- |
| root `fuse` | none | Linux FUSE wire/session codecs, projection and provider model, in-memory reference filesystem (`Fuse.Mem`), proofs |
| `packages/leanin-fuse` | LeanIn | transport-neutral message device boundary, fake device, per-request LeanIn tasks, bounded request/reply handling, correlation, shutdown drain, `LeanInFuse.Dynamic` state cell/refresher/emission sink |
| `packages/leanin-fuse-device` | LeanIn + C shim | `/dev/fuse` mount/unmount (`fusermount3`/`SCM_RIGHTS`), LeanIn `IoSource` pump, stop descriptor, raw-fd ioctl hook, kernel passthrough backing adapter, dynamic invalidation emission and zero-validity reply policy |
| `examples/cached-projection` | LeanIn | consumer reference composition over public `Fuse` and LeanIn primitives: per-user cache store, download-on-miss through `BlockingPool`, virtual `.metadata.json`, per-open policy evaluation — not library API |
| `examples/dynamic-projection` | LeanIn | dynamic consumer reference composition: per-scope layout install/refresh over one shared `Std.Mutex Fuse.Mem.State` with `StateCell.ofMutex`, `RefreshReport` mapping to content-cache/backing invalidation and open-handle/resource retirement, layout-generated `.metadata.json`, and `Pump.Hooks.onPump`/`Pump.toSink` notification wiring — not library API |
| `tests/` | varies | wire/session/projection/memory/dynamic/notification checks, adapter and device contracts, example composition checks, mounted host/VM suite, dynamic deterministic and mounted suite, dynamic-example check and audit, and C fixtures compiled against `<linux/fuse.h>` |
| root `fuse` | none | Linux FUSE wire/session codecs with read and core write operations, projection and provider model with writable virtual entries and namespaces, in-memory reference filesystem (`Fuse.Mem`), proofs |
| `packages/leanin-fuse` | LeanIn | transport-neutral message device boundary, fake device, per-request LeanIn tasks, bounded request/reply handling, correlation, shutdown drain |
| `packages/leanin-fuse-device` | LeanIn + C shim | read-only and writable `/dev/fuse` mount/unmount (`fusermount3`/`SCM_RIGHTS`), async LeanIn `IoSource` pump, stop descriptor, raw-fd ioctl hook, kernel passthrough backing adapter for read and write backing opens |
| `examples/cached-projection` | LeanIn | read-only consumer reference composition over public `Fuse` and LeanIn primitives: per-user cache store, download-on-miss through `BlockingPool`, virtual `.metadata.json`, per-open policy evaluation — not library API |
| `examples/writable-projection` | LeanIn | writable consumer reference composition over public `Fuse` and LeanIn primitives: per-user cache, download-on-miss and write-through flow, virtual `.metadata.json`, per-open policy, core write operations — not library API |
| `tests/` | varies | wire/session/projection/memory and write-model checks, adapter and device contracts, read-only and writable example composition checks, mounted read-only and writable host/VM suites, and C fixtures compiled against `<linux/fuse.h>` |

The core keeps the same split `sc-http-lean` and `leanin-quic` use: the library defines values and
decisions and performs no I/O; adapters own the device, executor, and tasks.

## Dynamic snapshots, invalidation, and scopes

The read-only dynamic path is documented in `tests/dynamic/README.md`. In summary:

- **Per-scope snapshots.** `Fuse.Provider.Snapshot` is an immutable indexed snapshot with a
  monotone generation; an unchanged refresh preserves the snapshot and generation, a changed
  path rebuilds only its ancestor directory chain, and cache invalidation drops only changed or
  removed paths in the refreshed scope. `Fuse.Mem` reconciles logical-path bindings on
  `installSnapshot`/`refreshSnapshot`: unchanged survivors keep their node ids, changed or
  removed paths retire old ids permanently, and changed paths allocate fresh non-reused ids on
  their next found resolution. A request captures its scope's snapshot once at entry.
- **Scopes on a mount.** Snapshots, versioned metadata and synthetic `.metadata.json` files, and
  cache entries are keyed by `UserScope` (`uid`, `gid`) from the request header. Refreshing one
  scope leaves other scopes intact. The mounted fixture installs primary `{uid=0,gid=0}` and
  secondary `{uid=1000,gid=2000}` snapshots, refreshes only the primary scope, and verifies
  through the server `STATE` report that the secondary scope's metadata stays at version 1.
- **Node ids and open handles.** Root is node id `1`; new ids allocate monotonically from `2`
  and are never reused. Unchanged paths retain their node id across refresh. An open virtual
  handle pins its content snapshot (and version) until release: changed or removed paths do not
  alter already-open handles, while new lookup/open of a removed path returns `NOENT` and a new
  open of a changed path sees the new content under a fresh node id. `OPENDIR` pins the sorted
  listing, child node ids, and offsets for that handle across refreshes; a fresh `OPENDIR`
  observes the new snapshot, and `RELEASEDIR` drops the pinned stream.
- **Invalidation and staleness.** `Fuse.Op` validates and frames entry and inode invalidations as
  unique-0 `FUSE_NOTIFY_INVAL_ENTRY` (code 3, trailing NUL payload) or `FUSE_NOTIFY_INVAL_INODE`
  (code 2) messages. `Fuse.Session.notificationFrame` gates emission on an initialized session
  with negotiated protocol minor at least `12` and reports typed `unavailable`,
  `protocolUnsupported`, or `invalid` refusals. `LeanInFuse.Dynamic.deriveInvalidations`
  deterministically deduplicates old-binding invalidations with entries sorted before inodes
  and no invalidations for added paths. `LeanInFuse.Adapter` and `LeanInFuseDevice.Pump` emit
  accepted frames through the ordered complete-frame write path, return an `EmissionSummary`
  with typed suppressions, wait for admitted emitters during shutdown, and suppress post-close
  emissions without writing. A valid notification frame (unique `0`) whose ordered write fails
  with libuv `ENOENT` (errno `2`) is dropped as a benign suppression and later queued frames
  continue in FIFO order; non-notification replies (even `ENOENT`), other notification errnos,
  short or over-accepted writes, malformed/non-notification framing, and protocol errors remain
  fatal. `SourceFailure.ioErrno`/`enoent?` carry the typed libuv errno classification. Every
  entry/attribute reply carries zero entry and attribute validity (`zeroValidityPolicy`), so
  kernel caching is bounded even when notifications are unsupported, rejected, or lost;
  notifications only shorten visibility.

## Dynamic cached-projection example and integration patterns

`examples/dynamic-projection` is the application-shaped dynamic reference composition, with
deterministic checks and a read-only audit under `tests/dynamic-example/`. It uses the public
dynamic primitives without adding any `Fuse` or adapter API. The three integration patterns it
demonstrates, with concrete references to the public API and the shipped example, are:

- **One shared request-handler mutex with `StateCell.ofMutex`.** Create a single
  `Std.Mutex Fuse.Mem.State`, wrap that exact mutex with `LeanInFuse.Dynamic.StateCell.ofMutex`,
  and pass the same mutex to the request handler (`LeanInFuseDevice.Pump.memHandler` or an
  application handler). Refreshes, generation-checked fills, and request handling then operate
  on one atomic state instead of two views that can diverge. See
  `examples/dynamic-projection/DynamicProjection/Projector.lean` (`Projector.mutex`,
  `Projector.cell`) and `Server.lean` (`Server.handlerOf`); checked by example groups DP2, DP7,
  and DP8.
- **`RefreshReport` and `deriveInvalidations` mapped to external cache, backing, and
  open-handle retirement.** `StateCell.refresh` returns a `RefreshOutcome` carrying the provider
  `RefreshReport` and the deterministic `deriveInvalidations` list (entries sorted before
  inodes; added paths produce no invalidation). A service maps changed/removed paths to delete
  only the old snapshot's invalidated content-cache keys, to pending versioned fill targets
  (refresh itself does not fetch), and to service-side open-handle retirement:
  affected open records are marked retired and each acquired external backing resource is
  retired exactly once, while already-open virtual handles keep their pinned content and new
  opens of changed paths allocate fresh non-reused node ids (removed paths return `NOENT`).
  The shipped mapping is `Projector.applyRefreshEffects` and `RefreshEffects` in
  `DynamicProjection/Types.lean`; checked by groups DP3–DP5 and DP7–DP8, with the mounted
  kernel-notification path in `tests/dynamic/`.
- **Layout-generated metadata paths versus synthetic `.metadata.json` across refresh.**
  `Layout.metadataPaths` derives `dir ++ [".metadata.json"]` for every directory, and
  `ProviderPlan.ofLayout` never emits a stored `.metadata.json` base entry: metadata is a
  scope-keyed record rendered by the provider as a read-only virtual file. A refresh that
  changes, removes, or reloads a directory's metadata reports `dir ++ [".metadata.json"]` in the
  report; the example classifies that path as metadata (`metadataChanged`, `metadataUpdated`,
  `metadataRemoved`) rather than a backing, so it never acquires a backing resource or
  content-cache file; old metadata handles keep their pinned rendered bytes and version, while
  new opens see the new version and fresh node id. See `Layout.metadataPaths`,
  `Projector.reloadMetadata`, `Projector.refreshScope`, and groups DP5, DP6, and DP8.

`tests/dynamic/README.md` and `examples/dynamic-projection/README.md` also carry two downstream
guidelines that the example checks do not exercise: serializing a service's synchronous and
asynchronous refresh channels with one shared busy flag (typed rejection, and releasing both the
busy flag and channel mutex on the async exception path), and keeping separate cache roots per
`UserScope` when a consumer cache is keyed more coarsely than the per-`UserScope` provider
snapshots, node bindings, and metadata but per-uid content can differ.

The full guidance lives in `tests/dynamic/README.md`; the example's own reference is
`examples/dynamic-projection/README.md`.

## Privilege note for kernel passthrough
## Privilege note for kernel read and write passthrough

`FUSE_DEV_IOC_BACKING_OPEN` and `FUSE_DEV_IOC_BACKING_CLOSE` require `CAP_SYS_ADMIN` in the
initial user namespace on Linux 6.18. An unprivileged host or user namespace can mount and serve
userspace reads and writes, but passthrough registration returns `EPERM`; the mounted suites report
that exact blocker rather than masking it and continue serving userspace operations. For writable
mounts, an unprivileged host reports the exact blocker for a writable backing open, leaves the host
backing file unchanged, and continues serving userspace writes and namespace mutations. The
privileged passthrough path is verified in a NixOS QEMU VM running as guest root (with
`CONFIG_FUSE_FS` and `CONFIG_FUSE_PASSTHROUGH` enabled) for both read passthrough and kernel-mapped
write passthrough to a writable backing file. A microVM container sandbox must expose `/dev/fuse`,
permit mounting, and run the daemon with initial-guest-namespace `CAP_SYS_ADMIN` for passthrough to
work.

## Build and checks

```sh
nix develop "path:$PWD" -c lake build
```

Root checks:

```sh
nix develop "path:$PWD" -c lake exe fuse-check                  # 96 wire-codec and kernel-ABI cases
nix develop "path:$PWD" -c lake exe fuse-session-check          # 235 fake-kernel session cases
nix develop "path:$PWD" -c lake env lean --run tests/FuseProjectionCheck.lean    # 298 cases
nix develop "path:$PWD" -c lake env lean --run tests/FuseMemCheck.lean           # 1432 cases
nix develop "path:$PWD" -c lake env lean --run tests/FuseDynamicCheck.lean       # 518 cases
nix develop "path:$PWD" -c lake env lean --run tests/FuseNotificationCheck.lean  # 136 cases
nix develop "path:$PWD" -c lake exe fuse-check                  # 631 wire-codec and kernel-ABI cases
nix develop "path:$PWD" -c lake exe fuse-session-check          # 565 fake-kernel session cases
nix develop "path:$PWD" -c lake env lean --run tests/FuseProjectionCheck.lean  # 674 cases
nix develop "path:$PWD" -c lake env lean --run tests/FuseMemCheck.lean         # 8103 cases
```

Package and composition checks:

```sh
nix develop "path:$PWD" -c bash -c '(cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check)'  # 266 cases
nix develop "path:$PWD" -c bash -c '(cd packages/leanin-fuse-device && lake build)'
nix develop "path:$PWD" -c bash tests/device/run.sh            # device 78 + shim 56 + pump 261 cases, plus mounted smoke
nix develop "path:$PWD" -c bash tests/passthrough/run.sh --deterministic-only  # 649 passthrough cases
nix develop "path:$PWD" -c bash tests/example/run.sh            # 950 cases + audit
nix develop "path:$PWD" -c bash tests/mounted/run.sh            # host evidence + privileged NixOS VM
nix develop "path:$PWD" -c bash tests/dynamic/run.sh            # 150 deterministic cases + live mounted dynamic driver
nix develop "path:$PWD" -c bash tests/dynamic/BlockerCheck.sh   # 5 blocker-line probes after run.sh builds the server
nix develop "path:$PWD" -c bash tests/dynamic-example/run.sh    # 577 deterministic example cases + 7 audit checks
nix develop "path:$PWD" -c bash -c '(cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check)'  # 407 cases
nix develop "path:$PWD" -c bash -c '(cd packages/leanin-fuse-device && lake build)'
nix develop "path:$PWD" -c bash tests/device/run.sh --deterministic-only       # 79 + 101 + 507 cases
nix develop "path:$PWD" -c bash tests/passthrough/run.sh --deterministic-only  # 1058 cases
nix develop "path:$PWD" -c bash tests/example/run.sh            # 866 cases + audit
nix develop "path:$PWD" -c bash tests/writable-example/run.sh   # 384 cases + audit
```

Mounted checks (each builds and runs the host path; privileged passthrough needs `/dev/fuse`,
`fusermount3`, `/dev/kvm`, and `nix` for the NixOS QEMU VM step):

```sh
nix develop "path:$PWD" -c bash tests/device/run.sh            # read-only and writable mounted smokes
nix develop "path:$PWD" -c bash tests/passthrough/run.sh       # host read-only/writable + privileged VM
nix develop "path:$PWD" -c bash tests/mounted/run.sh           # read-only host evidence + privileged VM
nix develop "path:$PWD" -c bash tests/writable-mounted/run.sh  # writable host evidence + privileged VM
```

The dynamic slice contract executables and their exact counts are listed in
`tests/dynamic/README.md`; the dynamic example's DP1–DP8 groups (577 cases) and DP8 audit checks
(A1–A7) are listed in `examples/dynamic-projection/README.md`, with the integration guidance in
`tests/dynamic/README.md`. Heavy build/check series on a shared host should be wrapped in `flock`
per the local machine policy.

See `ROADMAP.md` for the design record and `AGENTS.md` for repository build, proof, and check
instructions.
