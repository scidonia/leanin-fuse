/-!
# `LeanInFuseDevice.Shim`

Lean bindings for the native Linux FUSE device shim in `c/fuse_device_shim.c`.

The shim exposes the pieces the pure `Fuse` library and LeanIn's `IoSource` do not own:

- the read-only and writable `fusermount3` mounts using its `_FUSE_COMMFD` socketpair and
  `SCM_RIGHTS` descriptor handshake, with the helper tool name and version retrieval, and the
  read-only and writable backing path open helpers (`openReadOnly`/`openWritable`);
- the idempotent `fusermount3 --unmount --quiet --lazy --` unmount helper;
- the separate stop eventfd descriptor (nonblocking, close-on-exec) and optional SIGINT/SIGTERM
  handlers that write to it;
- an owned descriptor wrapper with a live `rawFd?` accessor, a close that is idempotent and clears
  that accessor, and a generic `ioctl` hook with typed errno;
- header-derived `FUSE_DEV_IOC_*` constants and kernel ABI facts.

The C shim creates no threads and runs no Lean code from a foreign thread. All operations are
called directly by the calling Lean thread.
-/

namespace LeanInFuseDevice.Shim

/-- The mount helper program used for every unprivileged mount and unmount. -/
def mountTool : String := "fusermount3"

/-- Header-derived kernel FUSE ABI facts, read from the compiled C shim. -/
structure Abi where
  kernelVersion : UInt32
  kernelMinorVersion : UInt32
  minReadBuffer : Nat
  fuseDevIocMagic : UInt32
  iocClone : UInt64
  iocBackingOpen : UInt64
  iocBackingClose : UInt64
  iocSyncInit : UInt64
  fuseBackingMapSize : Nat
  fuseInHeaderSize : Nat
  fuseOutHeaderSize : Nat
  fuseInitInSize : Nat
  fuseInitOutSize : Nat
  /-- `FUSE_INIT_EXT` from `<linux/fuse.h>`. -/
  fuseInitExt : UInt32
  /-- `FOPEN_PASSTHROUGH` from `<linux/fuse.h>`. -/
  fopenPassthrough : UInt32
  /-- `FOPEN_DIRECT_IO` from `<linux/fuse.h>`. -/
  fopenDirectIo : UInt32
  /-- `FUSE_PASSTHROUGH` shifted into the 32-bit `flags2` word. -/
  fusePassthroughFlags2 : UInt32
  /-- `FUSE_WRITEBACK_CACHE` from `<linux/fuse.h>`. -/
  fuseWritebackCache : UInt32
  deriving Repr, BEq, Inhabited

/-- A typed mount/unmount failure. `errno` values are Linux errno numbers. -/
inductive Error where
  /-- A caller argument was rejected before any helper was started. -/
  | invalidArgument (message : String)
  /-- A system call or descriptor operation failed with `errno`. -/
  | system (errno : Int32) (message : String)
  /-- The `fusermount3` helper could not be started. -/
  | helperUnavailable (errno : Int32) (message : String)
  /-- The `fusermount3` helper ran and did not complete successfully. -/
  | helperFailed (exitCode : Option Int32) (signal : Option Int32) (message : String)
  /-- The helper's descriptor handshake was malformed. -/
  | protocol (message : String)
  deriving Repr, BEq, Inhabited

