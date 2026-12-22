# Repository instructions

## Toolchain

`lean-toolchain` pins `leanprover/lean4:v4.35.0`; `flake.nix` provides that exact release in the
dev shell, with a C compiler, libuv, fuse3 and Linux kernel headers for the adapter and device
shim work that will need them. Run every command that needs the toolchain through the flake,
never an activated shell or `direnv`:

```bash
nix develop "path:$PWD" -c lake build
```

`path:$PWD` names the flake source explicitly, so an uncommitted tree is exercised. Where the
flake cannot be built, run the same commands with the toolchain `lean-toolchain` names and say
which of the two ran.

## Build

- `lake build` builds the `Fuse` library: root module `Fuse` plus every module under `Fuse/`.
  Everything under `tests/` and `packages/` stays out of the default target.
- `lake build` is compilation evidence only: it proves no kernel exchange, request handling, or
  mount behavior, and opens no device.
- Status: `Fuse.Wire` wire codecs (`fuse-check`), `Fuse.Op` typed read-only operation and reply
  codecs, and `Fuse.Session` pure protocol state machine (`fuse-session-check`) have landed. The
  in-memory reference filesystem, adapter package, backend/mount support, and mounted checks
  remain.

## Verification and checks

- Pure wire and model properties are proved as kernel-checked theorems or checked by executable
  checks under `tests/`; a check prints an `ok` or `FAIL` summary per group and a `FAIL` line for
  every failing case, and exits nonzero on any failure. A case that silently skips is a defect.
- The FUSE kernel ABI is defined by Linux `<linux/fuse.h>`. Byte-layout conformance is
  established against a C fixture compiled from that header: the check compares struct sizes
  and fixed sample bytes (which pin field offsets), and the fixture also prints field offsets
  for diagnosis. A Lean encoder/decoder round trip alone is not the layout authority.
- No check reads or writes a real backend until a backend exists; protocol and session checks
  drive a fake kernel/transport and the in-memory reference filesystem. A real `/dev/fuse` mount
  check is added with the adapter and is not a `lake build` dependency.
- A check that mounts uses the negotiated kernel FUSE protocol version and the mount tool in its
  report, and unmounts on every exit path.
- The runnable checks are `lake exe fuse-check` (wire codecs against the C ABI fixture, 63 cases)
  and `lake exe fuse-session-check` (the pure session state machine driven through encoded request
  bytes and captured actions/replies, 168 cases). Both are non-default `lean_exe` targets under
  `tests/` and exit nonzero on any failing case.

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

- `Fuse` is the root module; `Fuse/` holds the pure protocol core, session model, and in-memory
  reference filesystem.
- `packages/` will hold runtime adapters; the LeanIn adapter and its device shim are planned as
  `packages/leanin-fuse`.
- `tests/` will hold executable checks, kernel ABI fixtures, and behavior scenarios.
- `ROADMAP.md` records the exploration, decisions, and sequencing.

## Commits

- The repository's configured identity is used unchanged. No agent, role, or model appears in a
  commit message, trailer, branch, or pull request.
