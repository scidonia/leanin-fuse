import Fuse
import LeanInFuseDevice
import WritableProjection
import WritableMounted.Control
import WritableMounted.Fixture
import WritableMounted.Platform
import WritableMounted.Report

/-!
# `WritableMounted.ProjectionHandler`

The thin `LeanInFuseDevice.Pump.Handler` over `WritableProjection.Service.handleRequestAsync`. It
adds only the mounted harness concerns the service cannot express over its own replies:

* **Control lookup interception.** A `lookup` of a unique magic name `.control-apply-<seq>` at the
  mount root (node id `1`) reads the control file on the injected `Pump.BlockingRunner` pool,
  applies one command through `Control.applyLine` awaited on the pump runtime with the triggering
  request's `UserScope`, emits `CONTROL seq=<n> status=ok|error detail=<token>`, and replies
  `ENOENT`; normal lookups await `Service.handleRequestAsync`.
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
  (`backingId == 0`) replies with `openFlags = abi.fopenDirectIo` and `backingId = 0`. Direct I/O
  bypasses the shared kernel page cache so each virtual file's content and each open handle's
  pinned snapshot are read through the service handle rather than through an inode page cache.
* **`FATTR_LOCKOWNER` normalization.** The kernel includes `FATTR_LOCKOWNER` alongside `FATTR_SIZE`
  and `FATTR_FH` for an open-handle truncate; the reference handler refuses that lock-owner bit as
  unsupported, so the handler clears only that context bit in a `SETATTR` valid mask before
  delegating the request unchanged.
* **Release routing.** `RELEASE` awaits `Service.handleRequestAsync` and then releases the adapter
  mapping for `fh` on the handler's blocking pool (the fh→adapter table is held here), removing
  the mapping even when the adapter's close fails.
* **Statistics.** Handler counters (`opensBacking`, `opensVirtual`, `readsBacking`, `readsVirtual`,
  `metadataRequests`, `releases`, `deniedOpens`, `registerFailures`, `releaseFailures`,
  `controlApplied`, `openHandles`, plus `lastError`) are reported in `STATS` together with the
  public service counters and the aggregated per-scope adapter snapshot.

A backing `.read` (a handle whose open replied `FOPEN_PASSTHROUGH`) is never served in userspace:
the handler counts `readsBacking` and returns the Mem `ENOSYS` refusal. All other requests await
`Service.handleRequestAsync` unchanged. The errno mapping is the local
`Backing.Error.toErrno` / `Passthrough.errnoToFuse` idiom (`1→perm`, `2→noent`, `13→acces`,
`21→isdir`, `22→inval`, `95→notsupp`, everything else `io`).
-/

namespace WritableMounted

open Fuse
open Fuse.Provider
open LeanInFuseDevice

/-- Observable handler counters reported in `STATS`. `metadataRequests` counts all non-open/read/
release requests including directory operations and forget notifications; `controlApplied` counts
successfully applied control commands other than `counters`; `openHandles` counts currently open
virtual handles and returns to zero after every handle is released. -/
structure Stats where
  opensBacking : Nat := 0
  opensVirtual : Nat := 0
  readsBacking : Nat := 0
  readsVirtual : Nat := 0
  metadataRequests : Nat := 0
  releases : Nat := 0
  deniedOpens : Nat := 0
  registerFailures : Nat := 0
  releaseFailures : Nat := 0
  controlApplied : Nat := 0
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
    let current ← get
    set (f current)

end StatsCell

/-- Format the handler, aggregated per-scope adapter, and service counters shared by the `STATS`
report line and the `COUNTERS` control snapshot. -/
def counterFields (handled : Stats) (service : WritableProjection.Stats)
    (aggregate : Platform.Aggregate) : String :=
  s!"opensBacking={handled.opensBacking} opensVirtual={handled.opensVirtual} readsBacking={handled.readsBacking} readsVirtual={handled.readsVirtual} metadataRequests={handled.metadataRequests} releases={handled.releases} deniedOpens={handled.deniedOpens} registerFailures={handled.registerFailures} releaseFailures={handled.releaseFailures} controlApplied={handled.controlApplied} activeEntries={aggregate.activeEntries} activeHandles={aggregate.activeHandles} scopes={aggregate.scopes} scopesNegotiated={aggregate.negotiatedScopes} kernelOpens={aggregate.kernelOpens} reuses={aggregate.reuses} kernelCloses={aggregate.kernelCloses} closeFailures={aggregate.closeFailures} adapterRegisterFailures={aggregate.adapterRegisterFailures} adapterReleases={aggregate.adapterReleases} openHandles={handled.openHandles} fetches={service.fetches} cacheHits={service.cacheHits} fetchFailures={service.fetchFailures} writeThroughs={service.writeThroughs} writeThroughFailures={service.writeThroughFailures} metadataLoads={service.metadataLoads} metadataPersists={service.metadataPersists} invalidations={service.invalidations} permissionRefusals={service.permissionRefusals} metadataRefusals={service.metadataRefusals}"

/-- Shared state and report destination the thin handler needs from the running server. -/
structure Context where
  abi : Shim.Abi
  service : WritableProjection.Service
  store : Fixture.Store
  registry : Platform.Registry
  blocking : Pump.BlockingRunner
  controlFile : String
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
  | 13 => .acces
  | 21 => .isdir
  | 22 => .inval
  | 95 => .notsupp
  | _ => .io

