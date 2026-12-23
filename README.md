# leanin-fuse

A Lean 4 FUSE protocol core, pure projection model, and LeanIn adapter for read-only Linux FUSE
filesystems. The root `fuse` package remains pure and FFI-free; runtime adapters live in separate
packages, and a consumer example demonstrates a user-scoped cached projection.

Status: roadmap items P1–P7 and dynamic-filesystem items N1–N4 are landed, ready for the
v0.2.0 tag. This remains a read-only filesystem; no write-support path is included. The
repository contains:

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
- mounted end-to-end verification under `tests/mounted/`, including unprivileged-host fallback
  evidence and a privileged NixOS QEMU guest-root passthrough run, and dynamic projection
  verification under `tests/dynamic/` (deterministic contracts plus a live mounted refresh run).

The runtime packages pin LeanIn at released tag `v0.34.0` (commit
`49e73fd50da0d53ab2f9dbf07b659b24ef84397d`, which provides the `IoSource` primitive).
`ROADMAP.md` records the exploration, design decisions, and the P1–P7 and N1–N4 delivery
history.

## Repository shape

| piece | runtime | role |
| --- | --- | --- |
| root `fuse` | none | Linux FUSE wire/session codecs, projection and provider model, in-memory reference filesystem (`Fuse.Mem`), proofs |
| `packages/leanin-fuse` | LeanIn | transport-neutral message device boundary, fake device, per-request LeanIn tasks, bounded request/reply handling, correlation, shutdown drain, `LeanInFuse.Dynamic` state cell/refresher/emission sink |
| `packages/leanin-fuse-device` | LeanIn + C shim | `/dev/fuse` mount/unmount (`fusermount3`/`SCM_RIGHTS`), LeanIn `IoSource` pump, stop descriptor, raw-fd ioctl hook, kernel passthrough backing adapter, dynamic invalidation emission and zero-validity reply policy |
| `examples/cached-projection` | LeanIn | consumer reference composition over public `Fuse` and LeanIn primitives: per-user cache store, download-on-miss through `BlockingPool`, virtual `.metadata.json`, per-open policy evaluation — not library API |
| `tests/` | varies | wire/session/projection/memory/dynamic/notification checks, adapter and device contracts, example composition checks, mounted host/VM suite, dynamic deterministic and mounted suite, and C fixtures compiled against `<linux/fuse.h>` |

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
  emissions without writing. Every entry/attribute reply carries zero entry and attribute
  validity (`zeroValidityPolicy`), so kernel caching is bounded even when notifications are
  unsupported, rejected, or lost; notifications only shorten visibility.

## Privilege note for kernel passthrough

`FUSE_DEV_IOC_BACKING_OPEN` and `FUSE_DEV_IOC_BACKING_CLOSE` require `CAP_SYS_ADMIN` in the
initial user namespace on Linux 6.18. An unprivileged host or user namespace can mount and serve
through the userspace `READ` path, but passthrough registration returns `EPERM`; the mounted suite
reports that blocker rather than masking it. The privileged passthrough path is verified in a
NixOS QEMU VM running as guest root (with `CONFIG_FUSE_FS` and `CONFIG_FUSE_PASSTHROUGH` enabled).
A microVM container sandbox must expose `/dev/fuse`, permit mounting, and run the daemon with
initial-guest-namespace `CAP_SYS_ADMIN` for passthrough to work.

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
```

Package and composition checks:

```sh
nix develop "path:$PWD" -c bash -c '(cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check)'  # 266 cases
nix develop "path:$PWD" -c bash -c '(cd packages/leanin-fuse-device && lake build)'
nix develop "path:$PWD" -c bash tests/device/run.sh
nix develop "path:$PWD" -c bash tests/passthrough/run.sh --deterministic-only
nix develop "path:$PWD" -c bash tests/example/run.sh            # 950 cases + audit
nix develop "path:$PWD" -c bash tests/mounted/run.sh            # host evidence + privileged NixOS VM
nix develop "path:$PWD" -c bash tests/dynamic/run.sh            # 150 deterministic cases + live mounted dynamic driver
nix develop "path:$PWD" -c bash tests/dynamic/BlockerCheck.sh   # 5 blocker-line probes after run.sh builds the server
```

The dynamic slice contract executables and their exact counts are listed in
`tests/dynamic/README.md`. Heavy build/check series on a shared host should be wrapped in
`flock` per the local machine policy.

See `ROADMAP.md` for the design record and `AGENTS.md` for repository build, proof, and check
instructions.
