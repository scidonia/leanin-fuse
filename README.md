# leanin-fuse

A Lean 4 FUSE protocol core, pure projection model, and LeanIn adapter for read-only Linux FUSE
filesystems. The root `fuse` package remains pure and FFI-free; runtime adapters live in separate
packages, and a consumer example demonstrates a user-scoped cached projection.

Status: roadmap items P1–P7 are landed. The repository contains:

- the pure `Fuse` library (`Fuse.Wire`, `Fuse.Op`, `Fuse.Session`, `Fuse.Projection`,
  `Fuse.Provider`, and `Fuse.Mem`), with C kernel-ABI fixtures and deterministic fake-kernel
  checks;
- the transport-neutral `packages/leanin-fuse` adapter core and fake device;
- the native `packages/leanin-fuse-device` mount shim, LeanIn `IoSource` pump, and kernel
  passthrough backing adapter;
- the `examples/cached-projection` reference composition showing how to build download-on-miss,
  per-user caching, virtual `.metadata.json` files, and per-open permission enforcement from the
  public `Fuse` and LeanIn primitives without adding cache/download APIs to the library;
- mounted end-to-end verification under `tests/mounted/`, including unprivileged-host fallback
  evidence and a privileged NixOS QEMU guest-root passthrough run.

`ROADMAP.md` records the exploration, design decisions, and the P1–P7 delivery history.

## Repository shape

| piece | runtime | role |
| --- | --- | --- |
| root `fuse` | none | Linux FUSE wire/session codecs, projection and provider model, in-memory reference filesystem (`Fuse.Mem`), proofs |
| `packages/leanin-fuse` | LeanIn | transport-neutral message device boundary, fake device, per-request LeanIn tasks, bounded request/reply handling, correlation, shutdown drain |
| `packages/leanin-fuse-device` | LeanIn + C shim | `/dev/fuse` mount/unmount (`fusermount3`/`SCM_RIGHTS`), LeanIn `IoSource` pump, stop descriptor, raw-fd ioctl hook, kernel passthrough backing adapter |
| `examples/cached-projection` | LeanIn | consumer reference composition over public `Fuse` and LeanIn primitives: per-user cache store, download-on-miss through `BlockingPool`, virtual `.metadata.json`, per-open policy evaluation — not library API |
| `tests/` | varies | wire/session/projection/memory checks, adapter and device contracts, example composition checks, mounted host/VM suite, and C fixtures compiled against `<linux/fuse.h>` |

The core keeps the same split `sc-http-lean` and `leanin-quic` use: the library defines values and
decisions and performs no I/O; adapters own the device, executor, and tasks.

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
nix develop "path:$PWD" -c lake exe fuse-check                  # 75 wire-codec and kernel-ABI cases
nix develop "path:$PWD" -c lake exe fuse-session-check          # 211 fake-kernel session cases
nix develop "path:$PWD" -c lake env lean --run tests/FuseProjectionCheck.lean
nix develop "path:$PWD" -c lake env lean --run tests/FuseMemCheck.lean
```

Package and composition checks:

```sh
nix develop "path:$PWD" -c bash -c '(cd packages/leanin-fuse && lake build && lake exe leanin-fuse-check)'
nix develop "path:$PWD" -c bash -c '(cd packages/leanin-fuse-device && lake build)'
nix develop "path:$PWD" -c bash tests/device/run.sh
nix develop "path:$PWD" -c bash tests/passthrough/run.sh --deterministic-only
nix develop "path:$PWD" -c bash tests/example/run.sh            # 950 cases + audit
nix develop "path:$PWD" -c bash tests/mounted/run.sh            # host evidence + privileged NixOS VM
```

Heavy build/check series on a shared host should be wrapped in `flock` per the local machine
policy. See `ROADMAP.md` for the design record and `AGENTS.md` for repository build, proof, and
check instructions.
