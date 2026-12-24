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
public `WritableProjection` example, `LeanInFuseDevice` (`Device.runMounted`, `Pump`, `Backing`,
`Shim`), and pure `Fuse` primitives.
-/
