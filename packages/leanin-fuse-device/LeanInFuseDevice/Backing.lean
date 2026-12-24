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
  descriptor or a typed errno. The injected implementation opens read-only entries read-only (for
  example through `Shim.openReadOnly`) and writable entries read-write (for example through
  `Shim.openWritable`). -/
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

/-- Encode a signed model logical backing id into the unsigned key handed to
`Platform.openBacking`. Positive ids map to their own value; zero and negative ids keep their
two's-complement bit pattern so they remain distinct from every positive id. -/
def logicalIdKey (logicalId : Int32) : UInt64 :=
  UInt64.ofNat logicalId.toUInt32.toNat

/-- Whether the negotiated INIT fields enable kernel passthrough: `FUSE_INIT_EXT` is present in
`flags`, the header-derived `FUSE_PASSTHROUGH` bit is present in `flags2`, `maxStackDepth` is in
1..2, and `FUSE_WRITEBACK_CACHE` was not negotiated. -/
def passthroughEnabled (abi : Shim.Abi) (flags flags2 maxStackDepth : UInt32) : Bool :=
  (flags &&& abi.fuseInitExt) != 0 &&
  (flags2 &&& abi.fusePassthroughFlags2) != 0 &&
  (maxStackDepth >= 1 && maxStackDepth <= 2) &&
  (flags &&& abi.fuseWritebackCache) == 0

/-- One active per-node kernel backing registration. Handles on the same FUSE node share one
kernel backing id while `refs` is positive. -/
structure Entry where
  /-- The FUSE node identifier from the pure Mem handle. -/
  nodeId : UInt64
  /-- The model's logical backing id for this node. -/
  logicalId : Int32
  /-- The kernel-assigned backing id returned by `FUSE_DEV_IOC_BACKING_OPEN`. -/
  kernelBackingId : UInt32
  /-- Number of open file handles mapped to this registration. -/
  refs : Nat
  deriving Repr, BEq, Inhabited

/-- One open file handle mapped to its node's live kernel backing registration. -/
structure HandleBinding where
  fh : UInt64
  nodeId : UInt64
  logicalId : Int32
  kernelBackingId : UInt32
  deriving Repr, BEq, Inhabited

/-- A kernel backing id that could not be closed during `Adapter.closeAll`. -/
structure CloseFailure where
  kernelBackingId : UInt32
  errno : Int32
  deriving Repr, BEq, Inhabited

/-- A typed backing adapter failure. -/
inductive Error where
  /-- Passthrough was not negotiated for this session; registration was refused before any file
  open or ioctl. -/
  | notNegotiated
  /-- A file handle was already mapped in the adapter. -/
  | duplicateHandle (fh : UInt64)
  /-- The node already has a live registration for a different logical backing id. The kernel
  requires one backing id per inode while handles are open. -/
  | nodeConflict (nodeId : UInt64) (existingLogicalId requestedLogicalId : Int32)
  /-- Opening the backing file for the logical id failed with the given errno. -/
  | openBackingFailed (logicalId : Int32) (errno : Int32)
  /-- `FUSE_DEV_IOC_BACKING_OPEN` failed with the given errno. `closeErrno` records a failure to
  close the userspace backing descriptor on the same path. -/
  | registerFailed (logicalId : Int32) (errno : Int32) (closeErrno : Option Int32)
  /-- Closing the userspace backing descriptor after a successful registration failed;
  `rollbackErrno` records a failure to close the kernel backing id while rolling back. -/
  | closeBackingFailed (logicalId : Int32) (errno : Int32) (kernelBackingId : UInt32)
      (rollbackErrno : Option Int32)
  /-- `FUSE_DEV_IOC_BACKING_CLOSE` failed with the given errno. The entry and handle mapping have
  already been removed. -/
  | closeFailed (kernelBackingId : UInt32) (errno : Int32)
  /-- One or more kernel backing ids failed to close during `closeAll`; all entries and handles
  have already been removed. -/
  | closeAllFailed (failures : List CloseFailure)
  deriving Repr, BEq, Inhabited

namespace Error

/-- The errno carried by a failure. A refusal without a system errno uses the errno the kernel
reports for the same condition: `EPERM` for an unnegotiated backing open, `EINVAL` for a
duplicate handle, and `EBUSY` for a node conflict. -/
def toErrno : Error → Int32
  | .notNegotiated => 1
  | .duplicateHandle _ => 22
  | .nodeConflict _ _ _ => 16
  | .openBackingFailed _ errno => errno
  | .registerFailed _ errno _ => errno
  | .closeBackingFailed _ errno _ _ => errno
  | .closeFailed _ errno => errno
  | .closeAllFailed failures =>
    match failures with
    | failure :: _ => failure.errno
    | [] => 5

