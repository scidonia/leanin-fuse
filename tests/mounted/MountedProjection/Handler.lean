import CachedProjection
import Fuse.Op
import Fuse.Provider
import Fuse.Projection
import LeanInFuseDevice.Backing
import LeanInFuseDevice.Pump
import LeanInFuseDevice.Shim
import MountedProjection.Control
import MountedProjection.Fixture
import MountedProjection.Platform

/-!
# `MountedProjection.Handler`

The thin `LeanInFuseDevice.Pump.Handler` over `CachedProjection.Service.handleRequestAsync`. It
adds only the mounted harness concerns the library handler cannot express over a
`CachedProjection.Service`:

* **Control lookup interception.** A `lookup` of a unique magic name `.control-apply-<seq>` at the
  mount root (node id `1`) reads the control file on the handler's blocking pool, applies one
  command through `Control.applyLine` awaited on the pump runtime, emits
  `CONTROL seq=<n> status=ok|error detail=<token>`, and replies `ENOENT`; normal lookups await
  `Service.handleRequestAsync`.
* **Kernel passthrough open rewrite.** A successful `.open` reply whose model `backingId` is
  nonzero is registered on the handler's blocking pool with the request-scope adapter from
  `Platform.Registry` for `(fh, header.nodeid, logicalId)`, and the reply is rewritten to
  `openFlags = abi.fopenPassthrough` and `backingId = <kernel id>`. A registration failure rolls
  the Service handle back through a synthetic `.release` request awaited on
  `Service.handleRequestAsync`, counts `registerFailures`, maps the error through the local errno
  table, and — for an `EPERM` (initial-namespace `CAP_SYS_ADMIN` refusal) — emits one exact
  `BLOCKED phase=backing-open errno=<n> detail=<...> mountTool=... protocol=... mountpoint=...`
  line and signals the stop descriptor so the unprivileged host exits honestly without claiming
  mounted success. No backing bytes are ever served in userspace.
* **Virtual direct-I/O open rewrite.** A successful virtual `.open` reply (`backingId == 0`)
  replies with `openFlags = FOPEN_DIRECT_IO`, read from `<linux/fuse.h>` through the local
  `mounted_abi` extern fixture. Direct I/O bypasses the shared kernel page cache so each user's
  `.metadata.json` content and each open handle's pinned virtual snapshot are read through the
  Service handle rather than through an inode page cache shared across users or opens.
* **Release routing.** `RELEASE` awaits `Service.handleRequestAsync` and then releases the adapter
  mapping for `fh` on the handler's blocking pool (the fh→scope/backing table is held here),
  removing the mapping even when the adapter's close fails.
* **Statistics.** Handler counters (`opensBacking`, `opensVirtual`, `readsBacking`,
  `readsVirtual`, `metadataRequests`, `releases`, `deniedOpens`, `registerFailures`,
  `releaseFailures`, `controlApplied`, plus `lastError`) are reported in `STATS`; the `counters`
  control command emits the same fields as a `COUNTERS seq=<n> ...` snapshot.
* **Blocking work.** Control-file reads and backing adapter registration/release run on the
  injected `Pump.BlockingRunner`'s pool; pure bookkeeping and service state steps stay inline.

All other requests await `Service.handleRequestAsync` unchanged. The errno mapping is the local
`Backing.Error.toErrno` / `Passthrough.errnoToFuse` idiom (`1→perm`, `2→noent`, `21→isdir`,
`22→inval`, `95→notsupp`, everything else `io`).
-/

namespace MountedProjection

open Fuse
open Fuse.Provider
open LeanInFuseDevice

/-- Append-only report writer shared by server hooks and the request handler; serializes stdout
and report-file appends so concurrently emitted `CONTROL`/`READY`/`STATS`/`DONE` lines stay whole.
An empty report path prints to stdout only. -/
structure Reporter where
  path : String
  lock : Std.Mutex Unit

namespace Reporter

/-- Create a reporter writing stdout and the named report file. -/
def new (path : String) : IO Reporter := do
  let lock ← Std.Mutex.new (() : Unit)
  pure { path, lock }

/-- Emit one complete line to stdout and (when configured) append it to the report file. -/
def emit (reporter : Reporter) (line : String) : IO Unit :=
  reporter.lock.atomically do
    IO.println line
    if reporter.path != "" then
      let previous ←
        try IO.FS.readFile reporter.path
        catch _ => pure ""
      IO.FS.writeFile reporter.path (previous ++ line ++ "\n")

end Reporter

/-- Observable handler counters reported in `STATS`. `controlApplied` counts successfully applied
setup control commands (the `counters` snapshot command does not increment it);
`metadataRequests` counts all non-open/read/release requests including directory operations and
forget notifications. -/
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

private def modify (stats : StatsCell) (f : Stats → Stats) : IO Unit :=
  stats.cell.atomically do
    let current ← get
    set (f current)

