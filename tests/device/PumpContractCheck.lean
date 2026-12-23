import Std
import Lean.Data.Json
import LeanIn
import LeanIn.Runtime.Io
import Fuse.Op
import Fuse.Wire
import Fuse.Session
import LeanInFuseDevice

/-!
# `leanin-fuse-pump-contract-check`

Executable behavior contract for the device pump, its generic `Source` boundary, the deterministic
`ScriptedSource`, and the real LeanIn `IoSource` bridge. Groups PUMP1 through PUMP16 exercise the
public `LeanInFuseDevice` API:

- PUMP1: invalid configuration refused before source or handler contact;
- PUMP2: one-request read sizing, INIT negotiation, protocol errors, and no frame coalescing;
- PUMP3: complete reply frames per write and short-write abort;
- PUMP4: separate fuse/stop readiness, losing-wait withdrawal, and in-flight read handling;
- PUMP5: bounded in-flight work and back-pressure;
- PUMP6: concurrent per-request tasks, out-of-order reply correlation, and forget callbacks;
- PUMP7: interrupt target signaling and absent-target `EAGAIN`;
- PUMP8: shutdown drain across stop/EOF/read-failure/DESTROY/write-failure and cleanup errors;
- PUMP9: real descriptor `IoSource` bridge under `Runtime.withCarrierLoop`/`runOn`;
- PUMP10: async `Pump.Handler` awaited directly with bounded admission and suspended handlers;
- PUMP11: `Handler.ofIO` sync-to-async adaptation and typed thrown-error mapping;
- PUMP12: `BlockingRunner`/`Handler.ofBlockingIO` off-carrier blocking handlers;
- PUMP13: `Pump.runBlocking` per-operation offload inside an async handler;
- PUMP14: cooperative `InterruptContext.awaitSignal` interrupt and stop wakeups;
- PUMP15: LeanIn `v0.32.1` pin, zero `#311` markers, and zero raw `LeanIn.Task.Cancel` usage audit;
- PUMP16: `Pump.Hooks.onStart` async startup ordering, success, typed failure, cleanup, and error
  precedence.

Each failing case prints `FAIL` and each group prints `ok` or `FAIL`; the process exits nonzero on
any failure. No case is skipped silently.
-/

namespace PumpContractCheck

open LeanInFuseDevice

instance instBEqExceptPumpContract [BEq α] [BEq β] : BEq (Except α β) where
  beq a b :=
    match a, b with
    | .ok x, .ok y => x == y
    | .error x, .error y => x == y
    | _, _ => false

structure CheckCase where
  label : String
  passed : Bool
  detail : String

structure CheckGroup where
  name : String
  cases : List CheckCase

private def okCase (label : String) : CheckCase :=
  { label, passed := true, detail := "" }

private def failCase (label : String) (detail : String) : CheckCase :=
  { label, passed := false, detail }

private def checkEq [BEq α] [Repr α] (label : String) (expected observed : α) : CheckCase :=
  if expected == observed then
    okCase label
  else
    failCase label s!"expected {repr expected}, observed {repr observed}"

private def checkCond (label : String) (condition : Bool) (detail : String) : CheckCase :=
  if condition then okCase label else failCase label detail

private def runGroups (groups : List CheckGroup) : IO Bool := do
  let mut total := 0
  let mut failures := 0
  for group in groups do
    let mut groupFailures := 0
    for c in group.cases do
      total := total + 1
      if !c.passed then
        failures := failures + 1
        groupFailures := groupFailures + 1
        IO.println s!"FAIL {group.name}/{c.label}: {c.detail}"
    let count := group.cases.length
    if count == 0 then
      IO.println s!"FAIL {group.name} (no cases ran)"
    else if groupFailures == 0 then
      IO.println s!"ok   {group.name} ({count} cases)"
    else
      IO.println s!"FAIL {group.name} ({groupFailures}/{count} cases failed)"
  if failures == 0 then
    IO.println s!"all contract checks passed ({total} cases)"
    pure true
  else
    IO.println s!"{failures} of {total} contract checks failed"
    pure false

private def bytesOf (xs : List Nat) : ByteArray :=
  ByteArray.mk (xs.map (fun n => UInt8.ofNat n)).toArray

private def bytesData (b : ByteArray) : List Nat :=
  b.data.toList.map (fun x => x.toNat)

private def describeBytes (b : ByteArray) : String :=
  s!"{repr (bytesData b)}"

private def describeBytesList (xs : List ByteArray) : String :=
  s!"{repr (xs.map bytesData)}"

private def checkBytes (label : String) (expected observed : ByteArray) : CheckCase :=
  if expected == observed then
    okCase label
  else
    failCase label s!"expected {describeBytes expected}, observed {describeBytes observed}"

private def checkBytesList (label : String) (expected observed : List ByteArray) : CheckCase :=
  if expected == observed then
    okCase label
  else
    failCase label s!"expected {describeBytesList expected}, observed {describeBytesList observed}"

private def nth? {α : Type} (xs : List α) (n : Nat) : Option α :=
  (xs.drop n).head?

private def mkRequest (unique nodeid : UInt64) (body : Fuse.RequestBody) : Fuse.Request :=
  { header :=
      { len := 0
        opcode := 0
        unique := unique
        nodeid := nodeid
        uid := 1000
        gid := 1000
        pid := 4321
        totalExtlen := 0
        padding := 0 }
    body := body }

private def initRequestFrame (unique : UInt64) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0
    (.init { major := 7, minor := 50, maxReadahead := 262144, flags := 7, flags2 := 28 }))

private def getattrRequestFrame (unique nodeid fh : UInt64) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique nodeid
    (.getattr { getattrFlags := 1, dummy := 2, fh := fh }))

private def forgetRequestFrame (unique nodeid nlookup : UInt64) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique nodeid (.forget { nlookup := nlookup }))

private def batchForgetRequestFrame (unique : UInt64) (items : List Fuse.ForgetOne) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0 (.batchForget { count := 0, dummy := 0 } items))

private def interruptRequestFrame (unique target : UInt64) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0 (.interrupt { unique := target }))

private def destroyRequestFrame (unique : UInt64) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0 .destroy)

private def unknownRequestFrame (unique : UInt64) (opcode : UInt32) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0 (.unknown opcode))

private def frameUnique? (frame : ByteArray) : Option UInt64 :=
  match Fuse.decodeOutHeader frame with
  | .ok header => some header.unique
  | .error _ => none

private def replyFramingOk (frame : ByteArray) : Bool :=
  match Fuse.decodeOutHeader frame with
  | .error _ => false
  | .ok header =>
      let payload := frame.extract Fuse.outHeaderSize frame.size
      header.len.toNat == frame.size &&
        header.len.toNat == Fuse.outHeaderSize + payload.size

private def replySuccessOk (frame : ByteArray) : Bool :=
  match Fuse.decodeOutHeader frame with
  | .error _ => false
  | .ok header => header.error == 0

private def describeOutHeader (frame : ByteArray) : String :=
  match Fuse.decodeOutHeader frame with
  | .ok header =>
      s!"len={header.len.toNat} error={header.error} unique={header.unique} size={frame.size}"
  | .error e => s!"decode-failed {repr e} size={frame.size}"

private def describeReplyFrames (frames : List ByteArray) : String :=
  "[" ++ String.intercalate "; " (frames.map describeOutHeader) ++ "]"

private def uniquesOfFrames (frames : List ByteArray) : List UInt64 :=
  frames.foldl (fun acc frame =>
    match frameUnique? frame with
    | some u => acc ++ [u]
    | none => acc) []

private def countU (u : UInt64) (us : List UInt64) : Nat :=
  us.foldl (fun n x => if x == u then n + 1 else n) 0

private def containsU (u : UInt64) (us : List UInt64) : Bool :=
  us.foldl (fun b x => b || x == u) false

private def indexU? (u : UInt64) (us : List UInt64) : Option Nat :=
  let rec go : List UInt64 → Nat → Option Nat
    | [], _ => none
    | x :: xs, i => if x == u then some i else go xs (i + 1)
  go us 0

private def framesFramingOk (frames : List ByteArray) : Bool :=
  frames.foldl (fun ok frame => ok && replyFramingOk frame) true

private def decodeInitOutOfFrame (frame : ByteArray) : Option Fuse.InitOut :=
  match Fuse.decodeOutHeader frame with
  | .error _ => none
  | .ok _ =>
      match Fuse.decodeInitOut (frame.extract Fuse.outHeaderSize frame.size) with
      | .ok out => some out
      | .error _ => none

private def describeAdoptResult : Except SourceFailure Source → String
  | .ok _ => "ok"
  | .error failure => s!"error {repr failure}"

private def describePumpResult : Except Pump.Error Unit → String
  | .ok () => "ok ()"
  | .error e => s!"error {repr e}"

private def pumpSucceeded : Except Pump.Error Unit → Bool
  | .ok () => true
  | .error _ => false

private def describeScripted (s : ScriptedSnapshot) : String :=
  s!"\{ closed := {s.closed}, closeCalls := {s.closeCalls}, rawFd := {repr s.rawFd}, \
      waitCalls := {s.waitCalls}, activeWaits := {s.activeWaits}, resumedWaits := {s.resumedWaits}, \
      failedWaits := {s.failedWaits}, withdrawnWaits := {s.withdrawnWaits}, \
      readCalls := {s.readCalls}, pendingReads := {s.pendingReads}, \
      queuedReadOutcomes := {s.queuedReadOutcomes}, writes := {describeBytesList s.writes}, \
      queuedWriteOutcomes := {s.queuedWriteOutcomes} }"

-- LeanIn orchestration helpers -----------------------------------------------------------------

private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx k⟩

private def sharedSpawnRoute {α : Type} (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (a : LeanIn.Task.Async α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => a.step k { ctx with resume := sharedRoute }⟩

private def newJoinUnit : IO (LeanIn.Task.Join Unit) :=
  (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))

-- Write observation and source probing ---------------------------------------------------------

private structure WriteTracker where
  state : Std.Mutex (Nat × List (Nat × LeanIn.Task.Join Unit))
  push : LeanIn.Task.Item → BaseIO Unit

private def WriteTracker.new (push : LeanIn.Task.Item → BaseIO Unit) : IO WriteTracker := do
  let state ← Std.Mutex.new ((0 : Nat), ([] : List (Nat × LeanIn.Task.Join Unit)))
  pure { state, push }

private def WriteTracker.noteWrite (t : WriteTracker) : IO Unit := do
  let resolved ← t.state.atomically do
    let (count, waiters) ← get
    let next := count + 1
    let now := waiters.filter (fun (target, _) => target <= next)
    let later := waiters.filter (fun (target, _) => !(target <= next))
    set (next, later)
    pure now
  for (_, j) in resolved do
    LeanIn.Task.Join.resolveFirst j t.push ()
  pure ()

private def WriteTracker.awaitAtLeast (t : WriteTracker) (n : Nat) :
    LeanIn.Task.Async Unit := do
  let join ← LeanIn.Task.Async.ofIO newJoinUnit
  let registered ← LeanIn.Task.Async.ofIO do
    t.state.atomically do
      let (count, waiters) ← get
      if count >= n then
        pure false
      else
        set (count, waiters ++ [(n, join)])
        pure true
  if registered then
    awaitJoin join
  else
    pure ()

private structure Probe where
  tracker : WriteTracker
  closed : Std.Mutex Bool
  writesAfterClose : Std.Mutex Nat
  closeCount : Std.Mutex Nat
  firstClose : LeanIn.Task.Join Unit
  push : LeanIn.Task.Item → BaseIO Unit
  gateEntered : Option (LeanIn.Task.Join Unit)
  gateRelease : Option (LeanIn.Task.Join Unit)

private def Probe.new (push : LeanIn.Task.Item → BaseIO Unit)
    (gateEntered gateRelease : Option (LeanIn.Task.Join Unit) := none) : IO Probe := do
  let tracker ← WriteTracker.new push
  let closed ← Std.Mutex.new (false : Bool)
  let writesAfterClose ← Std.Mutex.new (0 : Nat)
  let closeCount ← Std.Mutex.new (0 : Nat)
  let firstClose ← newJoinUnit
  pure { tracker, closed, writesAfterClose, closeCount, firstClose, push, gateEntered, gateRelease }

private def Probe.wrap (p : Probe) (base : Source) : Source :=
  { base with
    write := fun bytes => do
      match p.gateEntered with
      | some j =>
          let push ← LeanIn.Task.Async.push
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst j push ())
      | none => pure ()
      match p.gateRelease with
      | some j => let _ ← awaitJoin j; pure ()
      | none => pure ()
      let closedBefore ← LeanIn.Task.Async.ofIO
        (p.closed.atomically do pure (← get))
      if closedBefore then
        LeanIn.Task.Async.ofIO
          (p.writesAfterClose.atomically do
            let n ← get
            set (n + 1))
      let r ← base.write bytes
      LeanIn.Task.Async.ofIO (p.tracker.noteWrite)
      pure r
    close := do
      let isFirst ← LeanIn.Task.Async.ofIO do
        p.closed.atomically do set true
        let n ← p.closeCount.atomically do
          let n ← get
          set (n + 1)
          pure n
        pure (n == 0)
      if isFirst then
        LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst p.firstClose p.push ())
      base.close }

private def Probe.writesAfterCloseCount (p : Probe) : LeanIn.Task.Async Nat :=
  LeanIn.Task.Async.ofIO (p.writesAfterClose.atomically do pure (← get))

private def Probe.isClosed (p : Probe) : LeanIn.Task.Async Bool :=
  LeanIn.Task.Async.ofIO (p.closed.atomically do pure (← get))

private def startPump (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (config : Pump.Config) (fuse stop : Source) (handler : Pump.Handler)
    (hooks : Pump.Hooks := {}) :
    LeanIn.Task.Async (Pump × LeanIn.Task.Task (Except Pump.Error Unit)) := do
  let pump ← LeanIn.Task.Async.ofIO (Pump.new config fuse stop handler hooks)
  let task ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute pump.runAsync)
  pure (pump, task)

private def countingHook (count : Std.Mutex Nat) (outcome : Except String Unit := .ok ()) :
    Pump.Hooks :=
  { onShutdown := do
      count.atomically do
        let n ← get
        set (n + 1)
      pure outcome }

private def hookCountOf (count : Std.Mutex Nat) : LeanIn.Task.Async Nat :=
  LeanIn.Task.Async.ofIO (count.atomically do pure (← get))

private def signalFuseReady (fuseS stopS : ScriptedSource) : LeanIn.Task.Async Unit := do
  let _ ← fuseS.awaitWaitersAtLeast 1
  let _ ← stopS.awaitWaitersAtLeast 1
  fuseS.signalReadable

private def pushReadIO (s : ScriptedSource) (bytes : ByteArray) : LeanIn.Task.Async Unit := do
  let _ ← LeanIn.Task.Async.ofIO (s.pushRead bytes)
  pure ()

private def pushEofIO (s : ScriptedSource) : LeanIn.Task.Async Unit := do
  let _ ← LeanIn.Task.Async.ofIO (s.pushEof)
  pure ()

