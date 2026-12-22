import Lake
open Lake DSL

/-!
The `leanin-fuse` package: the transport-neutral LeanIn adapter core over the pure `Fuse` protocol
library. Its root module is `LeanInFuse`; the library holds the message-level device boundary, the
deterministic fake device, and the LeanIn task adapter built on `Fuse.Session`.

The package requires the repository root `fuse` library by relative path and LeanIn at commit
`eb4b06527652b3e5cf20e3207638c6736fc5052c` (the `IoSource` primitive). `precompileImports := true`
is needed because Lean 4.35 elaborates non-module files whose imported modules carry
`@[extern]`-backed initializers (LeanIn's `AtomicUInt64`).
-/

package «leanin-fuse» where
  version := v!"0.1.0"
  description := "Transport-neutral LeanIn adapter core and deterministic fake device for the Fuse protocol library."
  keywords := #["fuse", "filesystem", "leanin", "adapter"]
  license := "Apache-2.0"
  licenseFiles := #["../../LICENSE", "../../NOTICE"]
  fixedToolchain := true
  precompileImports := true

require leanin from git "https://github.com/scidonia/leanin" @ "eb4b06527652b3e5cf20e3207638c6736fc5052c"
require fuse from "../.."

/-- The adapter library. Its root module is `LeanInFuse`; the submodule glob covers every module
under `LeanInFuse/`. -/
@[default_target]
lean_lib LeanInFuse where
  globs := #[.one `LeanInFuse, .submodules `LeanInFuse]

/-- The runnable deterministic fake-device check executable under `tests/`. It is not part of the
default build target. Its link arguments reach the dependency's native socket-shim archive and the
system `libuv` it wraps. -/
lean_exe «leanin-fuse-check» where
  root := `LeanInFuseCheck
  srcDir := "tests"
  moreLinkArgs := #[
    "-L", ".lake/packages/leanin/.lake/build/lib",
    "-L", ".lake/packages/leanin/leanin-core/.lake/build/lib",
    "-lnetuv", "-luv"
  ]
