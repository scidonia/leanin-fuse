# Repository instructions

## Toolchain

`lean-toolchain` pins `leanprover/lean4:v4.35.0`; `flake.nix` provides that exact release in the
dev shell, with a C compiler, libuv, fuse3 and Linux kernel headers for the adapter and device
shim work. Run every command that needs the toolchain through the flake,
never an activated shell or `direnv`:

```bash
nix develop "path:$PWD" -c lake build
```

`path:$PWD` names the flake source explicitly, so an uncommitted tree is exercised. Where the
flake cannot be built, run the same commands with the toolchain `lean-toolchain` names and say
which of the two ran. The LeanIn-dependent packages and `tests/dynamic` pin released LeanIn tag
`v0.34.0` (commit `49e73fd50da0d53ab2f9dbf07b659b24ef84397d`).

## Build

- `lake build` builds the root `Fuse` library: root module `Fuse` plus every module under `Fuse/`.
  Packages under `packages/` and `examples/` build on demand from their own directories.
- `lake build` is compilation evidence only: it proves no kernel exchange, request handling, or
  mount behavior, and opens no device.
- Status: all roadmap items P1–P7 and dynamic-filesystem items N1–N4 have landed and are tagged
  `v0.2.0` (read-only; no write support). The follow-up `dag/dynamic-example` delivery (dynamic
  reference example and integration documentation) is landed and tagged `v0.3.0`. The follow-up
  DAG `dag/notify-enoent` adds benign `ENOENT` notification-write suppression in the adapter and
  pump ordered writers plus its documentation, targeting `v0.3.1`. The pure core has
  `Fuse.Wire`, `Fuse.Op`, `Fuse.Session`, `Fuse.Projection`, `Fuse.Provider`, and `Fuse.Mem`;
  `packages/leanin-fuse` provides the transport-neutral adapter, fake device, and
  `LeanInFuse.Dynamic` state cell/refresher/sink integration; `packages/leanin-fuse-device`
  provides the native mount shim, LeanIn `IoSource` pump with dynamic invalidation emission and
  zero-validity replies, and kernel passthrough backing adapter; `examples/cached-projection`
  provides the static consumer reference composition; `examples/dynamic-projection` provides the
  dynamic refresh reference composition over the shared state-cell primitives; `tests/mounted/`
  provides mounted host/VM verification; `tests/dynamic/` provides deterministic dynamic
  contracts and a live mounted refresh suite; and `tests/dynamic-example/` provides the dynamic
  example's deterministic check and read-only audit.
- Status: roadmap items P1–P7 and the follow-on write-support items U1, G1, A1, W1–W5, and D1
  have landed, and all LeanIn-dependent packages pin LeanIn `v0.34.0` (commit
  `49e73fd50da0d53ab2f9dbf07b659b24ef84397d`). The pure core has `Fuse.Wire`, `Fuse.Op`, `Fuse.Session`, `Fuse.Projection`,
  `Fuse.Provider`, and `Fuse.Mem`, with read and core write operation support; `packages/leanin-fuse`
  provides the transport-neutral adapter and fake device; `packages/leanin-fuse-device` provides
  the read-only and writable native mount shim, async LeanIn `IoSource` pump, and kernel
  passthrough backing adapter for read-intent and write-intent backing opens;
  `examples/cached-projection` and `examples/writable-projection` provide the read-only and
  writable consumer reference compositions; and `tests/mounted/` and `tests/writable-mounted/`
  provide mounted host/VM verification.
- Core write support covers `WRITE`, `SETATTR` (size/truncate and timestamps), `CREATE`, `MKDIR`,
  `UNLINK`, `RMDIR`, `RENAME`, `RENAME2`, `FLUSH`, `FSYNC`, write-intent `OPEN`, and write-mode
  kernel passthrough on writable backing entries. Extended POSIX operations (`LINK`, `SYMLINK`,
  `READLINK`, `MKNOD`, `FALLOCATE`, `COPY_FILE_RANGE`, and xattrs) remain out of scope and are
  answered `ENOSYS` at session level; writeback cache is not negotiated.

## Verification and checks

- Pure wire and model properties are proved as kernel-checked theorems or checked by executable
  checks under `tests/`; a check prints an `ok` or `FAIL` summary per group and a `FAIL` line for
  every failing case, and exits nonzero on any failure. A case that silently skips is a defect.
- The FUSE kernel ABI is defined by Linux `<linux/fuse.h>`. Byte-layout conformance is
  established against a C fixture compiled from that header: the check compares struct sizes
  and fixed sample bytes (which pin field offsets), and the fixture also prints field offsets
  for diagnosis. A Lean encoder/decoder round trip alone is not the layout authority.
- Pure checks drive a fake kernel/transport and the in-memory reference filesystem. Adapter and
  device checks drive deterministic fake devices/sources; `tests/mounted/run.sh` mounts the real
  device through `/dev/fuse` and is not a `lake build` dependency.
- A check that mounts uses the negotiated kernel FUSE protocol version and the mount tool in its
  report, and unmounts on every exit path. The unprivileged host records the exact
  `FUSE_DEV_IOC_BACKING_OPEN` `EPERM` blocker; the privileged passthrough path runs in a NixOS
  QEMU guest root.