/-- A one-line description of a backing adapter failure. -/
def describe : Error → String
  | .notNegotiated => "passthrough was not negotiated for this session"
  | .duplicateHandle fh => s!"file handle {fh} is already mapped"
  | .nodeConflict nodeId existing requested =>
    s!"node {nodeId} already has backing id {existing}; cannot register {requested} while handles are open"
  | .openBackingFailed logicalId errno =>
    s!"opening backing file for logical id {logicalId} failed: errno {errno}"
  | .registerFailed logicalId errno closeErrno =>
    let closeText :=
      match closeErrno with
      | none => ""
      | some err => s!"; closing backing descriptor failed: errno {err}"
    s!"registering backing file for logical id {logicalId} failed: errno {errno}{closeText}"
  | .closeBackingFailed logicalId errno kernelBackingId rollbackErrno =>
    let rollbackText :=
      match rollbackErrno with
      | none => ""
      | some err => s!"; rolling back kernel backing id {kernelBackingId} failed: errno {err}"
    s!"closing backing descriptor for logical id {logicalId} failed: errno {errno}{rollbackText}"
  | .closeFailed kernelBackingId errno =>
    s!"closing kernel backing id {kernelBackingId} failed: errno {errno}"
  | .closeAllFailed failures =>
    let parts := failures.map fun failure =>
      s!"id {failure.kernelBackingId} errno {failure.errno}"
    s!"closing kernel backing ids failed: {String.intercalate "; " parts}"

end Error

private structure AdapterState where
  entries : List Entry := []
  handles : List HandleBinding := []
  negotiated : Bool := false
  kernelOpens : Nat := 0
  reuses : Nat := 0
  kernelCloses : Nat := 0
  closeFailures : Nat := 0
  registerFailures : Nat := 0
  releases : Nat := 0

/-- A read-only observation of a backing adapter's registrations, handle mappings, negotiation
state, and lifecycle counters. -/
structure Snapshot where
  /-- Whether passthrough has been marked negotiated for this adapter. -/
  negotiated : Bool := false
  /-- Successful `FUSE_DEV_IOC_BACKING_OPEN` registrations. -/
  kernelOpens : Nat := 0
  /-- Backing opens that reused a live per-node kernel backing id. -/
  reuses : Nat := 0
  /-- Successful `FUSE_DEV_IOC_BACKING_CLOSE` calls. -/
  kernelCloses : Nat := 0
  /-- Failed `FUSE_DEV_IOC_BACKING_CLOSE` calls (including `closeAll` failures and failed
  rollbacks after a backing-descriptor close failure). -/
  closeFailures : Nat := 0
  /-- Refused or failed registration attempts, including unnegotiated refusals and file-open,
  registration, or descriptor-close failures. -/
  registerFailures : Nat := 0
  /-- Handle mappings removed by a release. -/
  releases : Nat := 0
  /-- Currently live per-node registrations. -/
  activeEntries : Nat := 0
  /-- Currently mapped open handles. -/
  activeHandles : Nat := 0
  /-- The live per-node registrations in creation order. -/
  entries : List Entry := []
  /-- The live handle mappings in open order. -/
  handles : List HandleBinding := []
  deriving Repr, BEq, Inhabited

/-- A per-node kernel backing-id registry with reference-counted id reuse, handle mappings, and
lifecycle cleanup. All registrations open the backing file and issue ioctls through the injected
`Platform`; one kernel backing id is shared by every handle open on a node while its reference
count is positive. Initialization is not negotiated unless the caller requests otherwise. -/
structure Adapter where
  private mk ::
  private platform : Platform
  private state : Std.Mutex AdapterState
  private onError : Option (Error → IO Unit)

namespace Adapter

/-- Create an adapter over the injected platform. Passthrough registration is refused until
negotiation is marked; `onError` receives every typed failure after the adapter state has been
updated. -/
def new (platform : Platform) (negotiated : Bool := false)
    (onError : Option (Error → IO Unit) := none) : IO Adapter := do
  let state ← Std.Mutex.new ({ negotiated := negotiated } : AdapterState)
  pure { platform, state, onError }

/-- The header-derived kernel ABI facts of the adapter's platform. -/
def abi (adapter : Adapter) : Shim.Abi := adapter.platform.abi

