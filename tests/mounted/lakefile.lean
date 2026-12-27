import Lake
open Lake DSL

/-!
The nested `mounted-projection` package: the mounted cached-projection verification server
composed from the public repository `fuse` library, the `cached-projection` example, the
`leanin-fuse-device` package, and LeanIn v0.35.0.

The package requires the repository root `fuse` library by relative path, the `cached-projection`
example by relative path, the `leanin-fuse-device` package by relative path, and pins LeanIn to
tag `v0.35.0`. `precompileImports := true` is needed because Lean 4.35 elaborates non-module files
whose imported LeanIn modules carry `@[extern]`-backed initializers.
-/

package «mounted-projection» where
  version := v!"0.1.0"
  description := "Mounted cached-projection server and host-blocker probe for the mounted projection verification."
  keywords := #["fuse", "filesystem", "leanin", "cache", "projection", "mounted"]
  license := "Apache-2.0"
  licenseFiles := #["../../LICENSE", "../../NOTICE"]
  fixedToolchain := true
  precompileImports := true

require leanin from git "https://github.com/scidonia/leanin" @ "v0.35.0"
require fuse from "../.."
require «leanin-fuse» from "../../packages/leanin-fuse"
require «cached-projection» from "../../examples/cached-projection"
require «leanin-fuse-device» from "../../packages/leanin-fuse-device"

/-- Header-derived kernel FUSE constants used by the mounted harness, compiled against the
active `<linux/fuse.h>` rather than duplicated as Lean literals. -/
extern_lib mounted_abi pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "mounted_abi.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "mounted_abi.o") srcJob
    #["-fPIC", "-std=c11", "-Wall", "-Wextra"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "mounted_abi") #[oJob]

/-- The mounted-projection harness library. Its root module is `MountedProjection`; the submodule
glob covers every module under `MountedProjection/`. -/
@[default_target]
lean_lib MountedProjection where
  globs := #[.one `MountedProjection, .submodules `MountedProjection]

/-- The mounted cached-projection server executable. It composes `CachedProjection.Service` with
`LeanInFuseDevice.Device.runMountedAsync` / `MountOptions` / `Pump` / `Backing` / `Shim` on one
caller-owned entry `LeanIn.Sched.Executor` carrier loop and links the device shim archive through
the package dependency plus LeanIn's native libraries. Its root module is `ServerMain`, which
calls `MountedProjection.Server.main`; it is a default target so `lake build` in this package
produces both the harness library and the server. -/
@[default_target]
lean_exe «leanin-fuse-mounted-projection» where
  root := `ServerMain
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]
