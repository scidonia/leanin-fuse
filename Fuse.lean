import Fuse.Wire
import Fuse.Op
import Fuse.Session

/-!
# `Fuse`

The root module of the `fuse` package: the pure, FFI-free Linux FUSE protocol core and model.

The library defines FUSE kernel wire values, request and reply codecs, the protocol session state
machine, and an in-memory reference filesystem model. It imports no `LeanIn`, no `Std.Async`, and
performs no `IO`; it reads no clock and opens no `/dev/fuse` descriptor. The LeanIn adapter and the
native device shim are planned as a separate package under `packages/`.

This module imports the wire codecs (`Fuse.Wire`), the typed operation and reply model
(`Fuse.Op`), and the pure session state machine (`Fuse.Session`). The reference filesystem
arrives in the order `ROADMAP.md` records.
-/