private def notifyError (adapter : Adapter) (err : Error) : IO Unit := do
  match adapter.onError with
  | none => pure ()
  | some report => report err

/-- Mark whether passthrough has been negotiated for this session. Existing registrations stay
releasable and closable either way. -/
def setNegotiated (adapter : Adapter) (negotiated : Bool) : IO Unit :=
  adapter.state.atomically do
    let current ← get
    set { current with negotiated := negotiated }

/-- Whether passthrough is currently marked negotiated. -/
def isNegotiated (adapter : Adapter) : IO Bool :=
  adapter.state.atomically do
    let current ← get
    pure current.negotiated

/-- Set the negotiated state from the INIT reply fields using the header-derived passthrough
predicate. -/
def setProtocol (adapter : Adapter) (flags flags2 maxStackDepth : UInt32) : IO Unit :=
  adapter.setNegotiated
    (passthroughEnabled adapter.platform.abi flags flags2 maxStackDepth)

/-- A read-only snapshot of the live registrations, handle mappings, negotiation state, and
counters. -/
def snapshot (adapter : Adapter) : IO Snapshot :=
  adapter.state.atomically do
    let current ← get
    pure
      { negotiated := current.negotiated
        kernelOpens := current.kernelOpens
        reuses := current.reuses
        kernelCloses := current.kernelCloses
        closeFailures := current.closeFailures
        registerFailures := current.registerFailures
        releases := current.releases
        activeEntries := current.entries.length
        activeHandles := current.handles.length
        entries := current.entries
        handles := current.handles }

/-- Open a backing handle for `fh`, `nodeId`, and the model's `logicalId`. The first open of a
node opens the backing file through `Platform.openBacking`, registers it once through
`FUSE_DEV_IOC_BACKING_OPEN`, closes the userspace backing descriptor on every path, records the
entry with `refs = 1`, maps `fh`, and returns the kernel backing id. Further opens of the same
node while it is live increment `refs` and return the same kernel backing id without opening a
file or issuing an ioctl. A refusal or failure leaves no entry or handle mapping behind and
invokes the optional error callback. -/
def register (adapter : Adapter) (fh : UInt64) (nodeId : UInt64)
    (logicalId : Int32) : IO (Except Error UInt32) := do
  let outcome : Except Error UInt32 ← adapter.state.atomically do
    let st ← get
    if !st.negotiated then
      set { st with registerFailures := st.registerFailures + 1 }
      pure (.error .notNegotiated)
    else if st.handles.any (fun binding => binding.fh == fh) then
      set { st with registerFailures := st.registerFailures + 1 }
      pure (.error (.duplicateHandle fh))
    else
      match st.entries.find? (fun entry => entry.nodeId == nodeId) with
      | some entry =>
        if entry.logicalId == logicalId then
          let handles := st.handles ++
            [{ fh := fh
               nodeId := nodeId
               logicalId := logicalId
               kernelBackingId := entry.kernelBackingId }]
          let entries := st.entries.map fun existing =>
            if existing.nodeId == nodeId then
              { existing with refs := existing.refs + 1 }
            else
              existing
          set { st with
            entries := entries
            handles := handles
            reuses := st.reuses + 1 }
          pure (.ok entry.kernelBackingId)
        else
          set { st with registerFailures := st.registerFailures + 1 }
          pure (.error (.nodeConflict nodeId entry.logicalId logicalId))
      | none =>
        match ← adapter.platform.openBacking (logicalIdKey logicalId) with
        | .error errno =>
          set { st with registerFailures := st.registerFailures + 1 }
          pure (.error (.openBackingFailed logicalId errno))
        | .ok rawFd =>
          let openResult ← try
            rawOpen adapter.platform rawFd
          catch err =>
            let _ ← adapter.platform.closeBacking rawFd
            throw err
          match openResult with
          | .error errno =>
            let closeErrno : Option Int32 ←
              match ← adapter.platform.closeBacking rawFd with
              | .ok () => pure none
              | .error closeError => pure (some closeError)
            let closeFailures :=
              st.closeFailures + (match closeErrno with | some _ => 1 | none => 0)
            set { st with
              registerFailures := st.registerFailures + 1
              closeFailures := closeFailures }
            pure (.error (.registerFailed logicalId errno closeErrno))
          | .ok kernelId =>
            match ← adapter.platform.closeBacking rawFd with
            | .error closeErrno =>
              let rollbackErrno : Option Int32 ←
                match ← rawClose adapter.platform kernelId with
                | .ok () => pure none
                | .error rollbackError => pure (some rollbackError)
              let closed := match rollbackErrno with | none => 1 | some _ => 0
              let failed := match rollbackErrno with | none => 0 | some _ => 1
              set { st with
                registerFailures := st.registerFailures + 1
                kernelOpens := st.kernelOpens + 1
                kernelCloses := st.kernelCloses + closed
                closeFailures := st.closeFailures + failed }
              pure (.error
                (.closeBackingFailed logicalId closeErrno kernelId rollbackErrno))
            | .ok () =>
              let entry : Entry :=
                { nodeId := nodeId
                  logicalId := logicalId
                  kernelBackingId := kernelId
                  refs := 1 }
              let binding : HandleBinding :=
                { fh := fh
                  nodeId := nodeId
                  logicalId := logicalId
                  kernelBackingId := kernelId }
              set { st with
                entries := st.entries ++ [entry]
                handles := st.handles ++ [binding]
                kernelOpens := st.kernelOpens + 1 }
              pure (.ok kernelId)
  match outcome with
  | .ok kernelId => pure (.ok kernelId)
  | .error err =>
    adapter.notifyError err
    pure (.error err)