- The runnable root checks are `lake exe fuse-check` (wire codecs against the C ABI fixture,
  96 cases) and `lake exe fuse-session-check` (the pure session state machine driven through
  encoded request bytes and captured actions/replies, 235 cases), plus
  `tests/FuseProjectionCheck.lean` (298 cases), `tests/FuseMemCheck.lean` (1432 cases),
  `tests/FuseDynamicCheck.lean` (518 cases), and `tests/FuseNotificationCheck.lean` (136 cases).
  Adapter checks are `packages/leanin-fuse` (`leanin-fuse-check`, 266 cases), device checks are
  `tests/device/run.sh` (78 device, 56 shim, and 261 pump contract cases across PUMP1–PUMP11:
  PUMP10 14 and PUMP11 39; the pump's notification-`ENOENT` suppression and fatal regressions are
  PUMP10/PUMP11) and `tests/passthrough/run.sh --deterministic-only` (649 contract cases across
  PASS1–PASS4, PASS8, PASS9, and PASS10: PASS9 18 and PASS10 32 cover the adapter's
  notification-`ENOENT` suppression and fatal regressions), example composition checks are
  `tests/example/run.sh` (950 cases plus audit), and the mounted end-to-end suite is
  `tests/mounted/run.sh`.
- Dynamic checks are `tests/dynamic/run.sh` (builds packages, runs the deterministic
  `leanin-fuse-dynamic-contract-check`, 150 cases, then the live mounted dynamic driver requiring
  `/dev/fuse` and `fusermount3`), `tests/dynamic/BlockerCheck.sh` (5 exact blocker-line probes
  after `run.sh` has built the server), and the five slice contract executables documented with
  their exact counts in `tests/dynamic/README.md`. The dynamic example check is
  `tests/dynamic-example/run.sh`: it builds `examples/dynamic-projection`, runs
  `dynamic-projection-check` (577 cases across groups DP1–DP8), then runs the read-only audit
  (7 checks A1–A7) and prints `ok`/`FAIL` per step. The dynamic runner self-wraps in
  `unshare -Urm` for unprivileged callers and reports an exact `BLOCKED` line and nonzero exit on
  failure; no mount failure is skipped or masked. Dynamic snapshots, invalidation/staleness
  policy, node-id/open-handle semantics, per-mount scope model, and the dynamic integration
  patterns (shared handler mutex, `RefreshReport` mapping, layout metadata, the shared busy-flag
  guidance for concurrent sync/async refresh across channels, and per-`UserScope` cache-root
  guidance) are described in `tests/dynamic/README.md`.
  631 cases) and `lake exe fuse-session-check` (the pure session state machine driven through
  encoded request bytes and captured actions/replies, 565 cases), plus
  `tests/FuseProjectionCheck.lean` (674 cases) and `tests/FuseMemCheck.lean` (8103 cases), which
  cover projection, write-model, and in-memory filesystem behavior. Adapter checks are
  `packages/leanin-fuse` (`leanin-fuse-check`, 407 cases); device checks are
  `tests/device/run.sh --deterministic-only` (device check 79 cases, shim contract 101 cases, pump
  contract 507 cases) and the mounted read-only/writable smokes; passthrough checks are
  `tests/passthrough/run.sh --deterministic-only` (1058 cases) and the mounted host/VM runs;
  example composition checks are `tests/example/run.sh` (866 cases plus audit) and
  `tests/writable-example/run.sh` (384 cases plus audit); and the mounted end-to-end suites are
  `tests/mounted/run.sh` (read-only) and `tests/writable-mounted/run.sh` (writable).

## Proofs

- The allowed axiom set for a delivered theorem is `{propext, Classical.choice, Quot.sound}`;
  `sorry` and `native_decide` are not accepted.
- A theorem's statement is fixed before proof work; a change to a hypothesis, conclusion, or
  binder is a statement revision, not a proof detail.
- Every delivered theorem carries a non-triviality witness and an axiom report
  (`#print axioms`).
- The pure core imports no `LeanIn` and no `Std.Async` (do not add `import Std` to a pure
  module: it transitively imports `Std.Async`), performs no `IO`, reads no clock, and opens no
  device. Requests and replies reach it as values; the adapter performs the effects.

## Structure

- `Fuse` is the root module; `Fuse/` holds the pure protocol core, projection/provider model,
  session model, and in-memory reference filesystem.
- `packages/` holds the LeanIn runtime adapter (`packages/leanin-fuse`, including
  `LeanInFuse.Dynamic`) and native device shim (`packages/leanin-fuse-device`).
- `examples/cached-projection` is the static consumer reference composition; it uses public
  library primitives and does not add cache/download/metadata/permission APIs to the `Fuse`
  library.
- `examples/dynamic-projection` is the dynamic consumer reference composition; it adds no `Fuse`
  or adapter API and demonstrates the shared-mutex state cell, refresh-report mapping to
  external cache/backing invalidation and open-handle retirement, and layout-generated
  `.metadata.json` paths.
- `tests/` holds executable checks, kernel ABI fixtures, behavior contracts, example checks,
  the mounted host/VM verification suite, the dynamic deterministic/mounted suite
  (`tests/dynamic/`), and the dynamic example check and audit (`tests/dynamic-example/`).
- `packages/` holds the LeanIn runtime adapter (`packages/leanin-fuse`) and native device shim
  (`packages/leanin-fuse-device`).
- `examples/cached-projection` and `examples/writable-projection` are the read-only and writable
  consumer reference compositions; both use public library primitives and neither adds
  cache/download/metadata/permission/write-through APIs to the `Fuse` library.
- `tests/` holds executable checks, kernel ABI fixtures, behavior contracts, example checks, and
  the mounted read-only and writable host/VM verification suites.
- `ROADMAP.md` records the exploration, decisions, delivery history, and sequencing.

## Commits

- The repository's configured identity is used unchanged. No agent, role, or model appears in a
  commit message, trailer, branch, or pull request.
