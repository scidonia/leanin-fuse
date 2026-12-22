import Lake
open System Lake DSL

/-!
The `fuse` package: a pure, FFI-free Linux FUSE protocol core and model for Lean 4.

The `Fuse` library is the only default target, and that is deliberate. Its root module `Fuse`
imports nothing today, so a plain `lake build` compiles the library root and nothing else. The
wire codecs, session state machine, and in-memory reference filesystem arrive with later work,
and the submodule glob is added with the first module under `Fuse/`. A test, proof harness, or
adapter module stays out of this target. The LeanIn adapter and its native device shim are
planned as a separate package under `packages/`, not part of this library.
-/

package fuse where
  version := v!"0.1.0"
  description := "A pure, FFI-free Linux FUSE protocol core and model for Lean 4; the LeanIn adapter is planned separately."
  keywords := #["fuse", "filesystem", "linux", "leanin"]
  license := "Apache-2.0"
  licenseFiles := #["LICENSE", "NOTICE"]
  fixedToolchain := true

/-- The FUSE core library. Its root module is `Fuse`. The submodule glob is added with the first
module under `Fuse/`, so it joins the target without a second list to maintain; test, proof-harness,
and adapter modules stay out of this target. -/
@[default_target]
lean_lib Fuse where
  globs := #[.one `Fuse]
