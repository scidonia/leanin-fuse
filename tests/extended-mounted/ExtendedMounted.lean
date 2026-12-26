import ExtendedMounted.Report
import ExtendedMounted.Fixture
import ExtendedMounted.Platform
import ExtendedMounted.ProjectionHandler
import ExtendedMounted.ProjectionServer
import ExtendedMounted.PassthroughServer

/-!
# `ExtendedMounted`

The mounted extended-operation verification harness built under `tests/extended-mounted/` over
the public `WritableProjection` example, `LeanInFuseDevice` (`Device.runMounted`, `Pump`, `Backing`,
`Shim`, `Passthrough`), and pure `Fuse` primitives.
-/