@[extern "lf_shim_abi_kernel_version"] private opaque abiKernelVersion : BaseIO UInt32
@[extern "lf_shim_abi_kernel_minor_version"] private opaque abiKernelMinorVersion : BaseIO UInt32
@[extern "lf_shim_abi_min_read_buffer"] private opaque abiMinReadBuffer : BaseIO UInt32
@[extern "lf_shim_abi_fuse_dev_ioc_magic"] private opaque abiFuseDevIocMagic : BaseIO UInt32
@[extern "lf_shim_abi_ioc_clone"] private opaque abiIocClone : BaseIO UInt64
@[extern "lf_shim_abi_ioc_backing_open"] private opaque abiIocBackingOpen : BaseIO UInt64
@[extern "lf_shim_abi_ioc_backing_close"] private opaque abiIocBackingClose : BaseIO UInt64
@[extern "lf_shim_abi_ioc_sync_init"] private opaque abiIocSyncInit : BaseIO UInt64
@[extern "lf_shim_abi_fuse_backing_map_size"] private opaque abiFuseBackingMapSize : BaseIO UInt64
@[extern "lf_shim_abi_fuse_in_header_size"] private opaque abiFuseInHeaderSize : BaseIO UInt64
@[extern "lf_shim_abi_fuse_out_header_size"] private opaque abiFuseOutHeaderSize : BaseIO UInt64
@[extern "lf_shim_abi_fuse_init_in_size"] private opaque abiFuseInitInSize : BaseIO UInt64
@[extern "lf_shim_abi_fuse_init_out_size"] private opaque abiFuseInitOutSize : BaseIO UInt64
@[extern "lf_shim_abi_fuse_init_ext"] private opaque abiFuseInitExt : BaseIO UInt32
@[extern "lf_shim_abi_fopen_passthrough"] private opaque abiFopenPassthrough : BaseIO UInt32
@[extern "lf_shim_abi_fopen_direct_io"] private opaque abiFopenDirectIo : BaseIO UInt32
@[extern "lf_shim_abi_fuse_passthrough_flags2"] private opaque abiFusePassthroughFlags2 :
  BaseIO UInt32
@[extern "lf_shim_abi_fuse_writeback_cache"] private opaque abiFuseWritebackCache : BaseIO UInt32

/-- Read the kernel FUSE protocol version, the `FUSE_DEV_IOC_*` requests, and the relevant struct
sizes from the shim compiled against the active `<linux/fuse.h>`. -/
def abi : IO Abi := do
  let kernelVersion ← abiKernelVersion
  let kernelMinorVersion ← abiKernelMinorVersion
  let minReadBuffer ← abiMinReadBuffer
  let fuseDevIocMagic ← abiFuseDevIocMagic
  let iocClone ← abiIocClone
  let iocBackingOpen ← abiIocBackingOpen
  let iocBackingClose ← abiIocBackingClose
  let iocSyncInit ← abiIocSyncInit
  let fuseBackingMapSize ← abiFuseBackingMapSize
  let fuseInHeaderSize ← abiFuseInHeaderSize
  let fuseOutHeaderSize ← abiFuseOutHeaderSize
  let fuseInitInSize ← abiFuseInitInSize
  let fuseInitOutSize ← abiFuseInitOutSize
  let fuseInitExt ← abiFuseInitExt
  let fopenPassthrough ← abiFopenPassthrough
  let fopenDirectIo ← abiFopenDirectIo
  let fusePassthroughFlags2 ← abiFusePassthroughFlags2
  let fuseWritebackCache ← abiFuseWritebackCache
  pure
    { kernelVersion := kernelVersion
      kernelMinorVersion := kernelMinorVersion
      minReadBuffer := minReadBuffer.toNat
      fuseDevIocMagic := fuseDevIocMagic
      iocClone := iocClone
      iocBackingOpen := iocBackingOpen
      iocBackingClose := iocBackingClose
      iocSyncInit := iocSyncInit
      fuseBackingMapSize := fuseBackingMapSize.toNat
      fuseInHeaderSize := fuseInHeaderSize.toNat
      fuseOutHeaderSize := fuseOutHeaderSize.toNat
      fuseInitInSize := fuseInitInSize.toNat
      fuseInitOutSize := fuseInitOutSize.toNat
      fuseInitExt := fuseInitExt
      fopenPassthrough := fopenPassthrough
      fopenDirectIo := fopenDirectIo
      fusePassthroughFlags2 := fusePassthroughFlags2
      fuseWritebackCache := fuseWritebackCache }

