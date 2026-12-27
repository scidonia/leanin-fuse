import LeanIn
import Fuse.Op
import Fuse.Session
import Fuse.Mem
import Fuse.Provider
import LeanInFuse.Dynamic
import LeanInFuseDevice
import DynamicMounted.Fixture
import DynamicMounted.Control

/-!
# `DynamicMounted.Server`

The mounted dynamic projection server executable. It composes the in-memory `Fuse.Mem` provider
with `LeanInFuse.Dynamic.StateCell`/`Refresher` and `LeanInFuseDevice.Device.runMountedAsync`
with `MountOptions` on one explicit caller-owned entry `LeanIn.Sched.Executor` and carrier loop.

Usage:

```
leanin-fuse-dynamic-mount <mountpoint> <control-path> <report-path>
```

`control-path` is the host file read by the control lookup channel (`.control-apply-<seq>` at the
mount root; see `DynamicMounted.Control`). `report-path` receives every machine-readable line.

Startup and request flow:

1. create the single caller-owned entry `LeanIn.Sched.Executor` and the stop descriptor, and
   install SIGINT/SIGTERM handlers on the stop descriptor; if `/dev/fuse` is unavailable, close
   the stop descriptor once, uninstall the signal handlers, and report the exact `BLOCKED
   phase=open-fuse errno=2 ...` and `DONE` lines without mounting;
2. create the memory handler, state cell, references, stats, and thin async `Pump.Handler` before
   mounting;
3. drive `Device.runMountedAsync` with `MountOptions` (`fsname := "leanin-fuse-dynamic"`,
   `writable := false`) inside `LeanIn.Runtime.withCarrierLoop` / `LeanIn.Runtime.runOn` on that
   executor, so the device mounts read-only through `fusermount3` and every pump source binds to
   the calling carrier; the server mounts read-only, serves the fixture through
   `Pump.newMemHandler` over the shared `Fuse.Mem.State` mutex wrapped by
   `StateCell.ofMutex`, and on `Pump.Hooks.onPump` creates a `Refresher` over that cell whose
   sink is `Pump.toSink pump`;
4. control lookups run asynchronously on the pump runtime and await `Refresher.refresh` directly
   with no separate executor, applying deterministic refreshes, generation-checked cache
   fills/observations, and state observations; the refresh runs through the `Refresher` blocking
   pool off the carrier loop and its derived invalidations are emitted as validated unique-0
   notification frames through the pump writer;
5. `Pump.Hooks.onNegotiated` emits one `READY` line with the mount tool, dotted mount tool
   version, negotiated protocol `major.minor`, flags, flags2, maxStackDepth, notification
   negotiation status (`negotiated` when the negotiated minor is at least
   `Fuse.Session.notificationMinMinor`, else `unsupported`), `pump=leanin-iosource`, and
   mountpoint;
6. stop the carrier runtime with `LeanIn.Runtime.Io.stop` and uninstall the signal handlers
   immediately after the carrier block; the device owns closing the stop descriptor and unmounting
   once. On a mount failure, close any server-owned refresher, report the exact `BLOCKED
   phase=mount ...` and `DONE status=error cleanUnmount=ok ...` lines, and exit nonzero without
   unmounting. On every other outcome, close the refresher, check `/proc/self/mountinfo`, report
   `STATS` and `DONE`, emit `ERROR-DETAIL` diagnostics, and exit zero only when the run succeeded
   and the mountpoint is no longer listed.
-/

namespace DynamicMounted

open Fuse
open Fuse.Projection
open Fuse.Provider
open LeanInFuseDevice
open LeanInFuse.Dynamic

namespace Server

/-- Append-only report writer shared by hooks and the control handler. -/
structure Reporter where
  path : String
  lock : Std.Mutex Unit

namespace Reporter

def new (path : String) : IO Reporter := do
  let lock ← Std.Mutex.new (() : Unit)
  pure { path, lock }

def emit (reporter : Reporter) (line : String) : IO Unit :=
  reporter.lock.atomically do
    IO.println line
    if reporter.path != "" then
      let previous ←
        try IO.FS.readFile reporter.path
        catch _ => pure ""
      IO.FS.writeFile reporter.path (previous ++ line ++ "\n")

end Reporter