private def pushReadFailureIO (s : ScriptedSource) (failure : SourceFailure) :
    LeanIn.Task.Async Unit := do
  let _ ← LeanIn.Task.Async.ofIO (s.pushReadFailure failure)
  pure ()

private def defaultHandler : Pump.Handler :=
  { handle := fun _ _ => pure (.ok .empty) }

private def withFreshPump {α : Type} (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (config : Pump.Config := {})
    (handler : Pump.Handler := defaultHandler)
    (hooks : Pump.Hooks := {})
    (probeGated : Bool := false)
    (body : ScriptedSource → ScriptedSource → Probe → Pump →
      LeanIn.Task.Task (Except Pump.Error Unit) → LeanIn.Task.Async α) :
    LeanIn.Task.Async α := do
  let fuseS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
  let stopS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
  let probe ← LeanIn.Task.Async.ofIO do
    if probeGated then
      let entered ← newJoinUnit
      let release ← newJoinUnit
      Probe.new sharedRoute (some entered) (some release)
    else
      Probe.new sharedRoute
  let fuse := probe.wrap fuseS.source
  let stop := stopS.source
  let (pump, task) ← startPump sharedRoute config fuse stop handler hooks
  body fuseS stopS probe pump task

-- PUMP1: invalid configuration refused before contact -----------------------------------------

private def pump1Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP1 invalid configuration refused before contact"
  let handlerCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let handler : Pump.Handler :=
    Pump.Handler.ofIO (fun _ _ => do
      handlerCalls.atomically do
        let n ← get
        set (n + 1)
      pure (.ok .empty))
  let runOne (config : Pump.Config) : LeanIn.Task.Async (List CheckCase) := do
    let fuseS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
    let stopS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
    let pump ← LeanIn.Task.Async.ofIO (Pump.new config fuseS.source stopS.source handler)
    let beforeFuse ← LeanIn.Task.Async.ofIO fuseS.snapshot
    let beforeStop ← LeanIn.Task.Async.ofIO stopS.snapshot
    let result ← sharedSpawnRoute sharedRoute pump.runAsync
    let afterFuse ← LeanIn.Task.Async.ofIO fuseS.snapshot
    let afterStop ← LeanIn.Task.Async.ofIO stopS.snapshot
    let calls ← LeanIn.Task.Async.ofIO (handlerCalls.atomically do pure (← get))
    pure
      [ checkCond s!"{config.maxInFlight}/{config.maxQueuedReplies} new performs no contact"
          (beforeFuse.waitCalls == 0 && beforeFuse.readCalls.isEmpty &&
            beforeFuse.writes.isEmpty && beforeFuse.closeCalls == 0 &&
            beforeStop.waitCalls == 0 && beforeStop.readCalls.isEmpty &&
            beforeStop.writes.isEmpty && beforeStop.closeCalls == 0)
          s!"fuse {describeScripted beforeFuse}; stop {describeScripted beforeStop}"
      , checkEq s!"{config.maxInFlight}/{config.maxQueuedReplies} runAsync returns invalidConfig"
          (Except.error (Pump.Error.invalidConfig config.maxInFlight config.maxQueuedReplies))
          result
      , checkEq s!"{config.maxInFlight}/{config.maxQueuedReplies} zero fuse waits/reads/writes/closes"
          (0 : Nat) (afterFuse.waitCalls + afterFuse.readCalls.length +
            afterFuse.writes.length + afterFuse.closeCalls)
      , checkEq s!"{config.maxInFlight}/{config.maxQueuedReplies} zero stop waits/reads/writes/closes"
          (0 : Nat) (afterStop.waitCalls + afterStop.readCalls.length +
            afterStop.writes.length + afterStop.closeCalls)
      , checkEq s!"{config.maxInFlight}/{config.maxQueuedReplies} zero handler calls"
          (0 : Nat) calls ]
  let cases0 ← runOne { maxInFlight := 0, maxQueuedReplies := 16 }
  let cases1 ← runOne { maxInFlight := 16, maxQueuedReplies := 0 }
  let runCase (config : Pump.Config) (label : String) : LeanIn.Task.Async (List CheckCase) := do
    let fuseS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
    let stopS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
    let pump ← LeanIn.Task.Async.ofIO (Pump.new config fuseS.source stopS.source handler)
    let result ← LeanIn.Task.Async.ofIO pump.run
    let sf ← LeanIn.Task.Async.ofIO fuseS.snapshot
    let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
    pure
      [ checkEq s!"run refuses {label} with invalidConfig"
          (Except.error (Pump.Error.invalidConfig config.maxInFlight config.maxQueuedReplies))
          result
      , checkEq s!"run {label} contacts neither source"
          (0 : Nat) (sf.waitCalls + sf.readCalls.length + sf.writes.length + sf.closeCalls +
            ss.waitCalls + ss.readCalls.length + ss.writes.length + ss.closeCalls) ]
  let casesRun0 ← runCase { maxInFlight := 0, maxQueuedReplies := 16 } "maxInFlight=0"
  let casesRun1 ← runCase { maxInFlight := 16, maxQueuedReplies := 0 } "maxQueuedReplies=0"
  let calls ← LeanIn.Task.Async.ofIO (handlerCalls.atomically do pure (← get))
  pure { name, cases := cases0 ++ cases1 ++ casesRun0 ++ casesRun1 ++
    [checkEq "handler observed zero calls across all invalid-config runs" (0 : Nat) calls] }

-- PUMP2: one-request read sizing, INIT negotiation, protocol errors ----------------------------

private def pump2ProtocolCase (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (label : String) (malformed : ByteArray) : LeanIn.Task.Async (List CheckCase) := do
  let calls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let handler : Pump.Handler :=
    Pump.Handler.ofIO (fun _ _ => do
      calls.atomically do let n ← get; set (n + 1)
      pure (.ok .empty))
  withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 } handler {} false
    fun fuseS stopS _probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      let initial ← LeanIn.Task.Async.ofIO fuseS.snapshot
      pushReadIO fuseS malformed
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let callCount ← LeanIn.Task.Async.ofIO (calls.atomically do pure (← get))
      let accepted := match result with
        | .error (.protocolError detail) => !detail.isEmpty
        | _ => false
      pure
        [ checkCond s!"{label}: typed protocolError with diagnostic detail" accepted
            s!"observed {describePumpResult result}"
        , checkBytesList s!"{label}: no reply frame written" ([] : List ByteArray) fs.writes
        , checkEq s!"{label}: no handler called" (0 : Nat) callCount
        , checkCond s!"{label}: initial read size is at least 8192"
            (initial.readCalls.length == 1 && initial.readCalls.head?.getD 0 >= 8192)
            s!"readCalls {initial.readCalls}"
        , checkEq s!"{label}: fuse closed exactly once on drain" (1 : Nat) fs.closeCalls
        , checkEq s!"{label}: stop closed exactly once on drain" (1 : Nat) ss.closeCalls
        , checkEq s!"{label}: fuse marked closed on drain" true fs.closed
        , checkEq s!"{label}: stop marked closed on drain" true ss.closed ]

private def pump2Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP2 one-request read sizing and INIT negotiation"
  let abi ← LeanIn.Task.Async.ofIO LeanInFuseDevice.Shim.abi
  let baseSize := max Fuse.minReadBuffer abi.minReadBuffer
  let mut cases : List CheckCase :=
    [ checkEq "readBufferSizeFor default maxWrite 131072 is 135208"
        (135208 : Nat) (Pump.readBufferSizeFor baseSize (some 131072))
    , checkEq "readBufferSizeFor caps at IoSource.maxReadSize 4194304"
        (4194304 : Nat) (Pump.readBufferSizeFor baseSize (some 0xFFFFFFFF))
    , checkCond "readBufferSizeFor without negotiation is at least base"
        (Pump.readBufferSizeFor baseSize none >= 8192 &&
          Pump.readBufferSizeFor baseSize none >= abi.minReadBuffer)
        s!"base {baseSize}, observed {Pump.readBufferSizeFor baseSize none}" ]
  let seen ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List UInt64))
  let handler : Pump.Handler :=
    Pump.Handler.ofIO (fun req _ => do
      seen.atomically do
        let xs ← get
        set (xs ++ [req.header.unique])
      pure (.ok .empty))
  let valid ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 } handler {} false
    fun fuseS stopS probe _pump task => do
      let u0 : UInt64 := 0x201
      let u1 : UInt64 := 0x202
      let u2 : UInt64 := 0x203
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      let snap1 ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let firstSize := snap1.readCalls.head?.getD 0
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      let snap2 ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let fsNow ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let initFrame := fsNow.writes.head?.getD ByteArray.empty
      let initHeader? := match Fuse.decodeOutHeader initFrame with
        | .ok h => some h | .error _ => none
      let negotiated? := decodeInitOutOfFrame initFrame
      let expectedNext? := negotiated?.map fun out =>
        Pump.readBufferSizeFor baseSize (some out.maxWrite)
      let secondSize? := nth? snap2.readCalls 1
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← probe.tracker.awaitAtLeast 2
      let _ ← fuseS.awaitReadPending
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushReadIO fuseS (getattrRequestFrame u2 20 2)
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let observedUniques ← LeanIn.Task.Async.ofIO (seen.atomically do pure (← get))
      let replyUniques := uniquesOfFrames fs.writes
      let nextMatches :=
        match expectedNext?, secondSize? with
        | some expected, some observed => expected == observed
        | _, _ => false
      pure
        [ checkCond "INIT reply header binds to requesting unique u0"
            (match initHeader? with
              | some h => h.unique == u0 && h.error == 0 && h.len.toNat == initFrame.size
              | none => false)
            s!"header {describeOutHeader initFrame}"
        , checkCond "initial read size is at least 8192 and at least Shim.abi.minReadBuffer"
            (firstSize >= 8192 && firstSize >= abi.minReadBuffer && firstSize == baseSize)
            s!"first read {firstSize}, abi min {abi.minReadBuffer}, base {baseSize}"
        , checkEq "first read size equals max(8192, minReadBuffer)" baseSize firstSize
        , checkEq "INIT reply negotiates default maxWrite 131072"
            (some (131072 : UInt32)) (negotiated?.map (·.maxWrite))
        , checkCond "next read size equals readBufferSizeFor minReadBuffer (some negotiated maxWrite)"
            nextMatches
            s!"expected {repr expectedNext?}, observed {repr secondSize?}"
        , checkEq "negotiated next read size is 135208" (some (135208 : Nat)) secondSize?
        , checkEq "two requests require two reads (INIT + u1 + u2 = 3 reads)"
            (3 : Nat) fs.readCalls.length
        , checkEq "each request frame was dispatched once in order" [u1, u2] observedUniques
        , checkEq "one reply frame per request with unique correlation" [u0, u1, u2] replyUniques
        , checkCond "every reply frame is whole with len = size = 16 + payload"
            (framesFramingOk fs.writes) (describeReplyFrames fs.writes)
        , checkCond "pump returns ok after stop readiness" (pumpSucceeded result)
            (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  cases := cases ++ valid
  let malformedShort := bytesOf [1, 2, 3]
  let baseFrame := getattrRequestFrame 0x204 10 1
  let malformedLen := baseFrame.append (bytesOf [0])
  cases := cases ++ (← pump2ProtocolCase sharedRoute "short header" malformedShort)
  cases := cases ++ (← pump2ProtocolCase sharedRoute "header length mismatch" malformedLen)
  pure { name, cases }

-- PUMP3: complete reply per write and short-write abort ---------------------------------------

private def pump3Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP3 complete reply per write and short-write abort"
  let mut cases : List CheckCase := []
  let u0 : UInt64 := 0x301
  let u1 : UInt64 := 0x302
  let u2 : UInt64 := 0x303
  let payload1 := bytesOf [0xAA, 0xBB, 0xCC, 0xDD]
  let handler : Pump.Handler :=
    { handle := fun req _ =>
        if req.header.unique == u1 then
          pure (.ok (.data payload1))
        else if req.header.unique == u2 then
          pure (.error .inval)
        else
          pure (.ok .empty) }
  let framing ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 } handler {} false
    fun fuseS stopS _probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← fuseS.awaitReadPending
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushReadIO fuseS (getattrRequestFrame u2 20 2)
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let writes := fs.writes
      let f0 := nth? writes 0 |>.getD ByteArray.empty
      let f1 := nth? writes 1 |>.getD ByteArray.empty
      let f2 := nth? writes 2 |>.getD ByteArray.empty
      let h1? := match Fuse.decodeOutHeader f1 with | .ok h => some h | .error _ => none
      let h2? := match Fuse.decodeOutHeader f2 with | .ok h => some h | .error _ => none
      pure
        [ checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "one write per reply (INIT, u1, u2): 3 write entries" (3 : Nat) writes.length
        , checkCond "INIT reply is complete and framed"
            (replyFramingOk f0 && replySuccessOk f0) (describeOutHeader f0)
        , checkCond "u1 reply is one frame with unique=u1, error=0, len=frame size"
            (match h1? with
              | some h => h.unique == u1 && h.error == 0 &&
                  h.len.toNat == f1.size &&
                  h.len.toNat == Fuse.outHeaderSize + payload1.size
              | none => false)
            s!"{describeOutHeader f1}, payload expected {describeBytes payload1}"
        , checkBytes "u1 reply header+payload concatenated in single write; payload equals handler data"
            payload1 (f1.extract Fuse.outHeaderSize f1.size)
        , checkCond "u1 reply first 16 bytes are the encoded out header"
            (f1.extract 0 Fuse.outHeaderSize ==
              Fuse.encodeOutHeader
                { len := UInt32.ofNat f1.size
                  error := 0
                  unique := u1 })
            (describeOutHeader f1)
        , checkCond "u2 error reply is one 16-byte frame with unique=u2, error=-22"
            (match h2? with
              | some h => h.unique == u2 && h.error == Fuse.Errno.inval.toInt32 &&
                  h.len.toNat == Fuse.outHeaderSize && f2.size == Fuse.outHeaderSize
              | none => false)
            s!"{describeOutHeader f2}, expected error {Fuse.Errno.inval.toInt32}"
        , checkEq "u2 error reply carries no payload" (0 : Nat) (f2.size - Fuse.outHeaderSize) ]
  cases := cases ++ framing
  let uS : UInt64 := 0x304
  let uUnknown : UInt64 := 0x309
  let enteredU1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let releaseU1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let interruptedU1 ← LeanIn.Task.Async.ofIO (Std.Mutex.new (false : Bool))
  let hookCount ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let shortHandler : Pump.Handler :=
    { handle := fun req ctx => do
        if req.header.unique == uS then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve enteredU1 sharedRoute ())
          let _ ← awaitJoin releaseU1
          let i ← LeanIn.Task.Async.ofIO ctx.interrupted
          LeanIn.Task.Async.ofIO (interruptedU1.atomically do set i)
          pure (.ok .empty)
        else
          pure (.ok .empty) }
  let hooks := countingHook hookCount
  let shortCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      shortHandler hooks true
    fun fuseS stopS probe _pump task => do
      let _ ← fuseS.awaitWaitersAtLeast 1
      let _ ← stopS.awaitWaitersAtLeast 1
      fuseS.signalReadable
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      match probe.gateEntered with
      | some j => let _ ← awaitJoin j; pure ()
      | none => pure ()
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (unknownRequestFrame uUnknown 999)
      let _ ← fuseS.awaitReadPending
      let midPump ← LeanIn.Task.Async.ofIO _pump.snapshot
      fuseS.clearReady
      pushReadIO fuseS (getattrRequestFrame uS 10 1)
      let _ ← awaitJoin enteredU1
      LeanIn.Task.Async.ofIO (fuseS.pushShortWrite 7)
      let _ ← LeanIn.Task.Async.ofIO
        (match probe.gateRelease with
          | some j => LeanIn.Task.Join.resolve j sharedRoute ()
          | none => pure ())
      let _ ← awaitJoin probe.firstClose
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst releaseU1 sharedRoute ())
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let interrupted ← LeanIn.Task.Async.ofIO (interruptedU1.atomically do pure (← get))
      let hooksRan ← hookCountOf hookCount
      let writesAfter ← probe.writesAfterCloseCount
      let initFrame := fs.writes.head?.getD ByteArray.empty
      let initLen := match Fuse.decodeOutHeader initFrame with
        | .ok h => h.len.toNat | .error _ => 0
      let expected? := match result with
        | .error (.shortWrite expected accepted) => some (expected, accepted)
        | _ => none
      pure
        [ checkCond "pump returns typed shortWrite with expected frame size and accepted count"
            (match expected? with
              | some (expected, accepted) =>
                  expected == initFrame.size && expected == initLen && expected == 80 && accepted == 7
              | none => false)
            s!"observed {describePumpResult result}, init size {initFrame.size}"
        , checkEq "only the short-write attempt is written (no retry or remainder)"
            (1 : Nat) fs.writes.length
        , checkEq "queued replies were present before the short write (INIT + unknown)"
            (2 : Nat) midPump.queuedReplies
        , checkEq "no reply written after close" (0 : Nat) writesAfter
        , checkCond "pending request context was signaled interrupted before close" interrupted
            s!"observed {interrupted}"
        , checkEq "fuse closed exactly once despite abort and finish overlap" (1 : Nat) fs.closeCalls
        , checkEq "stop closed exactly once" (1 : Nat) ss.closeCalls
        , checkEq "onShutdown ran exactly once" (1 : Nat) hooksRan ]
  cases := cases ++ shortCases
  pure { name, cases }

