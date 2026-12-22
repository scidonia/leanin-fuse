# Native device shim behavior scenarios

### SHIM1 — Header-derived ABI agreement

- **Actor:** a Lean caller of `LeanInFuseDevice.Shim` (the `leanin-fuse-shim-contract-check` executable on this Linux host) reading the compiled shim's kernel ABI facts.
- **Boundary:** public `LeanInFuseDevice.Shim.Abi` and `LeanInFuseDevice.Shim.abi`, compared against an independent C fixture compiled from the active `<linux/fuse.h>`.
- **Given:** an independent C fixture (`tests/device/shim_abi.c`) compiled by `gcc` from the active `<linux/fuse.h>` and executed once, printing one `key=value` line for each of the thirteen ABI facts, and the live shim's `Shim.abi` value.
- **When:** run the header fixture and read `Shim.abi` twice.
- **Then:** for each field `f` of `Shim.Abi`, the numeric value of `f` equals the numeric value parsed for the same-named fixture key — `kernelVersion` with `kernel_version`, `kernelMinorVersion` with `kernel_minor_version`, `minReadBuffer` with `min_read_buffer`, `fuseDevIocMagic` with `fuse_dev_ioc_magic`, `iocClone` with `ioc_clone`, `iocBackingOpen` with `ioc_backing_open`, `iocBackingClose` with `ioc_backing_close`, `iocSyncInit` with `ioc_sync_init`, `fuseBackingMapSize` with `fuse_backing_map_size`, `fuseInHeaderSize` with `fuse_in_header_size`, `fuseOutHeaderSize` with `fuse_out_header_size`, `fuseInitInSize` with `fuse_init_in_size`, and `fuseInitOutSize` with `fuse_init_out_size` (so `kernelVersion`/`kernelMinorVersion` equal the header's `FUSE_KERNEL_VERSION`/`FUSE_KERNEL_MINOR_VERSION`), with a missing or unparseable fixture key failing the corresponding case; the four `FUSE_DEV_IOC_*` request values (`iocClone`, `iocBackingOpen`, `iocBackingClose`, `iocSyncInit`) are all nonzero and pairwise distinct; `minReadBuffer` equals `8192`; and the two `Shim.abi` reads are equal field for field.
- **Why:** so the shim's ABI constants are the active header's values rather than stale or retyped numbers.

### SHIM2 — Stop descriptor lifecycle

- **Actor:** a Lean caller of `LeanInFuseDevice.Shim` creating, signaling, draining, and closing a stop descriptor on this Linux host.
- **Boundary:** public `LeanInFuseDevice.Shim.StopDescriptor` (`create`, `signal`, `read`, `rawFd?`, `close`, `installSignalHandlers`), `Shim.uninstallStopSignalHandlers`, `Shim.fdIsCloexec`, and `Shim.fdIsNonblocking`.
- **Given:** a fresh process with no stop descriptor created yet, and Linux errno constants `EAGAIN = 11` and `EBADF = 9`.
- **When:** call `StopDescriptor.create`; inspect its `rawFd?` and descriptor flags through `fdIsCloexec`/`fdIsNonblocking`; read once before any signal; call `signal` once and read, then read again; call `signal` twice and read, then read again; call `installSignalHandlers` and `uninstallStopSignalHandlers`, then `uninstallStopSignalHandlers` again; call `close`, inspect `rawFd?`, call `close` again, and call `signal` and `read` after close.
- **Then:** `create` returns a live descriptor whose `rawFd?` is `some` and whose raw descriptor reports `FD_CLOEXEC` and `O_NONBLOCK` set; the unsignaled nonblocking `read` returns typed `EAGAIN` (11); a single `signal` succeeds and `read` returns typed counter `1`; the following `read` returns typed `EAGAIN`; two further `signal` calls succeed and `read` returns typed counter `2`, followed by `EAGAIN`; `installSignalHandlers` succeeds, `uninstallStopSignalHandlers` succeeds, and a second `uninstallStopSignalHandlers` succeeds idempotently; `close` succeeds, `rawFd?` becomes `none`, a second `close` succeeds idempotently, and both `signal` and `read` on the closed descriptor return typed `EBADF` (9).
- **Why:** so the stop mechanism is a nonblocking, close-on-exec, idempotently owned descriptor with typed errors on every state transition.

### SHIM3 — Raw-fd/ioctl hook

- **Actor:** a Lean caller of `LeanInFuseDevice.Shim` exercising an owned descriptor's raw-fd accessor and ioctl hook on the stop eventfd (a non-FUSE descriptor).
- **Boundary:** public `LeanInFuseDevice.Shim.OwnedFd` (`rawFd?`, `ioctl`, `close`), `StopDescriptor.fd`, `Shim.fdIsCloexec`, and the `FUSE_DEV_IOC_CLONE`/`FUSE_DEV_IOC_SYNC_INIT` request numbers parsed from the independent header fixture (`tests/device/shim_abi.c`).
- **Given:** a fresh `StopDescriptor` created through `StopDescriptor.create` (its `fd` is an `OwnedFd`), header fixture request values `clone = fixture[ioc_clone]` and `syncInit = fixture[ioc_sync_init]`, and Linux errno constants `ENOTTY = 25` and `EBADF = 9`.
- **When:** inspect `stop.fd.rawFd?`; call `stop.fd.ioctl clone 0` and `stop.fd.ioctl syncInit 0` while the descriptor is live; call `stop.fd.close`; inspect `stop.fd.rawFd?`; call `stop.fd.ioctl clone 0` and `stop.fd.ioctl syncInit 0` after close; call `stop.close` again; and call `fdIsCloexec` on the raw descriptor captured while open.
- **Then:** while open `rawFd?` is `some`; each live `ioctl` call with its requested header-fixture request value (`clone` for `FUSE_DEV_IOC_CLONE`, `syncInit` for `FUSE_DEV_IOC_SYNC_INIT`) on the non-FUSE eventfd returns typed `ENOTTY` (25) — not success and not a crash; after `close`, `rawFd?` is `none`, each closed `ioctl` call returns typed `EBADF` (9) without making a syscall, the second `stop.close` succeeds idempotently, and `fdIsCloexec` on the captured raw descriptor returns typed `EBADF` (9), showing the raw descriptor is really closed.
- **Why:** so the raw-fd accessor and ioctl hook expose typed errno bound to the requested operation and never touch a closed descriptor.

### SHIM4 — Mount tool identity/version and mount refusal paths

- **Actor:** a Lean caller of `LeanInFuseDevice.Shim` querying the mount helper version and exercising the mount/unmount refusal paths without creating a mount.
- **Boundary:** public `LeanInFuseDevice.Shim.mountTool`, `Shim.mountToolVersion`, `Shim.mount`, `Shim.unmount`, `Shim.OwnedFd.close`, and `Shim.Error`; the independent oracle is the installed `fusermount3 --version` process output.
- **Given:** the installed `fusermount3` helper on `PATH`; a nonexistent mountpoint path `/nonexistent-leanin-fuse-shim-contract-mountpoint` that is not in `/proc/self/mountinfo`; a fresh `StopDescriptor` closed through `StopDescriptor.close` for the closed-descriptor unmount case.
- **When:** read `Shim.mountTool`; run `fusermount3 --version` and read `Shim.mountToolVersion`; call `mount "" "leanin-fuse-contract"`, `mount "/tmp" "bad,fsname"`, and `mount "/nonexistent-leanin-fuse-shim-contract-mountpoint" "leanin-fuse-contract"`; call `unmount ""`, `unmount "/nonexistent-leanin-fuse-shim-contract-mountpoint"`, and `unmount "/nonexistent-leanin-fuse-shim-contract-mountpoint" (some closedFd)`.
- **Then:** `mountTool` is `"fusermount3"`; the independent `fusermount3 --version` oracle parses its first line into the helper name `fusermount3`, the literal `version:`, and a dotted-numeric version token, and `mountToolVersion` equals that parsed version token exactly and is itself dotted numeric; `mount ""` and `mount "/tmp" "bad,fsname"` return typed `.invalidArgument`; the mount of the nonexistent mountpoint returns `.helperFailed` with an exit code or termination signal present (`some` exit or `some` signal) and a nonempty diagnostic `message`, never a fabricated success; `unmount ""` returns typed `.invalidArgument`; `unmount` of the unmounted path returns `ok ()`; and `unmount` with the already-closed owned descriptor also returns `ok ()` idempotently.
- **Why:** so the shim reports the real installed helper version and refuses invalid or nonexistent mounts with typed, diagnostic failures rather than pretending to mount.

### SHIM5 — Absence of threads/foreign-thread mechanism in the shim source

- **Actor:** a source auditor scanning the native device shim source with a grep detector.
- **Boundary:** the two S2 shim source files `packages/leanin-fuse-device/c/fuse_device_shim.c` and `packages/leanin-fuse-device/LeanInFuseDevice/Shim.lean`.
- **Given:** the compiled shim source files as they stand, and an affirmative control token known present in the same files (`LEAN_EXPORT` in the C shim, `extern_lib` in the package lakefile or `@[extern` in `Shim.lean`) run on the same detector.
- **When:** scan the two shim source files with a grep detector for thread or foreign-thread entry mechanisms (`pthread_create`, `Thread.create`, `IO.asTask`, `std::thread`, `clone(`, foreign-thread Lean entry), and separately run the same detector for the affirmative control token; inspect the signal handler body for only async-signal-safe operations.
- **Then:** the detector finds no match for any thread-creation or foreign-thread Lean entry pattern in either file; the same detector run on the same base with the affirmative control finds the control token and prints its anchor, showing the detector finds present tokens; the C shim's stop signal handler performs only a nonblocking `write(2)` to the stop eventfd and runs no Lean code. This outcome is a focused absence audit recorded with its exact command and output, not a runtime scenario `Then` in the executable check.
- **Why:** so the shim creates no dedicated reader/writer threads and never enters Lean from a foreign thread.