@[extern "lf_shim_mount"] private opaque mountRaw (mountpoint : @& String) (fsname : @& String) :
  BaseIO UInt64
@[extern "lf_shim_mount_writable"] private opaque mountWritableRaw
  (mountpoint : @& String) (fsname : @& String) : BaseIO UInt64
@[extern "lf_shim_unmount"] private opaque unmountRaw (fuseFd : Int32) (mountpoint : @& String) :
  BaseIO UInt64
@[extern "lf_shim_result_kind"] private opaque resultKind (ptr : UInt64) : BaseIO Int32
@[extern "lf_shim_result_fd"] private opaque resultFd (ptr : UInt64) : BaseIO Int32
@[extern "lf_shim_result_fd2"] private opaque resultFd2 (ptr : UInt64) : BaseIO Int32
@[extern "lf_shim_result_errno"] private opaque resultErrno (ptr : UInt64) : BaseIO Int32
@[extern "lf_shim_result_helper_exit"] private opaque resultHelperExit (ptr : UInt64) :
  BaseIO Int32
@[extern "lf_shim_result_helper_signal"] private opaque resultHelperSignal (ptr : UInt64) :
  BaseIO Int32
@[extern "lf_shim_result_message"] private opaque resultMessage (ptr : UInt64) : BaseIO String
@[extern "lf_shim_result_free"] private opaque resultFree (ptr : UInt64) : BaseIO Unit

@[extern "lf_shim_mount_tool_version"] private opaque mountToolVersionRaw : IO String
@[extern "lf_shim_stop_create"] private opaque stopCreateRaw : BaseIO Int32
@[extern "lf_shim_stop_signal"] private opaque stopSignalRaw (fd : Int32) : BaseIO Int32
@[extern "lf_shim_stop_read"] private opaque stopReadRaw (fd : Int32) : BaseIO Int64
@[extern "lf_shim_stop_install_signals"] private opaque stopInstallSignalsRaw (fd : Int32) :
  BaseIO Int32
@[extern "lf_shim_stop_uninstall_signals"] private opaque stopUninstallSignalsRaw :
  BaseIO Int32
@[extern "lf_shim_fd_close"] private opaque fdCloseRaw (fd : Int32) : BaseIO Int32
@[extern "lf_shim_dup_cloexec"] private opaque dupCloexecRaw (fd : Int32) : BaseIO Int32
@[extern "lf_shim_fd_is_cloexec"] private opaque fdIsCloexecRaw (fd : Int32) : BaseIO Int32
@[extern "lf_shim_fd_is_nonblocking"] private opaque fdIsNonblockingRaw (fd : Int32) : BaseIO Int32
@[extern "lf_shim_ioctl"] private opaque ioctlRaw (fd : Int32) (request : UInt64) (arg : UInt64) :
  BaseIO Int64
@[extern "lf_shim_backing_map_new"] private opaque backingMapNewRaw
  (fd : Int32) (flags : UInt32) (padding : UInt64) : BaseIO UInt64
@[extern "lf_shim_backing_map_fd"] private opaque backingMapFdRaw (ptr : UInt64) : BaseIO Int32
@[extern "lf_shim_backing_map_flags"] private opaque backingMapFlagsRaw (ptr : UInt64) :
  BaseIO UInt32
@[extern "lf_shim_backing_map_padding"] private opaque backingMapPaddingRaw (ptr : UInt64) :
  BaseIO UInt64
@[extern "lf_shim_backing_map_free"] private opaque backingMapFreeRaw (ptr : UInt64) : BaseIO Unit
@[extern "lf_shim_u32_new"] private opaque u32NewRaw (value : UInt32) : BaseIO UInt64
@[extern "lf_shim_u32_get"] private opaque u32GetRaw (ptr : UInt64) : BaseIO UInt32
@[extern "lf_shim_u32_free"] private opaque u32FreeRaw (ptr : UInt64) : BaseIO Unit
@[extern "lf_shim_open_read_only"] private opaque openReadOnlyRaw (path : @& String) :
  BaseIO Int32
