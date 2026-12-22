import Fuse.Wire

/-!
# `Fuse`

The root module of the `fuse` package: the pure, FFI-free Linux FUSE protocol core and model.

The library defines FUSE kernel wire values, request and reply codecs, the protocol session state
machine, and an in-memory reference filesystem model. It imports no `LeanIn`, no `Std.Async`, and
performs no `IO`; it reads no clock and opens no `/dev/fuse` descriptor. The LeanIn adapter and the
native device shim are planned as a separate package under `packages/`.

This module imports the wire codecs. The session model and reference filesystem arrive in the
order `ROADMAP.md` records.
-/
