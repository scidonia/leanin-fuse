# leanin-fuse

A Lean 4 FUSE protocol core, pure projection model, and LeanIn adapter for Linux FUSE
filesystems, supporting read-only and writable projections. The root `fuse` package remains pure
and FFI-free; runtime adapters live in separate packages, and consumer examples demonstrate
user-scoped cached read-only, dynamic, and writable projections.

## Status

Roadmap items P1–P7 and dynamic-filesystem items N1–N4 are landed and tagged `v0.2.0`; the
dynamic-example delivery (E1–E2) shipped as `v0.3.0`; and the notification-`ENOENT` delivery
(F1–F2) landed for `v0.3.1`. The write-support items U1 (LeanIn `v0.35.0` pin), G1 (easy library
and adapter gaps), A1 (async pump handler and single-runtime execution), W1–W5 (core write
protocol/session, writable pure provider and in-memory handler, adapter/device write path,
writable cached-projection example, and mounted writable verification), and D1 (documentation)
are landed on the combined tree. The extended-operations items X1, X2, X3, X4, X5, and X7 are also
landed: the pure protocol and model add `LINK`, `SYMLINK`, `READLINK`, `MKNOD`, `FALLOCATE`,
`COPY_FILE_RANGE`, `SETXATTR`, `GETXATTR`, `LISTXATTR`, `REMOVEXATTR`, `FSYNCDIR`, `READDIRPLUS`,
`LSEEK`, and `STATX`, symbolic links, hard links (`linkGroup`), declarative alias groups
(`setAliasGroup`), and per-node extended attributes; adapter and device dispatch, the writable
example, and the mounted `tests/extended-mounted/` verification suite cover the same surface; and
X6 refreshes the reader-facing documentation and audits. All LeanIn-dependent packages and tests
pin released LeanIn tag `v0.35.0` (commit `919801f4aae2acb81992d727fce05d5dc84fe33e`, which
provides the `IoSource` and blocking-pool primitives).

The repository contains:

- the pure `Fuse` library (`Fuse.Wire`, `Fuse.Op`, `Fuse.Session`, `Fuse.Projection`,
  `Fuse.Provider`, and `Fuse.Mem`), with read, core write, and extended operation protocol
  support, symbolic links and hard links (`linkGroup`, `setAliasGroup`), per-node xattrs,
  negotiated SETXATTR layouts, C kernel-ABI fixtures, deterministic fake-kernel checks, immutable
  per-scope snapshots, stable and retired node ids, pinned handles and directory streams,
  versioned `.metadata.json`, and kernel invalidation notification framing;
- the transport-neutral `packages/leanin-fuse` adapter core, fake device, and
  `LeanInFuse.Dynamic` state cell/refresher/emission-sink integration;
- the native `packages/leanin-fuse-device` mount shim (`mount` for read-only mounts and
  `mountWritable` for writable mounts), async LeanIn `IoSource` pump with extended-operation
  dispatch, dynamic invalidation emission, and zero-validity replies (`zeroValidityPolicy`), and
  kernel passthrough backing adapter for read-intent and write-intent backing opens with extended
  `LeanInFuseDevice.Passthrough.Stats` classification;
- the `examples/cached-projection` read-only reference composition showing how to build
  download-on-miss, per-user caching, virtual `.metadata.json` files, and per-open permission
  enforcement from the public `Fuse` and LeanIn primitives without adding cache/download APIs to
  the library;
- the `examples/dynamic-projection` reference composition showing per-scope installation and
  refresh over one shared request-handler mutex, external cache/backing invalidation and
  open-handle retirement mapped from `RefreshReport`, and versioned synthetic `.metadata.json`
  files generated from layout metadata paths without adding any `Fuse` or adapter API;
- the `examples/writable-projection` writable reference composition built on the same public
  primitives: persistent per-user cache, download-on-miss and write-through flow, virtual
  `.metadata.json` files, per-open permission policy, and the core and extended operations; and
- deterministic, mounted, and integration verification under `tests/`: dynamic contracts and a
  live mounted refresh run (`tests/dynamic/`), dynamic-example check and audit
  (`tests/dynamic-example/`), read-only and writable example checks and audits
  (`tests/example/`, `tests/writable-example/`), mounted read-only and writable host/VM suites
  (`tests/mounted/`, `tests/writable-mounted/`), the mounted extended-operation suite
  (`tests/extended-mounted/`, XM1–XM11), and the combined integration runner
  (`tests/integration/run.sh`).