/-- Observable server counters included in the final `STATS` line. -/
structure Stats where
  opens : Nat := 0
  reads : Nat := 0
  releases : Nat := 0
  controls : Nat := 0
  refreshes : Nat := 0
  cacheFills : Nat := 0
  cacheAccepts : Nat := 0
  cacheRejects : Nat := 0
  notificationsEmitted : Nat := 0
  notificationsSuppressed : Nat := 0
  deriving Repr, BEq, Inhabited

/-- A readable cell of server counters. -/
structure StatsCell where
  private mk ::
  private cell : Std.Mutex Stats

namespace StatsCell

def new : IO StatsCell := do
  let cell ← Std.Mutex.new ({} : Stats)
  pure ⟨cell⟩

def snapshot (stats : StatsCell) : IO Stats :=
  stats.cell.atomically do
    pure (← get)

private def modify (stats : StatsCell) (f : Stats → Stats) : IO Unit :=
  stats.cell.atomically do
    set (f (← get))

end StatsCell

/-- Shared state for the control handler and hooks. -/
structure Context where
  cell : StateCell
  refresher : IO.Ref (Option Refresher)
  controlFile : String
  report : Reporter
  stop : Shim.StopDescriptor
  mountpoint : String
  protocolRef : IO.Ref String
  notificationStatusRef : IO.Ref String
  stats : StatsCell
  attrs : Std.Mutex (List (NodeId × Attr))
  errorsRef : IO.Ref (List String)

/-- Derive the displayed mount errno from the device's verbatim mount-failure detail. Only the
`helper unavailable (errno N)` and `system error (errno N)` prefixes carry an errno; every other
detail displays `none`. -/
private def mountDetailErrno (detail : String) : String :=
  let prefixErrno : String → Option String := fun pfx =>
    if detail.startsWith pfx then
      let chars := detail.toList.drop pfx.length
      let digits := chars.takeWhile (fun c => c >= '0' && c <= '9')
      let after := chars.drop digits.length
      match digits, after with
      | [], _ => none
      | _, ')' :: _ => some (String.ofList digits)
      | _, _ => none
    else
      none
  match prefixErrno "helper unavailable (errno " with
  | some errno => errno
  | none =>
    match prefixErrno "system error (errno " with
    | some errno => errno
    | none => "none"

private def mountpointListed (path : String) : IO (Except String Bool) := do
  try
    let text ← IO.FS.readFile "/proc/self/mountinfo"
    let listed := (text.splitOn "\n").any fun line =>
      match line.splitOn " " with
      | _ :: _ :: _ :: _ :: mountPoint :: _ => mountPoint == path
      | _ => false
    pure (.ok listed)
  catch err =>
    pure (.error s!"reading /proc/self/mountinfo: {err}")

private def reportSafe (ctx : Context) (line : String) : IO Unit := do
  try
    ctx.report.emit line
  catch err =>
    ctx.errorsRef.modify fun errors => errors ++ [s!"report: {err}"]

private def trimControlLine (s : String) : String :=
  let isSpace (c : Char) : Bool := c == ' ' || c == '\n' || c == '\r' || c == '\t'
  let cs := s.toList.dropWhile isSpace
  let cs := cs.reverse.dropWhile isSpace |>.reverse
  String.ofList cs

private def parseNatDigits (s : String) : Option Nat :=
  if s.isEmpty then
    none
  else if s.toList.all (fun c => c >= '0' && c <= '9') then
    some (s.toList.foldl (fun acc c => acc * 10 + (c.toNat - 48)) 0)
  else
    none

private def emitControl (ctx : Context) (seq : Nat) (status detail : String) : IO Unit :=
  reportSafe ctx s!"CONTROL seq={seq} status={status} detail={detail}"

private def entryToken (snapshot? : Option Provider.Snapshot) (path : Provider.Path) : String :=
  match snapshot? with
  | none => "none"
  | some snapshot =>
    match Provider.Snapshot.cacheEntry? snapshot path with
    | some entry => s!"{entry.version}/{entry.generation}"
    | none => "none"

private def metadataVersionToken (snapshot? : Option Provider.Snapshot) (dir : Provider.Path) :
    String :=
  match snapshot? with
  | none => "none"
  | some snapshot =>
    match snapshot.metadata.find? (fun record => record.path == dir) with
    | some record => toString record.metadata.version
    | none => "none"

