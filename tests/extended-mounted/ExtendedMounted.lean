import ExtendedMounted.Report
import ExtendedMounted.Fixture
import ExtendedMounted.Platform
import ExtendedMounted.ProjectionHandler
import ExtendedMounted.ProjectionServer
import ExtendedMounted.PassthroughServer

/-!
# `ExtendedMounted`

The mounted extended-operation verification harness built under `tests/extended-mounted/` over
the public `WritableProjection` example, `LeanInFuseDevice` (`Device.runMountedAsync`,
`MountOptions`, `Pump`, `Backing`, `Shim`, `Passthrough`), an explicit caller-owned
`LeanIn.Sched.Executor` carrier loop, and pure `Fuse` primitives.
-/
