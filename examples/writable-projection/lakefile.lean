import Lake
open Lake DSL

/-!
The `writable-projection` example package: a user-scoped writable cached projection with a
persistent per-user cache and a fake-remote write-through flow, composed from the public
repository `fuse` library and LeanIn v0.34.0.

The package requires the repository root `fuse` library by relative path and pins LeanIn to tag
`v0.34.0` (commit `49e73fd50da0d53ab2f9dbf07b659b24ef84397d`). `precompileImports := true` is
needed because Lean 4.35 elaborates non-module files whose imported LeanIn modules carry
`@[extern]`-backed initializers.
-/

package «writable-projection» where
  version := v!"0.1.0"
  description := "User-scoped writable cached projection with a persistent per-user cache and write-through over public Fuse and LeanIn primitives."
  keywords := #["fuse", "filesystem", "leanin", "cache", "projection", "writable"]
  license := "Apache-2.0"
  licenseFiles := #["../../LICENSE", "../../NOTICE"]
  fixedToolchain := true
  precompileImports := true

require leanin from git "https://github.com/scidonia/leanin" @ "v0.34.0"
require fuse from "../.."

/-- The writable-projection library. Its root module is `WritableProjection`; the submodule
glob covers every module under `WritableProjection/`. -/
@[default_target]
lean_lib WritableProjection where
  globs := #[.one `WritableProjection, .submodules `WritableProjection]

/-- The deterministic writable-projection check executable. Its source lives with the other
deterministic checks under the repository root `tests/writable-example/`. It is not part of the
default build target. -/
lean_exe «writable-projection-check» where
  root := `WritableProjectionCheck
  srcDir := "../../tests/writable-example"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]