end StatsCell

/-- `FOPEN_DIRECT_IO` from `<linux/fuse.h>`, supplied by the local `mounted_abi` C fixture. -/
@[extern "mounted_fopen_direct_io"] private opaque fopenDirectIoRaw : BaseIO UInt32

/-- The header-derived `FOPEN_DIRECT_IO` flag used for successful virtual opens. -/
def fopenDirectIo : IO UInt32 := fopenDirectIoRaw

/-- Format the handler, per-scope adapter aggregate, and service counters shared by the final
`STATS` report line and the `COUNTERS` control snapshot. -/
def counterFields (handled : Stats) (serviceSnap : CachedProjection.Stats)
    (aggregate : Platform.Aggregate) : String :=
  s!"opensBacking={handled.opensBacking} opensVirtual={handled.opensVirtual} readsBacking={handled.readsBacking} readsVirtual={handled.readsVirtual} metadataRequests={handled.metadataRequests} releases={handled.releases} deniedOpens={handled.deniedOpens} registerFailures={handled.registerFailures} releaseFailures={handled.releaseFailures} controlApplied={handled.controlApplied} scopes={aggregate.scopes} scopesNegotiated={aggregate.negotiatedScopes} kernelOpens={aggregate.kernelOpens} reuses={aggregate.reuses} kernelCloses={aggregate.kernelCloses} closeFailures={aggregate.closeFailures} adapterRegisterFailures={aggregate.adapterRegisterFailures} adapterReleases={aggregate.adapterReleases} activeEntries={aggregate.activeEntries} activeHandles={aggregate.activeHandles} fetches={serviceSnap.fetches} cacheHits={serviceSnap.cacheHits} fetchFailures={serviceSnap.fetchFailures} metadataLoads={serviceSnap.metadataLoads} metadataPersists={serviceSnap.metadataPersists} readOnlyRefusals={serviceSnap.readOnlyRefusals}"

/-- The local read-only errno mapping matching the existing `Passthrough.errnoToFuse` idiom. -/
private def errnoToFuse (errno : Int32) : Fuse.Errno :=
  match errno with
  | 1 => .perm
  | 2 => .noent
  | 21 => .isdir
  | 22 => .inval
  | 95 => .notsupp
  | _ => .io

private def isRegistrationError : Backing.Error → Bool
  | .notNegotiated => true
  | .duplicateHandle _ => true
  | .nodeConflict _ _ _ => true
  | .openBackingFailed _ _ => true
  | .registerFailed _ _ _ => true
  | .closeBackingFailed _ _ _ _ => true
  | .closeFailed _ _ => false
  | .closeAllFailed _ => false

/-- The shared state and callbacks the thin handler needs from the running server. -/
structure Context where
  abi : Shim.Abi
  fopenDirectIo : UInt32
  service : CachedProjection.Service
  metadataStore : Fixture.MetadataStore
  registry : Platform.Registry
  blocking : Pump.BlockingRunner
  controlFile : String
  report : Reporter
  stop : Shim.StopDescriptor
  mountpoint : String
  protocolRef : IO.Ref String
  blockedRef : IO.Ref (Option String)
  blockedEmitted : IO.Ref Bool
  errorsRef : IO.Ref (List String)

private inductive HandleKind where
  | backing
  | virtual

private structure HandleInfo where
  fh : UInt64
  kind : HandleKind
  adapter : Option Backing.Adapter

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
  let serviceSnap ← CachedProjection.Service.stats ctx.service
  let aggregate ← Platform.Registry.aggregate ctx.registry
  reportControlLine ctx
    s!"COUNTERS seq={seq} {counterFields handled serviceSnap aggregate}"

/-- Emit one exact `BLOCKED phase=backing-open ...` line and signal stop the first time an
initial-namespace `CAP_SYS_ADMIN` (EPERM) refusal occurs; later failures are recorded as details. -/
private def emitBlockedBackingOpen (ctx : Context) (errno : Int32) (detail : String) : IO Unit := do
  let first ← ctx.blockedEmitted.modifyGet fun emitted => (emitted, true)
  if !first then
    let protocol ← ctx.protocolRef.get
    let text :=
      s!"phase=backing-open errno={errno} detail={detail} mountTool={Shim.mountTool} protocol={protocol} mountpoint={ctx.mountpoint}"
    ctx.blockedRef.set (some text)
    reportControlLine ctx s!"BLOCKED {text}"
    match ← ctx.stop.signal with
    | .ok () => pure ()
    | .error signalErrno => recordError ctx s!"stop-signal: errno {signalErrno}"
  else
    recordError ctx s!"backing registration failure: {detail} (errno {errno})"

private def putHandle (handles : Std.Mutex (List HandleInfo)) (info : HandleInfo) : IO Unit :=
  handles.atomically do
    let current ← get
    set (current.filter (fun existing => existing.fh != info.fh) ++ [info])