private def nodeToken (state : Fuse.Mem.State) (path : Provider.Path) : String :=
  match Fuse.Mem.nodeId? state path with
  | some id => toString id
  | none => "none"

private def handleControl (ctx : Context) (seq : Nat) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := do
  let fileResult : Except String String ← LeanIn.Task.Async.ofIO <| do
    try
      let content ← IO.FS.readFile ctx.controlFile
      let lines :=
        (content.splitOn "\n").map trimControlLine |>.filter (fun line => !line.isEmpty)
      pure <|
        match lines with
        | [line] => .ok line
        | [] => .error "control-file-empty"
        | _ => .error "control-file-multiple-commands"
    catch _ =>
      pure (.error "control-file-unreadable")
  match fileResult with
  | .error detail =>
    LeanIn.Task.Async.ofIO (emitControl ctx seq "error" detail)
    pure (.error .noent)
  | .ok line =>
    match Control.parseCommand line with
    | .error detail =>
      LeanIn.Task.Async.ofIO (emitControl ctx seq "error" detail)
      pure (.error .noent)
    | .ok command =>
      match command with
      | .refreshBasic =>
        let refresher? ← LeanIn.Task.Async.ofIO ctx.refresher.get
        match refresher? with
        | none =>
          LeanIn.Task.Async.ofIO (emitControl ctx seq "error" "refresher-not-ready")
          pure (.error .noent)
        | some refresher =>
          match ← Refresher.refresh refresher primaryScope changedProvider with
          | .error _ =>
            LeanIn.Task.Async.ofIO (emitControl ctx seq "error" "refresh-failed")
            pure (.error .noent)
          | .ok outcome =>
            LeanIn.Task.Async.ofIO <|
              StatsCell.modify ctx.stats fun current =>
                { current with
                  controls := current.controls + 1
                  refreshes := current.refreshes + 1
                  notificationsEmitted :=
                    current.notificationsEmitted + outcome.emission.emitted
                  notificationsSuppressed :=
                    current.notificationsSuppressed + outcome.emission.suppressed.length }
            let notifStatus ← LeanIn.Task.Async.ofIO ctx.notificationStatusRef.get
            LeanIn.Task.Async.ofIO <|
              reportSafe ctx
                s!"REFRESH seq={seq} generation={outcome.report.generation} changed={outcome.report.changed.length} removed={outcome.report.removed.length} invalidations={outcome.invalidations.length} emitted={outcome.emission.emitted} suppressed={outcome.emission.suppressed.length} notifications={notifStatus}"
            LeanIn.Task.Async.ofIO (emitControl ctx seq "ok" "refresh-basic")
            pure (.error .noent)
      | .cacheFill observed path version =>
        let result ← LeanIn.Task.Async.ofIO <|
          StateCell.fillCache ctx.cell primaryScope observed path version
        LeanIn.Task.Async.ofIO <|
          StatsCell.modify ctx.stats fun current =>
            { current with
              controls := current.controls + 1
              cacheFills := current.cacheFills + 1
              cacheAccepts := current.cacheAccepts + (if result.accepted then 1 else 0)
              cacheRejects := current.cacheRejects + (if result.accepted then 0 else 1) }
        let snapshot? ← LeanIn.Task.Async.ofIO <|
          StateCell.snapshotFor? ctx.cell primaryScope
        LeanIn.Task.Async.ofIO <|
          reportSafe ctx
            s!"CACHE seq={seq} action=fill path={Control.pathToken path} observedGeneration={observed} version={version} accepted={if result.accepted then "true" else "false"} generation={result.generation} entry={entryToken snapshot? path}"
        LeanIn.Task.Async.ofIO (emitControl ctx seq "ok" "cache-fill")
        pure (.error .noent)
      | .cacheObserve path =>
        let snapshot? ← LeanIn.Task.Async.ofIO <|
          StateCell.snapshotFor? ctx.cell primaryScope
        let generation := snapshot?.map (fun snapshot => snapshot.generation) |>.getD 0
        LeanIn.Task.Async.ofIO <|
          StatsCell.modify ctx.stats fun current =>
            { current with controls := current.controls + 1 }
        LeanIn.Task.Async.ofIO <|
          reportSafe ctx
            s!"CACHE seq={seq} action=observe path={Control.pathToken path} generation={generation} entry={entryToken snapshot? path}"
        LeanIn.Task.Async.ofIO (emitControl ctx seq "ok" "cache-observe")
        pure (.error .noent)
      | .observe =>
        let state ← LeanIn.Task.Async.ofIO (StateCell.state ctx.cell)
        let primary? := Fuse.Mem.snapshotFor? state primaryScope
        let secondary? := Fuse.Mem.snapshotFor? state secondaryScope
        let generation := primary?.map (fun snapshot => snapshot.generation) |>.getD 0
        LeanIn.Task.Async.ofIO <|
          StatsCell.modify ctx.stats fun current =>
            { current with controls := current.controls + 1 }
        LeanIn.Task.Async.ofIO <|
          reportSafe ctx
            s!"STATE seq={seq} generation={generation} keepNode={nodeToken state ["dir", "keep.txt"]} changeNode={nodeToken state ["dir", "change.txt"]} removedNode={nodeToken state ["dir", "remove.txt"]} addedNode={nodeToken state ["added.txt"]} retiredCount={state.retiredNodeIds.length} metadataPrimary={metadataVersionToken primary? ["dir"]} metadataSecondary={metadataVersionToken secondary? ["dir"]}"
        LeanIn.Task.Async.ofIO (emitControl ctx seq "ok" "observe")
        pure (.error .noent)

