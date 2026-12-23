import LeanInFuse.Device
import LeanInFuse.FakeDevice
import LeanInFuse.Adapter
import LeanInFuse.Dynamic

/-!
# `LeanInFuse`

The root module of the `leanin-fuse` package: the transport-neutral message device boundary
(`LeanInFuse.Device`), the deterministic in-memory fake device (`LeanInFuse.FakeDevice`), the
LeanIn task adapter over the pure `Fuse` protocol library, and the shared dynamic refresh state
cell and invalidation derivation (`LeanInFuse.Dynamic`).
-/
