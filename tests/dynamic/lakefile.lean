import Lake
open Lake DSL

/-!
The nested `dynamic-mounted` package: the mounted dynamic projection verification server composed
from the public repository `fuse` library, `LeanInFuse.Dynamic`, `LeanInFuseDevice`, and LeanIn
v0.31.0.

The package requires the repository root `fuse` library, `packages/leanin-fuse`,
`packages/leanin-fuse-device` by relative path, and pins LeanIn to tag `v0.31.0`.
`precompileImports := true` is needed because Lean 4.35 elaborates non-module files whose imported
LeanIn modules carry `@[extern]`-backed initializers.
-/

package «dynamic-mounted» where
  version := v!"0.1.0"
  description := "Mounted dynamic projection server and verification harness over Fuse.Mem and LeanInFuseDevice."
  keywords := #["fuse", "filesystem", "leanin", "dynamic", "mounted"]
  license := "Apache-2.0"
  licenseFiles := #["../../LICENSE", "../../NOTICE"]
  fixedToolchain := true
  precompileImports := true

require leanin from git "https://github.com/scidonia/leanin" @ "v0.31.0"
require fuse from "../.."
require «leanin-fuse» from "../../packages/leanin-fuse"
require «leanin-fuse-device» from "../../packages/leanin-fuse-device"

@[default_target]
lean_lib DynamicMounted where
  globs := #[.one `DynamicMounted, .submodules `DynamicMounted]

@[default_target]
lean_exe «leanin-fuse-dynamic-mount» where
  root := `ServerMain
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]