@[extern "lf_shim_open_writable"] private opaque openWritableRaw (path : @& String) :
  BaseIO Int32
@[extern "lf_shim_pipe_pair"] private opaque pipePairRaw : BaseIO UInt64
@[extern "lf_shim_socket_pair"] private opaque socketPairRaw : BaseIO UInt64

/-- The `fusermount3` version string retrieved from the installed helper. Fails loudly if the
helper cannot be started, exits nonzero, or produces no parseable version. -/
def mountToolVersion : IO String := mountToolVersionRaw

private structure NativeResult where
  kind : Int32
  fd : Int32
  fd2 : Int32
  errNo : Int32
  helperExit : Int32
  helperSignal : Int32
  message : String

private def takeResult (ptr : UInt64) : BaseIO NativeResult := do
  let kind ← resultKind ptr
  let fd ← resultFd ptr
  let fd2 ← resultFd2 ptr
  let errNo ← resultErrno ptr
  let helperExit ← resultHelperExit ptr
  let helperSignal ← resultHelperSignal ptr
  let message ← resultMessage ptr
  resultFree ptr
  pure { kind, fd, fd2, errNo, helperExit, helperSignal, message }

private def resultError (r : NativeResult) : Error :=
  match r.kind with
  | 1 => .invalidArgument r.message
  | 2 => .system r.errNo r.message
  | 3 => .helperUnavailable r.errNo r.message
  | 4 =>
    let exitCode := if r.helperExit >= 0 then some r.helperExit else none
    let sig := if r.helperSignal > 0 then some r.helperSignal else none
    .helperFailed exitCode sig r.message
  | 5 => .protocol r.message
  | other => .protocol s!"unknown shim result kind {other}: {r.message}"

/-- Issue `ioctl(fd, request, arg)` on a raw descriptor. Returns the nonnegative ioctl result or a
typed `errno` on failure. -/
def ioctlFd (rawFd : UInt32) (request : UInt64) (arg : UInt64 := 0) :
    IO (Except Int32 Int32) := do
  let rc ← ioctlRaw rawFd.toInt32 request arg
  if rc >= 0 then
    pure (.ok rc.toInt32)
  else
    pure (.error ((-rc).toInt32))

/-- An owned Linux descriptor. Reads its raw descriptor through `rawFd?` while it is open; `close`
clears that accessor and is idempotent. The ioctl hook reports a typed errno and refuses a closed
descriptor with `EBADF` without making a syscall. -/
structure OwnedFd where
  private mk ::
  private cell : IO.Ref (Option UInt32)

namespace OwnedFd

private def ofRaw (fd : UInt32) : IO OwnedFd := do
  let cell ← IO.mkRef (some fd)
  pure ⟨cell⟩

/-- The open raw descriptor, or `none` once this wrapper has been closed. -/
def rawFd? (fd : OwnedFd) : IO (Option UInt32) :=
  fd.cell.get

/-- Whether this wrapper still owns an open descriptor. -/
def isOpen (fd : OwnedFd) : IO Bool := do
  pure (← fd.rawFd?).isSome

private def takeRaw (fd : OwnedFd) : IO (Option UInt32) :=
  fd.cell.modifyGet fun current => (current, none)

/-- Close the descriptor once. A second close succeeds without touching any descriptor. A real
close failure is still reported with its errno, and the wrapper is closed either way. -/
def close (fd : OwnedFd) : IO (Except Int32 Unit) := do
  let current ← fd.takeRaw
  match current with
  | none => pure (.ok ())
  | some raw =>
    let rc ← fdCloseRaw raw.toInt32
    if rc == 0 then
      pure (.ok ())
    else
      pure (.error (-rc))

