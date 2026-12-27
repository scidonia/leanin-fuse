import LeanInFuseDevice.Shim
import LeanInFuseDevice.Source
import LeanInFuseDevice.Backing
import LeanInFuseDevice.FakeSource
import LeanInFuseDevice.Pump
import LeanInFuseDevice.Passthrough
import LeanInFuseDevice.Device

/-!
# `LeanInFuseDevice`

The root module of the `leanin-fuse-device` package. It exposes:

- `LeanInFuseDevice.Shim`: the native Linux FUSE mount/unmount shim (`mount`/`mountWritable` for
  read-only and writable mounts), stop eventfd, descriptor pair helpers, raw-fd accessor, the
  read-only and writable backing path open helpers (`openReadOnly`/`openWritable`), and
  header-derived ioctl/ABI constants;
- `LeanInFuseDevice.Source`: the generic pollable-descriptor boundary, its production adapter over
  LeanIn `IoSource` at tag `v0.34.2`, and the withdrawable readiness-wait bridge;
- `LeanInFuseDevice.ScriptedSource`: the deterministic in-memory source with injectable readiness
  and scripted read/write outcomes for unmounted checks;
- `LeanInFuseDevice.Backing`: the raw-fd `FUSE_DEV_IOC_BACKING_OPEN`/`CLOSE` wrappers over an
  injected ioctl transport, header-derived passthrough flags, the passthrough session config, and
  the per-node reference-counted backing-id adapter; the platform opens read-only entries
  read-only and writable entries read-write through the backing open helper;
- `LeanInFuseDevice.Passthrough`: the mixed backing/virtual request handler over `Fuse.Mem` and
  the backing adapter; write-intent opens on writable backing entries are intercepted with
  authorization and `O_TRUNC` refusals, allocate a handle, register the kernel backing id, and
  reply `FOPEN_PASSTHROUGH`, while writable virtual writes stay on the userspace `Fuse.Mem` path;
  release cleanup and statistics include `opensBackingWritable`, `userspaceWrites`,
  `writeRequests`, and `backingWriteRefusals`;
- `LeanInFuseDevice.Pump`: the FUSE session pump over separate fuse and stop sources, with its own
  session state, handler/interrupt context, per-request LeanIn tasks, bounded in-flight and reply
  queues, ordered reply writer, interrupt handling, and shutdown drain; write requests route
  through the async handler;
- `LeanInFuseDevice.Device`: the shared-runtime session entry points (`MountOptions`,
  `runSourcesAsync`, `runDescriptorsAsync`, and `runMountedAsync`) that run on the caller's LeanIn
  runtime; writable mounts use the same `runMountedAsync` drain/unmount path as read-only mounts.
-/
