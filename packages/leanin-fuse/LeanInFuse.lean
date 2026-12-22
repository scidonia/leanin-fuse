import LeanInFuse.Device
import LeanInFuse.FakeDevice
import LeanInFuse.Adapter

/-!
# `LeanInFuse`

The root module of the `leanin-fuse` package: the transport-neutral message device boundary
(`LeanInFuse.Device`) and the deterministic in-memory fake device (`LeanInFuse.FakeDevice`). The
LeanIn task adapter over the pure `Fuse` protocol library joins this root with its own module.
-/
