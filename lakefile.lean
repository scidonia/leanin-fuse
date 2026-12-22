import Lake
open System Lake DSL

/-!
The `fuse` package: a pure, FFI-free Linux FUSE protocol core and model for Lean 4.

The `Fuse` library is the only default target, and that is deliberate. Its root module `Fuse`
imports the wire codecs under `Fuse/`; the session state machine and in-memory reference
filesystem arrive with later work. A test, proof harness, or adapter module stays out of this
target. The LeanIn adapter and its native device shim are planned as a separate package under
`packages/`, not part of this library.
-/

package fuse where
  version := v!"0.1.0"
  description := "A pure, FFI-free Linux FUSE protocol core and model for Lean 4; the LeanIn adapter is planned separately."
  keywords := #["fuse", "filesystem", "linux", "leanin"]
  license := "Apache-2.0"
  licenseFiles := #["LICENSE", "NOTICE"]
  fixedToolchain := true

/-- The FUSE core library. Its root module is `Fuse`. The submodule glob covers every module
under `Fuse/`, so new protocol modules join the target without a second list to maintain; test,
proof-harness, and adapter modules stay out of this target. -/
@[default_target]
lean_lib Fuse where
  globs := #[.andSubmodules `Fuse]

/-- The runnable wire-codec and kernel-ABI check executable under `tests/`. It is not part of the
default build target; its C fixture is compiled from `<linux/fuse.h>` when the check runs. -/
lean_exe «fuse-check» where
  root := `FuseCheck
  srcDir := "tests"
  supportInterpreter := true
