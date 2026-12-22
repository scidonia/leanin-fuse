import LeanInFuseDevice.Shim
import LeanInFuseDevice.Source
import Fuse.Session

/-!
# `LeanInFuseDevice.Backing`

The kernel-backed passthrough primitives: raw-fd wrappers around
`FUSE_DEV_IOC_BACKING_OPEN` and `FUSE_DEV_IOC_BACKING_CLOSE`, their injected platform shape, and
the header-derived passthrough session configuration.

Every argument buffer is built and freed through the native shim (`struct fuse_backing_map` and
`uint32_t`), and every ioctl request number comes from `Shim.Abi`, compiled against the active
`<linux/fuse.h>`. The ioctl transport is an injected `RawIoctl` closure; production wires it to
`Source.ioctl` (LeanIn `IoSource` raw descriptor) or `OwnedFd.ioctl`. This module creates no
threads and performs no mount or file I/O of its own.
-/

namespace LeanInFuseDevice.Backing

/-- An injected raw-fd ioctl transport: request and argument pointer to the nonnegative ioctl
result or a typed errno. -/
abbrev RawIoctl := UInt64 → UInt64 → IO (Except Int32 Int32)

/-- The raw-fd ioctl transport on a live fuse `Source` (`Source.rawFd?` plus `Shim.ioctlFd`). -/
def sourceIoctl (source : Source) : RawIoctl :=
  fun request arg => source.ioctl request arg

/-- The raw-fd ioctl transport on an owned descriptor. -/
def ownedFdIoctl (fd : Shim.OwnedFd) : RawIoctl :=
  fun request arg => fd.ioctl request arg

/-- The injected environment for backing-id operations: header-derived ABI facts, the raw-fd
ioctl transport, and the backing-file open/close operations. -/
structure Platform where
  /-- Header-derived kernel FUSE ABI facts, including the backing open/close requests and flags. -/
  abi : Shim.Abi
  /-- The raw-fd ioctl transport. -/
  ioctl : RawIoctl
  /-- Open the backing file for a model logical backing id, returning a close-on-exec raw
  descriptor or a typed errno. -/
  openBacking : UInt64 → IO (Except Int32 UInt32) := fun _ => pure (.error 2)
  /-- Close a userspace backing descriptor; the kernel holds its own file reference after
  registration. -/
  closeBacking : UInt32 → IO (Except Int32 Unit) := fun raw => Shim.closeFd raw

private def einval : Int32 := 22
private def eio : Int32 := 5

/-- Register a userspace backing descriptor with the kernel through
`FUSE_DEV_IOC_BACKING_OPEN`. Builds a `struct fuse_backing_map` with `fd`, zero flags, and zero
padding, issues the header-derived request through `platform.ioctl`, frees the map on every path,
and accepts only a positive backing id (a zero or negative result is typed `EINVAL`). -/
def rawOpen (platform : Platform) (fd : UInt32) : IO (Except Int32 UInt32) := do
  match ← Shim.backingMapNew fd.toInt32 0 0 with
  | .error err => pure (.error err)
  | .ok mapPtr =>
    let result : Except Int32 UInt32 ← try
      match ← platform.ioctl platform.abi.iocBackingOpen mapPtr with
      | .error err => pure (.error err)
      | .ok id =>
        if id > 0 then
          pure (.ok id.toUInt32)
        else
          pure (.error einval)
    catch err =>
      Shim.backingMapFree mapPtr
      throw err
    Shim.backingMapFree mapPtr
    pure result

/-- Release a kernel backing id through `FUSE_DEV_IOC_BACKING_CLOSE`. A zero backing id is refused
with typed `EINVAL` before any contact (valid kernel ids start at 1); otherwise builds a
`uint32_t` argument containing `backingId`, issues the header-derived request through
`platform.ioctl`, frees the argument buffer on every path, and succeeds only on a zero ioctl
result. -/
def rawClose (platform : Platform) (backingId : UInt32) : IO (Except Int32 Unit) := do
  if backingId == 0 then
    pure (.error einval)
  else
    match ← Shim.backingU32New backingId with
    | .error err => pure (.error err)
    | .ok argPtr =>
      let result : Except Int32 Unit ← try
        match ← platform.ioctl platform.abi.iocBackingClose argPtr with
        | .error err => pure (.error err)
        | .ok rc =>
          if rc == 0 then
            pure (.ok ())
          else
            pure (.error eio)
      catch err =>
        Shim.backingU32Free argPtr
        throw err
      Shim.backingU32Free argPtr
      pure result

/-- The session configuration for a kernel-passthrough FUSE session: offer `FUSE_INIT_EXT` in
the init flags, `FUSE_PASSTHROUGH` in `flags2` (header-derived bit 5), and `maxStackDepth = 1`,
with every other negotiation field at its `Fuse.Session.Config` default and no writeback cache. -/
def passthroughSessionConfig (abi : Shim.Abi) : Fuse.Session.Config :=
  { supportedFlags := abi.fuseInitExt
    supportedFlags2 := abi.fusePassthroughFlags2
    maxStackDepth := 1 }

end LeanInFuseDevice.Backing