Read and core write support covers `WRITE` (overwrite, zero-filled extension, append), `SETATTR`
(size/truncate and timestamps), `CREATE`, `MKDIR`, `UNLINK`, `RMDIR`, `RENAME`, `RENAME2`,
`FLUSH`, `FSYNC`, write-intent `OPEN`, and write-mode kernel passthrough on writable backing
entries. Extended protocol and model support covers `LINK`, `SYMLINK`, `READLINK`, `MKNOD`,
`FALLOCATE`, `COPY_FILE_RANGE`, `SETXATTR`, `GETXATTR`, `LISTXATTR`, `REMOVEXATTR`, `FSYNCDIR`,
`READDIRPLUS`, `LSEEK`, and `STATX`, served by userspace handlers in both read-only and writable
mounts. The remaining out-of-scope operations — `TMPFILE`, file locks (`GETLK`/`SETLK`/`SETLKW`),
`IOCTL`/`POLL`, `SYNCFS`, and setup/removemapping — decode as unknown opcodes and the session
answers them `ENOSYS`. Setups that do not activate kernel backing registration likewise refuse a
backing entry's userspace `READ` with `ENOSYS` rather than serving backing bytes in userspace. In
the pure model, writable entries are writable virtual files and directories; backing nodes are
non-writable in `Fuse.Mem` and refuse write-intent opens and writes with `EROFS`. Writeback cache
is not implemented or negotiated.

`ROADMAP.md` records the exploration, design decisions, and the P1–P7, N1–N4, E1–E2, F1–F2,
write-support, and extended-operations delivery history.

## Repository shape

| piece | runtime | role |
| --- | --- | --- |
| root `fuse` | none | Linux FUSE wire/session codecs with read, core write, and extended operations (`LINK`, `SYMLINK`, `READLINK`, `MKNOD`, `FALLOCATE`, `COPY_FILE_RANGE`, xattrs, `FSYNCDIR`, `READDIRPLUS`, `LSEEK`, `STATX`), projection and provider model with symbolic links, hard links/`linkGroup`/`setAliasGroup`, per-node xattrs, writable virtual entries and namespaces, in-memory reference filesystem (`Fuse.Mem`), proofs |
| `packages/leanin-fuse` | LeanIn | transport-neutral message device boundary (`Adapter.Config.sessionConfig`), fake device, per-request LeanIn tasks, bounded request/reply handling, correlation, shutdown drain, extended dispatch, `LeanInFuse.Dynamic` state cell/refresher/emission sink |
| `packages/leanin-fuse-device` | LeanIn + C shim | read-only and writable `/dev/fuse` mount/unmount (`fusermount3`/`SCM_RIGHTS`), async LeanIn `IoSource` pump (`Pump.Config.sessionConfig`) with extended dispatch, stop descriptor, raw-fd ioctl hook, kernel passthrough backing adapter for read-intent and write-intent backing opens, extended sets in `LeanInFuseDevice.Passthrough.Stats` counters, dynamic invalidation emission and zero-validity reply policy |
| `examples/cached-projection` | LeanIn | read-only consumer reference composition over public `Fuse` and LeanIn primitives: per-user cache store, download-on-miss through `BlockingPool`, virtual `.metadata.json`, per-open policy evaluation — not library API |
| `examples/dynamic-projection` | LeanIn | dynamic consumer reference composition: per-scope layout install/refresh over one shared `Std.Mutex Fuse.Mem.State` with `StateCell.ofMutex`, `RefreshReport` mapping to content-cache/backing invalidation and open-handle/resource retirement, layout-generated `.metadata.json`, and `Pump.Hooks.onPump`/`Pump.toSink` notification wiring — not library API |
| `examples/writable-projection` | LeanIn | writable consumer reference composition over public `Fuse` and LeanIn primitives: per-user cache, download-on-miss and write-through flow, virtual `.metadata.json`, per-open policy, core and extended operations — not library API |
| `tests/` | varies | wire/session/projection/memory and write-model checks including extended wire/session groups, adapter and device contracts including extended dispatch, read-only, dynamic, and writable example composition checks, mounted read-only and writable host/VM suites, the mounted extended-operation suite (`tests/extended-mounted/`), dynamic deterministic and mounted suites, combined integration runner, and C fixtures compiled against `<linux/fuse.h>` |

The core keeps the same split `sc-http-lean` and `leanin-quic` use: the library defines values and
decisions and performs no I/O; adapters own the device and the per-request tasks, and run on a
caller-owned LeanIn runtime whose executor the caller creates and drives.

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
  observes the new snapshot, and `RELEASEDIR` drops the pinned stream. Writes mutate the live
  provider state rather than an installed snapshot; a service publishes them by refreshing the
  snapshot and emitting derived invalidations.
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

## Extended operation API additions