/-- Release the handle mapping for `fh`. An unknown `fh` is a no-op. A known handle removes its
mapping and decrements the node's reference count; only when the last handle on the node
releases does the adapter remove the entry and call `FUSE_DEV_IOC_BACKING_CLOSE` with its kernel
backing id. The entry is removed before the ioctl, so a close failure returns a typed error and
never retries a stale id. -/
def release (adapter : Adapter) (fh : UInt64) : IO (Except Error Unit) := do
  let outcome : Except Error Unit ← adapter.state.atomically do
    let st ← get
    match st.handles.find? (fun binding => binding.fh == fh) with
    | none => pure (.ok ())
    | some binding =>
      let handles := st.handles.filter (fun existing => existing.fh != fh)
      match st.entries.find? (fun entry =>
          entry.nodeId == binding.nodeId && entry.logicalId == binding.logicalId &&
            entry.kernelBackingId == binding.kernelBackingId) with
      | none =>
        set { st with handles := handles }
        pure (.ok ())
      | some entry =>
        if entry.refs > 1 then
          let entries := st.entries.map fun existing =>
            if existing.nodeId == entry.nodeId && existing.logicalId == entry.logicalId then
              { existing with refs := existing.refs - 1 }
            else
              existing
          set { st with
            handles := handles
            entries := entries
            releases := st.releases + 1 }
          pure (.ok ())
        else
          let entries := st.entries.filter fun existing =>
            !(existing.nodeId == entry.nodeId && existing.logicalId == entry.logicalId)
          set { st with
            handles := handles
            entries := entries
            releases := st.releases + 1 }
          match ← rawClose adapter.platform entry.kernelBackingId with
          | .ok () =>
            let current ← get
            set { current with kernelCloses := current.kernelCloses + 1 }
            pure (.ok ())
          | .error errno =>
            let current ← get
            set { current with closeFailures := current.closeFailures + 1 }
            pure (.error (.closeFailed entry.kernelBackingId errno))
  match outcome with
  | .ok () => pure (.ok ())
  | .error err =>
    adapter.notifyError err
    pure (.error err)

/-- Snapshot and clear every live registration and handle mapping, then call
`FUSE_DEV_IOC_BACKING_CLOSE` once for each remaining kernel backing id. Close failures are
aggregated into `Error.closeAllFailed`; every entry and handle is removed even when some close
fails, and a second call issues no ioctl and succeeds. -/
def closeAll (adapter : Adapter) : IO (Except Error Unit) := do
  let failures : List CloseFailure ← adapter.state.atomically do
    let st ← get
    let entries := st.entries
    set { st with entries := [], handles := [] }
    let mut closed := 0
    let mut failed := 0
    let mut closeFailures : List CloseFailure := []
    for entry in entries do
      match ← rawClose adapter.platform entry.kernelBackingId with
      | .ok () => closed := closed + 1
      | .error errno =>
        failed := failed + 1
        closeFailures := closeFailures ++
          [{ kernelBackingId := entry.kernelBackingId, errno := errno }]
    let current ← get
    set { current with
      kernelCloses := current.kernelCloses + closed
      closeFailures := current.closeFailures + failed }
    pure closeFailures
  match failures with
  | [] => pure (.ok ())
  | _ =>
    let err := Error.closeAllFailed failures
    adapter.notifyError err
    pure (.error err)

end Adapter

end LeanInFuseDevice.Backing
