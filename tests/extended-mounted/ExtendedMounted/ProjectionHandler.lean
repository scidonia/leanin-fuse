import Fuse
import LeanInFuseDevice
import WritableProjection
import ExtendedMounted.Fixture
import ExtendedMounted.Platform
import ExtendedMounted.Report

/-!
# `ExtendedMounted.ProjectionHandler`

The thin `LeanInFuseDevice.Pump.Handler` over `WritableProjection.Service.handleRequestAsync`. It
adds only the mounted harness concerns the service cannot express over its own replies:

* **Kernel passthrough open rewrite.** A successful `.open` reply whose model `backingId` is
  nonzero is registered on the handler's blocking pool with the request-scope adapter from
  `Platform.Registry` for `(fh, header.nodeid, logicalId)`, and the reply is rewritten to
  `openFlags = abi.fopenPassthrough` and `backingId = <kernel id>`. A registration failure rolls
  the Service handle back through a synthetic `.release` request awaited on
  `Service.handleRequestAsync`, counts `registerFailures`, and maps the error through the local
  errno table. For an `EPERM` (initial-namespace `CAP_SYS_ADMIN` refusal) the handler emits one
  exact `BLOCKED phase=backing-open errno=<n> detail=<...> mountTool=... protocol=... mountpoint=...`
  line and continues serving the same mount; no stop is signaled and no backing bytes are served
  in userspace.
* **Virtual direct-I/O open rewrite.** A successful virtual or writable-virtual `.open` reply
  (`backingId == 0`) and a successful `.create` reply reply with
  `openFlags = abi.fopenDirectIo` and `backingId = 0`. Direct I/O bypasses the shared kernel page
  cache so each virtual file's content and each open handle's pinned snapshot are read through the
  service handle rather than through an inode page cache.
* **`FATTR_LOCKOWNER` normalization.** The kernel includes `FATTR_LOCKOWNER` alongside `FATTR_SIZE`
  and `FATTR_FH` for an open-handle truncate; the reference handler refuses that lock-owner bit as
  unsupported, so the handler clears only that context bit in a `SETATTR` valid mask before
  delegating the request unchanged.
* **Release routing.** `RELEASE` awaits `Service.handleRequestAsync` and then releases the adapter
  mapping for `fh` on the handler's blocking pool (the fh→adapter table is held here), removing
  the mapping even when the adapter's close fails.
* **Statistics.** Handler counters (per-opcode extended-operation counters and open/read/release
  counters) are reported in `STATS` together with the public service counters and the aggregated
  per-scope adapter snapshot.

A backing `.read` (a handle whose open replied `FOPEN_PASSTHROUGH`) is never served in userspace:
the handler counts `readsBacking` and returns the Mem `ENOSYS` refusal. All other requests await
`Service.handleRequestAsync` unchanged.
-/

namespace ExtendedMounted

open Fuse
open Fuse.Provider
open LeanInFuseDevice

/-- Observable handler and per-opcode extended-operation counters reported in `STATS`. -/
structure Stats where
  readdirplus : Nat := 0
  readlink : Nat := 0
  getxattr : Nat := 0
  listxattr : Nat := 0
  statx : Nat := 0
  lseek : Nat := 0
  fsyncdir : Nat := 0
  symlink : Nat := 0
  link : Nat := 0
  mknod : Nat := 0
  setxattr : Nat := 0
  removexattr : Nat := 0
  fallocate : Nat := 0
  copyFileRange : Nat := 0
  opensBacking : Nat := 0
  opensBackingWritable : Nat := 0
  opensVirtual : Nat := 0
  readsBacking : Nat := 0
  readsVirtual : Nat := 0
  metadataRequests : Nat := 0
  releases : Nat := 0
  deniedOpens : Nat := 0
  registerFailures : Nat := 0
  releaseFailures : Nat := 0
  openHandles : Nat := 0
  lastError : Option String := none
  deriving Repr, BEq, Inhabited