- **Negotiated SETXATTR layout (`Fuse.setxattrExt`).** `Fuse.Wire.setxattrExt` is the init flag
  bit `29` (`FUSE_SETXATTR_EXT`, value `536870912`). When the session negotiates it,
  `Fuse.Op.decodeRequest` decodes the extended 16-byte `fuse_setxattr_in` layout with its
  `setxattr_flags` field; otherwise it decodes the 8-byte compatibility layout. There is no
  fallback between layouts: a frame matching the other layout is refused as malformed. Wire
  evidence is in `lake exe fuse-check` groups `XW8` and `XW9` and the session groups `XS3` and
  `XS4`.
- **Negotiated flags on request decode and session state.** `Fuse.Op.decodeRequest` takes an
  optional `negotiatedFlags : UInt32 := 0` selecting the SETXATTR layout (default `0` decodes the
  legacy layout). `Fuse.Session.State.negotiatedFlags` records the init flags negotiated by the
  `INIT` exchange, zero before `INIT`; the session passes that value to `decodeRequest`, and `XS5`
  verifies the recorded state.
- **Configurable session negotiation.** `LeanInFuse.Adapter.Config.sessionConfig` and
  `LeanInFuseDevice.Pump.Config.sessionConfig` carry the pure `Fuse.Session.Config` handed to
  `Fuse.Session.init`. Both default to the conservative configuration with no optional init flags;
  setting `supportedFlags` (for example `Fuse.setxattrExt` or readdirplus flags) enables the
  corresponding negotiated layouts.
- **Zero validity on entry, attribute, readdirplus, and statx replies.** `Fuse.Session.zeroValidityPolicy`
  is the default zero entry/attribute validity policy, and the adapter and pump encode entry,
  create, attribute, `READDIRPLUS`, and `STATX` replies with zero validity applied to those fields
  — including `DirentPlus.entry` and `StatxOut`. `ADP19` and `PUMP25` check that other fields in
  the replies are preserved.
- **Extended passthrough statistics.** `LeanInFuseDevice.Passthrough.Stats.writeRequests` counts
  write-category requests including extended mutations `SYMLINK`, `LINK`, `MKNOD`, `SETXATTR`,
  `REMOVEXATTR`, `FSYNCDIR`, `FALLOCATE`, and `COPY_FILE_RANGE`.
  `LeanInFuseDevice.Passthrough.Stats.metadataRequests` counts read-side requests including
  `READLINK`, `GETXATTR`, `LISTXATTR`, `READDIRPLUS`, `LSEEK`, and `STATX`. Extended operations are
  served in userspace in both read-only and writable modes, and `PASS25` checks the classification
  over mixed backing and virtual trees.
- **Hard links and declarative alias groups.** `Fuse.Provider.Entry.linkGroup` and
  `ResolvedTarget.linkGroup` carry an optional hard-link group identifier. Effective non-directory
  entries in one group share node content, attributes, open policy, xattrs, and writability
  updates; grouped entries derive `attr.nlink` from the effective member count, and snapshot
  reconciliation keeps a shared node id live while any alias survives and retires it when the last
  alias leaves. Resources are shared through projected-path identity, so read-only entries continue
  to refuse `LINK`, `UNLINK`, `RENAME`, and writes. `Fuse.Provider.updateLinkGroup` applies a pure
  entry update to every effective non-directory member and drops affected caches;
  `Fuse.Provider.setAliasGroup` declaratively sets or replaces membership from logical member
  paths, validating non-normal (`.inval`), synthetic metadata (`.rofs`), missing (`.noent`), and
  directory (`.isdir`) members before mutation, deduplicating storage paths, synchronizing the
  first canonical member onto the others, clearing stale prior members to `linkGroup := none` and
  `nlink := 1` (an empty list clears the group), and invalidating affected caches. Directories are
  never group members and their link groups are suppressed in resolution and snapshots. `ALIAS1`–`ALIAS9`
  cover membership set/replace, directory rejection, propagation, read-only refusals, unchanged
  ungrouped entries, and last-alias retirement.

## Privilege note for kernel read and write passthrough

`FUSE_DEV_IOC_BACKING_OPEN` and `FUSE_DEV_IOC_BACKING_CLOSE` require `CAP_SYS_ADMIN` in the
initial user namespace on Linux 6.18. An unprivileged host or user namespace can mount and serve
userspace reads and writes, but passthrough registration returns `EPERM`; the mounted suites report
that exact blocker rather than masking it and continue serving userspace operations. For writable
mounts, an unprivileged host reports the exact blocker for a writable backing open, leaves the host
backing file unchanged, and continues serving userspace writes and namespace mutations. The
privileged passthrough path is verified in a NixOS QEMU VM running as guest root (with
`CONFIG_FUSE_FS` and `CONFIG_FUSE_PASSTHROUGH` enabled) for both read passthrough and kernel-mapped
write passthrough to a writable backing file. Extended namespace and metadata operations continue
to be served in userspace when backing registration is blocked by `EPERM`. A microVM container
sandbox must expose `/dev/fuse`, permit mounting, and run the daemon with
initial-guest-namespace `CAP_SYS_ADMIN` for passthrough to work.

