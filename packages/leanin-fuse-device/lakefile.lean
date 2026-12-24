import Lake
open Lake DSL

/-!
The `leanin-fuse-device` package: the native Linux FUSE mount and device shim for the
`leanin-fuse` package. Its root module is `LeanInFuseDevice`.

The package requires the repository root `fuse` library by relative path and pins LeanIn to tag
`v0.34.0` (commit `49e73fd50da0d53ab2f9dbf07b659b24ef84397d`, containing the `IoSource` primitive).
LeanIn's own `leanin-core` subpackage is inherited under the LeanIn package directory, so LeanIn's
compiled object paths and its nested core archives agree. The C shim is built as a Lake
`extern_lib` from `c/fuse_device_shim.c` against the active `<linux/fuse.h>`; no header path or
architecture constant is hardcoded in the build flags.
-/

package «leanin-fuse-device» where
  version := v!"0.1.0"
  description := "Native Linux FUSE mount and device shim for the leanin-fuse package."
  keywords := #["fuse", "filesystem", "linux", "leanin", "device"]
  license := "Apache-2.0"
  licenseFiles := #["../../LICENSE", "../../NOTICE"]
  fixedToolchain := true
  precompileImports := true

require leanin from git "https://github.com/scidonia/leanin" @ "v0.34.0"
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
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]

/-- The native device shim behavior contract check executable. Its source lives with the other
behavior scenario checks under the repository root `tests/device/`. -/
lean_exe «leanin-fuse-shim-contract-check» where
  root := `ShimContractCheck
  srcDir := "../../tests/device"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]

/-- The device pump behavior contract check executable under `tests/device/`. -/
lean_exe «leanin-fuse-pump-contract-check» where
  root := `PumpContractCheck
  srcDir := "../../tests/device"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]

/-- The combined integration behavior contract check executable under `tests/integration/`. -/
lean_exe «leanin-fuse-integration-check» where
  root := `IntegrationCheck
  srcDir := "../../tests/integration"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]

/-- The mounted read-only smoke server over `Fuse.Mem` under `tests/device/`. -/
lean_exe «leanin-fuse-mounted-smoke» where
  root := `MountedSmoke
  srcDir := "../../tests/device"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]

/-- The deterministic dynamic behavior contract check executable under `tests/dynamic/`. -/
lean_exe «leanin-fuse-dynamic-contract-check» where
  root := `DeterministicCheck
  srcDir := "../../tests/dynamic"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]

/-- The dynamic state cell, invalidation derivation, and blocking-pool refresher contract check
executable under `tests/dynamic/`. -/
lean_exe «leanin-fuse-dynamic-slice1-contract-check» where
  root := `Slice1ContractCheck
  srcDir := "../../tests/dynamic"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]

/-- The slice-2 dynamic emission, pump hook, and active-emitter shutdown contract check executable
under `tests/dynamic/`. -/
lean_exe «leanin-fuse-dynamic-slice2-contract-check» where
  root := `Slice2ContractCheck
  srcDir := "../../tests/dynamic"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]

/-- The slice-2 zero-validity reply staleness contract check executable under `tests/dynamic/`. -/
lean_exe «leanin-fuse-dynamic-slice2-zerovalidity-check» where
  root := `Slice2ZeroValidityCheck
  srcDir := "../../tests/dynamic"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]

/-- The slice-3 end-to-end refresh, concurrent listing, and in-flight shutdown contract check
executable under `tests/dynamic/`. -/
lean_exe «leanin-fuse-dynamic-slice3-contract-check» where
  root := `Slice3ContractCheck
  srcDir := "../../tests/dynamic"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]

/-- The dynamic directory-handle snapshot consistency contract check executable under
`tests/dynamic/`. -/
lean_exe «leanin-fuse-dynamic-delta-contract-check» where
  root := `DeltaDirectoryCheck
  srcDir := "../../tests/dynamic"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]

/-- The passthrough behavior contract check executable under `tests/passthrough/`. -/
lean_exe «leanin-fuse-passthrough-contract-check» where
  root := `PassthroughContractCheck
  srcDir := "../../tests/passthrough"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]

/-- The mounted passthrough server over a mixed backing/virtual tree under `tests/passthrough/`. -/
lean_exe «leanin-fuse-mounted-passthrough» where
  root := `MountedPassthrough
  srcDir := "../../tests/passthrough"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]
