import Lake
open Lake DSL

/-!
The `dynamic-projection` example package: a per-scope cached projection composition built on the
public repository `fuse` library, `LeanInFuse.Dynamic`, `LeanInFuseDevice`, and LeanIn v0.34.0.

The package requires the repository root `fuse` library, `packages/leanin-fuse`,
`packages/leanin-fuse-device` by relative path, and pins LeanIn to tag `v0.34.0`.
`precompileImports := true` is needed because Lean 4.35 elaborates non-module files whose imported
LeanIn modules carry `@[extern]`-backed initializers.
-/

package «dynamic-projection» where
  version := v!"0.1.0"
  description := "Per-scope cached dynamic projection over public Fuse, LeanInFuse.Dynamic, and LeanInFuseDevice primitives."
  keywords := #["fuse", "filesystem", "leanin", "cache", "projection", "dynamic"]
  license := "Apache-2.0"
  licenseFiles := #["../../LICENSE", "../../NOTICE"]
  fixedToolchain := true
  precompileImports := true

require leanin from git "https://github.com/scidonia/leanin" @ "v0.34.0"
require fuse from "../.."
require «leanin-fuse» from "../../packages/leanin-fuse"
require «leanin-fuse-device» from "../../packages/leanin-fuse-device"

/-- The dynamic-projection library. Its root module is `DynamicProjection`; the submodule glob
covers every module under `DynamicProjection/`. -/
@[default_target]
lean_lib DynamicProjection where
  globs := #[.one `DynamicProjection, .submodules `DynamicProjection]

/-- The deterministic dynamic-projection check executable. Its source lives under the repository
root `tests/dynamic-example/`. It is not part of the default build target. -/
lean_exe «dynamic-projection-check» where
  root := `DynamicProjectionCheck
  srcDir := "../../tests/dynamic-example"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]