private def rememberAttr (ctx : Context) (nodeId : NodeId) (attr : Attr) : IO Unit := do
  ctx.attrs.atomically do
    let current ← get
    set ((nodeId, attr) :: current.filter (fun entry => entry.1 != nodeId))

private def attrFor? (ctx : Context) (nodeId : NodeId) : IO (Option Attr) := do
  ctx.attrs.atomically do
    let found := (← get).find? (fun entry => entry.1 == nodeId)
    pure (found.map (fun entry => entry.2))

private def hasOpenHandle (ctx : Context) (nodeId : NodeId) : IO Bool := do
  ctx.cell.mutex.atomically do
    let state ← get
    pure (state.handles.handles.any (fun handle => handle.nodeId == nodeId))

/-- Remember node attributes observed in lookup/getattr replies and serve getattr from the
recorded attributes while a retired node still has an open handle (pinned content reads on an
existing fd). New path lookups still fail through the underlying handler. -/
private def normalizeResponse (ctx : Context) (request : Fuse.Request)
    (result : Except Fuse.Errno Fuse.Reply) : IO (Except Fuse.Errno Fuse.Reply) := do
  match result with
  | .ok (.entry entry) =>
    rememberAttr ctx entry.nodeid entry.attr
    pure result
  | .ok (.attr attrOut) =>
    rememberAttr ctx request.header.nodeid attrOut.attr
    pure result
  | .error .noent =>
    match request.body with
    | .getattr _ =>
      if ← hasOpenHandle ctx request.header.nodeid then
        match ← attrFor? ctx request.header.nodeid with
        | some attr =>
          pure (.ok (.attr
            { attrValid := 0
              attrValidNsec := 0
              dummy := 0
              attr := attr }))
        | none => pure result
      else pure result
    | _ => pure result
  | _ => pure result

private def countRequest (stats : StatsCell) (request : Fuse.Request) : IO Unit := do
  match request.body with
  | .open _ => StatsCell.modify stats fun current => { current with opens := current.opens + 1 }
  | .read _ => StatsCell.modify stats fun current => { current with reads := current.reads + 1 }
  | .release _ =>
    StatsCell.modify stats fun current => { current with releases := current.releases + 1 }
  | _ => pure ()

private def handleBase (ctx : Context) (base : Pump.Handler) (request : Fuse.Request)
    (context : Pump.InterruptContext) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := do
  LeanIn.Task.Async.ofIO (countRequest ctx.stats request)
  let result ← base.handle request context
  LeanIn.Task.Async.ofIO (normalizeResponse ctx request result)

