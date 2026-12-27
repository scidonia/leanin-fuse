import DynamicMounted.Fixture
import DynamicMounted.Control
import DynamicMounted.Server

/-!
# `DynamicMounted`

The mounted dynamic projection verification harness under `tests/dynamic/` over `Fuse.Mem`,
`LeanInFuse.Dynamic.StateCell`/`Refresher`, `LeanInFuseDevice.Pump`, and
`LeanInFuseDevice.Device.runMountedAsync` with `MountOptions` on one explicit caller-owned entry
`LeanIn.Sched.Executor` and carrier loop, plus `LeanInFuseDevice.Shim`.
-/