/-- A readable cell of handler statistics. -/
structure StatsCell where
  private mk ::
  private cell : Std.Mutex Stats

namespace StatsCell

/-- Read a consistent snapshot of the handler statistics. -/
def snapshot (stats : StatsCell) : IO Stats :=
  stats.cell.atomically do
    pure (← get)

/-- Replace one consistent snapshot of the handler statistics. -/
private def modify (stats : StatsCell) (f : Stats → Stats) : IO Unit :=
  stats.cell.atomically do
    set (f (← get))

end StatsCell

/-- Format the extended-operation, handler, aggregated per-scope adapter, and service counters
shared by the `STATS` report line. -/
def counterFields (handled : Stats) (service : WritableProjection.Stats)
    (aggregate : Platform.Aggregate) : String :=
  s!"readdirplus={handled.readdirplus} readlink={handled.readlink} getxattr={handled.getxattr} listxattr={handled.listxattr} statx={handled.statx} lseek={handled.lseek} fsyncdir={handled.fsyncdir} symlink={handled.symlink} link={handled.link} mknod={handled.mknod} setxattr={handled.setxattr} removexattr={handled.removexattr} fallocate={handled.fallocate} copy_file_range={handled.copyFileRange} " ++
  s!"opensBacking={handled.opensBacking} opensBackingWritable={handled.opensBackingWritable} opensVirtual={handled.opensVirtual} readsBacking={handled.readsBacking} readsVirtual={handled.readsVirtual} metadataRequests={handled.metadataRequests} releases={handled.releases} deniedOpens={handled.deniedOpens} registerFailures={handled.registerFailures} releaseFailures={handled.releaseFailures} openHandles={handled.openHandles} " ++
  s!"activeEntries={aggregate.activeEntries} activeHandles={aggregate.activeHandles} scopes={aggregate.scopes} scopesNegotiated={aggregate.negotiatedScopes} kernelOpens={aggregate.kernelOpens} reuses={aggregate.reuses} kernelCloses={aggregate.kernelCloses} closeFailures={aggregate.closeFailures} adapterRegisterFailures={aggregate.adapterRegisterFailures} adapterReleases={aggregate.adapterReleases} " ++
  s!"fetches={service.fetches} cacheHits={service.cacheHits} fetchFailures={service.fetchFailures} writeThroughs={service.writeThroughs} writeThroughFailures={service.writeThroughFailures} metadataLoads={service.metadataLoads} metadataPersists={service.metadataPersists} invalidations={service.invalidations} permissionRefusals={service.permissionRefusals} metadataRefusals={service.metadataRefusals}"

/-- Shared state and report destination the thin handler needs from the running server. -/
structure Context where
  abi : Shim.Abi
  service : WritableProjection.Service
  registry : Platform.Registry
  blocking : Pump.BlockingRunner
  report : Reporter
  stop : Shim.StopDescriptor
  mountpoint : String
  protocolRef : IO.Ref String
  backingBlockedEmitted : IO.Ref Bool
  errorsRef : IO.Ref (List String)

private def errnoToFuse (errno : Int32) : Fuse.Errno :=
  match errno with
  | 1 => .perm
  | 2 => .noent
  | 5 => .io
  | 9 => .badf
  | 13 => .acces
  | 17 => .exist
  | 20 => .notdir
  | 21 => .isdir
  | 22 => .inval
  | 27 => .fbig
  | 28 => .nospc
  | 30 => .rofs
  | 34 => .range
  | 36 => .nametoolong
  | 38 => .nosys
  | 40 => .loop
  | 61 => .nodata
  | 75 => .overflow
  | 95 => .notsupp
  | _ => .io

private def recordError (ctx : Context) (detail : String) : IO Unit :=
  ctx.errorsRef.modify fun errors => errors ++ [detail]

