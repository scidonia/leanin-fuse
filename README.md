# leanin-fuse

A Lean 4 FUSE protocol core, pure projection model, and LeanIn adapter for Linux FUSE
filesystems, supporting read-only and writable projections. The root `fuse` package remains pure
and FFI-free; runtime adapters live in separate packages, and consumer examples demonstrate
user-scoped cached read-only and writable projections.

Status: roadmap items P1–P7 and the follow-on write-support items U1, G1, A1, W1–W5, and D1 are
landed. All LeanIn-dependent packages pin LeanIn `v0.32.1` (commit
`69a9c3a6415751ff5d0b8751c2cfabe79671caa0`). The repository contains:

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
| root `fuse` | none | Linux FUSE wire/session codecs with read and core write operations, projection and provider model with writable virtual entries and namespaces, in-memory reference filesystem (`Fuse.Mem`), proofs |
| `packages/leanin-fuse` | LeanIn | transport-neutral message device boundary, fake device, per-request LeanIn tasks, bounded request/reply handling, correlation, shutdown drain |
| `packages/leanin-fuse-device` | LeanIn + C shim | read-only and writable `/dev/fuse` mount/unmount (`fusermount3`/`SCM_RIGHTS`), async LeanIn `IoSource` pump, stop descriptor, raw-fd ioctl hook, kernel passthrough backing adapter for read and write backing opens |
| `examples/cached-projection` | LeanIn | read-only consumer reference composition over public `Fuse` and LeanIn primitives: per-user cache store, download-on-miss through `BlockingPool`, virtual `.metadata.json`, per-open policy evaluation — not library API |
| `examples/writable-projection` | LeanIn | writable consumer reference composition over public `Fuse` and LeanIn primitives: per-user cache, download-on-miss and write-through flow, virtual `.metadata.json`, per-open policy, core write operations — not library API |
| `tests/` | varies | wire/session/projection/memory and write-model checks, adapter and device contracts, read-only and writable example composition checks, mounted read-only and writable host/VM suites, and C fixtures compiled against `<linux/fuse.h>` |

The core keeps the same split `sc-http-lean` and `leanin-quic` use: the library defines values and
decisions and performs no I/O; adapters own the device, executor, and tasks.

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
nix develop "path:$PWD" -c lake exe fuse-check                  # 631 wire-codec and kernel-ABI cases
nix develop "path:$PWD" -c lake exe fuse-session-check          # 565 fake-kernel session cases
nix develop "path:$PWD" -c lake env lean --run tests/FuseProjectionCheck.lean  # 674 cases
nix develop "path:$PWD" -c lake env lean --run tests/FuseMemCheck.lean         # 8103 cases
```

Package and composition checks:

```sh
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

Heavy build/check series on a shared host should be wrapped in `flock` per the local machine
policy. See `ROADMAP.md` for the design record and `AGENTS.md` for repository build, proof, and
check instructions.
