import MountedProjection.Fixture
import MountedProjection.Control
import MountedProjection.Platform
import MountedProjection.Handler
import MountedProjection.Server

/-!
# `MountedProjection`

The mounted cached-projection verification harness built under `tests/mounted/` over the public
`CachedProjection` example (`Service`), the `LeanInFuseDevice` explicit-runtime mounted entry
(`Device.runMountedAsync` with `MountOptions`, driven on one caller-owned entry
`LeanIn.Sched.Executor` carrier loop), `Pump`, `Backing.Adapter`, `Shim`, and pure `Fuse`
primitives.
-/