private def handleKind? (handles : Std.Mutex (List HandleInfo)) (fh : UInt64) :
    IO (Option HandleKind) :=
  handles.atomically do
    let current ← get
    pure ((current.find? (fun info => info.fh == fh)).map (fun info => info.kind))

private def takeHandle (handles : Std.Mutex (List HandleInfo)) (fh : UInt64) :
    IO (Option HandleInfo) :=
  handles.atomically do
    let current ← get
    match current.find? (fun info => info.fh == fh) with
    | some info =>
      set (current.filter (fun existing => existing.fh != fh))
      pure (some info)
    | none => pure none

private def rollbackServiceHandle (ctx : Context) (header : Fuse.InHeader) (fh : UInt64) :
    LeanIn.Task.Async Unit := do
  let request : Fuse.Request :=
    { header := header
      body := .release { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 } }
  match ← CachedProjection.Service.handleRequestAsync ctx.service request with
  | .ok _ => pure ()
  | .error errno =>
    LeanIn.Task.Async.ofIO <|
      recordError ctx s!"rollback-release-failed fh={fh} errno={Control.errnoToken errno}"

private def handleControlLookup (ctx : Context) (stats : StatsCell) (seq : Nat) :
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
    match ← Control.applyLine ctx.metadataStore ctx.service line with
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
    (handles : Std.Mutex (List HandleInfo)) (request : Fuse.Request) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := do
  match request.body with
  | .open _ =>
    let result ← CachedProjection.Service.handleRequestAsync ctx.service request
    match result with
    | .error errno =>
      LeanIn.Task.Async.ofIO <|
        StatsCell.modify stats fun current =>
          { current with deniedOpens := current.deniedOpens + 1 }
      pure (.error errno)
    | .ok (.open out) =>
      if out.backingId != 0 then
        let scope := Provider.UserScope.ofHeader request.header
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
          rollbackServiceHandle ctx request.header out.fh
          let rawErrno := Backing.Error.toErrno err
          let detail := Backing.Error.describe err
          LeanIn.Task.Async.ofIO <|
            StatsCell.modify stats fun current =>
              { current with
                registerFailures := current.registerFailures + 1
                lastError := some
                  s!"open backing fh={out.fh} node={request.header.nodeid}: {detail} (errno {rawErrno})" }
          if isRegistrationError err && rawErrno == 1 then
            LeanIn.Task.Async.ofIO (emitBlockedBackingOpen ctx rawErrno detail)
          else
            LeanIn.Task.Async.ofIO <|
              recordError ctx
                s!"backing registration failed fh={out.fh} node={request.header.nodeid} errno={rawErrno} detail={detail}"
          pure (.error (errnoToFuse rawErrno))
        | .error ioErr =>
          rollbackServiceHandle ctx request.header out.fh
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
            { current with opensVirtual := current.opensVirtual + 1 }
        pure (.ok (.open { out with openFlags := ctx.fopenDirectIo }))
    | .ok other => pure (.ok other)
  | .read readIn =>
    let kind? ← LeanIn.Task.Async.ofIO (handleKind? handles readIn.fh)
    let result ← CachedProjection.Service.handleRequestAsync ctx.service request
    match kind? with
    | some .backing =>
      LeanIn.Task.Async.ofIO <|
        StatsCell.modify stats fun current =>
          { current with readsBacking := current.readsBacking + 1 }
    | some .virtual =>
      LeanIn.Task.Async.ofIO <|
        StatsCell.modify stats fun current =>
          { current with readsVirtual := current.readsVirtual + 1 }
    | none => pure ()
    pure result
  | .release releaseIn =>
    LeanIn.Task.Async.ofIO <|
      StatsCell.modify stats fun current =>
        { current with releases := current.releases + 1 }
    let delegated ← CachedProjection.Service.handleRequestAsync ctx.service request
    let info? ← LeanIn.Task.Async.ofIO (takeHandle handles releaseIn.fh)
    match info? with
    | some info =>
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
    CachedProjection.Service.handleRequestAsync ctx.service request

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
            | some seq => handleControlLookup ctx stats seq
            | none =>
              LeanIn.Task.Async.ofIO (emitControl ctx 0 "error" "invalid-control-name")
              pure (.error .noent)
          else handleNormal ctx stats handles request
        | none => handleNormal ctx stats handles request
      else handleNormal ctx stats handles request
    | _ => handleNormal ctx stats handles request
  let handler : Pump.Handler :=
    { handle := handleRequest
      forget := fun _ _ =>
        LeanIn.Task.Async.ofIO <|
          StatsCell.modify stats fun current =>
            { current with metadataRequests := current.metadataRequests + 1 } }
  pure (handler, stats)

end MountedProjection