/-- Emit one exact `BLOCKED phase=backing-open ...` line the first time a backing-open registration
is refused with `EPERM` (initial-namespace `CAP_SYS_ADMIN` absent), without signaling stop. -/
private def emitBlockedBackingOpen (ctx : Context) (errno : Int32) (detail : String) : IO Unit := do
  let first ← ctx.backingBlockedEmitted.modifyGet fun emitted => (emitted, true)
  if !first then
    let protocol ← ctx.protocolRef.get
    let text :=
      s!"phase=backing-open errno={errno} detail={detail} mountTool={Shim.mountTool} protocol={protocol} mountpoint={ctx.mountpoint}"
    try
      ctx.report.emit s!"BLOCKED {text}"
    catch err =>
      recordError ctx s!"report: {err}"
      let _ ← ctx.stop.signal
  else pure ()

private def rollbackServiceHandle (stats : StatsCell)
    (service : WritableProjection.Service) (header : Fuse.InHeader) (fh : UInt64) :
    LeanIn.Task.Async Unit := do
  let request : Fuse.Request :=
    { header := header
      body := .release { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 } }
  match ← WritableProjection.Service.handleRequestAsync service request with
  | .ok _ => pure ()
  | .error errno =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with
          lastError := some s!"rollback-release-failed fh={fh} errno={repr errno}" }

private inductive HandleKind where
  | backing
  | virtual

private structure HandleInfo where
  fh : UInt64
  kind : HandleKind
  adapter : Option Backing.Adapter

private def putHandle (handles : Std.Mutex (List HandleInfo)) (info : HandleInfo) : IO Unit :=
  handles.atomically do
    let current ← get
    set (current.filter (fun existing => existing.fh != info.fh) ++ [info])

private def takeHandle (handles : Std.Mutex (List HandleInfo)) (fh : UInt64) :
    IO (Option HandleInfo) :=
  handles.atomically do
    let current ← get
    match current.find? (fun info => info.fh == fh) with
    | some info =>
      set (current.filter (fun existing => existing.fh != fh))
      pure (some info)
    | none => pure none

private def handleKind? (handles : Std.Mutex (List HandleInfo)) (fh : UInt64) :
    IO (Option HandleKind) :=
  handles.atomically do
    let current ← get
    pure ((current.find? (fun info => info.fh == fh)).map (fun info => info.kind))

private def normalizeRequest (request : Fuse.Request) : Fuse.Request :=
  match request.body with
  | .setattr setattr =>
    if (setattr.valid &&& Fuse.fattrLockowner) != 0 then
      { request with
        body := .setattr
          { setattr with valid := setattr.valid &&& ~~~Fuse.fattrLockowner } }
    else request
  | _ => request

private def bumpExtended (stats : StatsCell) (body : RequestBody) :
    LeanIn.Task.Async Unit :=
  match body with
  | .readdirplus _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with readdirplus := current.readdirplus + 1 }
  | .readlink =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with readlink := current.readlink + 1 }
  | .getxattr _ _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with getxattr := current.getxattr + 1 }
  | .listxattr _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with listxattr := current.listxattr + 1 }
  | .statx _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with statx := current.statx + 1 }
  | .lseek _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with lseek := current.lseek + 1 }
  | .fsyncdir _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with fsyncdir := current.fsyncdir + 1 }
  | .symlink _ _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with symlink := current.symlink + 1 }
  | .link _ _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with link := current.link + 1 }
  | .mknod _ _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with mknod := current.mknod + 1 }
  | .setxattr _ _ _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with setxattr := current.setxattr + 1 }
  | .removexattr _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with removexattr := current.removexattr + 1 }
  | .fallocate _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with fallocate := current.fallocate + 1 }
  | .copyFileRange _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with copyFileRange := current.copyFileRange + 1 }
  | _ => pure ()