/-- Issue `ioctl(fd, request, arg)`. Returns the nonnegative ioctl result, `Errno`-typed error on
failure, or `EBADF` when the wrapper is already closed. -/
def ioctl (fd : OwnedFd) (request : UInt64) (arg : UInt64 := 0) :
    IO (Except Int32 Int32) := do
  match ← fd.rawFd? with
  | none => pure (.error 9)
  | some raw => ioctlFd raw request arg

end OwnedFd

private def pairResult (ptr : UInt64) : IO (Except Error (OwnedFd × OwnedFd)) := do
  if ptr == 0 then
    pure (.error (.system 12 "descriptor pair: allocating the shim result failed"))
  else
    let r ← takeResult ptr
    if r.kind == 0 then
      if r.fd < 0 || r.fd2 < 0 then
        pure (.error (.protocol "descriptor pair succeeded without both descriptors"))
      else do
        let left ← OwnedFd.ofRaw r.fd.toUInt32
        let right ← OwnedFd.ofRaw r.fd2.toUInt32
        pure (.ok (left, right))
    else
      pure (.error (resultError r))

/-- Create a connected nonblocking close-on-exec pipe pair `(readEnd, writeEnd)`. -/
def pipePair : IO (Except Error (OwnedFd × OwnedFd)) := do
  pairResult (← pipePairRaw)

/-- Create a connected nonblocking close-on-exec `AF_UNIX` stream socket pair. -/
def socketPair : IO (Except Error (OwnedFd × OwnedFd)) := do
  pairResult (← socketPairRaw)

/-- Duplicate a raw descriptor with `FD_CLOEXEC`. Returns the new descriptor or a typed errno. -/
def dupFd (rawFd : UInt32) : IO (Except Int32 UInt32) := do
  let rc ← dupCloexecRaw rawFd.toInt32
  if rc >= 0 then
    pure (.ok rc.toUInt32)
  else
    pure (.error (-rc))

/-- Allocate a native `struct fuse_backing_map` initialized with `fd`, `flags`, and `padding`.
Returns its address or typed `ENOMEM` (12). Free it with `backingMapFree`. -/
def backingMapNew (fd : Int32) (flags : UInt32 := 0) (padding : UInt64 := 0) :
    IO (Except Int32 UInt64) := do
  let ptr ← backingMapNewRaw fd flags padding
  if ptr == 0 then pure (.error 12) else pure (.ok ptr)

/-- The backing descriptor field of a native `struct fuse_backing_map`. -/
def backingMapFd (ptr : UInt64) : IO Int32 := backingMapFdRaw ptr

/-- The flags field of a native `struct fuse_backing_map`. -/
def backingMapFlags (ptr : UInt64) : IO UInt32 := backingMapFlagsRaw ptr

/-- The padding field of a native `struct fuse_backing_map`. -/
def backingMapPadding (ptr : UInt64) : IO UInt64 := backingMapPaddingRaw ptr

/-- Free a native `struct fuse_backing_map` allocated by `backingMapNew`. -/
def backingMapFree (ptr : UInt64) : IO Unit := backingMapFreeRaw ptr

/-- Allocate a native `uint32_t` argument initialized with `value`. Returns its address or typed
`ENOMEM` (12). Free it with `backingU32Free`. -/
def backingU32New (value : UInt32) : IO (Except Int32 UInt64) := do
  let ptr ← u32NewRaw value
  if ptr == 0 then pure (.error 12) else pure (.ok ptr)

/-- Read the value of a native `uint32_t` argument. -/
def backingU32Get (ptr : UInt64) : IO UInt32 := u32GetRaw ptr

/-- Free a native `uint32_t` argument allocated by `backingU32New`. -/
def backingU32Free (ptr : UInt64) : IO Unit := u32FreeRaw ptr

