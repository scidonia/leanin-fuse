import WritableMounted.Report
import WritableMounted.Fixture
import WritableMounted.Control
import WritableMounted.Platform
import WritableMounted.ProjectionHandler
import WritableMounted.ProjectionServer
import WritableMounted.PassthroughServer

/-!
# `WritableMounted`

The mounted writable-projection verification harness built under `tests/writable-mounted/` over the
public `WritableProjection` example, `LeanInFuseDevice` (`Device.runMountedAsync`,
`MountOptions`, `Pump`, `Backing`, `Shim`), an explicit caller-owned `LeanIn.Sched.Executor`
carrier loop, and pure `Fuse` primitives.
-/