-- PUMP4: separate readiness, withdrawal, no read after stop, in-flight read --------------------

private def pump4Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP4 separate fuse/stop readiness and withdrawal"
  let mut cases : List CheckCase := []

  let caseA ← withFreshPump sharedRoute {} defaultHandler {} false
    fun fuseS stopS _probe _pump task => do
      let _ ← fuseS.awaitWaitersAtLeast 1
      let _ ← stopS.awaitWaitersAtLeast 1
      stopS.signalReadable
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      pure
        [ checkCond "stop made ready while fuse wait pending returns ok" (pumpSucceeded result)
            (describePumpResult result)
        , checkCond "fuse wait withdrawal won (withdrawnWaits >= 1)"
            (fs.withdrawnWaits >= 1) (describeScripted fs)
        , checkEq "fuse wait never resumed after withdrawal" (0 : Nat) fs.resumedWaits
        , checkEq "no read issued after stop readiness" ([] : List Nat) fs.readCalls
        , checkBytesList "no reply written" ([] : List ByteArray) fs.writes
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  cases := cases ++ caseA

  -- Stop becomes ready on the fuse readiness completion before any read is issued.
  let hookCountB ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let fuseSB ← LeanIn.Task.Async.ofIO ScriptedSource.new
  let stopSB ← LeanIn.Task.Async.ofIO ScriptedSource.new
  let fuseWrappedB : Source :=
    { fuseSB.source with
      waitReadyWithdrawable := fun readable writable resume =>
        fuseSB.source.waitReadyWithdrawable readable writable fun result => do
          stopSB.signalReadable
          resume result }
  let pumpB ← LeanIn.Task.Async.ofIO
    (Pump.new {} fuseWrappedB stopSB.source
      { handle := fun _ _ => pure (.ok .empty) } (countingHook hookCountB))
  let taskB ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute pumpB.runAsync)
  let _ ← fuseSB.awaitWaitersAtLeast 1
  let _ ← stopSB.awaitWaitersAtLeast 1
  fuseSB.signalReadable
  let resultB ← LeanIn.Task.Async.await taskB
  let fsB ← LeanIn.Task.Async.ofIO fuseSB.snapshot
  let ssB ← LeanIn.Task.Async.ofIO stopSB.snapshot
  cases := cases ++
    [ checkCond "stop becoming ready when fuse wait completes suppresses the read"
        (pumpSucceeded resultB) (describePumpResult resultB)
    , checkEq "no read issued when stop wins at readiness completion" ([] : List Nat) fsB.readCalls
    , checkEq "fuse closed once in completion-race case" (1 : Nat) fsB.closeCalls
    , checkEq "stop closed once in completion-race case" (1 : Nat) ssB.closeCalls ]

  -- Fuse wins, stop wait withdrawn, exactly one read; stop ready while read parked.
  let caseC ← withFreshPump sharedRoute {} defaultHandler {} false
    fun fuseS stopS _probe _pump task => do
      let _ ← fuseS.awaitWaitersAtLeast 1
      let _ ← stopS.awaitWaitersAtLeast 1
      fuseS.signalReadable
      let _ ← fuseS.awaitReadPending
      let fs1 ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss1 ← LeanIn.Task.Async.ofIO stopS.snapshot
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      let fsParked ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let _ ← LeanIn.Task.Async.ofIO fuseS.pushEof
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      pure
        [ checkCond "fuse wins readiness and pump stops on EOF cleanly" (pumpSucceeded result)
            (describePumpResult result)
        , checkEq "exactly one read issued when fuse wins" (1 : Nat) fs1.readCalls.length
        , checkCond "stop readiness wait withdrawn when fuse wins (withdrawnWaits >= 1)"
            (ss1.withdrawnWaits >= 1) (describeScripted ss1)
        , checkEq "stop wait never resumed after withdrawal" (0 : Nat) ss1.resumedWaits
        , checkEq "stop source never read" ([] : List Nat) ss1.readCalls
        , checkEq "stop ready while read parked does not withdraw the read"
            (1 : Nat) fsParked.pendingReads
        , checkEq "read stays open until source result while stop ready"
            (0 : Nat) fsParked.closeCalls
        , checkEq "no extra read after parked read completes" (1 : Nat) fs.readCalls.length
        , checkEq "fuse closed once after parked read drains" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls
        , checkBytesList "no reply written for EOF" ([] : List ByteArray) fs.writes ]
  cases := cases ++ caseC
  pure { name, cases }

-- PUMP5: bounded in-flight work ----------------------------------------------------------------

private def pump5Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP5 bounded in-flight work"
  let u0 : UInt64 := 0x501
  let u1 : UInt64 := 0x502
  let u2 : UInt64 := 0x503
  let u3 : UInt64 := 0x504
  let entered1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let entered2 ← LeanIn.Task.Async.ofIO newJoinUnit
  let entered3 ← LeanIn.Task.Async.ofIO newJoinUnit
  let release1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let release2 ← LeanIn.Task.Async.ofIO newJoinUnit
  let release3 ← LeanIn.Task.Async.ofIO newJoinUnit
  let active ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let maxActive ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let seen ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List UInt64))
  let handler : Pump.Handler :=
    { handle := fun req _ => do
        let u := req.header.unique
        LeanIn.Task.Async.ofIO (seen.atomically do let xs ← get; set (xs ++ [u]))
        LeanIn.Task.Async.ofIO (active.atomically do let n ← get; set (n + 1))
        LeanIn.Task.Async.ofIO (active.atomically do
          let n ← get
          maxActive.atomically do
            let m ← get
            if n > m then set n)
        if u == u1 then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve entered1 sharedRoute ())
        else if u == u2 then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve entered2 sharedRoute ())
        else if u == u3 then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve entered3 sharedRoute ())
        let _ ← awaitJoin
          (if u == u1 then release1 else if u == u2 then release2 else release3)
        LeanIn.Task.Async.ofIO (active.atomically do let n ← get; set (n - 1))
        pure (.ok .empty) }
  let cases ← withFreshPump sharedRoute { maxInFlight := 2, maxQueuedReplies := 8 } handler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← awaitJoin entered1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u2 20 2)
      let _ ← awaitJoin entered2
      let _ ← stopS.awaitWaitersAtLeast 1
      let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (getattrRequestFrame u3 30 3))
      let fsMid ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let pMid ← LeanIn.Task.Async.ofIO _pump.snapshot
      let activeMid ← LeanIn.Task.Async.ofIO (active.atomically do pure (← get))
      let maxMid ← LeanIn.Task.Async.ofIO (maxActive.atomically do pure (← get))
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve release1 sharedRoute ())
      let _ ← awaitJoin entered3
      let fsAfter ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let maxAfterOne ← LeanIn.Task.Async.ofIO (maxActive.atomically do pure (← get))
      fuseS.clearReady
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve release2 sharedRoute ())
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve release3 sharedRoute ())
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let seenFinal ← LeanIn.Task.Async.ofIO (seen.atomically do pure (← get))
      let activeFinal ← LeanIn.Task.Async.ofIO (active.atomically do pure (← get))
      let maxFinal ← LeanIn.Task.Async.ofIO (maxActive.atomically do pure (← get))
      let finalUniques := uniquesOfFrames fs.writes
      pure
        [ checkEq "at bound: exactly maxInFlight=2 requests pending"
            (2 : Nat) pMid.pendingUniques.length
        , checkEq "at bound: inFlight snapshot is 2" (2 : Nat) pMid.inFlight
        , checkEq "at bound: two blocked handlers active" (2 : Nat) activeMid
        , checkEq "at bound: maximum active handlers is 2" (2 : Nat) maxMid
        , checkEq "at bound: read calls stayed at INIT + 2 admitted requests (3)"
            (3 : Nat) fsMid.readCalls.length
        , checkEq "at bound: queued next request outcome remains unread (1)"
            (1 : Nat) fsMid.queuedReadOutcomes
        , checkCond "at bound: pending uniques are u1 and u2"
            (pMid.pendingUniques.contains u1 && pMid.pendingUniques.contains u2)
            s!"pending {repr pMid.pendingUniques}"
        , checkEq "after one handler settles the next read occurs (4 reads)"
            (4 : Nat) fsAfter.readCalls.length
        , checkCond "bound never exceeded: max active stays <= 2"
            (maxAfterOne <= 2) s!"observed max active {maxAfterOne}"
        , checkCond "pump returns ok after stop readiness" (pumpSucceeded result)
            (describePumpResult result)
        , checkEq "all three request handlers observed" [u1, u2, u3] seenFinal
        , checkEq "final active handlers is 0" (0 : Nat) activeFinal
        , checkEq "final max active handlers is 2" (2 : Nat) maxFinal
        , checkEq "no read after stop readiness (still 4 reads)"
            (4 : Nat) fs.readCalls.length
        , checkEq "replies written for INIT + all three requests"
            (4 : Nat) fs.writes.length
        , checkEq "every reply unique appears once"
            ([u0, u1, u2, u3].foldl (fun ok u => ok && countU u finalUniques == 1) true)
            true
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  pure { name, cases }

-- PUMP6: concurrent per-request tasks, out-of-order correlation, forget ------------------------

private def pump6Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP6 per-request tasks, out-of-order correlation, forget callbacks"
  let mut cases : List CheckCase := []
  let u0 : UInt64 := 0x601
  let u1 : UInt64 := 0x602
  let u2 : UInt64 := 0x603
  let payload1 := bytesOf [0x11, 0x12, 0x13, 0x14]
  let payload2 := bytesOf [0x21, 0x22, 0x23, 0x24]
  let entered1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let entered2 ← LeanIn.Task.Async.ofIO newJoinUnit
  let release1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let release2 ← LeanIn.Task.Async.ofIO newJoinUnit
  let active ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let maxActive ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let handler : Pump.Handler :=
    { handle := fun req _ => do
        if req.header.unique == u1 then
          LeanIn.Task.Async.ofIO (active.atomically do let n ← get; set (n + 1))
          LeanIn.Task.Async.ofIO (active.atomically do
            let n ← get
            maxActive.atomically do let m ← get; if n > m then set n)
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve entered1 sharedRoute ())
          let _ ← awaitJoin release1
          LeanIn.Task.Async.ofIO (active.atomically do let n ← get; set (n - 1))
          pure (.ok (.data payload1))
        else if req.header.unique == u2 then
          LeanIn.Task.Async.ofIO (active.atomically do let n ← get; set (n + 1))
          LeanIn.Task.Async.ofIO (active.atomically do
            let n ← get
            maxActive.atomically do let m ← get; if n > m then set n)
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve entered2 sharedRoute ())
          let _ ← awaitJoin release2
          LeanIn.Task.Async.ofIO (active.atomically do let n ← get; set (n - 1))
          pure (.ok (.data payload2))
        else
          pure (.ok .empty) }
  let conc ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 } handler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← awaitJoin entered1
      let _ ← fuseS.awaitReadPending
      fuseS.clearReady
      pushReadIO fuseS (getattrRequestFrame u2 20 2)
      let _ ← awaitJoin entered2
      let _ ← stopS.awaitWaitersAtLeast 1
      let activeBoth ← LeanIn.Task.Async.ofIO (active.atomically do pure (← get))
      let maxBoth ← LeanIn.Task.Async.ofIO (maxActive.atomically do pure (← get))
      let pMid ← LeanIn.Task.Async.ofIO _pump.snapshot
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve release2 sharedRoute ())
      let _ ← probe.tracker.awaitAtLeast 2
      let fsMid ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let pAfterU2 ← LeanIn.Task.Async.ofIO _pump.snapshot
      let frameU2 := nth? fsMid.writes 1 |>.getD ByteArray.empty
      let headerU2? := match Fuse.decodeOutHeader frameU2 with
        | .ok h => some h | .error _ => none
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve release1 sharedRoute ())
      let _ ← probe.tracker.awaitAtLeast 3
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      let result ← LeanIn.Task.Async.await task
      let fsFinal ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let activeFinal ← LeanIn.Task.Async.ofIO (active.atomically do pure (← get))
      let uniques := uniquesOfFrames fsFinal.writes
      let u2BeforeU1 :=
        match indexU? u2 uniques, indexU? u1 uniques with
        | some i2, some i1 => i2 < i1
        | _, _ => false
      let payloadU2 := frameU2.extract Fuse.outHeaderSize frameU2.size
      let frameU1 := nth? fsFinal.writes 2 |>.getD ByteArray.empty
      let payloadU1 := frameU1.extract Fuse.outHeaderSize frameU1.size
      pure
        [ checkEq "both handlers run concurrently as separate LeanIn tasks (active=2)"
            (2 : Nat) activeBoth
        , checkEq "maximum concurrent handlers is 2" (2 : Nat) maxBoth
        , checkEq "both requests pending before either settles" (2 : Nat) pMid.pendingUniques.length
        , checkCond "u2 settles first and reply frame binds unique=u2 and u2 payload"
            (match headerU2? with
              | some h => h.unique == u2 && h.error == 0 && h.len.toNat == frameU2.size &&
                  payloadU2 == payload2
              | none => false)
            s!"{describeOutHeader frameU2}, payload {describeBytes payloadU2}"
        , checkEq "after u2 settles only u1 remains pending" [u1] pAfterU2.pendingUniques
        , checkEq "after u2 settles inFlight is 1" (1 : Nat) pAfterU2.inFlight
        , checkCond "out-of-order replies: u2 written before u1" u2BeforeU1
            s!"reply uniques {repr uniques}"
        , checkBytes "u1 reply frame binds to u1 and u1 payload"
            payload1 payloadU1
        , checkEq "exactly one reply per request (INIT + u2 + u1)" [u0, u2, u1] uniques
        , checkCond "every reply frame is whole with len = size"
            (framesFramingOk fsFinal.writes) (describeReplyFrames fsFinal.writes)
        , checkEq "all handlers closed after replies" (0 : Nat) activeFinal
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fsFinal.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  cases := cases ++ conc

  -- forget / batchForget callback order and no reply.
  let forgetPairs ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List (UInt64 × UInt64)))
  let forgetHandler : Pump.Handler :=
    { handle := fun _ _ => pure (.ok .empty)
      forget := fun nodeid nlookup =>
        LeanIn.Task.Async.ofIO do
          forgetPairs.atomically do
            let ps ← get
            set (ps ++ [(nodeid, nlookup)]) }
  let uf : UInt64 := 0x611
  let ub : UInt64 := 0x612
  let forgetCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      forgetHandler {} false
    fun fuseS stopS probe _pump task => do
      let items : List Fuse.ForgetOne :=
        [{ nodeid := 12, nlookup := 120 }, { nodeid := 13, nlookup := 130 }]
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (forgetRequestFrame uf 11 110)
      let _ ← fuseS.awaitReadPending
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushReadIO fuseS (batchForgetRequestFrame ub items)
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let recorded ← LeanIn.Task.Async.ofIO (forgetPairs.atomically do pure (← get))
      let uniques := uniquesOfFrames fs.writes
      pure
        [ checkEq "forget and batchForget callbacks receive nodeid/nlookup in order"
            [(11, 110), (12, 120), (13, 130)] recorded
        , checkEq "no reply for forget or batchForget (only INIT reply)"
            [u0] uniques
        , checkEq "exactly one write for INIT reply" (1 : Nat) fs.writes.length
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls ]
  cases := cases ++ forgetCases
  pure { name, cases }

