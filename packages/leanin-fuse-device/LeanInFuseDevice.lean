import LeanInFuseDevice.Shim
import LeanInFuseDevice.Source
import LeanInFuseDevice.Backing
import LeanInFuseDevice.FakeSource
import LeanInFuseDevice.Pump
import LeanInFuseDevice.Device

/-!
# `LeanInFuseDevice`

The root module of the `leanin-fuse-device` package. It exposes:

- `LeanInFuseDevice.Shim`: the native Linux FUSE mount/unmount shim, stop eventfd, descriptor
  pair helpers, raw-fd accessor, and header-derived ioctl/ABI constants;
- `LeanInFuseDevice.Source`: the generic pollable-descriptor boundary, its production adapter over
  LeanIn `IoSource` at commit `eb4b065`, and the withdrawable readiness-wait bridge;
- `LeanInFuseDevice.ScriptedSource`: the deterministic in-memory source with injectable readiness
  and scripted read/write outcomes for unmounted checks;
- `LeanInFuseDevice.Backing`: the raw-fd `FUSE_DEV_IOC_BACKING_OPEN`/`CLOSE` wrappers over an
  injected ioctl transport, header-derived passthrough flags, and the passthrough session config;
- `LeanInFuseDevice.Pump`: the FUSE session pump over separate fuse and stop sources, with its own
  session state, handler/interrupt context, per-request LeanIn tasks, bounded in-flight and reply
  queues, ordered reply writer, interrupt handling, and shutdown drain;
- `LeanInFuseDevice.Device`: the mounted and raw-descriptor session entry points.
-/
