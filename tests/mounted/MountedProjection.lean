import MountedProjection.Fixture
import MountedProjection.Control
import MountedProjection.Platform
import MountedProjection.Handler
import MountedProjection.Server

/-!
# `MountedProjection`

The mounted cached-projection verification harness built under `tests/mounted/` over the public
`CachedProjection` example (`Service` / `Bridge`), `LeanInFuseDevice` (`Device.runMounted`, `Pump`,
`Backing.Adapter`, `Shim`), and pure `Fuse` primitives.
-/