## Build and checks

```sh
nix develop "path:$PWD" -c lake build
```

Root checks:

```sh
nix develop "path:$PWD" -c lake exe fuse-check                  # 1220 wire-codec and kernel-ABI cases (XW1–XW9)
nix develop "path:$PWD" -c lake exe fuse-session-check          # 964 fake-kernel session cases (XS1–XS5)
nix develop "path:$PWD" -c lake env lean --run tests/FuseProjectionCheck.lean    # 752 cases
nix develop "path:$PWD" -c lake env lean --run tests/FuseMemCheck.lean           # 14936 cases (ALIAS1–ALIAS3, ALIAS5, ALIAS7–ALIAS9)
nix develop "path:$PWD" -c lake env lean --run tests/FuseDynamicCheck.lean       # 1683 cases (ALIAS4, ALIAS6)
nix develop "path:$PWD" -c lake env lean --run tests/FuseNotificationCheck.lean  # 136 cases
```

Package and composition checks:

```sh
nix develop "path:$PWD" -c bash -c '(cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check)'  # 562 cases (ADP19, ADP20)
nix develop "path:$PWD" -c bash -c '(cd packages/leanin-fuse-device && lake build)'
nix develop "path:$PWD" -c bash tests/device/run.sh --deterministic-only       # 79 + 101 + 811 cases across PUMP1–PUMP27 (PUMP25, PUMP26, PUMP27)
nix develop "path:$PWD" -c bash tests/passthrough/run.sh --deterministic-only  # 1706 cases across PASS1–PASS4, PASS8–PASS16, PASS23–PASS25 (PASS25)
nix develop "path:$PWD" -c bash tests/example/run.sh            # 866 cases + audit
nix develop "path:$PWD" -c bash tests/writable-example/run.sh   # 1489 cases across WP1–WP19 + 7 audit checks
nix develop "path:$PWD" -c bash tests/dynamic-example/run.sh    # 577 deterministic example cases + 7 audit checks
nix develop "path:$PWD" -c bash tests/dynamic/run.sh            # 150 deterministic cases + live mounted dynamic driver
nix develop "path:$PWD" -c bash tests/integration/run.sh        # 38 integration cases (IN1–IN4) + pin/docs phases (IN5–IN6)
```

Mounted checks (each builds and runs the host path; privileged passthrough needs `/dev/fuse`,
`fusermount3`, `/dev/kvm`, and `nix` for the NixOS QEMU VM step):

```sh
nix develop "path:$PWD" -c bash tests/device/run.sh            # read-only and writable mounted smokes (SMOKE1–SMOKE14; SMOKE12/SMOKE13 extended, SMOKE14 multi-carrier runtime)
nix develop "path:$PWD" -c bash tests/passthrough/run.sh       # host read-only/writable + privileged VM
nix develop "path:$PWD" -c bash tests/mounted/run.sh           # read-only host evidence + privileged VM
nix develop "path:$PWD" -c bash tests/writable-mounted/run.sh  # writable host evidence + privileged VM
nix develop "path:$PWD" -c bash tests/extended-mounted/run.sh  # host and privileged VM extended operations, XM1–XM11
nix develop "path:$PWD" -c bash tests/extended-mounted/scope_audit.sh  # static scope/evidence audit
```

Extended-operation groups are `XW1–XW9` and `XS1–XS5` in the root wire and session checks,
`ADP19` and `ADP20` in `leanin-fuse-check`, `ALIAS1–ALIAS9` across `FuseMemCheck` and
`FuseDynamicCheck`, `PUMP25`, `PUMP26`, and `PUMP27` in the device pump contract, `PASS25` in the passthrough
contract, `SMOKE12` and `SMOKE13` in the mounted smokes, `SMOKE14` for the explicit
caller-owned multi-carrier mounted runtime, and `XM1–XM11` in
`tests/extended-mounted/`; `tests/extended-mounted/scope_audit.sh` is the static scope and
evidence audit. The dynamic slice contract executables and their exact counts are listed in
`tests/dynamic/README.md`; the dynamic example's DP1–DP8 groups (577 cases) and DP8 audit checks
(A1–A7) are listed in `examples/dynamic-projection/README.md`, with the integration guidance in
`tests/dynamic/README.md`. Heavy build/check series on a shared host should be wrapped in `flock`
per the local machine policy.

See `ROADMAP.md` for the design record and `AGENTS.md` for repository build, proof, and check
instructions.