private def decodeLookupName? (name : ByteArray) : Option String :=
  match String.fromUTF8? name with
  | none => none
  | some decoded =>
    if decoded.isEmpty || decoded == "." || decoded == ".." ||
        decoded.toList.any (fun c => c == '/') then
      none
    else
      some decoded

private def parseNatDigits (s : String) : Option Nat :=
  if s.isEmpty then
    none
  else if s.toList.all (fun c => c >= '0' && c <= '9') then
    some (s.toList.foldl (fun acc c => acc * 10 + (c.toNat - 48)) 0)
  else
    none

private def trimControlLine (s : String) : String :=
  let isSpace (c : Char) : Bool := c == ' ' || c == '\n' || c == '\r' || c == '\t'
  let cs := s.toList.dropWhile isSpace
  let cs := cs.reverse.dropWhile isSpace |>.reverse
  String.ofList cs

private def recordError (ctx : Context) (detail : String) : IO Unit :=
  ctx.errorsRef.modify fun errors => errors ++ [detail]

private def reportControlLine (ctx : Context) (line : String) : IO Unit := do
  try
    ctx.report.emit line
  catch err =>
    recordError ctx s!"report: {err}"
    match ← ctx.stop.signal with
    | .ok () => pure ()
    | .error errno => recordError ctx s!"stop-signal: errno {errno}"

private def emitControl (ctx : Context) (seq : Nat) (status detail : String) : IO Unit :=
  reportControlLine ctx s!"CONTROL seq={seq} status={status} detail={detail}"

private def emitCounters (ctx : Context) (stats : StatsCell) (seq : Nat) : IO Unit := do
  let handled ← StatsCell.snapshot stats
  let serviceSnap ← WritableProjection.Service.stats ctx.service
  let aggregate ← Platform.Registry.aggregate ctx.registry
  reportControlLine ctx
    s!"COUNTERS seq={seq} {counterFields handled serviceSnap aggregate}"

/-- Emit one exact `BLOCKED phase=backing-open ...` line the first time a backing-open registration
is refused with `EPERM` (initial-namespace `CAP_SYS_ADMIN` absent), without signaling stop. -/
private def emitBlockedBackingOpen (ctx : Context) (errno : Int32) (detail : String) : IO Unit := do
  let first ← ctx.backingBlockedEmitted.modifyGet fun emitted => (emitted, true)
  if !first then
    let protocol ← ctx.protocolRef.get
    let text :=
      s!"phase=backing-open errno={errno} detail={detail} mountTool={Shim.mountTool} protocol={protocol} mountpoint={ctx.mountpoint}"
    reportControlLine ctx s!"BLOCKED {text}"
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

private def handleControlLookup (ctx : Context) (stats : StatsCell)
    (header : Fuse.InHeader) (seq : Nat) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := do
  let readResult ←
    Pump.runBlocking ctx.blocking.pool ctx.blocking.hooks (IO.FS.readFile ctx.controlFile)
  let fileResult : Except String String :=
    match readResult with
    | .error _ => .error "control-file-unreadable"
    | .ok content =>
      let lines :=
        (content.splitOn "\n").map trimControlLine |>.filter (fun line => !line.isEmpty)
      match lines with
      | [line] => .ok line
      | [] => .error "control-file-empty"
      | _ => .error "control-file-multiple-commands"
  match fileResult with
  | .error detail =>
    LeanIn.Task.Async.ofIO (emitControl ctx seq "error" detail)
    pure (.error .noent)
  | .ok line =>
    let scope := UserScope.ofHeader header
    match ← Control.applyLine ctx.store ctx.blocking ctx.service scope line with
    | .ok commandName =>
      if commandName == "counters" then
        LeanIn.Task.Async.ofIO (emitCounters ctx stats seq)
        LeanIn.Task.Async.ofIO (emitControl ctx seq "ok" commandName)
        pure (.error .noent)
      else
        LeanIn.Task.Async.ofIO <|
          StatsCell.modify stats fun current =>
            { current with controlApplied := current.controlApplied + 1 }
        LeanIn.Task.Async.ofIO (emitControl ctx seq "ok" commandName)
        pure (.error .noent)
    | .error detail =>
      LeanIn.Task.Async.ofIO (emitControl ctx seq "error" detail)
      pure (.error .noent)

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
    match request.body with
    | .lookup name =>
      if request.header.nodeid == 1 then
        match decodeLookupName? name with
        | some decoded =>
          if decoded.startsWith Control.lookupPrefix then
            let suffix :=
              String.ofList (decoded.toList.drop Control.lookupPrefix.toList.length)
            match parseNatDigits suffix with
            | some seq => handleControlLookup ctx stats request.header seq
            | none =>
              LeanIn.Task.Async.ofIO (emitControl ctx 0 "error" "invalid-control-name")
              pure (.error .noent)
          else handleNormal ctx stats handles (normalizeRequest request)
        | none => handleNormal ctx stats handles (normalizeRequest request)
      else handleNormal ctx stats handles (normalizeRequest request)
    | _ => handleNormal ctx stats handles (normalizeRequest request)
  let handler : Pump.Handler :=
    { handle := handleRequest
      forget := fun _ _ =>
        LeanIn.Task.Async.ofIO <|
          StatsCell.modify stats fun current =>
            { current with metadataRequests := current.metadataRequests + 1 } }
  pure (handler, stats)

end WritableMounted
