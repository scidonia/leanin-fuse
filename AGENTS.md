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
which of the two ran. Every LeanIn-dependent package and test pins released LeanIn tag `v0.35.0`
(commit `919801f4aae2acb81992d727fce05d5dc84fe33e`, which provides the `IoSource` and
blocking-pool primitives).

## Build

- `lake build` builds the root `Fuse` library: root module `Fuse` plus every module under `Fuse/`.
  Packages under `packages/` and `examples/` build on demand from their own directories.
- `lake build` is compilation evidence only: it proves no kernel exchange, request handling, or
  mount behavior, and opens no device.
- Status: roadmap items P1–P7 and dynamic-filesystem items N1–N4 are landed and tagged `v0.2.0`;
  the dynamic-example delivery (E1–E2) shipped as `v0.3.0`; the notification-`ENOENT` delivery
  (F1–F2) landed for `v0.3.1`; the write-support items U1, G1, A1, W1–W5, and D1 are landed;
  and the extended-operations items X1, X2, X3, X4, X5, and X7 are landed on the combined tree.
  The pure core has `Fuse.Wire`, `Fuse.Op`, `Fuse.Session`, `Fuse.Projection`, `Fuse.Provider`,
  and `Fuse.Mem`, with read, core write, and extended operation support, symbolic links and hard
  links (`linkGroup`, `setAliasGroup`), per-node xattrs, negotiated SETXATTR layouts, and
  declarative alias groups; `packages/leanin-fuse` provides the transport-neutral adapter with
  `Adapter.Config.sessionConfig`, fake device, and `LeanInFuse.Dynamic` state
  cell/refresher/sink integration; `packages/leanin-fuse-device` provides the read-only and
  writable native mount shim, async LeanIn `IoSource` pump with `Pump.Config.sessionConfig`,
  extended-operation dispatch, dynamic invalidation emission and zero-validity replies
  (`zeroValidityPolicy`), and kernel passthrough backing adapter for read-intent and write-intent
  backing opens with extended `LeanInFuseDevice.Passthrough.Stats` classification;
  `examples/cached-projection`, `examples/dynamic-projection`, and
  `examples/writable-projection` provide the read-only, dynamic-refresh, and writable consumer
  reference compositions; and `tests/mounted/`, `tests/writable-mounted/`, `tests/dynamic/`,
  `tests/dynamic-example/`, `tests/writable-example/`, and `tests/extended-mounted/` provide the
  mounted, dynamic, extended-operation, and example verification suites.
- Core write support covers `WRITE`, `SETATTR` (size/truncate and timestamps), `CREATE`, `MKDIR`,
  `UNLINK`, `RMDIR`, `RENAME`, `RENAME2`, `FLUSH`, `FSYNC`, write-intent `OPEN`, and write-mode
  kernel passthrough on writable backing entries. Extended support covers `LINK`, `SYMLINK`,
  `READLINK`, `MKNOD`, `FALLOCATE`, `COPY_FILE_RANGE`, `SETXATTR`, `GETXATTR`, `LISTXATTR`,
  `REMOVEXATTR`, `FSYNCDIR`, `READDIRPLUS`, `LSEEK`, and `STATX`. The remaining out-of-scope
  operations — `TMPFILE`, file locks (`GETLK`/`SETLK`/`SETLKW`), `IOCTL`/`POLL`, `SYNCFS`, and
  setup/removemapping — decode as unknown opcodes and are answered `ENOSYS` at session level; a
  backing entry's userspace `READ` is also refused with `ENOSYS` where kernel backing is not
  registered. Writeback cache is not negotiated.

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
  QEMU guest root. Writable mounts keep serving userspace writes and namespace mutations when
  kernel backing registration is refused, leaving the host backing file unchanged, and extended
  namespace and metadata operations continue to be served in userspace in both read-only and
  writable mounts.