/-- Open `path` read-only with `FD_CLOEXEC`, returning the raw descriptor or a typed errno. -/
def openReadOnly (path : String) : IO (Except Int32 UInt32) := do
  let rc ← openReadOnlyRaw path
  if rc >= 0 then
    pure (.ok rc.toUInt32)
  else
    pure (.error (-rc))

/-- Open `path` read-write (`O_RDWR`) with `FD_CLOEXEC`, returning the raw descriptor or a typed
errno. -/
def openWritable (path : String) : IO (Except Int32 UInt32) := do
  let rc ← openWritableRaw path
  if rc >= 0 then
    pure (.ok rc.toUInt32)
  else
    pure (.error (-rc))

/-- Close a raw descriptor once. Returns a typed errno on failure. -/
def closeFd (rawFd : UInt32) : IO (Except Int32 Unit) := do
  let rc ← fdCloseRaw rawFd.toInt32
  if rc == 0 then pure (.ok ()) else pure (.error (-rc))

/-- Whether the raw descriptor has `FD_CLOEXEC` set. Diagnostic for descriptor creation checks. -/
def fdIsCloexec (rawFd : UInt32) : IO (Except Int32 Bool) := do
  let rc ← fdIsCloexecRaw rawFd.toInt32
  if rc >= 0 then pure (.ok (rc == 1)) else pure (.error (-rc))

/-- Whether the raw descriptor has `O_NONBLOCK` set. Diagnostic for descriptor creation checks. -/
def fdIsNonblocking (rawFd : UInt32) : IO (Except Int32 Bool) := do
  let rc ← fdIsNonblockingRaw rawFd.toInt32
  if rc >= 0 then pure (.ok (rc == 1)) else pure (.error (-rc))

/-- A live mount returned by `mount` (read-only) or `mountWritable` (writable). It owns the fuse
descriptor and records the mountpoint and helper tool name. -/
structure Mounted where
  fd : OwnedFd
  mountpoint : String
  tool : String := mountTool

namespace Mounted

/-- The live raw fuse descriptor while the mount's descriptor is open, `none` after close. -/
def rawFd? (m : Mounted) : IO (Option UInt32) := m.fd.rawFd?

/-- The raw-fd ioctl hook on the mount's fuse descriptor. -/
def ioctl (m : Mounted) (request : UInt64) (arg : UInt64 := 0) :
    IO (Except Int32 Int32) := m.fd.ioctl request arg

/-- Close the mount's fuse descriptor once. -/
def close (m : Mounted) : IO (Except Int32 Unit) := m.fd.close

end Mounted

/-- Mount `mountpoint` through `fusermount3` and its `_FUSE_COMMFD` / `SCM_RIGHTS` handshake using
the given option string prefix, returning the live mount or a typed error. -/
private def mountWithOptions (mountpoint : String) (fsname : String)
    (raw : String → String → BaseIO UInt64) : IO (Except Error Mounted) := do
  let ptr ← raw mountpoint fsname
  if ptr == 0 then
    pure (.error (.system 12 "mount: allocating the shim result failed"))
  else
    let r ← takeResult ptr
    if r.kind == 0 then
      if r.fd < 0 then
        pure (.error (.protocol "mount succeeded without a fuse descriptor"))
      else do
        let fd ← OwnedFd.ofRaw r.fd.toUInt32
        pure (.ok { fd, mountpoint, tool := mountTool })
    else
      pure (.error (resultError r))

/-- Mount `mountpoint` read-only through `fusermount3` and its `_FUSE_COMMFD` / `SCM_RIGHTS`
handshake. The options sent to the helper are `ro,nosuid,nodev,fsname=<fsname>`. -/
def mount (mountpoint : String) (fsname : String := "leanin-fuse") :
    IO (Except Error Mounted) :=
  mountWithOptions mountpoint fsname mountRaw

