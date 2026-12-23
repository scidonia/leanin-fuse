import Lake
open Lake DSL

/-!
The `cached-projection` example package: a user-scoped read-only projection with a persistent
per-user cache, composed from the public repository `fuse` library and LeanIn v0.32.1.

The package requires the repository root `fuse` library by relative path and pins LeanIn to tag
`v0.32.1` (commit `69a9c3a6415751ff5d0b8751c2cfabe79671caa0`). `precompileImports := true` is
needed because Lean 4.35 elaborates non-module files whose imported LeanIn modules carry
`@[extern]`-backed initializers.
-/

package «cached-projection» where
  version := v!"0.1.0"
  description := "User-scoped read-only projection with a persistent per-user cache over public Fuse and LeanIn primitives."
  keywords := #["fuse", "filesystem", "leanin", "cache", "projection"]
  license := "Apache-2.0"
  licenseFiles := #["../../LICENSE", "../../NOTICE"]
  fixedToolchain := true
  precompileImports := true

require leanin from git "https://github.com/scidonia/leanin" @ "v0.32.1"
require fuse from "../.."

/-- The cached-projection library. Its root module is `CachedProjection`; the submodule glob
covers every module under `CachedProjection/`. -/
@[default_target]
lean_lib CachedProjection where
  globs := #[.one `CachedProjection, .submodules `CachedProjection]

/-- The deterministic cached-projection check executable. Its source lives with the other
deterministic checks under the repository root `tests/example/`. It is not part of the default
build target. -/
lean_exe «cached-projection-check» where
  root := `CachedProjectionCheck
  srcDir := "../../tests/example"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]
