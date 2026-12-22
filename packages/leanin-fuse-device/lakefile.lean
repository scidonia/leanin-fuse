import Lake
open Lake DSL

/-!
The `leanin-fuse-device` package: the native Linux FUSE mount and device shim for the
`leanin-fuse` package. Its root module is `LeanInFuseDevice`.

The package requires the repository root `fuse` library and `leanin-fuse` by relative path, and it
pins LeanIn and its `leanin-core` subpackage to the same commit as `leanin-fuse` (the `IoSource`
primitive). Declaring `leanin-core` directly keeps the package self-contained instead of inheriting
`leanin-fuse`'s build-directory dependency path. The C shim is built as a Lake `extern_lib` from
`c/fuse_device_shim.c` against the active `<linux/fuse.h>`; no header path or architecture constant
is hardcoded in the build flags.
-/

package «leanin-fuse-device» where
  version := v!"0.1.0"
  description := "Native Linux FUSE mount and device shim for the leanin-fuse package."
  keywords := #["fuse", "filesystem", "linux", "leanin", "device"]
  license := "Apache-2.0"
  licenseFiles := #["../../LICENSE", "../../NOTICE"]
  fixedToolchain := true
  precompileImports := true

require leanin from git "https://github.com/scidonia/leanin" @ "eb4b06527652b3e5cf20e3207638c6736fc5052c"
require «leanin-core» from git "https://github.com/scidonia/leanin" @ "eb4b06527652b3e5cf20e3207638c6736fc5052c" / "leanin-core"
require fuse from "../.."
require «leanin-fuse» from "../leanin-fuse"

/-- The native device shim, compiled into the package's build directory as a static archive. It is
compiled from the active `<linux/fuse.h>` and the Lean headers by the dev shell's C compiler. -/
extern_lib fuse_device_shim pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "fuse_device_shim.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "fuse_device_shim.o") srcJob
    #["-fPIC", "-std=c11", "-Wall", "-Wextra", s!"-I{← getLeanIncludeDir}"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "fuse_device_shim") #[oJob]

/-- The device library. Its root module is `LeanInFuseDevice`; the submodule glob covers every
module under `LeanInFuseDevice/`. -/
@[default_target]
lean_lib LeanInFuseDevice where
  globs := #[.one `LeanInFuseDevice, .submodules `LeanInFuseDevice]

/-- The focused deterministic shim check executable under `tests/`. It is part of the default
build target and links the package's shim archive plus LeanIn's native libraries in the same
layout as the `leanin-fuse` package. -/
@[default_target]
lean_exe «leanin-fuse-device-check» where
  root := `ShimCheck
  srcDir := "tests"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin-core/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]

/-- The native device shim behavior contract check executable. Its source lives with the other
behavior scenario checks under the repository root `tests/device/`. -/
lean_exe «leanin-fuse-shim-contract-check» where
  root := `ShimContractCheck
  srcDir := "../../tests/device"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin-core/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]