- The runnable root checks are `lake exe fuse-check` (wire codecs against the C ABI fixture,
  1220 cases including `XW1–XW9`) and `lake exe fuse-session-check` (the pure session state
  machine driven through encoded request bytes and captured actions/replies, 964 cases including
  `XS1–XS5`), plus `tests/FuseProjectionCheck.lean` (752 cases), `tests/FuseMemCheck.lean`
  (14936 cases including `ALIAS1–ALIAS3`, `ALIAS5`, and `ALIAS7–ALIAS9`),
  `tests/FuseDynamicCheck.lean` (1667 cases including `ALIAS4` and `ALIAS6`), and
  `tests/FuseNotificationCheck.lean` (136 cases); the `ALIAS1–ALIAS9` groups span both the
  memory and dynamic checks. Adapter checks are `packages/leanin-fuse`
  (`leanin-fuse-check`, 562 cases including `ADP19` and `ADP20`); device checks are
  `tests/device/run.sh --deterministic-only` (device check 79 cases, shim contract 101 cases,
  pump contract 811 cases across `PUMP1–PUMP27`: PUMP23 has 14 cases for benign notification
  `ENOENT` suppression, PUMP24 has 39 cases for fatal write regressions, PUMP25 covers
  zero-validity `READDIRPLUS` and `STATX` replies, PUMP26 covers extended request dispatch, and
  PUMP27 covers the shared-runtime `Device` async entries (`runSourcesAsync`,
  `runDescriptorsAsync`, `runMountedAsync`), `MountOptions`, and `mountFailed` on caller-owned
  runtimes with `Pump.runAsync` as the only pump run entry)
  and the mounted read-only/writable smokes `SMOKE1–SMOKE14` (`SMOKE12` read-only extended
  operations, `SMOKE13` writable extended operations, `SMOKE14` explicit caller-owned
  multi-carrier mounted runtime); passthrough checks are
  `tests/passthrough/run.sh --deterministic-only` (1706 contract cases across `PASS1–PASS4`,
  `PASS8–PASS16`, `PASS23–PASS25`: PASS23 18 and PASS24 32 cover adapter notification-`ENOENT`
  suppression and fatal regressions, and PASS25 covers extended statistics and mixed-tree
  behavior) and the mounted host/VM runs; example composition checks are `tests/example/run.sh`
  (866 cases plus audit) and `tests/writable-example/run.sh` (1489 cases across `WP1–WP19` plus
  audit); and the mounted end-to-end suites are `tests/mounted/run.sh` (read-only),
  `tests/writable-mounted/run.sh` (writable), and `tests/extended-mounted/run.sh` (extended
  operations, `XM1–XM11`) with `tests/extended-mounted/scope_audit.sh`.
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
- The combined integration check is `tests/integration/run.sh`: it builds and runs
  `leanin-fuse-integration-check` (38 cases across IN1–IN4 covering combined Provider/Mem/
  Projection, Wire/Op/Session, async Pump with dynamic emission and ENOENT suppression, and read
  and writable passthrough), then runs static pin census and documentation/counts/audit phases
  (IN5–IN6) and exits nonzero on any failure.
- Other commands: `tests/device/run.sh` (deterministic plus mounted read-only/writable smokes),
  `tests/passthrough/run.sh` (deterministic plus mounted host/VM passthrough), `tests/mounted/run.sh`
  (read-only host/VM), `tests/writable-mounted/run.sh` (writable host/VM),
  `tests/extended-mounted/run.sh` (mounted extended operations, `XM1–XM11`), and the static audits
  `tests/device/docs_audit.sh`, `tests/example/audit.sh`, `tests/writable-example/audit.sh`,
  `tests/dynamic-example/audit.sh`, `tests/passthrough/PassthroughScopeCheck.sh`,
  `tests/mounted/scope_audit.sh`, `tests/writable-mounted/scope_audit.sh`, and
  `tests/extended-mounted/scope_audit.sh`.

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

- `Fuse` is the root module; `Fuse/` holds the pure protocol core with read, core write, and
  extended operations (including negotiated SETXATTR layout decoding with
  `Fuse.setxattrExt`/`Fuse.Op.decodeRequest` `negotiatedFlags` and
  `Fuse.Session.State.negotiatedFlags`), projection/provider model with symbolic links, hard
  links (`linkGroup`), declarative alias groups (`setAliasGroup`), per-node xattrs, and writable
  virtual entries and namespaces, session model, and in-memory reference filesystem.
- `packages/` holds the LeanIn runtime adapter (`packages/leanin-fuse`, including
  `LeanInFuse.Dynamic` and `Adapter.Config.sessionConfig`) and native device shim
  (`packages/leanin-fuse-device`, including `Pump.Config.sessionConfig`,
  `zeroValidityPolicy` application on `DirentPlus.entry`/`StatxOut` replies, and extended
  `Passthrough.Stats` classification).
- `examples/cached-projection`, `examples/dynamic-projection`, and `examples/writable-projection`
  are the read-only, dynamic-refresh, and writable consumer reference compositions; all three use
  public library primitives and add no cache/download/metadata/permission/write-through APIs to the
  `Fuse` library; the writable example composes the extended operations.
- `tests/` holds executable checks, kernel ABI fixtures, behavior contracts, example checks and
  audits, the mounted read-only and writable host/VM verification suites (`tests/mounted/`,
  `tests/writable-mounted/`), the mounted extended-operation suite (`tests/extended-mounted/`,
  `XM1–XM11`), the dynamic deterministic/mounted suite (`tests/dynamic/`), the dynamic example
  check and audit (`tests/dynamic-example/`), and the combined integration runner
  (`tests/integration/`).
- `ROADMAP.md` records the exploration, decisions, delivery history, and sequencing.

## Commits

- The repository's configured identity is used unchanged. No agent, role, or model appears in a
  commit message, trailer, branch, or pull request.