-- PUMP7: interrupt handling --------------------------------------------------------------------

private def pump7Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP7 interrupt handling"
  let mut cases : List CheckCase := []
  let u0 : UInt64 := 0x701
  let u1 : UInt64 := 0x702
  let ui : UInt64 := 0x703
  let entered1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let release1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let interrupted1 ← LeanIn.Task.Async.ofIO (Std.Mutex.new (false : Bool))
  let handler1 : Pump.Handler :=
    { handle := fun req ctx => do
        if req.header.unique == u1 then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve entered1 sharedRoute ())
          let _ ← awaitJoin release1
          let i ← LeanIn.Task.Async.ofIO ctx.interrupted
          LeanIn.Task.Async.ofIO (interrupted1.atomically do set i)
          pure (.ok .empty)
        else
          pure (.ok .empty) }
  let pendingCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      handler1 {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← awaitJoin entered1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (interruptRequestFrame ui u1)
      let _ ← fuseS.awaitReadPending
      let mid ← LeanIn.Task.Async.ofIO _pump.snapshot
      let fsInterrupt ← LeanIn.Task.Async.ofIO fuseS.snapshot
      fuseS.clearReady
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve release1 sharedRoute ())
      let _ ← probe.tracker.awaitAtLeast 2
      let interrupted ← LeanIn.Task.Async.ofIO (interrupted1.atomically do pure (← get))
      let fsBeforeDrain ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let uniques := uniquesOfFrames fs.writes
      pure
        [ checkCond "pending request context is marked interrupted"
            interrupted s!"observed {interrupted}"
        , checkEq "interrupt requester gets no reply before target settles"
            [u0] (uniquesOfFrames fsInterrupt.writes)
        , checkCond "target request remains pending while interrupted"
            (mid.pendingUniques.contains u1) s!"pending {repr mid.pendingUniques}"
        , checkEq "target reply is correlated to target unique u1 with no interrupt reply"
            [u0, u1] (uniquesOfFrames fsBeforeDrain.writes)
        , checkCond "no fabricated reply for interrupt requester"
            (!containsU ui uniques) s!"reply uniques {repr uniques}"
        , checkEq "interrupt read did not add extra request dispatch"
            (2 : Nat) (uniques.filter (fun u => u == u0 || u == u1)).length
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls ]
  cases := cases ++ pendingCases

  -- Absent target produces EAGAIN correlated to the interrupt requester's unique.
  let callCountAbsent ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let absentHandler : Pump.Handler :=
    Pump.Handler.ofIO (fun _ _ => do
      callCountAbsent.atomically do let n ← get; set (n + 1)
      pure (.ok .empty))
  let absentCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      absentHandler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (interruptRequestFrame ui 0x7FFF)
      let _ ← probe.tracker.awaitAtLeast 2
      let _ ← fuseS.awaitReadPending
      let fsNow ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let reply := nth? fsNow.writes 1 |>.getD ByteArray.empty
      let header? := match Fuse.decodeOutHeader reply with
        | .ok h => some h | .error _ => none
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let calls ← LeanIn.Task.Async.ofIO (callCountAbsent.atomically do pure (← get))
      pure
        [ checkCond "absent-target interrupt produces EAGAIN reply correlated to requester unique"
            (match header? with
              | some h => h.unique == ui && h.error == Fuse.Errno.again.toInt32 &&
                  h.len.toNat == Fuse.outHeaderSize && reply.size == Fuse.outHeaderSize
              | none => false)
            s!"{describeOutHeader reply}, expected error {Fuse.Errno.again.toInt32}"
        , checkEq "absent-target interrupt invokes no handler" (0 : Nat) calls
        , checkEq "writes are INIT reply plus the EAGAIN reply only" (2 : Nat) fs.writes.length
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result) ]
  cases := cases ++ absentCases

  -- Settled target also produces EAGAIN correlated to the interrupt requester unique.
  let uSettled : UInt64 := 0x711
  let uiSettled : UInt64 := 0x712
  let settledCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      defaultHandler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame uSettled 10 1)
      let _ ← probe.tracker.awaitAtLeast 2
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (interruptRequestFrame uiSettled uSettled)
      let _ ← probe.tracker.awaitAtLeast 3
      let _ ← fuseS.awaitReadPending
      let fsNow ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let reply := nth? fsNow.writes 2 |>.getD ByteArray.empty
      let header? := match Fuse.decodeOutHeader reply with
        | .ok h => some h | .error _ => none
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let uniques := uniquesOfFrames fs.writes
      pure
        [ checkCond "settled-target interrupt produces EAGAIN correlated to requester unique"
            (match header? with
              | some h => h.unique == uiSettled && h.error == Fuse.Errno.again.toInt32 &&
                  h.len.toNat == Fuse.outHeaderSize && reply.size == Fuse.outHeaderSize
              | none => false)
            s!"{describeOutHeader reply}"
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "reply uniques are INIT, target, and EAGAIN requester"
            [u0, uSettled, uiSettled] uniques ]
  cases := cases ++ settledCases
  pure { name, cases }

-- PUMP8: shutdown drain ------------------------------------------------------------------------

