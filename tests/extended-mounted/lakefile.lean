import Lake
open Lake DSL

/-!
The nested `extended-mounted` package: the mounted extended-operation verification package for
the `writable-projection` example composed from the public repository `fuse` library, the
`writable-projection` example, the `leanin-fuse-device` package, and LeanIn v0.34.2.

The package requires the repository root `fuse` library, the `leanin-fuse` and
`leanin-fuse-device` packages, and the `writable-projection` example by relative path, and pins
LeanIn to tag `v0.34.2`. `precompileImports := true` is needed because Lean 4.35
elaborates non-module files whose imported LeanIn modules carry `@[extern]`-backed initializers.
-/

package «extended-mounted» where
  version := v!"0.1.0"
  description := "Mounted extended-operation server and verification suite for the writable projection."
  keywords := #["fuse", "filesystem", "leanin", "cache", "projection", "mounted", "extended"]
  license := "Apache-2.0"
  licenseFiles := #["../../LICENSE", "../../NOTICE"]
  fixedToolchain := true
  precompileImports := true

require leanin from git "https://github.com/scidonia/leanin" @ "v0.34.2"
require fuse from "../.."
require «leanin-fuse» from "../../packages/leanin-fuse"
require «writable-projection» from "../../examples/writable-projection"
require «leanin-fuse-device» from "../../packages/leanin-fuse-device"

/-- The extended-mounted verification library. Its root module is `ExtendedMounted`; the
submodule glob covers every module under `ExtendedMounted/`. -/
@[default_target]
lean_lib ExtendedMounted where
  globs := #[.one `ExtendedMounted, .submodules `ExtendedMounted]

/-- The mounted extended-operation server executable. It composes `WritableProjection.Service`
with `LeanInFuseDevice.Device.runMountedAsync` / `MountOptions` / `Pump` / `Backing` / `Shim` on
one explicit caller-owned entry executor and carrier loop, and links the device shim archive
through the package dependency plus LeanIn's native libraries. Its root module is
`ServerMain`; it is a default target so `lake build` in this package produces both the harness
library and the server. -/
@[default_target]
lean_exe «leanin-fuse-extended-mounted» where
  root := `ServerMain
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]