/-- Mount `mountpoint` read-write through `fusermount3` and its `_FUSE_COMMFD` / `SCM_RIGHTS`
handshake. The options sent to the helper are `rw,nosuid,nodev,fsname=<fsname>`. -/
def mountWritable (mountpoint : String) (fsname : String := "leanin-fuse") :
    IO (Except Error Mounted) :=
  mountWithOptions mountpoint fsname mountWritableRaw

/-- Unmount `mountpoint`. If a mount's owned descriptor is supplied it is closed first (via the
C shim) before the helper runs; the descriptor's `rawFd?` becomes `none` regardless of the helper
result. A path that is not mounted succeeds idempotently, and an unavailable helper falls back to
a direct detaching `umount2`. -/
def unmount (mountpoint : String) (fd : Option OwnedFd := none) :
    IO (Except Error Unit) := do
  let rawFd ← match fd with
    | none => pure (-1 : Int32)
    | some owned => do
      match ← owned.takeRaw with
      | none => pure (-1 : Int32)
      | some raw => pure raw.toInt32
  let ptr ← unmountRaw rawFd mountpoint
  if ptr == 0 then
    pure (.error (.system 12 "unmount: allocating the shim result failed"))
  else
    let r ← takeResult ptr
    if r.kind == 0 then
      pure (.ok ())
    else
      pure (.error (resultError r))

/-- A separate stop descriptor: a nonblocking, close-on-exec eventfd that is never an alias of the
fuse descriptor. `signal` makes it readable; `read` drains its counter in one nonblocking read. -/
structure StopDescriptor where
  fd : OwnedFd

namespace StopDescriptor

/-- Create the stop eventfd. Returns the Linux errno on failure. -/
def create : IO (Except Int32 StopDescriptor) := do
  let raw ← stopCreateRaw
  if raw >= 0 then
    let fd ← OwnedFd.ofRaw raw.toUInt32
    pure (.ok ⟨fd⟩)
  else
    pure (.error (-raw))

/-- The live raw stop descriptor, or `none` after close. -/
def rawFd? (s : StopDescriptor) : IO (Option UInt32) := s.fd.rawFd?

/-- Signal stop by writing one to the eventfd. Returns success when the eventfd is already
saturated, since stop is a level rather than a count. A closed descriptor reports `EBADF`. -/
def signal (s : StopDescriptor) : IO (Except Int32 Unit) := do
  match ← s.fd.rawFd? with
  | none => pure (.error 9)
  | some raw =>
    let rc ← stopSignalRaw raw.toInt32
    if rc == 0 then pure (.ok ()) else pure (.error (-rc))

/-- Nonblocking read of the stop eventfd counter: the counter value when signaled, a typed errno
(`EAGAIN` when no signal is pending) otherwise. -/
def read (s : StopDescriptor) : IO (Except Int32 UInt64) := do
  match ← s.fd.rawFd? with
  | none => pure (.error 9)
  | some raw =>
    let rc ← stopReadRaw raw.toInt32
    if rc >= 0 then pure (.ok rc.toUInt64) else pure (.error ((-rc).toInt32))

/-- Close the stop descriptor once. -/
def close (s : StopDescriptor) : IO (Except Int32 Unit) := s.fd.close

/-- Install async-signal-safe SIGINT/SIGTERM handlers that write to this stop descriptor. -/
def installSignalHandlers (s : StopDescriptor) : IO (Except Int32 Unit) := do
  match ← s.fd.rawFd? with
  | none => pure (.error 9)
  | some raw =>
    let rc ← stopInstallSignalsRaw raw.toInt32
    if rc == 0 then pure (.ok ()) else pure (.error (-rc))

end StopDescriptor

/-- Restore the signal dispositions saved by the first `installSignalHandlers` call. Idempotent
when no handlers are installed. -/
def uninstallStopSignalHandlers : IO (Except Int32 Unit) := do
  let rc ← stopUninstallSignalsRaw
  if rc == 0 then pure (.ok ()) else pure (.error (-rc))

end LeanInFuseDevice.Shim