private def pump8Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP8 shutdown drain"
  let mut cases : List CheckCase := []
  let u0 : UInt64 := 0x801
  let u1 : UInt64 := 0x802

  -- Stop readiness with a gated writer holding a complete queued reply; drain flushes it.
  let hookCountS ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let stopCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      defaultHandler
      (countingHook hookCountS) true
    fun fuseS stopS probe _pump task => do
      let _ ← fuseS.awaitWaitersAtLeast 1
      let _ ← stopS.awaitWaitersAtLeast 1
      fuseS.signalReadable
      let _ ← fuseS.awaitReadPending
      fuseS.clearReady
      pushReadIO fuseS (initRequestFrame u0)
      match probe.gateEntered with
      | some j => let _ ← awaitJoin j; pure ()
      | none => pure ()
      let _ ← stopS.awaitWaitersAtLeast 1
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      let _ ← LeanIn.Task.Async.ofIO
        (match probe.gateRelease with
          | some j => LeanIn.Task.Join.resolve j sharedRoute ()
          | none => pure ())
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let hooksRan ← hookCountOf hookCountS
      let writesAfter ← probe.writesAfterCloseCount
      pure
        [ checkCond "stop drain flushes queued complete reply and returns ok"
            (pumpSucceeded result) (describePumpResult result)
        , checkEq "no read after stop (only INIT read issued)" (1 : Nat) fs.readCalls.length
        , checkEq "queued INIT reply written exactly once" (1 : Nat) fs.writes.length
        , checkCond "INIT reply framed completely"
            (match fs.writes.head? with
              | some f => replyFramingOk f && replySuccessOk f
              | none => false) (describeReplyFrames fs.writes)
        , checkEq "no reply written after close" (0 : Nat) writesAfter
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls
        , checkEq "onShutdown ran once" (1 : Nat) hooksRan ]
  cases := cases ++ stopCases

  -- EOF / none drains cleanly.
  let hookCountE ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let eofCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      defaultHandler
      (countingHook hookCountE) false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let hooksRan ← hookCountOf hookCountE
      let writesAfter ← probe.writesAfterCloseCount
      pure
        [ checkCond "EOF returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "EOF stops reading (INIT + EOF = 2 reads)" (2 : Nat) fs.readCalls.length
        , checkEq "only INIT reply written before EOF" (1 : Nat) fs.writes.length
        , checkEq "no reply written after close" (0 : Nat) writesAfter
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls
        , checkEq "onShutdown ran once" (1 : Nat) hooksRan ]
  cases := cases ++ eofCases

  -- Read failure returns typed readFailed and drains.
  let hookCountR ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let readFailCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      defaultHandler
      (countingHook hookCountR) false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadFailureIO fuseS (.io "boom")
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let hooksRan ← hookCountOf hookCountR
      let writesAfter ← probe.writesAfterCloseCount
      let okDetail := match result with
        | .error (.readFailed detail) => detail.contains "boom"
        | _ => false
      pure
        [ checkCond "read failure returns typed readFailed with source detail" okDetail
            (describePumpResult result)
        , checkEq "read failure stops reading (2 reads)" (2 : Nat) fs.readCalls.length
        , checkEq "only INIT reply written before read failure" (1 : Nat) fs.writes.length
        , checkEq "no reply written after close" (0 : Nat) writesAfter
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls
        , checkEq "onShutdown ran once" (1 : Nat) hooksRan ]
  cases := cases ++ readFailCases

  -- DESTROY writes its reply exactly once and drains.
  let uD : UInt64 := 0x803
  let hookCountD ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let destroyCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      defaultHandler
      (countingHook hookCountD) false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (destroyRequestFrame uD)
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let hooksRan ← hookCountOf hookCountD
      let writesAfter ← probe.writesAfterCloseCount
      let uniques := uniquesOfFrames fs.writes
      let destroyFrame := nth? fs.writes 1 |>.getD ByteArray.empty
      let header? := match Fuse.decodeOutHeader destroyFrame with
        | .ok h => some h | .error _ => none
      pure
        [ checkCond "DESTROY returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "DESTROY reply written exactly once (INIT + DESTROY = 2 writes)"
            (2 : Nat) fs.writes.length
        , checkEq "DESTROY reply unique appears once" (1 : Nat) (countU uD uniques)
        , checkCond "DESTROY reply is a complete 16-byte success frame"
            (match header? with
              | some h => h.unique == uD && h.error == 0 &&
                  h.len.toNat == Fuse.outHeaderSize && destroyFrame.size == Fuse.outHeaderSize
              | none => false)
            s!"{describeOutHeader destroyFrame}"
        , checkEq "no read after DESTROY (2 reads)" (2 : Nat) fs.readCalls.length
        , checkEq "no reply written after close" (0 : Nat) writesAfter
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls
        , checkEq "onShutdown ran once" (1 : Nat) hooksRan ]
  cases := cases ++ destroyCases

  -- Write failure aborts with typed writeFailed and no retry.
  let hookCountW ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let writeFailCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      defaultHandler
      (countingHook hookCountW) false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      fuseS.clearReady
      let _ ← LeanIn.Task.Async.ofIO (fuseS.pushWriteFailure (.io "disk gone"))
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let hooksRan ← hookCountOf hookCountW
      let writesAfter ← probe.writesAfterCloseCount
      let okDetail := match result with
        | .error (.writeFailed detail) => detail.contains "disk gone"
        | _ => false
      pure
        [ checkCond "write failure returns typed writeFailed with source detail" okDetail
            (describePumpResult result)
        , checkEq "failed write attempted once after INIT (2 writes total, no retry)"
            (2 : Nat) fs.writes.length
        , checkEq "write failure stops reading (2 reads)" (2 : Nat) fs.readCalls.length
        , checkEq "no reply written after close" (0 : Nat) writesAfter
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls
        , checkEq "onShutdown ran once" (1 : Nat) hooksRan ]
  cases := cases ++ writeFailCases

  -- Cleanup failure surfaced when no earlier failure.
  let hookCountC ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let cleanupCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      defaultHandler
      (countingHook hookCountC (.error "hook exploded")) false
    fun fuseS stopS _probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let hooksRan ← hookCountOf hookCountC
      let okDetail := match result with
        | .error (.cleanupFailed detail) => detail.contains "hook exploded"
        | _ => false
      pure
        [ checkCond "cleanup failure surfaced as typed cleanupFailed" okDetail
            (describePumpResult result)
        , checkEq "cleanup failure still closes fuse once" (1 : Nat) fs.closeCalls
        , checkEq "cleanup failure still closes stop once" (1 : Nat) ss.closeCalls
        , checkEq "onShutdown ran once" (1 : Nat) hooksRan ]
  cases := cases ++ cleanupCases

  -- Earlier failure is preserved over cleanup failure.
  let hookCountP ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let precedenceCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      defaultHandler
      (countingHook hookCountP (.error "hook exploded")) false
    fun fuseS stopS _probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadFailureIO fuseS (.io "early boom")
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let hooksRan ← hookCountOf hookCountP
      let okDetail := match result with
        | .error (.readFailed detail) => detail.contains "early boom"
        | _ => false
      pure
        [ checkCond "earlier read failure is preserved over cleanup failure" okDetail
            (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls
        , checkEq "onShutdown still ran once" (1 : Nat) hooksRan ]
  cases := cases ++ precedenceCases
  pure { name, cases }

-- PUMP9: real LeanIn IoSource bridge over real descriptors ------------------------------------

private def pump9Program : LeanIn.Task.Async (List CheckCase) := do
  let mut cases : List CheckCase := []
  -- Pipe adopt: readiness wait completes on data, write/read bytes, rawFd lifecycle, close.
  let pipe ← LeanIn.Task.Async.ofIO Shim.pipePair
  match pipe with
  | .error err =>
      cases := cases ++ [failCase "Shim.pipePair succeeds" s!"observed {repr err}"]
  | .ok (readEnd, writeEnd) =>
      let rawRead? ← LeanIn.Task.Async.ofIO readEnd.rawFd?
      let rawWrite? ← LeanIn.Task.Async.ofIO writeEnd.rawFd?
      match rawRead?, rawWrite? with
      | some rr, some rw =>
          let adoptRead ← adoptIoSource rr.toNat
          let adoptWrite ← adoptIoSource rw.toNat
          match adoptRead, adoptWrite with
          | .ok readSrc, .ok writeSrc =>
              let hello := bytesOf [0x68, 0x69, 0x21]
              let wr ← writeSrc.write hello
              let accepted := match wr with | .ok n => n | .error _ => 0
              let wait ← Source.startWait readSrc true false
              let wo ← wait.await
              let readyOk := match wo with
                | .ready r => r.readable || r.disconnect
                | _ => false
              let rd ← readSrc.read 16
              let rawBefore ← LeanIn.Task.Async.ofIO readSrc.rawFd?
              let close1 ← readSrc.close
              let close2 ← readSrc.close
              let isClosed ← LeanIn.Task.Async.ofIO readSrc.isClosed
              let rawAfter ← LeanIn.Task.Async.ofIO readSrc.rawFd?
              let writeClose ← writeSrc.close
              cases := cases ++
                [ checkEq "adopted pipe write accepts all written bytes" hello.size accepted
                , checkCond "withdrawable readiness wait completes readable on data" readyOk
                    s!"observed {repr wo}"
                , checkBytes "one read returns the bytes written to the pipe" hello
                    (match rd with | .ok (some data) => data | _ => ByteArray.empty)
                , checkEq "adopted source reports live raw descriptor before close"
                    true (rawBefore.isSome)
                , checkEq "adopted source close is idempotent (both ok)"
                    true (close1 == Except.ok () && close2 == Except.ok ())
                , checkEq "adopted source isClosed true after close" true isClosed
                , checkEq "adopted source rawFd? is none after close" true rawAfter.isNone
                , checkEq "write-side close succeeds" true (writeClose == Except.ok ()) ]
          | _, _ =>
              cases := cases ++ [failCase "adoptIoSource succeeds for both pipe ends"
                s!"read {describeAdoptResult adoptRead}, write {describeAdoptResult adoptWrite}"]
      | _, _ =>
          cases := cases ++ [failCase "pipePair descriptors have live raw fds"
            s!"read {repr rawRead?}, write {repr rawWrite?}"]

  -- Withdrawn wait never resumes its callback and drops late readiness.
  let pipe2 ← LeanIn.Task.Async.ofIO Shim.pipePair
  match pipe2 with
  | .error err =>
      cases := cases ++ [failCase "second Shim.pipePair succeeds" s!"observed {repr err}"]
  | .ok (readEnd2, writeEnd2) =>
      let rawR2? ← LeanIn.Task.Async.ofIO readEnd2.rawFd?
      let rawW2? ← LeanIn.Task.Async.ofIO writeEnd2.rawFd?
      match rawR2?, rawW2? with
      | some rr, some rw =>
          let adoptR2 ← adoptIoSource rr.toNat
          let adoptW2 ← adoptIoSource rw.toNat
          match adoptR2, adoptW2 with
          | .ok readSrc, .ok writeSrc =>
              let resumes ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
              let withdrawAction ← LeanIn.Task.Async.ofIO
                (readSrc.waitReadyWithdrawable true false fun _ => do
                  resumes.atomically do
                    let n ← get
                    set (n + 1))
              LeanIn.Task.Async.ofIO withdrawAction
              let _ ← writeSrc.write (bytesOf [0x7a])
              let freshWait ← Source.startWait readSrc true false
              let freshOutcome ← freshWait.await
              let freshReady := match freshOutcome with
                | .ready r => r.readable || r.disconnect
                | _ => false
              let rd ← readSrc.read 8
              let resumeCount ← LeanIn.Task.Async.ofIO (resumes.atomically do pure (← get))
              let _ ← readSrc.close
              let _ ← writeSrc.close
              cases := cases ++
                [ checkEq "withdrawn readiness wait never invokes its resume callback"
                    (0 : Nat) resumeCount
                , checkCond "fresh wait after withdrawal completes on late data" freshReady
                    s!"observed {repr freshOutcome}"
                , checkBytes "late data remains readable after withdrawal"
                    (bytesOf [0x7a])
                    (match rd with | .ok (some data) => data | _ => ByteArray.empty) ]
          | _, _ =>
              cases := cases ++ [failCase "adoptIoSource succeeds for second pipe pair"
                s!"read {describeAdoptResult adoptR2}, write {describeAdoptResult adoptW2}"]
      | _, _ =>
          cases := cases ++ [failCase "second pipePair descriptors have live raw fds"
            s!"read {repr rawR2?}, write {repr rawW2?}"]

  -- Socket pair: adopt one end, register the other; bytes round-trip; raw fd/close lifecycle.
  let sock ← LeanIn.Task.Async.ofIO Shim.socketPair
  match sock with
  | .error err =>
      cases := cases ++ [failCase "Shim.socketPair succeeds" s!"observed {repr err}"]
  | .ok (leftFd, rightFd) =>
      let rawL? ← LeanIn.Task.Async.ofIO leftFd.rawFd?
      let rawR? ← LeanIn.Task.Async.ofIO rightFd.rawFd?
      match rawL?, rawR? with
      | some rl, some rr =>
          let adoptLeft ← adoptIoSource rl.toNat
          let regRight ← registerIoSource rr.toNat
          match adoptLeft, regRight with
          | .ok leftSrc, .ok rightSrc =>
              let msg := bytesOf [1, 2, 3]
              let wr ← leftSrc.write msg
              let accepted := match wr with | .ok n => n | .error _ => 0
              let rd ← rightSrc.read 8
              let rawRight ← LeanIn.Task.Async.ofIO rightSrc.rawFd?
              let close1 ← rightSrc.close
              let close2 ← rightSrc.close
              let isClosed ← LeanIn.Task.Async.ofIO rightSrc.isClosed
              let rawAfter ← LeanIn.Task.Async.ofIO rightSrc.rawFd?
              let borrowedClose ← LeanIn.Task.Async.ofIO rightFd.close
              let _ ← leftSrc.close
              cases := cases ++
                [ checkEq "adopted socket end write accepts all bytes" msg.size accepted
                , checkBytes "registered borrowed socket end reads written bytes" msg
                    (match rd with | .ok (some data) => data | _ => ByteArray.empty)
                , checkEq "registered source reports live raw fd before close"
                    true rawRight.isSome
                , checkEq "registered source close is idempotent"
                    true (close1 == Except.ok () && close2 == Except.ok ())
                , checkEq "registered source isClosed true after close" true isClosed
                , checkEq "registered source rawFd? is none after close" true rawAfter.isNone
                , checkEq "borrowed descriptor wrapper still closes successfully after source close"
                    true (borrowedClose == Except.ok ())]
          | _, _ =>
              cases := cases ++ [failCase "adopt/register succeeds for socket pair"
                s!"left {describeAdoptResult adoptLeft}, right {describeAdoptResult regRight}"]
      | _, _ =>
          cases := cases ++ [failCase "socketPair descriptors have live raw fds"
            s!"left {repr rawL?}, right {repr rawR?}"]

  -- Eventfd via StopDescriptor: register as Source, signal, wait, read 8-byte counter.
  let stopDesc ← LeanIn.Task.Async.ofIO Shim.StopDescriptor.create
  match stopDesc with
  | .error errno =>
      cases := cases ++ [failCase "StopDescriptor.create succeeds" s!"errno {errno}"]
  | .ok stop =>
      match ← LeanIn.Task.Async.ofIO stop.fd.rawFd? with
      | none =>
          cases := cases ++ [failCase "stop descriptor rawFd? is some" "observed none"]
      | some raw =>
          let reg ← registerIoSource raw.toNat
          match reg with
          | .error failure =>
              cases := cases ++ [failCase "registerIoSource succeeds for stop eventfd"
                s!"observed {repr failure}"]
          | .ok src =>
              let signalResult ← LeanIn.Task.Async.ofIO stop.signal
              let wait ← Source.startWait src true false
              let wo ← wait.await
              let readyOk := match wo with
                | .ready r => r.readable || r.disconnect
                | _ => false
              let rd ← src.read 8
              let readBytes := match rd with
                | .ok (some data) => data.size
                | _ => 0
              let rawBefore ← LeanIn.Task.Async.ofIO src.rawFd?
              let c1 ← src.close
              let c2 ← src.close
              let rawAfter ← LeanIn.Task.Async.ofIO src.rawFd?
              let stopClose1 ← LeanIn.Task.Async.ofIO stop.close
              let stopClose2 ← LeanIn.Task.Async.ofIO stop.close
              cases := cases ++
                [ checkEq "stop eventfd signal succeeds" true (signalResult == Except.ok ())
                , checkCond "registered eventfd wait completes readable after signal" readyOk
                    s!"observed {repr wo}"
                , checkEq "one read returns the 8-byte eventfd counter" (8 : Nat) readBytes
                , checkEq "registered eventfd rawFd? live before close" true rawBefore.isSome
                , checkEq "registered eventfd close is idempotent"
                    true (c1 == Except.ok () && c2 == Except.ok ())
                , checkEq "registered eventfd rawFd? none after close" true rawAfter.isNone
                , checkEq "borrowed stop descriptor closes idempotently after source close"
                    true (stopClose1 == Except.ok () && stopClose2 == Except.ok ()) ]
  pure cases

private def pump9Group : IO CheckGroup := do
  let name := "PUMP9 real LeanIn IoSource bridge over real descriptors"
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let outcome : Except String (List CheckCase) ←
    try
      let cases ← LeanIn.Runtime.withCarrierLoop fun lp =>
        LeanIn.Runtime.runOn lp e pump9Program
      pure (.ok cases)
    catch err => pure (.error (toString err))
  LeanIn.Runtime.Io.stop
  match outcome with
  | .ok cases => pure { name, cases }
  | .error detail =>
      pure { name, cases := [failCase "PUMP9 real-descriptor program completes" detail] }

-- Shared helpers for PUMP10-PUMP15 -------------------------------------------------------------

private def frameHeader? (frame : ByteArray) : Option Fuse.OutHeader :=
  match Fuse.decodeOutHeader frame with
  | .ok header => some header
  | .error _ => none

private def framePayload (frame : ByteArray) : ByteArray :=
  frame.extract Fuse.outHeaderSize frame.size

private structure ReleaseGate where
  cell : Std.Mutex Bool
  cv : Std.Condvar

private def ReleaseGate.new : IO ReleaseGate := do
  let cell ← Std.Mutex.new (false : Bool)
  let cv ← Std.Condvar.new
  pure { cell := cell, cv := cv }

private def ReleaseGate.wait (g : ReleaseGate) : IO Unit := do
  let mut opened := false
  while !opened do
    let current ← g.cell.atomically do pure (← get)
    opened := current
  pure ()

private def ReleaseGate.open (g : ReleaseGate) : IO Unit :=
  g.cell.atomically do
    set true
    g.cv.notifyAll

-- PUMP10: async handler awaited directly, bounded and responsive --------------------------------

private def pump10Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP10 async handler awaited directly, bounded and responsive"
  let mut cases : List CheckCase := []
  let u0 : UInt64 := 0xA01
  let u1 : UInt64 := 0xA02
  let u2 : UInt64 := 0xA03
  let u3 : UInt64 := 0xA04
  let payload1 := bytesOf [0x31, 0x32]
  let payload2 := bytesOf [0x41, 0x42, 0x43]
  let payload3 := bytesOf [0x51]
  let entered1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let entered2 ← LeanIn.Task.Async.ofIO newJoinUnit
  let entered3 ← LeanIn.Task.Async.ofIO newJoinUnit
  let release1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let release2 ← LeanIn.Task.Async.ofIO newJoinUnit
  let release3 ← LeanIn.Task.Async.ofIO newJoinUnit
  let active ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let maxActive ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let seen ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List UInt64))
  let handler : Pump.Handler :=
    { handle := fun req _ => do
        let u := req.header.unique
        LeanIn.Task.Async.ofIO (seen.atomically do let xs ← get; set (xs ++ [u]))
        LeanIn.Task.Async.ofIO (active.atomically do let n ← get; set (n + 1))
        LeanIn.Task.Async.ofIO (active.atomically do
          let n ← get
          maxActive.atomically do
            let m ← get
            if n > m then set n)
        if u == u1 then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve entered1 sharedRoute ())
          let _ ← awaitJoin release1
          LeanIn.Task.Async.ofIO (active.atomically do let n ← get; set (n - 1))
          pure (.ok (.data payload1))
        else if u == u2 then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve entered2 sharedRoute ())
          let _ ← awaitJoin release2
          LeanIn.Task.Async.ofIO (active.atomically do let n ← get; set (n - 1))
          pure (.ok (.data payload2))
        else if u == u3 then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve entered3 sharedRoute ())
          let _ ← awaitJoin release3
          LeanIn.Task.Async.ofIO (active.atomically do let n ← get; set (n - 1))
          pure (.ok (.data payload3))
        else
          LeanIn.Task.Async.ofIO (active.atomically do let n ← get; set (n - 1))
          pure (.ok .empty) }
  let hookCount ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let concCases ← withFreshPump sharedRoute { maxInFlight := 2, maxQueuedReplies := 8 }
      handler (countingHook hookCount) false
    fun fuseS stopS probe pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← awaitJoin entered1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u2 20 2)
      let _ ← awaitJoin entered2
      let _ ← stopS.awaitWaitersAtLeast 1
      let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (getattrRequestFrame u3 30 3))
      let fsMid ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let pMid ← LeanIn.Task.Async.ofIO pump.snapshot
      let activeMid ← LeanIn.Task.Async.ofIO (active.atomically do pure (← get))
      let maxMid ← LeanIn.Task.Async.ofIO (maxActive.atomically do pure (← get))
      LeanIn.Task.Async.ofIO fuseS.clearReady
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve release2 sharedRoute ())
      let _ ← probe.tracker.awaitAtLeast 2
      let pAfterU2 ← LeanIn.Task.Async.ofIO pump.snapshot
      let fsAfterU2 ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let frameU2 := nth? fsAfterU2.writes 1 |>.getD ByteArray.empty
      let headerU2? := frameHeader? frameU2
      let payloadU2 := framePayload frameU2
      LeanIn.Task.Async.ofIO fuseS.signalReadable
      let _ ← awaitJoin entered3
      let fsAfterU3 ← LeanIn.Task.Async.ofIO fuseS.snapshot
      LeanIn.Task.Async.ofIO fuseS.clearReady
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve release1 sharedRoute ())
      let _ ← probe.tracker.awaitAtLeast 3
      let fsAfterU1 ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let frameU1 := nth? fsAfterU1.writes 2 |>.getD ByteArray.empty
      let headerU1? := frameHeader? frameU1
      let payloadU1 := framePayload frameU1
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve release3 sharedRoute ())
      let _ ← probe.tracker.awaitAtLeast 4
      let _ ← stopS.awaitWaitersAtLeast 1
      LeanIn.Task.Async.ofIO stopS.signalReadable
      let result ← LeanIn.Task.Async.await task
      let fsFinal ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let seenFinal ← LeanIn.Task.Async.ofIO (seen.atomically do pure (← get))
      let activeFinal ← LeanIn.Task.Async.ofIO (active.atomically do pure (← get))
      let maxFinal ← LeanIn.Task.Async.ofIO (maxActive.atomically do pure (← get))
      let hooksRan ← hookCountOf hookCount
      let uniquesFinal := uniquesOfFrames fsFinal.writes
      let frameU3 := nth? fsFinal.writes 3 |>.getD ByteArray.empty
      let payloadU3 := framePayload frameU3
      pure
        [ checkEq "two suspended handlers pending: pendingUniques is [u1,u2]"
            [u1, u2] pMid.pendingUniques
        , checkEq "two suspended handlers inFlight = 2" (2 : Nat) pMid.inFlight
        , checkEq "two suspended handlers active = 2" (2 : Nat) activeMid
        , checkEq "maximum active handlers = 2" (2 : Nat) maxMid
        , checkEq "third request read only after slot frees (3 reads at bound)"
            (3 : Nat) fsMid.readCalls.length
        , checkEq "third request queued unread at bound (1)" (1 : Nat) fsMid.queuedReadOutcomes
        , checkCond "releasing second-settled writes u2 frame bound to unique/payload"
            (match headerU2? with
              | some h => h.unique == u2 && h.error == 0 &&
                  h.len.toNat == frameU2.size && payloadU2 == payload2
              | none => false)
            s!"{describeOutHeader frameU2}, payload {describeBytes payloadU2}"
        , checkEq "after u2 settles only u1 remains pending" [u1] pAfterU2.pendingUniques
        , checkEq "after u2 settles inFlight = 1" (1 : Nat) pAfterU2.inFlight
        , checkEq "third request read after slot frees (4 reads)"
            (4 : Nat) fsAfterU3.readCalls.length
        , checkCond "releasing first writes correlated u1 frame and order [INIT,U2,U1]"
            (match headerU1? with
              | some h => h.unique == u1 && h.error == 0 &&
                  h.len.toNat == frameU1.size && payloadU1 == payload1 &&
                  uniquesOfFrames fsAfterU1.writes == [u0, u2, u1]
              | none => false)
            s!"{describeOutHeader frameU1}, writes {describeReplyFrames fsAfterU1.writes}"
        , checkCond "u3 reply frame binds unique/payload"
            (match frameHeader? frameU3 with
              | some h => h.unique == u3 && h.error == 0 &&
                  h.len.toNat == frameU3.size && payloadU3 == payload3
              | none => false) (describeOutHeader frameU3)
        , checkEq "complete write order is [INIT,U2,U1,U3]" [u0, u2, u1, u3] uniquesFinal
        , checkCond "all replies are whole frames with len = size = 16 + payload"
            (framesFramingOk fsFinal.writes) (describeReplyFrames fsFinal.writes)
        , checkEq "all three request handlers observed in dispatch order"
            [u1, u2, u3] seenFinal
        , checkEq "final active handlers is 0" (0 : Nat) activeFinal
        , checkEq "final maximum active handlers is 2" (2 : Nat) maxFinal
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fsFinal.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls
        , checkEq "onShutdown hook ran once" (1 : Nat) hooksRan ]
  cases := cases ++ concCases

  let forgetPairs ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List (UInt64 × UInt64)))
  let forgetHandler : Pump.Handler :=
    { handle := fun _ _ => pure (.ok .empty)
      forget := fun nodeid nlookup => do
        LeanIn.Task.Async.ofIO do
          forgetPairs.atomically do
            let ps ← get
            set (ps ++ [(nodeid, nlookup)]) }
  let uf : UInt64 := 0xA11
  let ub : UInt64 := 0xA12
  let forgetCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      forgetHandler {} false
    fun fuseS stopS probe _pump task => do
      let items : List Fuse.ForgetOne :=
        [{ nodeid := 12, nlookup := 120 }, { nodeid := 13, nlookup := 130 }]
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (forgetRequestFrame uf 11 110)
      let _ ← fuseS.awaitReadPending
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushReadIO fuseS (batchForgetRequestFrame ub items)
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss := stopS
      let ssSnap ← LeanIn.Task.Async.ofIO ss.snapshot
      let recorded ← LeanIn.Task.Async.ofIO (forgetPairs.atomically do pure (← get))
      let uniques := uniquesOfFrames fs.writes
      pure
        [ checkEq "async forget callback observes exact decoded (nodeid,nlookup) sequence"
            [(11, 110), (12, 120), (13, 130)] recorded
        , checkEq "no reply for forget or batchForget (only INIT reply)" [u0] uniques
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ssSnap.closeCalls ]
  cases := cases ++ forgetCases
  pure { name, cases }