private def newHandler (ctx : Context) (base : Pump.Handler) : Pump.Handler :=
  { handle := fun request context => do
      match request.body with
      | .lookup name =>
        if request.header.nodeid == 1 then
          match String.fromUTF8? name with
          | some decoded =>
            if decoded.startsWith Control.lookupPrefix then
              let suffix :=
                String.ofList (decoded.toList.drop Control.lookupPrefix.toList.length)
              match parseNatDigits suffix with
              | some seq => handleControl ctx seq
              | none =>
                LeanIn.Task.Async.ofIO (emitControl ctx 0 "error" "invalid-control-name")
                pure (.error .noent)
            else handleBase ctx base request context
          | none => handleBase ctx base request context
        else handleBase ctx base request context
      | _ => handleBase ctx base request context
    forget := fun nodeid nlookup => base.forget nodeid nlookup }

private def closeRefresher (ref : IO.Ref (Option Refresher)) : IO (List String) := do
  match ← ref.get with
  | none => pure []
  | some refresher =>
    try
      Refresher.close refresher
      pure []
    catch err =>
      pure [s!"closing refresher: {err}"]

private def devFusePresent : IO Bool := do
  try
    let _ ← System.FilePath.metadata "/dev/fuse"
    pure true
  catch _ =>
    pure false