private def handleNormal (ctx : Context) (stats : StatsCell)
    (handles : Std.Mutex (List HandleInfo))
    (request : Fuse.Request) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := do
  match request.body with
  | .open _ =>
    let result ← WritableProjection.Service.handleRequestAsync ctx.service request
    match result with
    | .error errno =>
      LeanIn.Task.Async.ofIO <|
        StatsCell.modify stats fun current =>
          { current with deniedOpens := current.deniedOpens + 1 }
      pure (.error errno)
    | .ok (.open out) =>
      if out.backingId != 0 then
        let scope := UserScope.ofHeader request.header
        let adapter ← LeanIn.Task.Async.ofIO (Platform.Registry.adapterFor ctx.registry scope)
        match ← Pump.runBlocking ctx.blocking.pool ctx.blocking.hooks
            (Backing.Adapter.register adapter out.fh request.header.nodeid out.backingId) with
        | .ok (.ok kernelId) =>
          LeanIn.Task.Async.ofIO <| putHandle handles
            { fh := out.fh, kind := .backing, adapter := some adapter }
          LeanIn.Task.Async.ofIO <|
            StatsCell.modify stats fun current =>
              { current with opensBacking := current.opensBacking + 1 }
          pure (.ok (.open
            { out with
              openFlags := ctx.abi.fopenPassthrough
              backingId := Int32.ofUInt32 kernelId }))
        | .ok (.error err) =>
          rollbackServiceHandle stats ctx.service request.header out.fh
          let rawErrno := Backing.Error.toErrno err
          let detail := Backing.Error.describe err
          if rawErrno == 1 then
            LeanIn.Task.Async.ofIO <|
              StatsCell.modify stats fun current =>
                { current with registerFailures := current.registerFailures + 1 }
            LeanIn.Task.Async.ofIO (emitBlockedBackingOpen ctx rawErrno detail)
          else
            LeanIn.Task.Async.ofIO <|
              StatsCell.modify stats fun current =>
                { current with
                  registerFailures := current.registerFailures + 1
                  lastError := some
                    s!"open backing fh={out.fh} node={request.header.nodeid}: {detail} (errno {rawErrno})" }
            LeanIn.Task.Async.ofIO <|
              recordError ctx
                s!"backing registration failed fh={out.fh} node={request.header.nodeid} errno={rawErrno} detail={detail}"
          pure (.error (errnoToFuse rawErrno))
        | .error ioErr =>
          rollbackServiceHandle stats ctx.service request.header out.fh
          let detail := s!"blocking job failed: {toString ioErr}"
          LeanIn.Task.Async.ofIO <|
            StatsCell.modify stats fun current =>
              { current with
                registerFailures := current.registerFailures + 1
                lastError := some
                  s!"open backing fh={out.fh} node={request.header.nodeid}: {detail}" }
          LeanIn.Task.Async.ofIO <|
            recordError ctx
              s!"backing registration failed fh={out.fh} node={request.header.nodeid} errno=5 detail={detail}"
          pure (.error .io)
      else
        LeanIn.Task.Async.ofIO <| putHandle handles
          { fh := out.fh, kind := .virtual, adapter := none }
        LeanIn.Task.Async.ofIO <|
          StatsCell.modify stats fun current =>
            { current with
              opensVirtual := current.opensVirtual + 1
              openHandles := current.openHandles + 1 }
        pure (.ok (.open
          { out with
            openFlags := ctx.abi.fopenDirectIo
            backingId := 0 }))
    | .ok other => pure (.ok other)
  | .create _ _ =>
    let result ← WritableProjection.Service.handleRequestAsync ctx.service request
    match result with
    | .error errno =>
      LeanIn.Task.Async.ofIO <|
        StatsCell.modify stats fun current =>
          { current with deniedOpens := current.deniedOpens + 1 }
      pure (.error errno)
    | .ok (.create entryOut out) =>
      LeanIn.Task.Async.ofIO <| putHandle handles
        { fh := out.fh, kind := .virtual, adapter := none }
      LeanIn.Task.Async.ofIO <|
        StatsCell.modify stats fun current =>
          { current with
            opensVirtual := current.opensVirtual + 1
            openHandles := current.openHandles + 1 }
      pure (.ok (.create entryOut
        { out with
          openFlags := ctx.abi.fopenDirectIo
          backingId := 0 }))
    | .ok other => pure (.ok other)
  | .read readIn =>
    let kind? ← LeanIn.Task.Async.ofIO (handleKind? handles readIn.fh)
    match kind? with
    | some .backing =>
      LeanIn.Task.Async.ofIO <|
        StatsCell.modify stats fun current =>
          { current with readsBacking := current.readsBacking + 1 }
      pure (.error .nosys)
    | some .virtual =>
      let result ← WritableProjection.Service.handleRequestAsync ctx.service request
      LeanIn.Task.Async.ofIO <|
        StatsCell.modify stats fun current =>
          { current with readsVirtual := current.readsVirtual + 1 }
      pure result
    | none =>
      WritableProjection.Service.handleRequestAsync ctx.service request
  | .release releaseIn =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with releases := current.releases + 1 }
    let delegated ← WritableProjection.Service.handleRequestAsync ctx.service request
    let info? ← LeanIn.Task.Async.ofIO (takeHandle handles releaseIn.fh)
    match info? with
    | some info =>
      match info.kind with
      | .virtual =>
        LeanIn.Task.Async.ofIO <|
          StatsCell.modify stats fun current =>
            { current with openHandles := current.openHandles - 1 }
      | .backing => pure ()
      match info.adapter with
      | some adapter =>
        match ← Pump.runBlocking ctx.blocking.pool ctx.blocking.hooks
            (Backing.Adapter.release adapter releaseIn.fh) with
        | .ok (.ok ()) => pure delegated
        | .ok (.error err) =>
          let rawErrno := Backing.Error.toErrno err
          let detail := Backing.Error.describe err
          LeanIn.Task.Async.ofIO <|
            StatsCell.modify stats fun current =>
              { current with
                releaseFailures := current.releaseFailures + 1
                lastError := some
                  s!"release fh={releaseIn.fh}: {detail} (errno {rawErrno})" }
          LeanIn.Task.Async.ofIO <|
            recordError ctx
              s!"release failed fh={releaseIn.fh} errno={rawErrno} detail={detail}"
          pure (.error (errnoToFuse rawErrno))
        | .error ioErr =>
          let detail := s!"blocking job failed: {toString ioErr}"
          LeanIn.Task.Async.ofIO <|
            StatsCell.modify stats fun current =>
              { current with
                releaseFailures := current.releaseFailures + 1
                lastError := some s!"release fh={releaseIn.fh}: {detail}" }
          LeanIn.Task.Async.ofIO <|
            recordError ctx
              s!"release failed fh={releaseIn.fh} errno=5 detail={detail}"
          pure (.error .io)
      | none => pure delegated
    | none => pure delegated
  | _ =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with metadataRequests := current.metadataRequests + 1 }
    WritableProjection.Service.handleRequestAsync ctx.service request

/-- Create the thin mounted handler over the running server context and expose its statistics
cell. -/
def newHandler (ctx : Context) : IO (Pump.Handler × StatsCell) := do
  let cell ← Std.Mutex.new ({} : Stats)
  let stats : StatsCell := { cell := cell }
  let handles ← Std.Mutex.new ([] : List HandleInfo)
  let handleRequest : Fuse.Request → Pump.InterruptContext →
      LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := fun request _context => do
    bumpExtended stats request.body
    handleNormal ctx stats handles (normalizeRequest request)
  let handler : Pump.Handler :=
    { handle := handleRequest
      forget := fun _ _ =>
        LeanIn.Task.Async.ofIO <|
          StatsCell.modify stats fun current =>
            { current with metadataRequests := current.metadataRequests + 1 } }
  pure (handler, stats)

end ExtendedMounted