-- PUMP11: Handler.ofIO adaptation --------------------------------------------------------------

private def pump11Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP11 Handler.ofIO adapts synchronous handlers"
  let mut cases : List CheckCase := []
  let u0 : UInt64 := 0xB01
  let u1 : UInt64 := 0xB02
  let u2 : UInt64 := 0xB03
  let uf : UInt64 := 0xB04
  let payload := bytesOf [0x71, 0x72, 0x73]
  let calls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let forgetPairs ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List (UInt64 × UInt64)))
  let pureHandler : Pump.Handler := Pump.Handler.ofIO
    (fun req _ => do
      calls.atomically do let n ← get; set (n + 1)
      if req.header.unique == u1 then
        pure (.ok (.data payload))
      else if req.header.unique == u2 then
        pure (.error .inval)
      else
        pure (.ok .empty))
    (fun nodeid nlookup => do
      forgetPairs.atomically do
        let ps ← get
        set (ps ++ [(nodeid, nlookup)]))
  let pureCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      pureHandler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← probe.tracker.awaitAtLeast 2
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u2 20 2)
      let _ ← probe.tracker.awaitAtLeast 3
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (forgetRequestFrame uf 11 110)
      let _ ← fuseS.awaitReadPending
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let recorded ← LeanIn.Task.Async.ofIO (forgetPairs.atomically do pure (← get))
      let callCount ← LeanIn.Task.Async.ofIO (calls.atomically do pure (← get))
      let frameU1 := nth? fs.writes 1 |>.getD ByteArray.empty
      let frameU2 := nth? fs.writes 2 |>.getD ByteArray.empty
      let uniques := uniquesOfFrames fs.writes
      pure
        [ checkCond "ofIO data reply correlates unique and exact payload"
            (match frameHeader? frameU1 with
              | some h => h.unique == u1 && h.error == 0 &&
                  h.len.toNat == frameU1.size && framePayload frameU1 == payload
              | none => false) (describeOutHeader frameU1)
        , checkCond "ofIO error reply maps typed inval to 16-byte -22 frame"
            (match frameHeader? frameU2 with
              | some h => h.unique == u2 && h.error == Fuse.Errno.inval.toInt32 &&
                  h.len.toNat == Fuse.outHeaderSize && frameU2.size == Fuse.outHeaderSize
              | none => false) (describeOutHeader frameU2)
        , checkEq "forget callback receives decoded (nodeid,nlookup) once"
            [(11, 110)] recorded
        , checkCond "no reply written for forget unique"
            (!containsU uf uniques) s!"reply uniques {repr uniques}"
        , checkEq "sync handle called once per request (2)" (2 : Nat) callCount
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  cases := cases ++ pureCases

  let throwHandler : Pump.Handler := Pump.Handler.ofIO
    (fun (_ : Fuse.Request) (_ : Pump.InterruptContext) =>
      (throw (IO.userError "sync handler blew up") :
        IO (Except Fuse.Errno Fuse.Reply)))
  let throwCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      throwHandler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← probe.tracker.awaitAtLeast 2
      let _ ← fuseS.awaitReadPending
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let frame := nth? fs.writes 1 |>.getD ByteArray.empty
      pure
        [ checkCond "thrown IO.Error maps to typed Fuse.Errno.io reply"
            (match frameHeader? frame with
              | some h => h.unique == u1 && h.error == Fuse.Errno.io.toInt32 &&
                  h.len.toNat == Fuse.outHeaderSize && frame.size == Fuse.outHeaderSize
              | none => false) (describeOutHeader frame)
        , checkCond "pump returns ok with no failed task" (pumpSucceeded result)
            (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  cases := cases ++ throwCases
  pure { name, cases }

-- PUMP12: BlockingRunner / Handler.ofBlockingIO -----------------------------------------------

private def pump12Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP12 BlockingRunner and Handler.ofBlockingIO off-carrier"
  let mut cases : List CheckCase := []
  let zeroRefused ← LeanIn.Task.Async.ofIO <| do
    try
      let _ ← Pump.BlockingRunner.new 0
      pure false
    catch _ => pure true
  cases := cases ++
    [ checkEq "BlockingRunner.new 0 refuses a no-worker pool" true zeroRefused ]

  let u0 : UInt64 := 0xC01
  let u1 : UInt64 := 0xC02
  let u2 : UInt64 := 0xC03
  let uf : UInt64 := 0xC04
  let payload := bytesOf [0x81, 0x82]
  let runner ← LeanIn.Task.Async.ofIO (Pump.BlockingRunner.new 1)
  let gate ← LeanIn.Task.Async.ofIO ReleaseGate.new
  let entered ← LeanIn.Task.Async.ofIO newJoinUnit
  let callbackCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let callbackFinished ← LeanIn.Task.Async.ofIO (Std.Mutex.new (false : Bool))
  let forgetPairs ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List (UInt64 × UInt64)))
  let handler : Pump.Handler := Pump.Handler.ofBlockingIO runner.pool runner.hooks
    (fun req _ => do
      callbackCalls.atomically do let n ← get; set (n + 1)
      if req.header.unique == u1 then
        LeanIn.Task.Join.resolveFirst entered sharedRoute ()
        gate.wait
        callbackFinished.atomically do set true
        pure (.ok (.data payload))
      else
        pure (.ok .empty))
    (fun nodeid nlookup => do
      forgetPairs.atomically do
        let ps ← get
        set (ps ++ [(nodeid, nlookup)]))
  let blockingCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 8 }
      handler {} false
    fun fuseS stopS probe pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← awaitJoin entered
      let _ ← fuseS.awaitReadPending
      LeanIn.Task.Async.ofIO fuseS.clearReady
      pushReadIO fuseS (getattrRequestFrame u2 20 2)
      let _ ← stopS.awaitWaitersAtLeast 1
      let pMid ← LeanIn.Task.Async.ofIO pump.snapshot
      let fsMid ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let callsMid ← LeanIn.Task.Async.ofIO (callbackCalls.atomically do pure (← get))
      LeanIn.Task.Async.ofIO gate.open
      let _ ← probe.tracker.awaitAtLeast 3
      LeanIn.Task.Async.ofIO fuseS.signalReadable
      let _ ← fuseS.awaitReadPending
      LeanIn.Task.Async.ofIO fuseS.clearReady
      pushReadIO fuseS (forgetRequestFrame uf 11 110)
      let _ ← stopS.awaitWaitersAtLeast 1
      let recorded ← LeanIn.Task.Async.ofIO (forgetPairs.atomically do pure (← get))
      LeanIn.Task.Async.ofIO stopS.signalReadable
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let frameU1 := nth? fs.writes 1 |>.getD ByteArray.empty
      let frameU2 := nth? fs.writes 2 |>.getD ByteArray.empty
      let uniques := uniquesOfFrames fs.writes
      LeanIn.Task.Async.ofIO (Pump.BlockingRunner.shutdown runner)
      let finished ← LeanIn.Task.Async.ofIO (callbackFinished.atomically do pure (← get))
      pure
        [ checkCond "blocking callback polled off carrier: pump reads/dispatches u2 while gate held"
            (pMid.pendingUniques.contains u1 && pMid.pendingUniques.contains u2 &&
              fsMid.readCalls.length == 3)
            s!"pending {repr pMid.pendingUniques}, reads {fsMid.readCalls.length}"
        , checkEq "single blocking worker prevents second callback entering while gated (1)"
            (1 : Nat) callsMid
        , checkCond "released blocking reply correlates unique and exact payload"
            (match frameHeader? frameU1 with
              | some h => h.unique == u1 && h.error == 0 &&
                  h.len.toNat == frameU1.size && framePayload frameU1 == payload
              | none => false) (describeOutHeader frameU1)
        , checkCond "second request reply correlates to u2 with empty payload"
            (match frameHeader? frameU2 with
              | some h => h.unique == u2 && h.error == 0 &&
                  h.len.toNat == Fuse.outHeaderSize
              | none => false) (describeOutHeader frameU2)
        , checkEq "reply order was INIT, u1, u2" [u0, u1, u2] uniques
        , checkEq "blocking forget callback records decoded pair" [(11, 110)] recorded
        , checkEq "shutdown returns only after gated blocking job finished"
            true finished
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  cases := cases ++ blockingCases

  let runner2 ← LeanIn.Task.Async.ofIO (Pump.BlockingRunner.new 1)
  let throwHandler : Pump.Handler := Pump.Handler.ofBlockingIO runner2.pool runner2.hooks
    (fun (_ : Fuse.Request) (_ : Pump.InterruptContext) =>
      (throw (IO.userError "blocking boom") :
        IO (Except Fuse.Errno Fuse.Reply)))
  let throwCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      throwHandler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← probe.tracker.awaitAtLeast 2
      let _ ← fuseS.awaitReadPending
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let frame := nth? fs.writes 1 |>.getD ByteArray.empty
      LeanIn.Task.Async.ofIO (Pump.BlockingRunner.shutdown runner2)
      pure
        [ checkCond "throwing blocking callback maps to typed Fuse.Errno.io"
            (match frameHeader? frame with
              | some h => h.unique == u1 && h.error == Fuse.Errno.io.toInt32 &&
                  h.len.toNat == Fuse.outHeaderSize && frame.size == Fuse.outHeaderSize
              | none => false) (describeOutHeader frame)
        , checkCond "pump returns ok after throwing blocking callback"
            (pumpSucceeded result) (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  cases := cases ++ throwCases
  pure { name, cases }

-- PUMP13: Pump.runBlocking per-operation offload ----------------------------------------------

private def pump13Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP13 Pump.runBlocking offloads one operation inside an async handler"
  let mut cases : List CheckCase := []
  let u0 : UInt64 := 0xD01
  let u1 : UInt64 := 0xD02
  let u2 : UInt64 := 0xD03
  let u3 : UInt64 := 0xD04
  let blockingPayload := bytesOf [0x91, 0x92, 0x93]
  let inlinePayload := bytesOf [0xA1, 0xA2]
  let runner ← LeanIn.Task.Async.ofIO (Pump.BlockingRunner.new 1)
  let gate ← LeanIn.Task.Async.ofIO ReleaseGate.new
  let entered ← LeanIn.Task.Async.ofIO newJoinUnit
  let jobFinished ← LeanIn.Task.Async.ofIO (Std.Mutex.new (false : Bool))
  let gotError ← LeanIn.Task.Async.ofIO (Std.Mutex.new (false : Bool))
  let handler : Pump.Handler :=
    { handle := fun req _ => do
        if req.header.unique == u1 then
          let outcome ← Pump.runBlocking runner.pool runner.hooks (do
            LeanIn.Task.Join.resolveFirst entered sharedRoute ()
            gate.wait
            jobFinished.atomically do set true
            pure blockingPayload)
          match outcome with
          | .ok bytes => pure (.ok (.data bytes))
          | .error _ => pure (.error .io)
        else if req.header.unique == u2 then
          pure (.ok (.data inlinePayload))
        else if req.header.unique == u3 then
          let outcome ← Pump.runBlocking runner.pool runner.hooks
            (do throw (IO.userError "runBlocking boom") : IO Unit)
          match outcome with
          | .ok () => pure (.ok .empty)
          | .error _ =>
              LeanIn.Task.Async.ofIO (gotError.atomically do set true)
              pure (.error .io)
        else
          pure (.ok .empty) }
  let cases13 ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 8 }
      handler {} false
    fun fuseS stopS probe pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← awaitJoin entered
      let _ ← fuseS.awaitReadPending
      LeanIn.Task.Async.ofIO fuseS.clearReady
      pushReadIO fuseS (getattrRequestFrame u2 20 2)
      let _ ← probe.tracker.awaitAtLeast 2
      let snapInline ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let frameInline := nth? snapInline.writes 1 |>.getD ByteArray.empty
      let _ ← stopS.awaitWaitersAtLeast 1
      let pInline ← LeanIn.Task.Async.ofIO pump.snapshot
      LeanIn.Task.Async.ofIO gate.open
      let _ ← probe.tracker.awaitAtLeast 3
      let snapBlocking ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let frameBlocking := nth? snapBlocking.writes 2 |>.getD ByteArray.empty
      LeanIn.Task.Async.ofIO fuseS.signalReadable
      let _ ← fuseS.awaitReadPending
      LeanIn.Task.Async.ofIO fuseS.clearReady
      pushReadIO fuseS (getattrRequestFrame u3 30 3)
      let _ ← probe.tracker.awaitAtLeast 4
      let _ ← stopS.awaitWaitersAtLeast 1
      LeanIn.Task.Async.ofIO stopS.signalReadable
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let frameError := nth? fs.writes 3 |>.getD ByteArray.empty
      let finished ← LeanIn.Task.Async.ofIO (jobFinished.atomically do pure (← get))
      let errored ← LeanIn.Task.Async.ofIO (gotError.atomically do pure (← get))
      LeanIn.Task.Async.ofIO (Pump.BlockingRunner.shutdown runner)
      let uniques := uniquesOfFrames fs.writes
      pure
        [ checkCond "inline request settles and writes reply while blocking action gated"
            (match frameHeader? frameInline with
              | some h => h.unique == u2 && h.error == 0 &&
                  h.len.toNat == frameInline.size &&
                  framePayload frameInline == inlinePayload &&
                  pInline.pendingUniques.contains u1 &&
                  !pInline.pendingUniques.contains u2
              | none => false)
            s!"{describeOutHeader frameInline}, pending {repr pInline.pendingUniques}"
        , checkCond "runBlocking ok value used in correlated reply after release"
            (match frameHeader? frameBlocking with
              | some h => h.unique == u1 && h.error == 0 &&
                  h.len.toNat == frameBlocking.size &&
                  framePayload frameBlocking == blockingPayload
              | none => false) (describeOutHeader frameBlocking)
        , checkCond "failed runBlocking action yields typed error mapped to Fuse.Errno.io"
            (errored && match frameHeader? frameError with
              | some h => h.unique == u3 && h.error == Fuse.Errno.io.toInt32 &&
                  h.len.toNat == Fuse.outHeaderSize && frameError.size == Fuse.outHeaderSize
              | none => false) (describeOutHeader frameError)
        , checkEq "write order is INIT, inline u2, blocking u1, error u3"
            [u0, u2, u1, u3] uniques
        , checkEq "released blocking job finished before shutdown" true finished
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  cases := cases ++ cases13
  pure { name, cases }

-- PUMP14: cooperative interruption via awaitSignal --------------------------------------------

private def pump14Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP14 cooperative interrupt and stop wake awaitSignal"
  let mut cases : List CheckCase := []

  -- Pending target: INTERRUPT wakes handler parked on awaitSignal.
  let u0 : UInt64 := 0xE01
  let u1 : UInt64 := 0xE02
  let ui : UInt64 := 0xE03
  let entered ← LeanIn.Task.Async.ofIO newJoinUnit
  let observed ← LeanIn.Task.Async.ofIO (Std.Mutex.new (false : Bool))
  let targetHandler : Pump.Handler :=
    { handle := fun req ctx => do
        if req.header.unique == u1 then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve entered sharedRoute ())
          let _ ← ctx.awaitSignal
          let inter ← LeanIn.Task.Async.ofIO ctx.interrupted
          LeanIn.Task.Async.ofIO (observed.atomically do set inter)
          pure (.ok .empty)
        else
          pure (.ok .empty) }
  let pendingCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      targetHandler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← awaitJoin entered
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (interruptRequestFrame ui u1)
      let _ ← probe.tracker.awaitAtLeast 2
      let interrupted ← LeanIn.Task.Async.ofIO (observed.atomically do pure (← get))
      let _ ← fuseS.awaitReadPending
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let uniques := uniquesOfFrames fs.writes
      pure
        [ checkEq "awaitSignal wakeup observes interrupted = true" true interrupted
        , checkEq "interrupt adds no Ui reply and target replies once"
            [u0, u1] uniques
        , checkCond "no fabricated reply for interrupt requester"
            (!containsU ui uniques) s!"reply uniques {repr uniques}"
        , checkEq "target reply appears exactly once" (1 : Nat) (countU u1 uniques)
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  cases := cases ++ pendingCases

  -- Absent target EAGAIN.
  let callsAbsent ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let absentHandler : Pump.Handler := Pump.Handler.ofIO (fun _ _ => do
    callsAbsent.atomically do let n ← get; set (n + 1)
    pure (.ok .empty))
  let absentCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      absentHandler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (interruptRequestFrame ui 0x7FFF)
      let _ ← probe.tracker.awaitAtLeast 2
      let fsNow ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let reply := nth? fsNow.writes 1 |>.getD ByteArray.empty
      let header? := frameHeader? reply
      let _ ← fuseS.awaitReadPending
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let calls ← LeanIn.Task.Async.ofIO (callsAbsent.atomically do pure (← get))
      pure
        [ checkCond "absent-target interrupt yields 16-byte EAGAIN correlated to requester"
            (match header? with
              | some h => h.unique == ui && h.error == Fuse.Errno.again.toInt32 &&
                  h.len.toNat == Fuse.outHeaderSize && reply.size == Fuse.outHeaderSize
              | none => false) (describeOutHeader reply)
        , checkEq "absent-target interrupt invokes no handler" (0 : Nat) calls
        , checkEq "writes are INIT reply plus EAGAIN reply" (2 : Nat) fs.writes.length
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result) ]
  cases := cases ++ absentCases

  -- Settled target EAGAIN, no duplicate target reply.
  let uSettled : UInt64 := 0xE11
  let uiSettled : UInt64 := 0xE12
  let settledCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      defaultHandler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame uSettled 10 1)
      let _ ← probe.tracker.awaitAtLeast 2
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (interruptRequestFrame uiSettled uSettled)
      let _ ← probe.tracker.awaitAtLeast 3
      let fsNow ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let reply := nth? fsNow.writes 2 |>.getD ByteArray.empty
      let header? := frameHeader? reply
      let _ ← fuseS.awaitReadPending
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let uniques := uniquesOfFrames fs.writes
      pure
        [ checkCond "settled-target interrupt yields 16-byte EAGAIN correlated to requester"
            (match header? with
              | some h => h.unique == uiSettled && h.error == Fuse.Errno.again.toInt32 &&
                  h.len.toNat == Fuse.outHeaderSize && reply.size == Fuse.outHeaderSize
              | none => false) (describeOutHeader reply)
        , checkEq "target has exactly one reply (no duplicate)"
            (1 : Nat) (countU uSettled uniques)
        , checkEq "reply uniques are INIT, target, EAGAIN requester"
            [u0, uSettled, uiSettled] uniques
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result) ]
  cases := cases ++ settledCases

  -- Stop readiness wakes a parked handler with maxInFlight = 1.
  let parkedEntered ← LeanIn.Task.Async.ofIO newJoinUnit
  let parkedObserved ← LeanIn.Task.Async.ofIO (Std.Mutex.new (false : Bool))
  let parkedHandler : Pump.Handler :=
    { handle := fun req ctx => do
        if req.header.unique == u1 then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve parkedEntered sharedRoute ())
          let _ ← ctx.awaitSignal
          let inter ← LeanIn.Task.Async.ofIO ctx.interrupted
          LeanIn.Task.Async.ofIO (parkedObserved.atomically do set inter)
          pure (.ok .empty)
        else
          pure (.ok .empty) }
  let stopCases ← withFreshPump sharedRoute { maxInFlight := 1, maxQueuedReplies := 4 }
      parkedHandler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← awaitJoin parkedEntered
      let _ ← stopS.awaitWaitersAtLeast 1
      LeanIn.Task.Async.ofIO stopS.signalReadable
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let observedStop ← LeanIn.Task.Async.ofIO (parkedObserved.atomically do pure (← get))
      let uniques := uniquesOfFrames fs.writes
      pure
        [ checkEq "stop readiness signals parked handler awaitSignal (interrupted=true)"
            true observedStop
        , checkCond "stop drain writes only the target's single reply (INIT + target)"
            (uniques == [u0, u1]) s!"reply uniques {repr uniques}"
        , checkCond "pump returns ok after cooperative handler wake"
            (pumpSucceeded result) (describePumpResult result)
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  cases := cases ++ stopCases

  -- Direct pre-signaled context: awaitSignal returns immediately, signal idempotent.
  let ctxCell ← LeanIn.Task.Async.ofIO (Std.Mutex.new (none : Option Pump.InterruptContext))
  let captureHandler : Pump.Handler :=
    { handle := fun _ ctx => do
        LeanIn.Task.Async.ofIO do
          ctxCell.atomically do
            let current ← get
            if current.isNone then set (some ctx)
        pure (.ok .empty) }
  let directCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      captureHandler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← probe.tracker.awaitAtLeast 2
      let _ ← fuseS.awaitReadPending
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let ctx? ← LeanIn.Task.Async.ofIO (ctxCell.atomically do pure (← get))
      match ctx? with
      | none =>
          pure [failCase "direct context captured" "no context recorded"]
      | some ctx => do
          let before ← LeanIn.Task.Async.ofIO ctx.interrupted
          LeanIn.Task.Async.ofIO ctx.signal
          LeanIn.Task.Async.ofIO ctx.signal
          let _ ← ctx.awaitSignal
          let after ← LeanIn.Task.Async.ofIO ctx.interrupted
          pure
            [ checkEq "fresh context interrupted false before signal" false before
            , checkEq "pre-signaled awaitSignal returns immediately and interrupted true"
                true after
            , checkCond "pump returns ok alongside direct context" (pumpSucceeded result)
                (describePumpResult result)
            , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
            , checkEq "stop closed once" (1 : Nat) ss.closeCalls
            ]
  cases := cases ++ directCases
  pure { name, cases }

-- PUMP15: LeanIn pin, #311 marker, and raw Task.Cancel usage audit -----------------------------

private def pump15ReadFile? (path : String) : IO (Option String) := do
  try
    pure (some (← IO.FS.readFile path))
  catch _ => pure none

private def pump15Group : IO CheckGroup := do
  let name := "PUMP15 LeanIn v0.32.1 pin, #311 markers, and raw LeanIn.Task.Cancel audit"
  let mut cases : List CheckCase := []
  let rootPrefix ← do
    let pkgManifest? ← pump15ReadFile? "packages/leanin-fuse-device/lake-manifest.json"
    match pkgManifest? with
    | some _ => pure "packages/leanin-fuse-device/"
    | none => pure ""
  let manifest? ← pump15ReadFile? s!"{rootPrefix}lake-manifest.json"
  let lakefile? ← pump15ReadFile? s!"{rootPrefix}lakefile.lean"
  let sourceNames : List String :=
    ["Pump.lean", "Passthrough.lean", "Device.lean", "Source.lean", "Backing.lean", "Shim.lean"]
  let mut sources : List (String × String) := []
  let mut readFailures : List String := []
  for src in sourceNames do
    let maybeContent ← pump15ReadFile? s!"{rootPrefix}LeanInFuseDevice/{src}"
    match maybeContent with
    | some text => sources := sources ++ [(src, text)]
    | none => readFailures := readFailures ++ [src]
  let markers : List String := ["#311", "issues/311", "LeanIn.Task.Cancel"]
  let markerHits (text : String) : List String :=
    markers.filter (fun m => text.contains m)

  cases := cases ++
    [ checkEq "all named device source files readable" ([] : List String) readFailures ]

  match manifest? with
  | none => cases := cases ++ [failCase "lake-manifest.json readable" "missing"]
  | some manifest =>
      match Lean.Json.parse manifest with
      | .error err =>
          cases := cases ++ [failCase "lake-manifest.json parses as JSON" err]
      | .ok json =>
          let entry? : Option Lean.Json :=
            match Lean.Json.getObjVal? json "packages" with
            | Except.ok pkgs =>
                match Lean.Json.getArr? pkgs with
                | Except.ok arr =>
                    arr.toList.find? fun pkg =>
                      match Lean.Json.getObjVal? pkg "name" with
                      | Except.ok n =>
                          match Lean.Json.getStr? n with
                          | Except.ok s => s == "leanin"
                          | Except.error _ => false
                      | Except.error _ => false
                | Except.error _ => none
            | Except.error _ => none
          match entry? with
          | none =>
              cases := cases ++ [failCase "manifest has leanin package entry" "not found"]
          | some pkg =>
              let field (key : String) : Except String String :=
                match Lean.Json.getObjVal? pkg key with
                | Except.ok v => Lean.Json.getStr? v
                | Except.error e => Except.error e
              cases := cases ++
                [ checkEq "manifest leanin inputRev equals v0.32.1"
                    (Except.ok "v0.32.1" : Except String String) (field "inputRev")
                , checkEq "manifest leanin rev equals pinned commit"
                    (Except.ok "69a9c3a6415751ff5d0b8751c2cfabe79671caa0" :
                      Except String String) (field "rev")
                , checkEq "manifest leanin url equals scidonia/leanin"
                    (Except.ok "https://github.com/scidonia/leanin" :
                      Except String String) (field "url") ]

  match lakefile? with
  | none => cases := cases ++ [failCase "lakefile.lean readable" "missing"]
  | some lakefile =>
      let requireLines :=
        (lakefile.splitOn "\n").filter (fun line => line.contains "require leanin")
      let expected := "require leanin from git \"https://github.com/scidonia/leanin\" @ \"v0.32.1\""
      cases := cases ++
        [ checkCond "lakefile requires leanin from git at tag v0.32.1"
            (requireLines.any fun line => line == expected)
            s!"require lines {repr requireLines}" ]

  let scanHits :=
    sources.foldl (fun acc (src, text) =>
      acc ++ (markerHits text).map (fun m => s!"{src}:{m}")) []
  let control := "refs #311, https://github.com/scidonia/leanin/issues/311, LeanIn.Task.Cancel"
  let controlHits := markerHits control
  let pumpText := (sources.find? (fun (src, _) => src == "Pump.lean")).map (·.2) |>.getD ""
  cases := cases ++
    [ checkEq "device sources contain zero #311 markers and zero raw LeanIn.Task.Cancel usage"
        ([] : List String) scanHits
    , checkEq "same marker detector finds #311 and raw LeanIn.Task.Cancel markers in seeded affirmative control"
        ["#311", "issues/311", "LeanIn.Task.Cancel"] controlHits
    , checkCond "cooperative Pump boundary uses pinned Task.Join/Task.Async names"
        (pumpText.contains "LeanIn.Task.Join" && pumpText.contains "Task.Async")
        "Pump.lean lacks LeanIn.Task.Join or Task.Async" ]
  pure { name, cases }

-- PUMP16: Pump.Hooks.onStart async startup lifecycle ------------------------------------------

private structure Pump16Contact where
  fuseReads : Nat := 0
  fuseWrites : Nat := 0
  fuseCloses : Nat := 0
  stopReads : Nat := 0
  stopWrites : Nat := 0
  stopCloses : Nat := 0
  deriving Repr, BEq, Inhabited

private def pump16Record (order : Std.Mutex (List String)) (name : String) : IO Unit :=
  order.atomically do
    let xs ← get
    set (xs ++ [name])

private def pump16CountingHandler (calls : Std.Mutex Nat) : Pump.Handler :=
  { handle := fun _ _ => do
      LeanIn.Task.Async.ofIO (calls.atomically do
        let n ← get
        set (n + 1))
      pure (.ok .empty) }

private def pump16WithSources {α : Type} (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (config : Pump.Config := {})
    (handler : Pump.Handler := defaultHandler)
    (hooksOf : ScriptedSource → ScriptedSource → Pump.Hooks)
    (body : ScriptedSource → ScriptedSource → Probe → Pump →
      LeanIn.Task.Task (Except Pump.Error Unit) → LeanIn.Task.Async α) :
    LeanIn.Task.Async α := do
  let fuseS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
  let stopS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
  let probe ← LeanIn.Task.Async.ofIO (Probe.new sharedRoute)
  let fuse := probe.wrap fuseS.source
  let stop := stopS.source
  let (pump, task) ← startPump sharedRoute config fuse stop handler (hooksOf fuseS stopS)
  body fuseS stopS probe pump task

private def pump16Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP16 Pump.Hooks.onStart async startup lifecycle"
  let mut cases : List CheckCase := []

  -- Success case: onStart suspends on a release join; no source/handler contact while gated.
  let u0 : UInt64 := 0xF01
  let u1 : UInt64 := 0xF02
  let order ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List String))
  let entryContact ← LeanIn.Task.Async.ofIO (Std.Mutex.new (none : Option Pump16Contact))
  let entered ← LeanIn.Task.Async.ofIO newJoinUnit
  let release ← LeanIn.Task.Async.ofIO newJoinUnit
  let handlerCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let hooksOf (fuseS stopS : ScriptedSource) : Pump.Hooks :=
    { onFuseSource := fun _ => pump16Record order "onFuseSource"
      onStart := do
        LeanIn.Task.Async.ofIO (pump16Record order "onStart")
        LeanIn.Task.Async.ofIO do
          let fs ← fuseS.snapshot
          let ss ← stopS.snapshot
          let contact : Pump16Contact := {
            fuseReads := fs.readCalls.length
            fuseWrites := fs.writes.length
            fuseCloses := fs.closeCalls
            stopReads := ss.readCalls.length
            stopWrites := ss.writes.length
            stopCloses := ss.closeCalls }
          entryContact.atomically do
            set (some contact)
        LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve entered sharedRoute ())
        let _ ← awaitJoin release
        pure (.ok ())
      onBeforeClose := do
        pump16Record order "onBeforeClose"
        pure (.ok ())
      onShutdown := do
        pump16Record order "onShutdown"
        pure (.ok ()) }
  let successCases ← pump16WithSources sharedRoute
      { maxInFlight := 4, maxQueuedReplies := 8 } (pump16CountingHandler handlerCalls) hooksOf
    fun fuseS stopS probe _pump task => do
      let _ ← awaitJoin entered
      let fsMid ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ssMid ← LeanIn.Task.Async.ofIO stopS.snapshot
      let entry? ← LeanIn.Task.Async.ofIO (entryContact.atomically do pure (← get))
      let orderMid ← LeanIn.Task.Async.ofIO (order.atomically do pure (← get))
      let callsMid ← LeanIn.Task.Async.ofIO (handlerCalls.atomically do pure (← get))
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve release sharedRoute ())
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (getattrRequestFrame u1 10 1)
      let _ ← probe.tracker.awaitAtLeast 2
      let _ ← fuseS.awaitReadPending
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let orderFinal ← LeanIn.Task.Async.ofIO (order.atomically do pure (← get))
      let callsFinal ← LeanIn.Task.Async.ofIO (handlerCalls.atomically do pure (← get))
      let uniques := uniquesOfFrames fs.writes
      let initFrame := nth? fs.writes 0 |>.getD ByteArray.empty
      pure
        [ checkEq "onFuseSource before onStart and onStart once while gated"
            ["onFuseSource", "onStart"] orderMid
        , checkEq "onStart entry sees zero source contact"
            (some ({} : Pump16Contact)) entry?
        , checkEq "while onStart gated: zero fuse reads" (0 : Nat) fsMid.readCalls.length
        , checkEq "while onStart gated: zero writes" (0 : Nat) fsMid.writes.length
        , checkEq "while onStart gated: zero fuse closes" (0 : Nat) fsMid.closeCalls
        , checkEq "while onStart gated: zero stop reads" (0 : Nat) ssMid.readCalls.length
        , checkEq "while onStart gated: zero stop writes" (0 : Nat) ssMid.writes.length
        , checkEq "while onStart gated: zero stop closes" (0 : Nat) ssMid.closeCalls
        , checkEq "while onStart gated: zero handler calls" (0 : Nat) callsMid
        , checkEq "success hooks run once each in order"
            ["onFuseSource", "onStart", "onBeforeClose", "onShutdown"] orderFinal
        , checkEq "handler runs once after release" (1 : Nat) callsFinal
        , checkCond "INIT reply written after release"
            (match frameHeader? initFrame with
              | some h => h.unique == u0 && h.error == 0
              | none => false) (describeOutHeader initFrame)
        , checkEq "success writes are INIT and request replies" [u0, u1] uniques
        , checkCond "success pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "success fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "success stop closed once" (1 : Nat) ss.closeCalls ]
  cases := cases ++ successCases

  -- Startup failure: typed startupFailed, full cleanup, zero contact.
  let orderF1 ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List String))
  let callsF1 ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let hooksF1 : Pump.Hooks :=
    { onFuseSource := fun _ => pump16Record orderF1 "onFuseSource"
      onStart := do
        LeanIn.Task.Async.ofIO (pump16Record orderF1 "onStart")
        pure (.error "fixture-setup")
      onBeforeClose := do
        pump16Record orderF1 "onBeforeClose"
        pure (.ok ())
      onShutdown := do
        pump16Record orderF1 "onShutdown"
        pure (.ok ()) }
  let failureCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      (pump16CountingHandler callsF1) hooksF1 false
    fun fuseS stopS _probe pump task => do
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let snap ← LeanIn.Task.Async.ofIO pump.snapshot
      let order ← LeanIn.Task.Async.ofIO (orderF1.atomically do pure (← get))
      let calls ← LeanIn.Task.Async.ofIO (callsF1.atomically do pure (← get))
      pure
        [ checkEq "startup failure result is typed startupFailed"
            (Except.error (Pump.Error.startupFailed "fixture-setup") :
              Except Pump.Error Unit) result
        , checkEq "startup failure runs each hook once in order"
            ["onFuseSource", "onStart", "onBeforeClose", "onShutdown"] order
        , checkEq "startup failure closes fuse once" (1 : Nat) fs.closeCalls
        , checkEq "startup failure closes stop once" (1 : Nat) ss.closeCalls
        , checkEq "startup failure issues zero fuse reads" (0 : Nat) fs.readCalls.length
        , checkEq "startup failure issues zero writes" (0 : Nat) fs.writes.length
        , checkEq "startup failure calls no handler" (0 : Nat) calls
        , checkEq "startup failure negotiatedProtocol is none"
            (none : Option Pump.ProtocolVersion) snap.negotiatedProtocol ]
  cases := cases ++ failureCases

  -- Failure precedence: onShutdown error does not overwrite startupFailed.
  let orderF2 ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List String))
  let hooksF2 : Pump.Hooks :=
    { onFuseSource := fun _ => pump16Record orderF2 "onFuseSource"
      onStart := do
        LeanIn.Task.Async.ofIO (pump16Record orderF2 "onStart")
        pure (.error "fixture-setup")
      onBeforeClose := do
        pump16Record orderF2 "onBeforeClose"
        pure (.ok ())
      onShutdown := do
        pump16Record orderF2 "onShutdown"
        pure (.error "shutdown boom") }
  let precedenceCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      defaultHandler hooksF2 false
    fun fuseS stopS _probe _pump task => do
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let order ← LeanIn.Task.Async.ofIO (orderF2.atomically do pure (← get))
      pure
        [ checkEq "startupFailed is not overwritten by onShutdown error"
            (Except.error (Pump.Error.startupFailed "fixture-setup") :
              Except Pump.Error Unit) result
        , checkEq "precedence runs each hook once in order"
            ["onFuseSource", "onStart", "onBeforeClose", "onShutdown"] order
        , checkEq "precedence closes fuse once" (1 : Nat) fs.closeCalls
        , checkEq "precedence closes stop once" (1 : Nat) ss.closeCalls ]
  cases := cases ++ precedenceCases

  -- Invalid configuration: typed error before any hook or source contact.
  let orderI ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List String))
  let hooksI : Pump.Hooks :=
    { onFuseSource := fun _ => pump16Record orderI "onFuseSource"
      onStart := do
        LeanIn.Task.Async.ofIO (pump16Record orderI "onStart")
        pure (.ok ())
      onBeforeClose := do
        pump16Record orderI "onBeforeClose"
        pure (.ok ())
      onShutdown := do
        pump16Record orderI "onShutdown"
        pure (.ok ()) }
  let invalidCases ← withFreshPump sharedRoute { maxInFlight := 0, maxQueuedReplies := 4 }
      defaultHandler hooksI false
    fun fuseS stopS _probe _pump task => do
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let order ← LeanIn.Task.Async.ofIO (orderI.atomically do pure (← get))
      pure
        [ checkEq "invalid config result before hooks"
            (Except.error (Pump.Error.invalidConfig 0 4) :
              Except Pump.Error Unit) result
        , checkEq "invalid config invokes no hook" ([] : List String) order
        , checkEq "invalid config fuse wait calls zero" (0 : Nat) fs.waitCalls
        , checkEq "invalid config fuse reads zero" (0 : Nat) fs.readCalls.length
        , checkEq "invalid config fuse writes zero" (0 : Nat) fs.writes.length
        , checkEq "invalid config fuse close zero" (0 : Nat) fs.closeCalls
        , checkEq "invalid config stop wait calls zero" (0 : Nat) ss.waitCalls
        , checkEq "invalid config stop reads zero" (0 : Nat) ss.readCalls.length
        , checkEq "invalid config stop writes zero" (0 : Nat) ss.writes.length
        , checkEq "invalid config stop close zero" (0 : Nat) ss.closeCalls ]
  cases := cases ++ invalidCases

  -- Default hooks: no explicit onStart starts normally and reaches the loop.
  let defaultCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      defaultHandler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let initFrame := nth? fs.writes 0 |>.getD ByteArray.empty
      pure
        [ checkCond "default hooks write INIT reply"
            (match frameHeader? initFrame with
              | some h => h.unique == u0 && h.error == 0
              | none => false) (describeOutHeader initFrame)
        , checkEq "default hooks write only INIT reply" [u0] (uniquesOfFrames fs.writes)
        , checkCond "default hooks pump returns ok" (pumpSucceeded result)
            (describePumpResult result)
        , checkEq "default hooks fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "default hooks stop closed once" (1 : Nat) ss.closeCalls ]
  cases := cases ++ defaultCases

  pure { name, cases }

-- Main ----------------------------------------------------------------------------------------

private def allPumpGroups (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckGroup) := do
  let g1 ← pump1Group sharedRoute
  let g2 ← pump2Group sharedRoute
  let g3 ← pump3Group sharedRoute
  let g4 ← pump4Group sharedRoute
  let g5 ← pump5Group sharedRoute
  let g6 ← pump6Group sharedRoute
  let g7 ← pump7Group sharedRoute
  let g8 ← pump8Group sharedRoute
  let g10 ← pump10Group sharedRoute
  let g11 ← pump11Group sharedRoute
  let g12 ← pump12Group sharedRoute
  let g13 ← pump13Group sharedRoute
  let g14 ← pump14Group sharedRoute
  let g15 ← LeanIn.Task.Async.ofIO pump15Group
  let g16 ← pump16Group sharedRoute
  pure [g1, g2, g3, g4, g5, g6, g7, g8, g10, g11, g12, g13, g14, g15, g16]

def main : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let (_, groups) ← LeanIn.Runtime.runCarriersWait e 3
    (allPumpGroups (LeanIn.Runtime.sharedPush e))
  let g9 ← try
      pump9Group
    catch err =>
      pure { name := "PUMP9 real LeanIn IoSource bridge over real descriptors",
             cases := [failCase "unexpected IO error" (toString err)] }
  let ok ← runGroups (groups ++ [g9])
  pure (if ok then 0 else 1)

end PumpContractCheck

def main : IO UInt32 := PumpContractCheck.main