private def run (mountpoint controlPath reportPath : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let report ← Reporter.new reportPath
  let pid ← IO.Process.getPID
  let toolVersion ←
    try Shim.mountToolVersion
    catch err => pure s!"unavailable({err})"
  let stop ←
    match ← Shim.StopDescriptor.create with
    | .ok stop => pure stop
    | .error errno =>
      report.emit
        s!"ERROR phase=stop-create mountTool={Shim.mountTool} mountpoint={mountpoint} errno={errno}"
      return 1
  match ← stop.installSignalHandlers with
  | .error errno =>
    let _ ← stop.close
    report.emit
      s!"ERROR phase=signal-install mountTool={Shim.mountTool} mountpoint={mountpoint} errno={errno}"
    return 1
  | .ok () => pure ()
  if !(← devFusePresent) then
    let _ ← stop.close
    let _ ← Shim.uninstallStopSignalHandlers
    report.emit
      s!"BLOCKED phase=open-fuse errno=2 detail=/dev/fuse is unavailable mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol=unknown mountpoint={mountpoint}"
    report.emit
      s!"DONE pid={pid} status=error cleanUnmount=ok mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol=unknown mountpoint={mountpoint}"
    return 1
  let (baseHandler, memMutex) ← Pump.newMemHandler initialState
  let cell := StateCell.ofMutex memMutex
  let refresherRef ← IO.mkRef (none : Option Refresher)
  let stats ← StatsCell.new
  let protocolRef ← IO.mkRef "unknown"
  let notificationStatusRef ← IO.mkRef "unknown"
  let readyEmitted ← IO.mkRef false
  let errorsRef ← IO.mkRef ([] : List String)
  let attrs ← Std.Mutex.new ([] : List (NodeId × Attr))
  let ctx : Context :=
    { cell := cell
      refresher := refresherRef
      controlFile := controlPath
      report := report
      stop := stop
      mountpoint := mountpoint
      protocolRef := protocolRef
      notificationStatusRef := notificationStatusRef
      stats := stats
      attrs := attrs
      errorsRef := errorsRef }
  let handler := newHandler ctx baseHandler
  let hooks : Pump.Hooks :=
    { onPump := fun pump => do
        try
          let refresher ← Refresher.new cell (Pump.toSink pump) 1
          refresherRef.set (some refresher)
        catch err =>
          errorsRef.modify fun errors => errors ++ [s!"refresher-create: {err}"]
          let _ ← stop.signal
      onNegotiated := fun protocol => do
        let text := s!"{protocol.major}.{protocol.minor}"
        protocolRef.set text
        let notifStatus :=
          if protocol.minor >= Fuse.Session.notificationMinMinor then "negotiated"
          else "unsupported"
        notificationStatusRef.set notifStatus
        let first ← readyEmitted.modifyGet fun emitted => (emitted, true)
        if !first then
          try
            report.emit
              s!"READY pid={pid} mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol={text} flags={protocol.flags} flags2={protocol.flags2} maxStackDepth={protocol.maxStackDepth} notifications={notifStatus} pump=leanin-iosource mountpoint={mountpoint}"
          catch err =>
            errorsRef.modify fun errors => errors ++ [s!"report: {err}"]
            let _ ← stop.signal
        else pure () }
  let config : Pump.Config :=
    { maxInFlight := 16, maxQueuedReplies := 16 }
  let options : Device.MountOptions :=
    { mountpoint := mountpoint
      fsname := "leanin-fuse-dynamic"
      writable := false }
  -- Sources bind to the calling carrier's loop, so drive the task on one caller-owned carrier
  -- loop: every pump step then submits on, and is polled by, that loop's owner.
  let pumpResult : Except Pump.Error Unit ←
    try
      let result ← LeanIn.Runtime.withCarrierLoop fun lp =>
        LeanIn.Runtime.runOn lp e
          (Device.runMountedAsync options stop config handler hooks)
      pure result
    catch err =>
      pure (.error (.cleanupFailed s!"exception: {err}"))
  LeanIn.Runtime.Io.stop
  let uninstallErrors : List String ←
    match ← Shim.uninstallStopSignalHandlers with
    | .ok () => pure []
    | .error errno => pure [s!"uninstall signals: errno {errno}"]
  match pumpResult with
  | .error (.mountFailed detail) =>
    let mut mountDetails := ← errorsRef.get
    mountDetails := mountDetails ++ uninstallErrors
    mountDetails := mountDetails ++ (← closeRefresher refresherRef)
    report.emit
      s!"BLOCKED phase=mount errno={mountDetailErrno detail} detail={detail} mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol=unknown mountpoint={mountpoint}"
    report.emit
      s!"DONE pid={pid} status=error cleanUnmount=ok mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol=unknown mountpoint={mountpoint}"
    for entry in mountDetails do
      report.emit s!"ERROR-DETAIL {entry}"
    return 1
  | _ => pure ()
  let mut details := ← errorsRef.get
  details := details ++ uninstallErrors
  details := details ++ (← closeRefresher refresherRef)
  let listedResult ← mountpointListed mountpoint
  let mut pumpOk := true
  match pumpResult with
  | .ok () => pure ()
  | .error err =>
    pumpOk := false
    details := details ++ [s!"pump: {Pump.Error.describe err}"]
  let mut mountpointGone := true
  match listedResult with
  | .ok listed =>
    if listed then
      mountpointGone := false
      details := details ++ ["mountpoint still listed in /proc/self/mountinfo"]
  | .error detail =>
    mountpointGone := false
    details := details ++ [detail]
  let unmountClean := pumpOk && mountpointGone
  let status := if unmountClean && details.isEmpty then "ok" else "error"
  let cleanText := if unmountClean then "ok" else "failed"
  let protocol ← protocolRef.get
  let notifStatus ← notificationStatusRef.get
  let snapshot? ← StateCell.snapshotFor? cell primaryScope
  let generation := snapshot?.map (fun snapshot => snapshot.generation) |>.getD 0
  let statsSnap ← StatsCell.snapshot stats
  report.emit
    s!"STATS pid={pid} generation={generation} opens={statsSnap.opens} reads={statsSnap.reads} releases={statsSnap.releases} controls={statsSnap.controls} refreshes={statsSnap.refreshes} cacheFills={statsSnap.cacheFills} cacheAccepts={statsSnap.cacheAccepts} cacheRejects={statsSnap.cacheRejects} notificationsEmitted={statsSnap.notificationsEmitted} notificationsSuppressed={statsSnap.notificationsSuppressed} notifications={notifStatus} protocol={protocol} mountTool={Shim.mountTool} mountpoint={mountpoint}"
  report.emit
    s!"DONE pid={pid} status={status} cleanUnmount={cleanText} mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol={protocol} mountpoint={mountpoint}"
  for detail in details do
    report.emit s!"ERROR-DETAIL {detail}"
  pure (if status == "ok" then 0 else 1)

def main (args : List String) : IO UInt32 := do
  match args with
  | [mountpoint, controlPath, reportPath] => run mountpoint controlPath reportPath
  | _ =>
    IO.eprintln "usage: leanin-fuse-dynamic-mount <mountpoint> <control-path> <report-path>"
    pure 2

end Server

end DynamicMounted
