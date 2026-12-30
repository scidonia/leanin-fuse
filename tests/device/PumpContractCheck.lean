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
`ScriptedSource`, and the real LeanIn `IoSource` bridge. Groups PUMP1 through PUMP27 exercise the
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
- PUMP23: a valid notification write failing with libuv `ENOENT` is suppressed while later frames
  are delivered, and the pump continues;
- PUMP24: write failures — an `ENOENT` reply to an aborted request drops only that reply, while a
  notification failure with a non-`ENOENT` failure and a notification short write abort with queued
  frames dropped.
- PUMP10: async `Pump.Handler` awaited directly with bounded admission and suspended handlers;
- PUMP11: `Handler.ofIO` sync-to-async adaptation and typed thrown-error mapping;
- PUMP12: `BlockingRunner`/`Handler.ofBlockingIO` off-carrier blocking handlers;
- PUMP13: `Pump.runBlocking` per-operation offload inside an async handler;
- PUMP14: cooperative `InterruptContext.awaitSignal` interrupt and stop wakeups;
- PUMP15: LeanIn `v0.35.0` pin, zero `#311` markers, zero raw `LeanIn.Task.Cancel` usage, and a
  comment-stripped library audit with no runtime construction tokens;
- PUMP16: `Pump.Hooks.onStart` async startup ordering, success, typed failure, cleanup, and error
  precedence;
- PUMP17: write-intent OPEN and WRITE frames decode through `Pump.Handler` and return whole
  correlated typed reply frames through `Source.write`;
- PUMP18: SETATTR truncate, FLUSH, and FSYNC frames decode and return typed `attr`/`empty` replies;
- PUMP19: CREATE, MKDIR, UNLINK, RMDIR, RENAME, and RENAME2 frames decode and return typed
  `create`/`entry`/`empty` replies;
- PUMP20: bounded write admission with `maxInFlight = 1` reads the second WRITE only after the
  first settles and drains cleanly;
- PUMP21: matched INTERRUPT on a pending WRITE task yields cooperative `interrupted = true`, one
  correlated write reply, no fabricated interrupt reply, and clean drain;
- PUMP22: write replies travel over `Source.write` with no dedicated thread or foreign-thread
  mechanism;
- PUMP25: READDIRPLUS and STATX reply validity is zeroed while every other field is preserved;
- PUMP26: extended requests dispatch through `Pump.Handler` and `Pump.newMemHandler` with bounded
  admission, interrupt, and clean drain;
- PUMP27: `Device.runSourcesAsync`, `Device.runDescriptorsAsync`, and `Device.runMountedAsync` run
  on caller-owned runtimes with cleanup-once, typed invalid-config/mount-failure, and `MountOptions`
  contracts.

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

private def setxattrInitRequestFrame (unique : UInt64) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0
    (.init { major := 7, minor := 50, maxReadahead := 262144, flags := 7 ||| Fuse.setxattrExt, flags2 := 28 }))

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
  let calls ← LeanIn.Task.Async.ofIO (handlerCalls.atomically do pure (← get))
  pure { name, cases := cases0 ++ cases1 ++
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

-- PUMP10/PUMP11 helpers -----------------------------------------------------------------------

private structure WriteGate where
  attempts : Std.Mutex Nat
  gateAt : Nat
  entered : LeanIn.Task.Join Unit
  release : LeanIn.Task.Join Unit
  push : LeanIn.Task.Item → BaseIO Unit

private def WriteGate.new (push : LeanIn.Task.Item → BaseIO Unit) (gateAt : Nat) :
    IO WriteGate := do
  let attempts ← Std.Mutex.new (0 : Nat)
  let entered ← newJoinUnit
  let release ← newJoinUnit
  pure { attempts, gateAt, entered, release, push }

private def WriteGate.wrap (g : WriteGate) (base : Source) : Source :=
  { base with
    write := fun bytes => do
      let n ← LeanIn.Task.Async.ofIO (g.attempts.atomically do
        let n ← get
        set (n + 1)
        pure n)
      if n == g.gateAt then
        LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst g.entered g.push ())
        let _ ← awaitJoin g.release
        pure ()
      base.write bytes }

private def libuvEnoentFailure : SourceFailure :=
  SourceFailure.ofIOError (IO.userError "IoSource.write: a write failed: ENOENT (-2)")

private def libuvEioFailure : SourceFailure :=
  SourceFailure.ofIOError (IO.userError "IoSource.write: a write failed: EIO (-5)")

private def decodeNotificationOf? (frame : ByteArray) : Option Fuse.Invalidation :=
  match Fuse.decodeNotification frame with
  | .ok invalidation => some invalidation
  | .error _ => none

private structure RawPumpHarness where
  fuseS : ScriptedSource
  stopS : ScriptedSource
  probe : Probe
  gate : WriteGate
  pump : Pump
  task : LeanIn.Task.Task (Except Pump.Error Unit)

private def startGatedPump (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (config : Pump.Config) (gateAt : Nat) (handler : Pump.Handler) :
    LeanIn.Task.Async RawPumpHarness := do
  let fuseS ← LeanIn.Task.Async.ofIO ScriptedSource.new
  let stopS ← LeanIn.Task.Async.ofIO ScriptedSource.new
  let probe ← LeanIn.Task.Async.ofIO (Probe.new sharedRoute)
  let gate ← LeanIn.Task.Async.ofIO (WriteGate.new sharedRoute gateAt)
  let fuse := probe.wrap (WriteGate.wrap gate fuseS.source)
  let stop := stopS.source
  let (pump, task) ← startPump sharedRoute config fuse stop handler
  pure { fuseS, stopS, probe, gate, pump, task }

private def pump23Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP23 notification ENOENT suppression continues later frames"
  let u0 : UInt64 := 0xA01
  let u1 : UInt64 := 0xA02
  let inv1 : Fuse.Invalidation := .inode 41 0 0
  let inv2 : Fuse.Invalidation := .entry 42 "late".toUTF8
  let enteredU1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let releaseU1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let handler : Pump.Handler :=
    { handle := fun req _ => do
        if req.header.unique == u1 then
          LeanIn.Task.Join.resolve enteredU1 sharedRoute ()
          let _ ← awaitJoin releaseU1
          pure (.ok .empty)
        else
          pure (.ok .empty) }
  let h ← startGatedPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 8 } 999 handler
  let fuseS := h.fuseS
  let pump := h.pump
  signalFuseReady fuseS h.stopS
  let _ ← fuseS.awaitReadPending
  pushReadIO fuseS (initRequestFrame u0)
  let _ ← h.probe.tracker.awaitAtLeast 1
  let _ ← fuseS.awaitReadPending
  pushReadIO fuseS (getattrRequestFrame u1 10 1)
  let _ ← awaitJoin enteredU1
  LeanIn.Task.Async.ofIO (fuseS.pushWriteFailure libuvEnoentFailure)
  let summary1 ← Pump.emitInvalidations pump [inv1]
  let _ ← h.probe.tracker.awaitAtLeast 2
  LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve releaseU1 sharedRoute ())
  let hWrite ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute (do
      let _ ← h.probe.tracker.awaitAtLeast 3
      pure ()))
  let hDone ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute (do
      let _ ← LeanIn.Task.Async.await h.task
      pure ()))
  let (winner, _) ← LeanIn.Task.select hWrite [hDone]
  if winner == 0 then
    LeanIn.Task.Async.ofIO (LeanIn.Task.Task.cancel hDone sharedRoute ())
  else
    LeanIn.Task.Async.ofIO (LeanIn.Task.Task.cancel hWrite sharedRoute ())
  let summary2 ← Pump.emitInvalidations pump [inv2]
  LeanIn.Task.Async.ofIO h.stopS.signalReadable
  pushEofIO fuseS
  let result ← LeanIn.Task.Async.await h.task
  let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let ss ← LeanIn.Task.Async.ofIO h.stopS.snapshot
  let pSnap ← LeanIn.Task.Async.ofIO pump.snapshot
  let writesAfter ← h.probe.writesAfterCloseCount
  let writes := fs.writes
  let uniques := uniquesOfFrames writes
  let frame1 := nth? writes 1 |>.getD ByteArray.empty
  let frame3 := nth? writes 3 |>.getD ByteArray.empty
  let frame2 := nth? writes 2 |>.getD ByteArray.empty
  let header2? := match Fuse.decodeOutHeader frame2 with
    | .ok h => some h | .error _ => none
  let firstNotifAttempts := writes.foldl (fun n f =>
    n + (match Fuse.decodeNotification f with
      | .ok inv => if inv == inv1 then 1 else 0
      | .error _ => 0)) 0
  pure
    { name := name
      cases :=
        [ checkCond "pump returns ok after suppressed notification ENOENT and drain"
            (pumpSucceeded result) (describePumpResult result)
        , checkEq "pump snapshot records no abort" (none : Option Pump.Error) pSnap.abort
        , checkEq "write attempts are INIT, notif1, U1 reply, notif2 in order"
            [u0, 0, u1, 0] uniques
        , checkEq "exactly four write attempts were made" (4 : Nat) writes.length
        , checkEq "first notification frame decodes to the supplied invalidation"
            (some inv1) (decodeNotificationOf? frame1)
        , checkEq "first notification was attempted exactly once and dropped"
            (1 : Nat) firstNotifAttempts
        , checkCond "U1 reply frame binds unique=u1 with success header"
            (match header2? with
              | some hdr => hdr.unique == u1 && hdr.error == 0 &&
                  hdr.len.toNat == frame2.size
              | none => false)
            (describeOutHeader frame2)
        , checkEq "second notification frame decodes to the supplied invalidation"
            (some inv2) (decodeNotificationOf? frame3)
        , checkEq "first emission reported one emitted frame" (1 : Nat) summary1.emitted
        , checkEq "second emission reported one emitted frame" (1 : Nat) summary2.emitted
        , checkEq "final queuedReplies is 0" (0 : Nat) pSnap.queuedReplies
        , checkEq "fuse source closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop source closed once" (1 : Nat) ss.closeCalls
        , checkEq "no write after close" (0 : Nat) writesAfter ] }

private def pump11NonNotificationEnoent (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0xB01
  let u1 : UInt64 := 0xB02
  let inv1 : Fuse.Invalidation := .inode 51 0 0
  let h ← startGatedPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 8 } 1 defaultHandler
  let fuseS := h.fuseS
  signalFuseReady fuseS h.stopS
  let _ ← fuseS.awaitReadPending
  pushReadIO fuseS (initRequestFrame u0)
  let _ ← h.probe.tracker.awaitAtLeast 1
  LeanIn.Task.Async.ofIO (fuseS.pushWriteFailure libuvEnoentFailure)
  let _ ← fuseS.awaitReadPending
  pushReadIO fuseS (getattrRequestFrame u1 10 1)
  let _ ← awaitJoin h.gate.entered
  let summary ← Pump.emitInvalidations h.pump [inv1]
  let midQueued ← LeanIn.Task.Async.ofIO h.pump.snapshot
  LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve h.gate.release sharedRoute ())
  let hWrite ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute (do
      let _ ← h.probe.tracker.awaitAtLeast 3
      pure ()))
  let hDone ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute (do
      let _ ← LeanIn.Task.Async.await h.task
      pure ()))
  let (winner, _) ← LeanIn.Task.select hWrite [hDone]
  LeanIn.Task.Async.ofIO (LeanIn.Task.Task.cancel
    (if winner == 0 then hDone else hWrite) sharedRoute ())
  LeanIn.Task.Async.ofIO h.stopS.signalReadable
  pushEofIO fuseS
  let result ← LeanIn.Task.Async.await h.task
  let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let ss ← LeanIn.Task.Async.ofIO h.stopS.snapshot
  let writesAfter ← h.probe.writesAfterCloseCount
  let writes := fs.writes
  let uniques := uniquesOfFrames writes
  pure
    [ checkCond "pump survives an ENOENT reply to an aborted request"
        (pumpSucceeded result) (describePumpResult result)
    , checkEq "the U1 reply is attempted once and the later frame follows" [u0, u1, 0] uniques
    , checkEq "later queued notification frame was present before the failing write"
        (2 : Nat) midQueued.queuedReplies
    , checkEq "first emission reported one queued frame" (1 : Nat) summary.emitted
    , checkEq "exactly three write attempts were made"
        (3 : Nat) writes.length
    , checkEq "later queued notification frame was written" (1 : Nat)
        (writes.foldl (fun n f => n + (if frameUnique? f == some 0 then 1 else 0)) 0)
    , checkEq "fuse source closed once" (1 : Nat) fs.closeCalls
    , checkEq "stop source closed once" (1 : Nat) ss.closeCalls
    , checkEq "no write after close" (0 : Nat) writesAfter ]

private def pump11NotificationFailure (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (label : String) (message : String) (expectDetail : String) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0xB11
  let inv1 : Fuse.Invalidation := .inode 61 0 0
  let inv2 : Fuse.Invalidation := .inode 62 0 0
  let h ← startGatedPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 8 } 1 defaultHandler
  let fuseS := h.fuseS
  signalFuseReady fuseS h.stopS
  let _ ← fuseS.awaitReadPending
  pushReadIO fuseS (initRequestFrame u0)
  let _ ← h.probe.tracker.awaitAtLeast 1
  LeanIn.Task.Async.ofIO
    (fuseS.pushWriteFailure (SourceFailure.ofIOError (IO.userError message)))
  let summary1 ← Pump.emitInvalidations h.pump [inv1]
  let _ ← awaitJoin h.gate.entered
  let summary2 ← Pump.emitInvalidations h.pump [inv2]
  let midQueued ← LeanIn.Task.Async.ofIO h.pump.snapshot
  LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve h.gate.release sharedRoute ())
  let result ← LeanIn.Task.Async.await h.task
  let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let ss ← LeanIn.Task.Async.ofIO h.stopS.snapshot
  let writesAfter ← h.probe.writesAfterCloseCount
  let writes := fs.writes
  let detailOk := match result with
    | .error (.writeFailed detail) => detail.contains expectDetail
    | _ => false
  let frame1 := nth? writes 1 |>.getD ByteArray.empty
  pure
    [ checkCond s!"{label}: typed writeFailed with the non-ENOENT detail"
        detailOk (describePumpResult result)
    , checkEq s!"{label}: both notifications were queued before the failing write"
        (2 : Nat) midQueued.queuedReplies
    , checkEq s!"{label}: first emission reported one queued frame" (1 : Nat) summary1.emitted
    , checkEq s!"{label}: second emission reported one queued frame" (1 : Nat) summary2.emitted
    , checkEq s!"{label}: only INIT and the failing notification were attempted"
        (2 : Nat) writes.length
    , checkEq s!"{label}: failing notification decoded to the supplied invalidation"
        (some inv1) (decodeNotificationOf? frame1)
    , checkEq s!"{label}: second notification was never written"
        (0 : Nat) (writes.foldl (fun n f =>
          n + (match Fuse.decodeNotification f with
            | .ok inv => if inv == inv2 then 1 else 0
            | .error _ => 0)) 0)
    , checkEq s!"{label}: fuse source closed once" (1 : Nat) fs.closeCalls
    , checkEq s!"{label}: stop source closed once" (1 : Nat) ss.closeCalls
    , checkEq s!"{label}: no write after close" (0 : Nat) writesAfter ]

private def pump11ShortWrite (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0xB21
  let inv1 : Fuse.Invalidation := .inode 71 0 0
  let inv2 : Fuse.Invalidation := .inode 72 0 0
  let h ← startGatedPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 8 } 1 defaultHandler
  let fuseS := h.fuseS
  signalFuseReady fuseS h.stopS
  let _ ← fuseS.awaitReadPending
  pushReadIO fuseS (initRequestFrame u0)
  let _ ← h.probe.tracker.awaitAtLeast 1
  LeanIn.Task.Async.ofIO (fuseS.pushShortWrite 7)
  let summary1 ← Pump.emitInvalidations h.pump [inv1]
  let _ ← awaitJoin h.gate.entered
  let summary2 ← Pump.emitInvalidations h.pump [inv2]
  let midQueued ← LeanIn.Task.Async.ofIO h.pump.snapshot
  LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve h.gate.release sharedRoute ())
  let result ← LeanIn.Task.Async.await h.task
  let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let ss ← LeanIn.Task.Async.ofIO h.stopS.snapshot
  let writesAfter ← h.probe.writesAfterCloseCount
  let writes := fs.writes
  let frame1 := nth? writes 1 |>.getD ByteArray.empty
  let shortOk := match result with
    | .error (.shortWrite expected accepted) =>
        expected == frame1.size && accepted == 7
    | _ => false
  pure
    [ checkCond "notification short write returns typed shortWrite expected=frame.size accepted=7"
        shortOk (describePumpResult result)
    , checkEq "both notifications were queued before the short write"
        (2 : Nat) midQueued.queuedReplies
    , checkEq "first emission reported one queued frame" (1 : Nat) summary1.emitted
    , checkEq "second emission reported one queued frame" (1 : Nat) summary2.emitted
    , checkEq "only INIT and the short-written notification were attempted"
        (2 : Nat) writes.length
    , checkEq "short-written notification decoded to the supplied invalidation"
        (some inv1) (decodeNotificationOf? frame1)
    , checkEq "second notification was never written" (0 : Nat)
        (writes.foldl (fun n f =>
          n + (match Fuse.decodeNotification f with
            | .ok inv => if inv == inv2 then 1 else 0
            | .error _ => 0)) 0)
    , checkEq "fuse source closed once" (1 : Nat) fs.closeCalls
    , checkEq "stop source closed once" (1 : Nat) ss.closeCalls
    , checkEq "no write after close" (0 : Nat) writesAfter ]

private def pump24Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP24 an aborted reply is dropped, other write failures are fatal"
  let mut cases : List CheckCase := []
  cases := cases ++ (← pump11NonNotificationEnoent sharedRoute)
  cases := cases ++ (← pump11NotificationFailure sharedRoute "notification EIO (-5)"
    "IoSource.write: a write failed: EIO (-5)" "EIO (-5)")
  cases := cases ++ (← pump11NotificationFailure sharedRoute "notification io disk gone"
    "disk gone" "disk gone")
  cases := cases ++ (← pump11ShortWrite sharedRoute)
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

-- PUMP15: LeanIn pin, #311 marker, raw Task.Cancel, and library runtime-token audit --------------

private def isIdentChar (c : Char) : Bool :=
  ('a' ≤ c && c ≤ 'z') || ('A' ≤ c && c ≤ 'Z') || ('0' ≤ c && c ≤ '9') || c == '_'

private def stripComments (text : String) : String :=
  let rec go (fuel : Nat) (state : Nat) (acc : List Char) (cs : List Char) : List Char :=
    match fuel with
    | 0 => acc.reverse
    | fuel' + 1 =>
      match cs with
      | [] => acc.reverse
      | c :: rest =>
        match state with
        | 0 =>
          match c, rest with
          | '/', '*' :: rest' => go fuel' 2 acc rest'
          | '/', '-' :: rest' => go fuel' 2 acc rest'
          | '/', '/' :: rest' => go fuel' 1 acc rest'
          | '-', '-' :: rest' => go fuel' 1 acc rest'
          | _, _ => go fuel' 0 (c :: acc) rest
        | 1 =>
          if c == '\n' then go fuel' 0 ('\n' :: acc) rest
          else go fuel' 1 acc rest
        | _ =>
          match c, rest with
          | '*', '/' :: rest' => go fuel' 0 acc rest'
          | '-', '/' :: rest' => go fuel' 0 acc rest'
          | _, _ => go fuel' 2 (if c == '\n' then c :: acc else acc) rest
  String.ofList (go (text.length + 1) 0 [] text.toList)

/-- Whether stripped source text contains a Top-level `def` declaration named exactly `name`;
the character after the name must not be an identifier character, so `def run` does not match
`def runAsync` or `def runSourcesAsync`. -/
private def pump15HasDecl (text : String) (name : String) : Bool :=
  let needle := "def " ++ name
  let parts := text.splitOn needle
  match parts with
  | [] => false
  | _ :: tails =>
    tails.any fun tail =>
      match tail.toList with
      | [] => true
      | c :: _ => !(isIdentChar c)

private def pump15ReadFile? (path : String) : IO (Option String) := do
  try
    pure (some (← IO.FS.readFile path))
  catch _ => pure none

private def pump15Group : IO CheckGroup := do
  let name := "PUMP15 LeanIn pin, #311/Task.Cancel markers, and library runtime-token audit"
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
                [ checkEq "manifest leanin inputRev equals v0.35.0"
                    (Except.ok "v0.35.0" : Except String String) (field "inputRev")
                , checkEq "manifest leanin rev equals pinned commit"
                    (Except.ok "919801f4aae2acb81992d727fce05d5dc84fe33e" :
                      Except String String) (field "rev")
                , checkEq "manifest leanin url equals scidonia/leanin"
                    (Except.ok "https://github.com/scidonia/leanin" :
                      Except String String) (field "url") ]

  match lakefile? with
  | none => cases := cases ++ [failCase "lakefile.lean readable" "missing"]
  | some lakefile =>
      let requireLines :=
        (lakefile.splitOn "\n").filter (fun line => line.contains "require leanin")
      let expected := "require leanin from git \"https://github.com/scidonia/leanin\" @ \"v0.35.0\""
      cases := cases ++
        [ checkCond "lakefile requires leanin from git at tag v0.35.0"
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

  -- Library-wide runtime-token audit: scan both package libraries with comments stripped.
  let leaninFusePrefix :=
    if rootPrefix.isEmpty then "../../packages/leanin-fuse/LeanInFuse/"
    else "packages/leanin-fuse/LeanInFuse/"
  let leaninFuseRoot :=
    if rootPrefix.isEmpty then "../../packages/leanin-fuse/LeanInFuse.lean"
    else "packages/leanin-fuse/LeanInFuse.lean"
  let leaninNames : List String :=
    ["Adapter.lean", "Device.lean", "Dynamic.lean", "FakeDevice.lean"]
  let deviceLibNames : List String :=
    ["Backing.lean", "Device.lean", "FakeSource.lean", "Passthrough.lean", "Pump.lean",
      "Shim.lean", "Source.lean"]
  let mut libSources : List (String × String) := []
  let mut libReadFailures : List String := []
  for src in leaninNames do
    let path := s!"{leaninFusePrefix}{src}"
    match ← pump15ReadFile? path with
    | some text => libSources := libSources ++ [(s!"leanin-fuse/{src}", text)]
    | none => libReadFailures := libReadFailures ++ [path]
  for src in deviceLibNames do
    let path := s!"{rootPrefix}LeanInFuseDevice/{src}"
    match ← pump15ReadFile? path with
    | some text => libSources := libSources ++ [(s!"leanin-fuse-device/{src}", text)]
    | none => libReadFailures := libReadFailures ++ [path]
  let optionalRoots : List (String × String) :=
    [("leanin-fuse/LeanInFuse.lean", leaninFuseRoot),
     ("leanin-fuse-device/LeanInFuseDevice.lean", s!"{rootPrefix}LeanInFuseDevice.lean")]
  for (label, path) in optionalRoots do
    match ← pump15ReadFile? path with
    | some text => libSources := libSources ++ [(label, text)]
    | none => pure ()
  let runtimeTokens : List String :=
    ["Executor.new", "Runtime.run", "Runtime.runCarriers", "Runtime.runOn",
      "Runtime.withCarrierLoop", "Runtime.Io.stop"]
  let runtimeTokenHits (text : String) : List String :=
    runtimeTokens.filter (fun token => text.contains token)
  let runtimeScanHits : List String :=
    libSources.foldl (fun acc (label, text) =>
      acc ++ (runtimeTokenHits (stripComments text)).map
        (fun token => s!"{label}:{token}")) []
  let affirmativeControl :=
    "Executor.new Runtime.run Runtime.runCarriers Runtime.runOn Runtime.withCarrierLoop " ++
      "Runtime.Io.stop def runSources def runDescriptors def runMounted def run (pump : Pump)"
  let cleanControl :=
    "structure MountOptions def runSourcesAsync def runDescriptorsAsync def runMountedAsync " ++
      "def runAsync def runBlocking mountFailed"
  let removedDeclNames : List String :=
    ["runSources", "runDescriptors", "runMounted", "run"]
  let affirmativeControlHits := runtimeTokenHits affirmativeControl
  let removedDeclControlHits :=
    removedDeclNames.filter (fun name => pump15HasDecl affirmativeControl name)
  let cleanRuntimeHits := runtimeTokenHits cleanControl
  let cleanDeclHits :=
    removedDeclNames.filter (fun name => pump15HasDecl cleanControl name)
  let libText (label : String) : String :=
    (libSources.find? (fun (name, _) => name == label)).map (·.2) |>.getD ""
  let deviceLibText := libText "leanin-fuse-device/Device.lean"
  let pumpLibText := libText "leanin-fuse-device/Pump.lean"
  let adapterLibText := libText "leanin-fuse/Adapter.lean"
  let deviceStripped := stripComments deviceLibText
  let pumpStripped := stripComments pumpLibText
  let adapterStripped := stripComments adapterLibText
  let newDeviceDecls : List String :=
    ["structure MountOptions", "def runSourcesAsync", "def runDescriptorsAsync",
      "def runMountedAsync"]
  let missingDeviceDecls :=
    newDeviceDecls.filter (fun needle => !deviceStripped.contains needle)
  let missingPumpDecls : List String :=
    if pumpStripped.contains "mountFailed" then [] else ["mountFailed"]
  let oldDeviceDecls : List String := ["runSources", "runDescriptors", "runMounted"]
  let oldDeviceHits :=
    oldDeviceDecls.filter (fun name => pump15HasDecl deviceStripped name)
  let oldRunHits :=
    [("leanin-fuse/Adapter.lean", adapterStripped),
     ("leanin-fuse-device/Pump.lean", pumpStripped),
     ("leanin-fuse-device/Device.lean", deviceStripped)].filterMap fun (label, text) =>
      if pump15HasDecl text "run" then some label else none
  cases := cases ++
    [ checkEq "all named library source files readable" ([] : List String) libReadFailures
    , checkEq "comment-stripped library sources contain zero forbidden runtime tokens"
        ([] : List String) runtimeScanHits
    , checkEq "affirmative control detects every seeded forbidden runtime token"
        runtimeTokens affirmativeControlHits
    , checkEq "affirmative control detects every seeded removed sync declaration"
        removedDeclNames removedDeclControlHits
    , checkEq "clean identifier control has zero forbidden runtime token hits"
        ([] : List String) cleanRuntimeHits
    , checkEq "clean identifier control has zero removed declaration hits"
        ([] : List String) cleanDeclHits
    , checkEq "Device.lean defines MountOptions and the three async run entries"
        ([] : List String) missingDeviceDecls
    , checkEq "Pump.lean defines Error.mountFailed" ([] : List String) missingPumpDecls
    , checkEq "Device.lean has no old runSources/runDescriptors/runMounted declarations"
        ([] : List String) oldDeviceHits
    , checkEq "Adapter/Pump/Device have no old def run declarations"
        ([] : List String) oldRunHits ]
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

-- Shared helpers for PUMP17-PUMP22 -------------------------------------------------------------

private abbrev RequestObservation := UInt64 × UInt64 × UInt32 × Fuse.RequestBody

private abbrev WriteEntryObservation := UInt64 × Nat × Nat × List UInt64 × Nat

private def observationsOf (u : UInt64) (entries : List RequestObservation) :
    List RequestObservation :=
  entries.filter (fun entry => entry.1 == u)

private def findFrame? (u : UInt64) (frames : List ByteArray) : Option ByteArray :=
  frames.find? (fun frame => frameUnique? frame == some u)

private def framesSuccessOk (frames : List ByteArray) : Bool :=
  frames.foldl (fun ok frame => ok && replySuccessOk frame) true

private def checkOptBytes (label : String) (expected observed : Option ByteArray) : CheckCase :=
  match expected, observed with
  | some e, some o => checkBytes label e o
  | none, none => okCase label
  | some e, none => failCase label s!"expected {describeBytes e}, observed none"
  | none, some o => failCase label s!"expected none, observed {describeBytes o}"

private def decodeOpenOutOf (frame : ByteArray) : Option Fuse.OpenOut :=
  match Fuse.decodeOpenOut frame Fuse.outHeaderSize with
  | .ok out => some out
  | .error _ => none

private def decodeWriteOutOf (frame : ByteArray) : Option Fuse.WriteOut :=
  match Fuse.decodeWriteOut frame Fuse.outHeaderSize with
  | .ok out => some out
  | .error _ => none

private def decodeAttrOutOf (frame : ByteArray) : Option Fuse.AttrOut :=
  match Fuse.decodeAttrOut frame Fuse.outHeaderSize with
  | .ok out => some out
  | .error _ => none

private def decodeEntryOutOf (frame : ByteArray) : Option Fuse.EntryOut :=
  match Fuse.decodeEntryOut frame Fuse.outHeaderSize with
  | .ok out => some out
  | .error _ => none

private def decodeCreateOpenOutOf (frame : ByteArray) : Option Fuse.OpenOut :=
  match Fuse.decodeOpenOut frame (Fuse.outHeaderSize + Fuse.entryOutSize) with
  | .ok out => some out
  | .error _ => none

-- PUMP17: write-intent OPEN and WRITE frames through the pump --------------------------------

private def pump17Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP17 write-intent OPEN and WRITE frames through the pump"
  let u0 : UInt64 := 0x1701
  let u1 : UInt64 := 0x1702
  let u2 : UInt64 := 0x1703
  let n1 : UInt64 := 0x11
  let n2 : UInt64 := 0x12
  let openIn : Fuse.OpenIn := { flags := Fuse.oRDWR ||| Fuse.oAPPEND, openFlags := 0 }
  let data := bytesOf [0x41, 0x42, 0x43, 0x44, 0x45]
  let writeInInput : Fuse.WriteIn :=
    { fh := 0x51, offset := 4096, size := 0, writeFlags := 0, lockOwner := 0,
      flags := 0, padding := 0 }
  let writeInExpected : Fuse.WriteIn :=
    { writeInInput with size := UInt32.ofNat data.size }
  let replyOpen : Fuse.OpenOut :=
    { fh := 0x51, openFlags := Fuse.fopenPassthrough ||| Fuse.fopenDirectIo, backingId := 7 }
  let replyWrite : Fuse.WriteOut :=
    { size := UInt32.ofNat data.size, padding := 0 }
  let observations ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List RequestObservation))
  let handler : Pump.Handler :=
    { handle := fun request _ctx => do
        LeanIn.Task.Async.ofIO (observations.atomically do
          let xs ← get
          set (xs ++ [(request.header.unique, request.header.nodeid,
            request.header.opcode, request.body)]))
        if request.header.unique == u1 then
          pure (.ok (.open replyOpen))
        else if request.header.unique == u2 then
          pure (.ok (.write replyWrite))
        else
          pure (.error .inval) }
  let cases ← withFreshPump sharedRoute { maxInFlight := 16, maxQueuedReplies := 16 } handler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u1 n1 (.open openIn)))
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u2 n2 (.write writeInInput data)))
      let _ ← probe.tracker.awaitAtLeast 3
      let _ ← fuseS.awaitReadPending
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let snap ← LeanIn.Task.Async.ofIO _pump.snapshot
      let recorded ← LeanIn.Task.Async.ofIO (observations.atomically do pure (← get))
      let frames := fs.writes
      let uniques := uniquesOfFrames frames
      let u1Frame := findFrame? u1 frames |>.getD ByteArray.empty
      let u2Frame := findFrame? u2 frames |>.getD ByteArray.empty
      let allRequesting :=
        uniques.foldl (fun ok u => ok && (u == u0 || u == u1 || u == u2)) true
      pure
        [ checkEq "recorded observations count is two" (2 : Nat) recorded.length
        , checkEq "U1 observation binds decoded write-intent open"
            [(u1, n1, Fuse.opcodeOpen, .open openIn)] (observationsOf u1 recorded)
        , checkEq "U2 observation binds decoded write body"
            [(u2, n2, Fuse.opcodeWrite, .write writeInExpected data)]
            (observationsOf u2 recorded)
        , checkEq "no extra unique is recorded" ([] : List RequestObservation)
            (recorded.filter (fun e => e.1 != u1 && e.1 != u2))
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "exactly three complete reply frames are captured" (3 : Nat) frames.length
        , checkEq "INIT reply U0 appears exactly once" (1 : Nat) (countU u0 uniques)
        , checkEq "OPEN reply U1 appears exactly once" (1 : Nat) (countU u1 uniques)
        , checkEq "WRITE reply U2 appears exactly once" (1 : Nat) (countU u2 uniques)
        , checkCond "every reply frame unique is a requesting unique"
            allRequesting (describeReplyFrames frames)
        , checkCond "every reply frame is whole-framed" (framesFramingOk frames)
            (describeReplyFrames frames)
        , checkCond "every success reply carries error 0" (framesSuccessOk frames)
            (describeReplyFrames frames)
        , checkEq "U1 open payload decodes to typed reply open"
            (some replyOpen) (decodeOpenOutOf u1Frame)
        , checkEq "U1 open reply frame length is outHeaderSize + openOutSize"
            (some (Fuse.outHeaderSize + Fuse.openOutSize)) (some u1Frame.size)
        , checkOptBytes "U1 open reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u1 (.ok (.open replyOpen)))) (some u1Frame)
        , checkEq "U2 write payload decodes to typed reply write"
            (some replyWrite) (decodeWriteOutOf u2Frame)
        , checkEq "U2 write reply frame length is outHeaderSize + writeOutSize"
            (some (Fuse.outHeaderSize + Fuse.writeOutSize)) (some u2Frame.size)
        , checkOptBytes "U2 write reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u2 (.ok (.write replyWrite)))) (some u2Frame)
        , checkEq "final inFlight is 0" (0 : Nat) snap.inFlight
        , checkEq "final pendingUniques is empty" ([] : List UInt64) snap.pendingUniques
        , checkEq "final queuedReplies is 0" (0 : Nat) snap.queuedReplies
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  pure { name, cases }

-- PUMP18: SETATTR truncate, FLUSH, and FSYNC through the pump --------------------------------

private def pump18Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP18 SETATTR truncate, FLUSH, and FSYNC through the pump"
  let u0 : UInt64 := 0x1801
  let u1 : UInt64 := 0x1802
  let u2 : UInt64 := 0x1803
  let u3 : UInt64 := 0x1804
  let n1 : UInt64 := 0x21
  let n2 : UInt64 := 0x22
  let n3 : UInt64 := 0x23
  let setattrIn : Fuse.SetattrIn :=
    { valid := Fuse.fattrSize, padding := 0, fh := 0x61, size := 0x1234,
      lockOwner := 0, atime := 0, mtime := 0, ctime := 0, atimensec := 0,
      mtimensec := 0, ctimensec := 0, mode := 0, unused4 := 0, uid := 0, gid := 0,
      unused5 := 0 }
  let flushIn : Fuse.FlushIn :=
    { fh := 0x61, unused := 0, padding := 0, lockOwner := 0x71 }
  let fsyncIn : Fuse.FsyncIn := { fh := 0x61, fsyncFlags := 1, padding := 0 }
  let attrTrunc : Fuse.Attr :=
    { ino := 0x91, size := 0x1234, blocks := 0, atime := 0, mtime := 0, ctime := 0,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x1a4, nlink := 1,
      uid := 1000, gid := 1000, rdev := 0, blksize := 4096, flags := 0 }
  let attrOut : Fuse.AttrOut :=
    { attrValid := 7, attrValidNsec := 0, dummy := 0, attr := attrTrunc }
  let attrOutBounded : Fuse.AttrOut := { attrOut with attrValid := 0 }
  let observations ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List RequestObservation))
  let handler : Pump.Handler :=
    { handle := fun request _ctx => do
        LeanIn.Task.Async.ofIO (observations.atomically do
          let xs ← get
          set (xs ++ [(request.header.unique, request.header.nodeid,
            request.header.opcode, request.body)]))
        if request.header.unique == u1 then
          pure (.ok (.attr attrOut))
        else if request.header.unique == u2 || request.header.unique == u3 then
          pure (.ok .empty)
        else
          pure (.error .inval) }
  let cases ← withFreshPump sharedRoute { maxInFlight := 16, maxQueuedReplies := 16 } handler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u1 n1 (.setattr setattrIn)))
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u2 n2 (.flush flushIn)))
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u3 n3 (.fsync fsyncIn)))
      let _ ← probe.tracker.awaitAtLeast 4
      let _ ← fuseS.awaitReadPending
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let snap ← LeanIn.Task.Async.ofIO _pump.snapshot
      let recorded ← LeanIn.Task.Async.ofIO (observations.atomically do pure (← get))
      let frames := fs.writes
      let uniques := uniquesOfFrames frames
      let u1Frame := findFrame? u1 frames |>.getD ByteArray.empty
      let u2Frame := findFrame? u2 frames |>.getD ByteArray.empty
      let u3Frame := findFrame? u3 frames |>.getD ByteArray.empty
      let allRequesting :=
        uniques.foldl (fun ok u =>
          ok && (u == u0 || u == u1 || u == u2 || u == u3)) true
      pure
        [ checkEq "recorded observations count is three" (3 : Nat) recorded.length
        , checkEq "U1 observation binds decoded setattr truncate"
            [(u1, n1, Fuse.opcodeSetattr, .setattr setattrIn)] (observationsOf u1 recorded)
        , checkEq "U2 observation binds decoded flush"
            [(u2, n2, Fuse.opcodeFlush, .flush flushIn)] (observationsOf u2 recorded)
        , checkEq "U3 observation binds decoded fsync"
            [(u3, n3, Fuse.opcodeFsync, .fsync fsyncIn)] (observationsOf u3 recorded)
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "exactly four complete reply frames are captured" (4 : Nat) frames.length
        , checkEq "INIT reply U0 appears exactly once" (1 : Nat) (countU u0 uniques)
        , checkEq "SETATTR reply U1 appears exactly once" (1 : Nat) (countU u1 uniques)
        , checkEq "FLUSH reply U2 appears exactly once" (1 : Nat) (countU u2 uniques)
        , checkEq "FSYNC reply U3 appears exactly once" (1 : Nat) (countU u3 uniques)
        , checkCond "every reply frame unique is a requesting unique"
            allRequesting (describeReplyFrames frames)
        , checkCond "every reply frame is whole-framed" (framesFramingOk frames)
            (describeReplyFrames frames)
        , checkCond "every success reply carries error 0" (framesSuccessOk frames)
            (describeReplyFrames frames)
        , checkEq "U1 attr payload decodes to typed bounded attr reply"
            (some attrOutBounded) (decodeAttrOutOf u1Frame)
        , checkEq "U1 attr reply frame length is outHeaderSize + attrOutSize"
            (some (Fuse.outHeaderSize + Fuse.attrOutSize)) (some u1Frame.size)
        , checkOptBytes "U1 attr reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u1 (.ok (.attr attrOutBounded)))) (some u1Frame)
        , checkEq "U2 empty reply frame length is outHeaderSize"
            (some Fuse.outHeaderSize) (some u2Frame.size)
        , checkOptBytes "U2 flush reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u2 (.ok .empty))) (some u2Frame)
        , checkEq "U3 empty reply frame length is outHeaderSize"
            (some Fuse.outHeaderSize) (some u3Frame.size)
        , checkOptBytes "U3 fsync reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u3 (.ok .empty))) (some u3Frame)
        , checkEq "final inFlight is 0" (0 : Nat) snap.inFlight
        , checkEq "final pendingUniques is empty" ([] : List UInt64) snap.pendingUniques
        , checkEq "final queuedReplies is 0" (0 : Nat) snap.queuedReplies
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  pure { name, cases }

-- PUMP19: namespace write operations through the pump ----------------------------------------

private def pump19Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP19 namespace write operations through the pump"
  let u0 : UInt64 := 0x1901
  let u1 : UInt64 := 0x1902
  let u2 : UInt64 := 0x1903
  let u3 : UInt64 := 0x1904
  let u4 : UInt64 := 0x1905
  let u5 : UInt64 := 0x1906
  let u6 : UInt64 := 0x1907
  let n1 : UInt64 := 0x31
  let n2 : UInt64 := 0x32
  let n3 : UInt64 := 0x33
  let n4 : UInt64 := 0x34
  let n5 : UInt64 := 0x35
  let n6 : UInt64 := 0x36
  let newTxt := bytesOf [110, 101, 119, 46, 116, 120, 116]
  let dirName := bytesOf [100, 105, 114]
  let oldTxt := bytesOf [111, 108, 100, 46, 116, 120, 116]
  let emptyDir := bytesOf [101, 109, 112, 116, 121, 100, 105, 114]
  let nameA := bytesOf [97]
  let nameB := bytesOf [98]
  let nameC := bytesOf [99]
  let nameD := bytesOf [100]
  let createIn : Fuse.CreateIn :=
    { flags := Fuse.oCREAT ||| Fuse.oRDWR, mode := 0x1a4, umask := 18, openFlags := 0 }
  let mkdirIn : Fuse.MkdirIn := { mode := 0x1ed, umask := 18 }
  let renameIn : Fuse.RenameIn := { newdir := 0x201 }
  let rename2In : Fuse.Rename2In :=
    { newdir := 0x202, flags := Fuse.renameNoreplace, padding := 0 }
  let attr1 : Fuse.Attr :=
    { ino := 0x201, size := 0, blocks := 0, atime := 0, mtime := 0, ctime := 0,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81a4, nlink := 1,
      uid := 1000, gid := 1000, rdev := 0, blksize := 4096, flags := 0 }
  let entryOut1 : Fuse.EntryOut :=
    { nodeid := 0x201, generation := 0, entryValid := 1, attrValid := 2,
      entryValidNsec := 0, attrValidNsec := 0, attr := attr1 }
  let openOut1 : Fuse.OpenOut := { fh := 0x21, openFlags := 0, backingId := 0 }
  let attr2 : Fuse.Attr :=
    { ino := 0x202, size := 0, blocks := 0, atime := 0, mtime := 0, ctime := 0,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x41ed, nlink := 1,
      uid := 1000, gid := 1000, rdev := 0, blksize := 4096, flags := 0 }
  let entryOut2 : Fuse.EntryOut :=
    { nodeid := 0x202, generation := 0, entryValid := 3, attrValid := 4,
      entryValidNsec := 0, attrValidNsec := 0, attr := attr2 }
  let entryOut1Bounded : Fuse.EntryOut := { entryOut1 with entryValid := 0, attrValid := 0 }
  let entryOut2Bounded : Fuse.EntryOut := { entryOut2 with entryValid := 0, attrValid := 0 }
  let observations ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List RequestObservation))
  let handler : Pump.Handler :=
    { handle := fun request _ctx => do
        LeanIn.Task.Async.ofIO (observations.atomically do
          let xs ← get
          set (xs ++ [(request.header.unique, request.header.nodeid,
            request.header.opcode, request.body)]))
        if request.header.unique == u1 then
          pure (.ok (.create entryOut1 openOut1))
        else if request.header.unique == u2 then
          pure (.ok (.entry entryOut2))
        else if request.header.unique == u3 || request.header.unique == u4 ||
            request.header.unique == u5 || request.header.unique == u6 then
          pure (.ok .empty)
        else
          pure (.error .inval) }
  let cases ← withFreshPump sharedRoute { maxInFlight := 16, maxQueuedReplies := 16 } handler {} false
    fun fuseS stopS probe _pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u1 n1 (.create createIn newTxt)))
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u2 n2 (.mkdir mkdirIn dirName)))
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u3 n3 (.unlink oldTxt)))
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u4 n4 (.rmdir emptyDir)))
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u5 n5 (.rename renameIn nameA nameB)))
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u6 n6 (.rename2 rename2In nameC nameD)))
      let _ ← probe.tracker.awaitAtLeast 7
      let _ ← fuseS.awaitReadPending
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let snap ← LeanIn.Task.Async.ofIO _pump.snapshot
      let recorded ← LeanIn.Task.Async.ofIO (observations.atomically do pure (← get))
      let frames := fs.writes
      let uniques := uniquesOfFrames frames
      let u1Frame := findFrame? u1 frames |>.getD ByteArray.empty
      let u2Frame := findFrame? u2 frames |>.getD ByteArray.empty
      let u3Frame := findFrame? u3 frames |>.getD ByteArray.empty
      let u4Frame := findFrame? u4 frames |>.getD ByteArray.empty
      let u5Frame := findFrame? u5 frames |>.getD ByteArray.empty
      let u6Frame := findFrame? u6 frames |>.getD ByteArray.empty
      let allRequesting :=
        uniques.foldl (fun ok u =>
          ok && (u == u0 || u == u1 || u == u2 || u == u3 || u == u4 || u == u5 || u == u6))
          true
      pure
        [ checkEq "recorded observations count is six" (6 : Nat) recorded.length
        , checkEq "U1 observation binds decoded create"
            [(u1, n1, Fuse.opcodeCreate, .create createIn newTxt)]
            (observationsOf u1 recorded)
        , checkEq "U2 observation binds decoded mkdir"
            [(u2, n2, Fuse.opcodeMkdir, .mkdir mkdirIn dirName)]
            (observationsOf u2 recorded)
        , checkEq "U3 observation binds decoded unlink"
            [(u3, n3, Fuse.opcodeUnlink, .unlink oldTxt)] (observationsOf u3 recorded)
        , checkEq "U4 observation binds decoded rmdir"
            [(u4, n4, Fuse.opcodeRmdir, .rmdir emptyDir)] (observationsOf u4 recorded)
        , checkEq "U5 observation binds decoded rename"
            [(u5, n5, Fuse.opcodeRename, .rename renameIn nameA nameB)]
            (observationsOf u5 recorded)
        , checkEq "U6 observation binds decoded rename2"
            [(u6, n6, Fuse.opcodeRename2, .rename2 rename2In nameC nameD)]
            (observationsOf u6 recorded)
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "exactly seven complete reply frames are captured" (7 : Nat) frames.length
        , checkEq "INIT reply U0 appears exactly once" (1 : Nat) (countU u0 uniques)
        , checkEq "CREATE reply U1 appears exactly once" (1 : Nat) (countU u1 uniques)
        , checkEq "MKDIR reply U2 appears exactly once" (1 : Nat) (countU u2 uniques)
        , checkEq "UNLINK reply U3 appears exactly once" (1 : Nat) (countU u3 uniques)
        , checkEq "RMDIR reply U4 appears exactly once" (1 : Nat) (countU u4 uniques)
        , checkEq "RENAME reply U5 appears exactly once" (1 : Nat) (countU u5 uniques)
        , checkEq "RENAME2 reply U6 appears exactly once" (1 : Nat) (countU u6 uniques)
        , checkCond "every reply frame unique is a requesting unique"
            allRequesting (describeReplyFrames frames)
        , checkCond "every reply frame is whole-framed" (framesFramingOk frames)
            (describeReplyFrames frames)
        , checkCond "every success reply carries error 0" (framesSuccessOk frames)
            (describeReplyFrames frames)
        , checkEq "U1 create entry payload decodes to entryOut1 with zero validity"
            (some entryOut1Bounded) (decodeEntryOutOf u1Frame)
        , checkEq "U1 create open payload decodes to openOut1"
            (some openOut1) (decodeCreateOpenOutOf u1Frame)
        , checkEq "U1 create reply frame length is outHeaderSize + entryOutSize + openOutSize"
            (some (Fuse.outHeaderSize + Fuse.entryOutSize + Fuse.openOutSize))
            (some u1Frame.size)
        , checkOptBytes "U1 create reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u1 (.ok (.create entryOut1Bounded openOut1))))
            (some u1Frame)
        , checkEq "U2 mkdir entry payload decodes to entryOut2 with zero validity"
            (some entryOut2Bounded) (decodeEntryOutOf u2Frame)
        , checkEq "U2 mkdir reply frame length is outHeaderSize + entryOutSize"
            (some (Fuse.outHeaderSize + Fuse.entryOutSize)) (some u2Frame.size)
        , checkOptBytes "U2 mkdir reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u2 (.ok (.entry entryOut2Bounded)))) (some u2Frame)
        , checkEq "U3 unlink reply frame length is outHeaderSize"
            (some Fuse.outHeaderSize) (some u3Frame.size)
        , checkOptBytes "U3 unlink reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u3 (.ok .empty))) (some u3Frame)
        , checkEq "U4 rmdir reply frame length is outHeaderSize"
            (some Fuse.outHeaderSize) (some u4Frame.size)
        , checkOptBytes "U4 rmdir reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u4 (.ok .empty))) (some u4Frame)
        , checkEq "U5 rename reply frame length is outHeaderSize"
            (some Fuse.outHeaderSize) (some u5Frame.size)
        , checkOptBytes "U5 rename reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u5 (.ok .empty))) (some u5Frame)
        , checkEq "U6 rename2 reply frame length is outHeaderSize"
            (some Fuse.outHeaderSize) (some u6Frame.size)
        , checkOptBytes "U6 rename2 reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u6 (.ok .empty))) (some u6Frame)
        , checkEq "final inFlight is 0" (0 : Nat) snap.inFlight
        , checkEq "final pendingUniques is empty" ([] : List UInt64) snap.pendingUniques
        , checkEq "final queuedReplies is 0" (0 : Nat) snap.queuedReplies
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  pure { name, cases }

-- PUMP20: bounded write admission with maxInFlight = 1 ---------------------------------------

private def pump20Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP20 bounded write admission with maxInFlight = 1"
  let u0 : UInt64 := 0x1A01
  let u1 : UInt64 := 0x1A02
  let u2 : UInt64 := 0x1A03
  let n1 : UInt64 := 0x41
  let n2 : UInt64 := 0x42
  let data1 := bytesOf [0x11, 0x22]
  let data2 := bytesOf [0x33, 0x44, 0x55]
  let writeIn1 : Fuse.WriteIn :=
    { fh := 0x71, offset := 0, size := 0, writeFlags := 0, lockOwner := 0, flags := 0,
      padding := 0 }
  let writeIn2 : Fuse.WriteIn :=
    { fh := 0x72, offset := 4, size := 0, writeFlags := 0, lockOwner := 0, flags := 0,
      padding := 0 }
  let writeIn1Expected : Fuse.WriteIn := { writeIn1 with size := UInt32.ofNat data1.size }
  let writeIn2Expected : Fuse.WriteIn := { writeIn2 with size := UInt32.ofNat data2.size }
  let reply1 : Fuse.WriteOut := { size := UInt32.ofNat data1.size, padding := 0 }
  let reply2 : Fuse.WriteOut := { size := UInt32.ofNat data2.size, padding := 0 }
  let entered1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let release1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let entered2 ← LeanIn.Task.Async.ofIO newJoinUnit
  let active ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let maxActive ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let entries ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List WriteEntryObservation))
  let bodies ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List RequestObservation))
  let sourcesCell ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new (none : Option (ScriptedSource × Pump)))
  let handler : Pump.Handler :=
    { handle := fun request _ctx => do
        let u := request.header.unique
        let activeNow ← LeanIn.Task.Async.ofIO (active.atomically do
          let n ← get
          set (n + 1)
          pure (n + 1))
        LeanIn.Task.Async.ofIO (maxActive.atomically do
          let m ← get
          if activeNow > m then set activeNow)
        let snap? ← LeanIn.Task.Async.ofIO (sourcesCell.atomically do pure (← get))
        let (reads, inFlight, pending) ← match snap? with
          | some (fuseS, pump) => do
              let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
              let ps ← LeanIn.Task.Async.ofIO pump.snapshot
              pure (fs.readCalls.length, ps.inFlight, ps.pendingUniques)
          | none => pure ((0 : Nat), (0 : Nat), ([] : List UInt64))
        LeanIn.Task.Async.ofIO (entries.atomically do
          let xs ← get
          set (xs ++ [(u, reads, inFlight, pending, activeNow)]))
        LeanIn.Task.Async.ofIO (bodies.atomically do
          let xs ← get
          set (xs ++ [(request.header.unique, request.header.nodeid,
            request.header.opcode, request.body)]))
        if u == u1 then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst entered1 sharedRoute ())
          let _ ← awaitJoin release1
          LeanIn.Task.Async.ofIO (active.atomically do
            let n ← get
            set (n - 1))
          pure (.ok (.write reply1))
        else if u == u2 then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst entered2 sharedRoute ())
          LeanIn.Task.Async.ofIO (active.atomically do
            let n ← get
            set (n - 1))
          pure (.ok (.write reply2))
        else
          LeanIn.Task.Async.ofIO (active.atomically do
            let n ← get
            set (n - 1))
          pure (.error .inval) }
  let cases ← withFreshPump sharedRoute { maxInFlight := 1, maxQueuedReplies := 16 } handler {} false
    fun fuseS stopS probe pump task => do
      LeanIn.Task.Async.ofIO (sourcesCell.atomically do set (some (fuseS, pump)))
      -- Resolve each entry gate on handler entry, or on the request's error reply when the
      -- handler is not invoked, so the scenario always completes and reaches its checks.
      let _ ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute (do
        let _ ← probe.tracker.awaitAtLeast 2
        LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst entered1 sharedRoute ())))
      let _ ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute (do
        let _ ← probe.tracker.awaitAtLeast 3
        LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst entered2 sharedRoute ())))
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u1 n1 (.write writeIn1 data1)))
      let _ ← awaitJoin entered1
      let fsMid ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let pMid ← LeanIn.Task.Async.ofIO pump.snapshot
      let activeMid ← LeanIn.Task.Async.ofIO (active.atomically do pure (← get))
      let maxMid ← LeanIn.Task.Async.ofIO (maxActive.atomically do pure (← get))
      let entriesMid ← LeanIn.Task.Async.ofIO (entries.atomically do pure (← get))
      let _ ← LeanIn.Task.Async.ofIO
        (fuseS.pushRead (Fuse.encodeRequest (mkRequest u2 n2 (.write writeIn2 data2))))
      let fsQueued ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let pQueued ← LeanIn.Task.Async.ofIO pump.snapshot
      let entriesQueued ← LeanIn.Task.Async.ofIO (entries.atomically do pure (← get))
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst release1 sharedRoute ())
      let _ ← awaitJoin entered2
      let entriesAfter ← LeanIn.Task.Async.ofIO (entries.atomically do pure (← get))
      let _ ← probe.tracker.awaitAtLeast 3
      fuseS.clearReady
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let snap ← LeanIn.Task.Async.ofIO pump.snapshot
      let recorded ← LeanIn.Task.Async.ofIO (entries.atomically do pure (← get))
      let recordedBodies ← LeanIn.Task.Async.ofIO (bodies.atomically do pure (← get))
      let maxFinal ← LeanIn.Task.Async.ofIO (maxActive.atomically do pure (← get))
      let writesAfter ← probe.writesAfterCloseCount
      let frames := fs.writes
      let uniques := uniquesOfFrames frames
      let u1Frame := findFrame? u1 frames |>.getD ByteArray.empty
      let u2Frame := findFrame? u2 frames |>.getD ByteArray.empty
      let allRequesting :=
        uniques.foldl (fun ok u => ok && (u == u0 || u == u1 || u == u2)) true
      let u2InMid := (entriesMid.filter (fun e => e.1 == u2)).length
      pure
        [ checkEq "U1 handler-entry observation binds reads=2, inFlight=1, pending=[U1], active=1"
            [(u1, (2 : Nat), (1 : Nat), [u1], (1 : Nat))]
            (recorded.filter (fun e => e.1 == u1))
        , checkEq "U2 is absent from recorded entries before U1 settles"
            (0 : Nat) u2InMid
        , checkEq "at bound: active handlers is 1" (1 : Nat) activeMid
        , checkEq "at bound: maximum active handlers is 1" (1 : Nat) maxMid
        , checkEq "at bound: fuse read calls stayed at INIT + U1 (2)"
            (2 : Nat) fsMid.readCalls.length
        , checkEq "at bound: pump inFlight is 1" (1 : Nat) pMid.inFlight
        , checkEq "at bound: pending uniques are [U1]" [u1] pMid.pendingUniques
        , checkEq "before U1 settles: no read issued for queued U2 (still 2 reads)"
            (2 : Nat) fsQueued.readCalls.length
        , checkEq "before U1 settles: queued U2 outcome remains unread (1)"
            (1 : Nat) fsQueued.queuedReadOutcomes
        , checkEq "before U1 settles: U2 is not dispatched"
            ([] : List WriteEntryObservation) (entriesQueued.filter (fun e => e.1 == u2))
        , checkEq "before U1 settles: pump still holds only U1" [u1] pQueued.pendingUniques
        , checkEq "U2 handler-entry observation binds reads=3, inFlight=1, pending=[U2], active=1"
            [(u2, (3 : Nat), (1 : Nat), [u2], (1 : Nat))]
            (entriesAfter.filter (fun e => e.1 == u2))
        , checkEq "exactly one recorded observation per unique" (2 : Nat) recorded.length
        , checkEq "U1 observation binds literal decoded WRITE body"
            [(u1, n1, Fuse.opcodeWrite, .write writeIn1Expected data1)]
            (observationsOf u1 recordedBodies)
        , checkEq "U2 observation binds literal decoded WRITE body"
            [(u2, n2, Fuse.opcodeWrite, .write writeIn2Expected data2)]
            (observationsOf u2 recordedBodies)
        , checkEq "max active handlers over the run is 1" (1 : Nat) maxFinal
        , checkEq "exactly three complete reply frames are written" (3 : Nat) frames.length
        , checkEq "INIT reply U0 appears exactly once" (1 : Nat) (countU u0 uniques)
        , checkEq "WRITE reply U1 appears exactly once" (1 : Nat) (countU u1 uniques)
        , checkEq "WRITE reply U2 appears exactly once" (1 : Nat) (countU u2 uniques)
        , checkCond "every reply frame unique is a requesting unique"
            allRequesting (describeReplyFrames frames)
        , checkCond "every reply frame is whole-framed" (framesFramingOk frames)
            (describeReplyFrames frames)
        , checkCond "every success reply carries error 0" (framesSuccessOk frames)
            (describeReplyFrames frames)
        , checkEq "U1 write reply payload decodes to size 2"
            (some reply1) (decodeWriteOutOf u1Frame)
        , checkEq "U1 write reply frame length is outHeaderSize + writeOutSize"
            (some (Fuse.outHeaderSize + Fuse.writeOutSize)) (some u1Frame.size)
        , checkOptBytes "U1 write reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u1 (.ok (.write reply1)))) (some u1Frame)
        , checkEq "U2 write reply payload decodes to size 3"
            (some reply2) (decodeWriteOutOf u2Frame)
        , checkEq "U2 write reply frame length is outHeaderSize + writeOutSize"
            (some (Fuse.outHeaderSize + Fuse.writeOutSize)) (some u2Frame.size)
        , checkOptBytes "U2 write reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u2 (.ok (.write reply2)))) (some u2Frame)
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "final inFlight is 0" (0 : Nat) snap.inFlight
        , checkEq "final pendingUniques is empty" ([] : List UInt64) snap.pendingUniques
        , checkEq "final queuedReplies is 0" (0 : Nat) snap.queuedReplies
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls
        , checkEq "no write after close" (0 : Nat) writesAfter ]
  pure { name, cases }

-- PUMP21: matched INTERRUPT on a pending WRITE task ------------------------------------------

private def pump21Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP21 matched INTERRUPT on a pending WRITE task"
  let u0 : UInt64 := 0x1B01
  let u1 : UInt64 := 0x1B02
  let ui : UInt64 := 0x1B03
  let n1 : UInt64 := 0x51
  let data := bytesOf [0x5A, 0x5B, 0x5C, 0x5D]
  let writeIn : Fuse.WriteIn :=
    { fh := 0x81, offset := 8, size := 0, writeFlags := 0, lockOwner := 0, flags := 0,
      padding := 0 }
  let replyWrite : Fuse.WriteOut := { size := UInt32.ofNat data.size, padding := 0 }
  let entered ← LeanIn.Task.Async.ofIO newJoinUnit
  let release ← LeanIn.Task.Async.ofIO newJoinUnit
  let calls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let observed ← LeanIn.Task.Async.ofIO (Std.Mutex.new (none : Option Bool))
  let handler : Pump.Handler :=
    { handle := fun request ctx => do
        if request.header.unique == u1 then
          LeanIn.Task.Async.ofIO (calls.atomically do
            let n ← get
            set (n + 1))
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst entered sharedRoute ())
          let _ ← awaitJoin release
          let interrupted ← LeanIn.Task.Async.ofIO ctx.interrupted
          LeanIn.Task.Async.ofIO (observed.atomically do set (some interrupted))
          pure (.ok (.write replyWrite))
        else
          pure (.error .inval) }
  let cases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 16 } handler {} false
    fun fuseS stopS probe pump task => do
      -- The entry gate resolves on handler entry, or on the request's error reply when the
      -- handler is not invoked, so the scenario always completes and reaches its checks.
      let _ ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute (do
        let _ ← probe.tracker.awaitAtLeast 2
        LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst entered sharedRoute ())))
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u1 n1 (.write writeIn data)))
      let _ ← awaitJoin entered
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (interruptRequestFrame ui u1)
      let _ ← fuseS.awaitReadPending
      let mid ← LeanIn.Task.Async.ofIO pump.snapshot
      let fsInterrupt ← LeanIn.Task.Async.ofIO fuseS.snapshot
      fuseS.clearReady
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst release sharedRoute ())
      let _ ← probe.tracker.awaitAtLeast 2
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let snap ← LeanIn.Task.Async.ofIO pump.snapshot
      let callCount ← LeanIn.Task.Async.ofIO (calls.atomically do pure (← get))
      let interrupted ← LeanIn.Task.Async.ofIO (observed.atomically do pure (← get))
      let frames := fs.writes
      let uniques := uniquesOfFrames frames
      let u1Frame := findFrame? u1 frames |>.getD ByteArray.empty
      let initFrame := findFrame? u0 frames |>.getD ByteArray.empty
      let uiFrames := uniques.filter (fun u => u == ui)
      pure
        [ checkEq "U1 handler invoked exactly once" (1 : Nat) callCount
        , checkEq "U1 handler observes interrupted = true" (some true) interrupted
        , checkCond "U1 remains pending at interrupt time" (mid.pendingUniques.contains u1)
            s!"pending {repr mid.pendingUniques}"
        , checkEq "at interrupt time writes contain only the INIT reply"
            [u0] (uniquesOfFrames fsInterrupt.writes)
        , checkEq "no reply frame binds the interrupt unique Ui"
            (0 : Nat) uiFrames.length
        , checkEq "exactly two reply frames are written (INIT and U1)"
            (2 : Nat) frames.length
        , checkEq "INIT reply U0 appears exactly once" (1 : Nat) (countU u0 uniques)
        , checkEq "WRITE reply U1 appears exactly once" (1 : Nat) (countU u1 uniques)
        , checkCond "both present reply frames carry error 0"
            (replySuccessOk initFrame && replySuccessOk u1Frame)
            s!"init {describeOutHeader initFrame}, u1 {describeOutHeader u1Frame}"
        , checkEq "U1 write reply payload decodes to typed write reply"
            (some replyWrite) (decodeWriteOutOf u1Frame)
        , checkEq "U1 write reply frame length is outHeaderSize + writeOutSize"
            (some (Fuse.outHeaderSize + Fuse.writeOutSize)) (some u1Frame.size)
        , checkOptBytes "U1 write reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u1 (.ok (.write replyWrite)))) (some u1Frame)
        , checkCond "every reply frame is whole-framed" (framesFramingOk frames)
            (describeReplyFrames frames)
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "final inFlight is 0" (0 : Nat) snap.inFlight
        , checkEq "final pendingUniques is empty" ([] : List UInt64) snap.pendingUniques
        , checkEq "final queuedReplies is 0" (0 : Nat) snap.queuedReplies
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  pure { name, cases }

-- PUMP22: write replies over Source.write with no thread/foreign-thread mechanism ------------

private def hasCloneCall (line : String) : Bool :=
  let rec go (prev : Option Char) : List Char → Bool
    | [] => false
    | 'c' :: 'l' :: 'o' :: 'n' :: 'e' :: '(' :: rest =>
        match prev with
        | some p => if isIdentChar p then go (some '(') rest else true
        | none => true
    | c :: rest => go (some c) rest
  go none line.toList

private def pump22ThreadPatterns : List String :=
  ["Thread.create", "IO.asTask", "pthread_create", "std::thread", "foreign-thread", "clone("]

private def pump22HasPattern (line : String) (pat : String) : Bool :=
  if pat == "clone(" then hasCloneCall line else line.contains pat

private def pump22ThreadHits (text : String) : List (String × Nat) :=
  let lines := (stripComments text).splitOn "\n"
  let rec go (lineNo : Nat) : List String → List (String × Nat)
    | [] => []
    | line :: rest =>
      let hits := pump22ThreadPatterns.filterMap (fun p =>
        if pump22HasPattern line p then some (p, lineNo) else none)
      hits ++ go (lineNo + 1) rest
  go 1 lines

private def pump22Audit : IO (List CheckCase) := do
  let rootPrefix ← do
    match ← pump15ReadFile? "packages/leanin-fuse-device/lake-manifest.json" with
    | some _ => pure "packages/leanin-fuse-device/"
    | none => pure ""
  let sourceNames : List String :=
    ["Pump.lean", "Source.lean", "Device.lean", "Backing.lean", "Shim.lean"]
  let mut files : List (String × String) := []
  let mut missing : List String := []
  for src in sourceNames do
    let path := s!"{rootPrefix}LeanInFuseDevice/{src}"
    match ← pump15ReadFile? path with
    | some text => files := files ++ [(src, text)]
    | none => missing := missing ++ [path]
  let cPath := s!"{rootPrefix}c/fuse_device_shim.c"
  match ← pump15ReadFile? cPath with
  | some text => files := files ++ [("c/fuse_device_shim.c", text)]
  | none => missing := missing ++ [cPath]
  let mut cases : List CheckCase :=
    [checkEq "all named device source files readable" ([] : List String) missing]
  let mut forbiddenHits : List String := []
  for (name, text) in files do
    let hits := pump22ThreadHits text
    if !hits.isEmpty then
      IO.println s!"[PUMP22 detector] {name}: {hits.length} forbidden thread matches"
      for (pat, lineNo) in hits do
        IO.println s!"[PUMP22 detector] {name}:{lineNo}: {pat}"
      for (pat, lineNo) in hits do
        forbiddenHits := forbiddenHits ++ [s!"{name}:{lineNo}:{pat}"]
    else
      IO.println s!"[PUMP22 detector] {name}: 0 forbidden thread matches"
  let control :=
    "Thread.create IO.asTask pthread_create std::thread foreign-thread clone(fd)"
  let controlHits := pump22ThreadHits control
  for (pat, lineNo) in controlHits do
    IO.println s!"[PUMP22 detector control] line {lineNo}: {pat}"
  let controlPatterns := controlHits.map (·.1)
  let sourceText := (files.find? (fun (name, _) => name == "Source.lean")).map (·.2) |>.getD ""
  let pumpText := (files.find? (fun (name, _) => name == "Pump.lean")).map (·.2) |>.getD ""
  let cText := (files.find? (fun (name, _) => name == "c/fuse_device_shim.c")).map (·.2) |>.getD ""
  let hasAll (text : String) (needles : List String) : Bool :=
    needles.foldl (fun ok needle => ok && text.contains needle) true
  cases := cases ++
    [ checkEq "thread detector finds zero forbidden patterns in every named source file"
        ([] : List String) forbiddenHits
    , checkEq "same detector on the seeded control finds all seeded patterns"
        pump22ThreadPatterns controlPatterns
    , checkCond "Source.lean contains the production IoSource bridge markers"
        (hasAll sourceText
          ["LeanIn.Runtime.Io.IoSource.adopt", "LeanIn.Runtime.Io.IoSource.register",
           "sourceOfIoSource", "dupFd", "adoptFuseSource", "registerFuseSource"])
        "Source.lean lacks one or more IoSource bridge markers"
    , checkCond "Pump.lean uses LeanIn.Task.Async and LeanIn.Task.Join"
        (pumpText.contains "LeanIn.Task.Async" && pumpText.contains "LeanIn.Task.Join")
        "Pump.lean lacks LeanIn.Task.Async or LeanIn.Task.Join"
    , checkCond "C shim has no thread-creation call and stop handler is only the nonblocking write"
        (!cText.contains "pthread_create" &&
          cText.contains "static void stop_signal_handler" &&
          cText.contains "write(fd, &one, sizeof(one))")
        "C shim thread or stop-handler shape mismatch" ]
  pure cases

private def pump22Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP22 write replies over Source.write with no thread mechanism"
  let u0 : UInt64 := 0x1C01
  let u1 : UInt64 := 0x1C02
  let n1 : UInt64 := 0x61
  let data := bytesOf [0x0A, 0x0B]
  let writeIn : Fuse.WriteIn :=
    { fh := 0x91, offset := 0, size := 0, writeFlags := 0, lockOwner := 0, flags := 0,
      padding := 0 }
  let replyWrite : Fuse.WriteOut := { size := UInt32.ofNat data.size, padding := 0 }
  let calls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let handler : Pump.Handler :=
    { handle := fun request _ctx => do
        if request.header.unique == u1 then
          LeanIn.Task.Async.ofIO (calls.atomically do
            let n ← get
            set (n + 1))
          pure (.ok (.write replyWrite))
        else
          pure (.error .inval) }
  let runtimeCases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 4 }
      handler {} false
    fun fuseS stopS probe pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u1 n1 (.write writeIn data)))
      let _ ← probe.tracker.awaitAtLeast 2
      let _ ← fuseS.awaitReadPending
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let snap ← LeanIn.Task.Async.ofIO pump.snapshot
      let callCount ← LeanIn.Task.Async.ofIO (calls.atomically do pure (← get))
      let writesAfter ← probe.writesAfterCloseCount
      let frames := fs.writes
      let uniques := uniquesOfFrames frames
      let u1Frame := findFrame? u1 frames |>.getD ByteArray.empty
      let initFrame := findFrame? u0 frames |>.getD ByteArray.empty
      pure
        [ checkEq "handler is invoked exactly once for U1" (1 : Nat) callCount
        , checkEq "exactly two reply frames are written" (2 : Nat) frames.length
        , checkEq "each reply is one Source.write entry (INIT and U1)"
            [u0, u1] uniques
        , checkEq "INIT reply U0 appears exactly once" (1 : Nat) (countU u0 uniques)
        , checkEq "WRITE reply U1 appears exactly once" (1 : Nat) (countU u1 uniques)
        , checkCond "U1 reply carries error 0 and INIT reply carries error 0"
            (replySuccessOk initFrame && replySuccessOk u1Frame)
            s!"init {describeOutHeader initFrame}, u1 {describeOutHeader u1Frame}"
        , checkEq "U1 write reply payload decodes to typed write reply"
            (some replyWrite) (decodeWriteOutOf u1Frame)
        , checkEq "U1 write reply frame length is outHeaderSize + writeOutSize"
            (some (Fuse.outHeaderSize + Fuse.writeOutSize)) (some u1Frame.size)
        , checkOptBytes "U1 write reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u1 (.ok (.write replyWrite)))) (some u1Frame)
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "final inFlight is 0" (0 : Nat) snap.inFlight
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls
        , checkEq "no write after close" (0 : Nat) writesAfter ]
  let auditCases ← LeanIn.Task.Async.ofIO pump22Audit
  pure { name, cases := runtimeCases ++ auditCases }

-- PUMP25 / PUMP26 helpers -----------------------------------------------------------------------

private def decodeReaddirPlusListOf (frame : ByteArray) : Option (List Fuse.DirentPlus) :=
  match Fuse.decodeDirentPlusList frame Fuse.outHeaderSize with
  | .ok entries => some entries
  | .error _ => none

private def decodeStatxOutOf (frame : ByteArray) : Option Fuse.StatxOut :=
  match Fuse.decodeStatxOut frame Fuse.outHeaderSize with
  | .ok out => some out
  | .error _ => none

-- PUMP25: zero validity on readdirplus entries and statx replies ------------------------------

private def pump25Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP25 zero validity on readdirplus entries and statx replies"
  let u0 : UInt64 := 0x1901
  let u1 : UInt64 := 0x1902
  let u2 : UInt64 := 0x1903
  let u3 : UInt64 := 0x1904
  let n1 : UInt64 := 0x61
  let n2 : UInt64 := 0x62
  let n3 : UInt64 := 0x63
  let readIn : Fuse.ReadIn :=
    { fh := 0x71, offset := 0, size := 4096, readFlags := 0, lockOwner := 0,
      flags := 0, padding := 0 }
  let statxIn : Fuse.StatxIn :=
    { getattrFlags := 1, reserved := 0, fh := 0x72, sxFlags := 0x100, sxMask := 0x7ff }
  let lookupName := bytesOf [0x65, 0x6e, 0x74, 0x72, 0x79]
  let attrA : Fuse.Attr :=
    { ino := 0x601, size := 11, blocks := 1, atime := 1, mtime := 2, ctime := 3,
      atimensec := 4, mtimensec := 5, ctimensec := 6, mode := 0x81a4, nlink := 1,
      uid := 1000, gid := 1000, rdev := 0x10, blksize := 4096, flags := 0x20 }
  let attrB : Fuse.Attr :=
    { ino := 0x602, size := 22, blocks := 2, atime := 7, mtime := 8, ctime := 9,
      atimensec := 10, mtimensec := 11, ctimensec := 12, mode := 0x41ed, nlink := 2,
      uid := 1001, gid := 1002, rdev := 0x30, blksize := 8192, flags := 0x40 }
  let attrC : Fuse.Attr :=
    { ino := 0x603, size := 33, blocks := 3, atime := 13, mtime := 14, ctime := 15,
      atimensec := 16, mtimensec := 17, ctimensec := 18, mode := 0xa1ff, nlink := 3,
      uid := 1003, gid := 1004, rdev := 0x50, blksize := 12288, flags := 0x60 }
  let entry1 : Fuse.EntryOut :=
    { nodeid := 0x611, generation := 0x21, entryValid := 11, attrValid := 12,
      entryValidNsec := 13, attrValidNsec := 14, attr := attrA }
  let entry2 : Fuse.EntryOut :=
    { nodeid := 0x612, generation := 0x22, entryValid := 21, attrValid := 22,
      entryValidNsec := 23, attrValidNsec := 24, attr := attrB }
  let entry1Bounded : Fuse.EntryOut :=
    { entry1 with entryValid := 0, attrValid := 0, entryValidNsec := 0, attrValidNsec := 0 }
  let entry2Bounded : Fuse.EntryOut :=
    { entry2 with entryValid := 0, attrValid := 0, entryValidNsec := 0, attrValidNsec := 0 }
  let dirent1 : Fuse.DirentPlus :=
    { entry := entry1, ino := 0x621, off := 0x31, direntType := 8,
      name := bytesOf [0x61, 0x6c, 0x70, 0x68, 0x61] }
  let dirent2 : Fuse.DirentPlus :=
    { entry := entry2, ino := 0x622, off := 0x32, direntType := 4,
      name := bytesOf [0x62, 0x65, 0x74, 0x61] }
  let entries : List Fuse.DirentPlus := [dirent1, dirent2]
  let expectedEntries : List Fuse.DirentPlus :=
    [{ dirent1 with entry := entry1Bounded }, { dirent2 with entry := entry2Bounded }]
  let expectedReaddirSize : Nat :=
    Fuse.outHeaderSize +
      expectedEntries.foldl (fun acc d => acc + Fuse.direntPlusSize d.name.size) 0
  let sxTimeA : Fuse.SxTime := { sec := Int64.ofUInt64 5, nsec := 6, reserved := 0 }
  let sxTimeB : Fuse.SxTime := { sec := Int64.ofUInt64 7, nsec := 8, reserved := 0 }
  let statxStat : Fuse.Statx :=
    { mask := 0x7ff, blksize := 4096, attributes := 0x1234, nlink := 2, uid := 1000,
      gid := 1000, mode := 0x81a4, spare0 := 0x40, ino := 0x631, size := 1234,
      blocks := 7, attributesMask := 0x55, atime := sxTimeA, btime := sxTimeB,
      ctime := sxTimeB, mtime := sxTimeA, rdevMajor := 1, rdevMinor := 2,
      devMajor := 3, devMinor := 4 }
  let statxOut : Fuse.StatxOut :=
    { attrValid := 17, attrValidNsec := 18, flags := 0x12340000, spare := (0, 0),
      stat := statxStat }
  let statxOutBounded : Fuse.StatxOut :=
    { statxOut with attrValid := 0, attrValidNsec := 0 }
  let controlEntry : Fuse.EntryOut :=
    { nodeid := 0x641, generation := 0x41, entryValid := 31, attrValid := 32,
      entryValidNsec := 33, attrValidNsec := 34, attr := attrC }
  let controlEntryBounded : Fuse.EntryOut :=
    { controlEntry with entryValid := 0, attrValid := 0, entryValidNsec := 0, attrValidNsec := 0 }
  let observations ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List RequestObservation))
  let handler : Pump.Handler :=
    { handle := fun request _ctx => do
        LeanIn.Task.Async.ofIO (observations.atomically do
          let xs ← get
          set (xs ++ [(request.header.unique, request.header.nodeid,
            request.header.opcode, request.body)]))
        if request.header.unique == u1 then
          pure (.ok (.readdirplus entries))
        else if request.header.unique == u2 then
          pure (.ok (.statx statxOut))
        else if request.header.unique == u3 then
          pure (.ok (.entry controlEntry))
        else
          pure (.error .inval) }
  let cases ← withFreshPump sharedRoute { maxInFlight := 16, maxQueuedReplies := 16 } handler {} false
    fun fuseS stopS probe pump task => do
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u1 n1 (.readdirplus readIn)))
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u2 n2 (.statx statxIn)))
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u3 n3 (.lookup lookupName)))
      let _ ← probe.tracker.awaitAtLeast 4
      let _ ← fuseS.awaitReadPending
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let snap ← LeanIn.Task.Async.ofIO pump.snapshot
      let recorded ← LeanIn.Task.Async.ofIO (observations.atomically do pure (← get))
      let frames := fs.writes
      let uniques := uniquesOfFrames frames
      let allRequesting :=
        uniques.foldl (fun ok u => ok && (u == u0 || u == u1 || u == u2 || u == u3)) true
      let decodedEntries? := (findFrame? u1 frames).bind decodeReaddirPlusListOf
      let decodedStatx? := (findFrame? u2 frames).bind decodeStatxOutOf
      let decodedControl? := (findFrame? u3 frames).bind decodeEntryOutOf
      let decodedEntryPairs? :=
        Option.map (fun xs => xs.map (fun d => (d.ino, d.off, d.direntType)))
          decodedEntries?
      let decodedEntryNames? :=
        Option.map (fun xs => xs.map (fun d => bytesData d.name)) decodedEntries?
      let decodedEntryFields? :=
        Option.map (fun xs =>
          xs.map (fun d => (d.entry.nodeid, d.entry.generation, d.entry.attr)))
          decodedEntries?
      let decodedFirstEntry? :=
        Option.map (fun d => d.entry) (Option.bind decodedEntries? (fun xs => xs.head?))
      let decodedSecondEntry? :=
        Option.map (fun d => d.entry)
          (Option.bind decodedEntries? (fun xs => xs.drop 1 |>.head?))
      let decodedStatxValidity? :=
        Option.map (fun s => (s.attrValid, s.attrValidNsec)) decodedStatx?
      pure
        [ checkEq "recorded request observations count is three" (3 : Nat) recorded.length
        , checkEq "U1 recorded request observation binds decoded readdirplus body"
            [(u1, n1, Fuse.opcodeReaddirplus, .readdirplus readIn)]
            (observationsOf u1 recorded)
        , checkEq "U2 recorded request observation binds decoded statx body"
            [(u2, n2, Fuse.opcodeStatx, .statx statxIn)] (observationsOf u2 recorded)
        , checkEq "U3 recorded request observation binds decoded lookup body"
            [(u3, n3, Fuse.opcodeLookup, .lookup lookupName)] (observationsOf u3 recorded)
        , checkEq "READDIRPLUS fixture first entry carries nonzero validity" true
            (dirent1.entry.entryValid != 0 && dirent1.entry.attrValid != 0 &&
              dirent1.entry.entryValidNsec != 0 && dirent1.entry.attrValidNsec != 0)
        , checkEq "READDIRPLUS fixture second entry carries nonzero validity" true
            (dirent2.entry.entryValid != 0 && dirent2.entry.attrValid != 0 &&
              dirent2.entry.entryValidNsec != 0 && dirent2.entry.attrValidNsec != 0)
        , checkEq "READDIRPLUS decoded entry list binds zero-validity expected records"
            (some expectedEntries) decodedEntries?
        , checkEq "READDIRPLUS decoded first entry validity fields are all zero"
            (some entry1Bounded) decodedFirstEntry?
        , checkEq "READDIRPLUS decoded second entry validity fields are all zero"
            (some entry2Bounded) decodedSecondEntry?
        , checkEq "READDIRPLUS decoded entries preserve ino, off, and direntType"
            (some [(dirent1.ino, dirent1.off, dirent1.direntType),
              (dirent2.ino, dirent2.off, dirent2.direntType)])
            decodedEntryPairs?
        , checkEq "READDIRPLUS decoded entries preserve every dirent name"
            (some [bytesData dirent1.name, bytesData dirent2.name])
            decodedEntryNames?
        , checkEq "READDIRPLUS decoded entries preserve nodeid, generation, and attr"
            (some [(entry1.nodeid, entry1.generation, entry1.attr),
              (entry2.nodeid, entry2.generation, entry2.attr)])
            decodedEntryFields?
        , checkEq "READDIRPLUS reply frame length is outHeaderSize plus aligned record sizes"
            (some expectedReaddirSize) ((findFrame? u1 frames).map ByteArray.size)
        , checkOptBytes "READDIRPLUS reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u1 (.ok (.readdirplus expectedEntries))))
            (findFrame? u1 frames)
        , checkEq "STATX fixture carries nonzero attrValid and attrValidNsec" true
            (statxOut.attrValid != 0 && statxOut.attrValidNsec != 0)
        , checkEq "STATX decoded reply binds zero-validity expected statx"
            (some statxOutBounded) decodedStatx?
        , checkEq "STATX decoded validity fields are both zero"
            (some ((0 : UInt64), (0 : UInt32))) decodedStatxValidity?
        , checkEq "STATX decoded flags equals fixture flags"
            (some statxOut.flags) (Option.map (fun s => s.flags) decodedStatx?)
        , checkEq "STATX decoded spare equals fixture spare"
            (some statxOut.spare) (Option.map (fun s => s.spare) decodedStatx?)
        , checkEq "STATX decoded stat equals fixture stat"
            (some statxOut.stat) (Option.map (fun s => s.stat) decodedStatx?)
        , checkEq "STATX reply frame length is outHeaderSize + statxOutSize"
            (some (Fuse.outHeaderSize + Fuse.statxOutSize))
            ((findFrame? u2 frames).map ByteArray.size)
        , checkOptBytes "STATX reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u2 (.ok (.statx statxOutBounded))))
            (findFrame? u2 frames)
        , checkEq "entry control fixture carries nonzero entry and attribute validity" true
            (controlEntry.entryValid != 0 && controlEntry.attrValid != 0 &&
              controlEntry.entryValidNsec != 0 && controlEntry.attrValidNsec != 0)
        , checkEq "entry control decoded reply binds zero-validity expected entry"
            (some controlEntryBounded) decodedControl?
        , checkEq "entry control reply frame length is outHeaderSize + entryOutSize"
            (some (Fuse.outHeaderSize + Fuse.entryOutSize))
            ((findFrame? u3 frames).map ByteArray.size)
        , checkOptBytes "entry control reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u3 (.ok (.entry controlEntryBounded))))
            (findFrame? u3 frames)
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "exactly four complete reply frames are written" (4 : Nat) frames.length
        , checkEq "INIT reply U0 appears exactly once" (1 : Nat) (countU u0 uniques)
        , checkEq "READDIRPLUS reply U1 appears exactly once" (1 : Nat) (countU u1 uniques)
        , checkEq "STATX reply U2 appears exactly once" (1 : Nat) (countU u2 uniques)
        , checkEq "LOOKUP reply U3 appears exactly once" (1 : Nat) (countU u3 uniques)
        , checkCond "every reply frame unique is a requesting unique"
            allRequesting (describeReplyFrames frames)
        , checkCond "every reply frame is whole-framed" (framesFramingOk frames)
            (describeReplyFrames frames)
        , checkCond "every success reply carries error 0" (framesSuccessOk frames)
            (describeReplyFrames frames)
        , checkEq "final inFlight is 0" (0 : Nat) snap.inFlight
        , checkEq "final pendingUniques is empty" ([] : List UInt64) snap.pendingUniques
        , checkEq "final queuedReplies is 0" (0 : Nat) snap.queuedReplies
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  pure { name, cases }

-- PUMP26: extended requests through Pump.Handler, Pump.newMemHandler, bounded, interrupt, drain --

private def pump26DispatchCases (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x2601
  let u1 : UInt64 := 0x2602
  let u2 : UInt64 := 0x2603
  let u3 : UInt64 := 0x2604
  let u4 : UInt64 := 0x2605
  let u5 : UInt64 := 0x2606
  let u6 : UInt64 := 0x2607
  let u7 : UInt64 := 0x2608
  let u8 : UInt64 := 0x2609
  let u9 : UInt64 := 0x260A
  let u10 : UInt64 := 0x260B
  let u11 : UInt64 := 0x260C
  let u12 : UInt64 := 0x260D
  let u13 : UInt64 := 0x260E
  let u14 : UInt64 := 0x260F
  let n1 : UInt64 := 0x161
  let n2 : UInt64 := 0x162
  let n3 : UInt64 := 0x163
  let n4 : UInt64 := 0x164
  let n5 : UInt64 := 0x165
  let n6 : UInt64 := 0x166
  let n7 : UInt64 := 0x167
  let n8 : UInt64 := 0x168
  let n9 : UInt64 := 0x169
  let n10 : UInt64 := 0x16A
  let n11 : UInt64 := 0x16B
  let n12 : UInt64 := 0x16C
  let n13 : UInt64 := 0x16D
  let n14 : UInt64 := 0x16E
  let linkName := bytesOf [0x68, 0x61, 0x72, 0x64]
  let symlinkName := bytesOf [0x73, 0x79, 0x6d]
  let symlinkTarget := bytesOf [0x74, 0x61, 0x72, 0x67, 0x65, 0x74]
  let mknodName := bytesOf [0x6e, 0x6f, 0x64, 0x65]
  let xattrName := bytesOf [0x75, 0x73, 0x65, 0x72, 0x2e, 0x6b]
  let xattrValue := bytesOf [0x76, 0x61, 0x6c]
  let xattrNamesPayload := bytesOf [0x75, 0x73, 0x65, 0x72, 0x2e, 0x6b, 0x00]
  let readlinkData := bytesOf [0x74, 0x61, 0x72, 0x67, 0x65, 0x74]
  let linkIn : Fuse.LinkIn := { oldnodeid := 0x71 }
  let mknodIn : Fuse.MknodIn := { mode := 0o100644, rdev := 0x22, umask := 18, padding := 0 }
  let setxattrIn : Fuse.SetxattrIn :=
    { size := UInt32.ofNat xattrValue.size, flags := 0, setxattrFlags := 0, padding := 0 }
  let getxattrIn : Fuse.GetxattrIn := { size := 16, padding := 0 }
  let listxattrIn : Fuse.GetxattrIn := { size := 64, padding := 0 }
  let fsyncDirIn : Fuse.FsyncIn := { fh := 0x99, fsyncFlags := 1, padding := 0 }
  let fallocateIn : Fuse.FallocateIn :=
    { fh := 0x9A, offset := 4096, length := 8192, mode := 0x10, padding := 0 }
  let readIn : Fuse.ReadIn :=
    { fh := 0x9B, offset := 2, size := 4096, readFlags := 0, lockOwner := 0,
      flags := 0, padding := 0 }
  let lseekIn : Fuse.LseekIn :=
    { fh := 0x9C, offset := 7, whence := 1, padding := 0 }
  let copyIn : Fuse.CopyFileRangeIn :=
    { fhIn := 0x9D, offIn := 11, nodeidOut := 0x1E5, fhOut := 0x9E, offOut := 22,
      len := 33, flags := 1 }
  let statxIn : Fuse.StatxIn :=
    { getattrFlags := 1, reserved := 0, fh := 0x9F, sxFlags := 0x100, sxMask := 0x7ff }
  let mkAttr (ino : UInt64) (size : UInt64) (mode : UInt32) (nlink : UInt32) :
      Fuse.Attr :=
    { ino := ino, size := size, blocks := 0, atime := 0, mtime := 0, ctime := 0,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := mode, nlink := nlink,
      uid := 1000, gid := 1000, rdev := 0, blksize := 4096, flags := 0 }
  let mkEntry (nodeid generation : UInt64) (attr : Fuse.Attr) : Fuse.EntryOut :=
    { nodeid := nodeid, generation := generation, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := attr }
  let entryLink : Fuse.EntryOut := mkEntry 0x771 0x21 (mkAttr 0x761 11 0x81a4 1)
  let entrySym : Fuse.EntryOut := mkEntry 0x772 0x22 (mkAttr 0x762 22 0xa1ff 2)
  let entryMk : Fuse.EntryOut := mkEntry 0x773 0x23 (mkAttr 0x763 33 0x81a4 3)
  let direntA : Fuse.DirentPlus :=
    { entry := mkEntry 0x781 0x31 (mkAttr 0x771 1 0x81a4 1), ino := 0x781,
      off := 1, direntType := 8, name := bytesOf [0x61] }
  let direntB : Fuse.DirentPlus :=
    { entry := mkEntry 0x782 0x32 (mkAttr 0x772 2 0x41ed 2), ino := 0x782,
      off := 2, direntType := 4, name := bytesOf [0x62] }
  let dirents : List Fuse.DirentPlus := [direntA, direntB]
  let lseekOut : Fuse.LseekOut := { offset := 0x12345 }
  let writeOut : Fuse.WriteOut := { size := 0x20, padding := 0 }
  let sxTimeA : Fuse.SxTime := { sec := Int64.ofUInt64 11, nsec := 12, reserved := 0 }
  let sxTimeB : Fuse.SxTime := { sec := Int64.ofUInt64 13, nsec := 14, reserved := 0 }
  let statxStat : Fuse.Statx :=
    { mask := 0x7ff, blksize := 4096, attributes := 0x1234, nlink := 2, uid := 1000,
      gid := 1000, mode := 0x81a4, spare0 := 0x40, ino := 0x791, size := 1234,
      blocks := 7, attributesMask := 0x55, atime := sxTimeA, btime := sxTimeB,
      ctime := sxTimeB, mtime := sxTimeA, rdevMajor := 1, rdevMinor := 2,
      devMajor := 3, devMinor := 4 }
  let statxOut : Fuse.StatxOut :=
    { attrValid := 0, attrValidNsec := 0, flags := 0x12340000, spare := (0, 0),
      stat := statxStat }
  let observations ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List RequestObservation))
  let handler : Pump.Handler :=
    { handle := fun request _ctx => do
        LeanIn.Task.Async.ofIO (observations.atomically do
          let xs ← get
          set (xs ++ [(request.header.unique, request.header.nodeid,
            request.header.opcode, request.body)]))
        if request.header.unique == u1 then
          pure (.ok (.entry entryLink))
        else if request.header.unique == u2 then
          pure (.ok (.entry entrySym))
        else if request.header.unique == u3 then
          pure (.ok (.data readlinkData))
        else if request.header.unique == u4 then
          pure (.ok (.entry entryMk))
        else if request.header.unique == u5 || request.header.unique == u8 ||
            request.header.unique == u9 || request.header.unique == u10 then
          pure (.ok .empty)
        else if request.header.unique == u6 then
          pure (.ok (.data xattrValue))
        else if request.header.unique == u7 then
          pure (.ok (.data xattrNamesPayload))
        else if request.header.unique == u11 then
          pure (.ok (.readdirplus dirents))
        else if request.header.unique == u12 then
          pure (.ok (.lseek lseekOut))
        else if request.header.unique == u13 then
          pure (.ok (.write writeOut))
        else if request.header.unique == u14 then
          pure (.ok (.statx statxOut))
        else
          pure (.error .inval) }
  let inputs : List ByteArray :=
    [ setxattrInitRequestFrame u0,
      Fuse.encodeRequest (mkRequest u1 n1 (.link linkIn linkName)),
      Fuse.encodeRequest (mkRequest u2 n2 (.symlink symlinkName symlinkTarget)),
      Fuse.encodeRequest (mkRequest u3 n3 .readlink),
      Fuse.encodeRequest (mkRequest u4 n4 (.mknod mknodIn mknodName)),
      Fuse.encodeRequest (mkRequest u5 n5 (.setxattr setxattrIn xattrName xattrValue)),
      Fuse.encodeRequest (mkRequest u6 n6 (.getxattr getxattrIn xattrName)),
      Fuse.encodeRequest (mkRequest u7 n7 (.listxattr listxattrIn)),
      Fuse.encodeRequest (mkRequest u8 n8 (.removexattr xattrName)),
      Fuse.encodeRequest (mkRequest u9 n9 (.fsyncdir fsyncDirIn)),
      Fuse.encodeRequest (mkRequest u10 n10 (.fallocate fallocateIn)),
      Fuse.encodeRequest (mkRequest u11 n11 (.readdirplus readIn)),
      Fuse.encodeRequest (mkRequest u12 n12 (.lseek lseekIn)),
      Fuse.encodeRequest (mkRequest u13 n13 (.copyFileRange copyIn)),
      Fuse.encodeRequest (mkRequest u14 n14 (.statx statxIn)) ]
  let cases ← withFreshPump sharedRoute
      { maxInFlight := 16, maxQueuedReplies := 16
        sessionConfig := { supportedFlags := Fuse.setxattrExt } } handler {} false
    fun fuseS stopS probe pump task => do
      signalFuseReady fuseS stopS
      let _ ← inputs.forM fun input => do
        let _ ← fuseS.awaitReadPending
        let _ ← pushReadIO fuseS input
      let _ ← probe.tracker.awaitAtLeast 15
      let _ ← fuseS.awaitReadPending
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let snap ← LeanIn.Task.Async.ofIO pump.snapshot
      let recorded ← LeanIn.Task.Async.ofIO (observations.atomically do pure (← get))
      let frames := fs.writes
      let uniques := uniquesOfFrames frames
      let expectedRequests : List (String × UInt64 × UInt64 × UInt32 × Fuse.RequestBody) :=
        [ ("link", u1, n1, Fuse.opcodeLink, .link linkIn linkName),
          ("symlink", u2, n2, Fuse.opcodeSymlink, .symlink symlinkName symlinkTarget),
          ("readlink", u3, n3, Fuse.opcodeReadlink, .readlink),
          ("mknod", u4, n4, Fuse.opcodeMknod, .mknod mknodIn mknodName),
          ("setxattr", u5, n5, Fuse.opcodeSetxattr,
            .setxattr setxattrIn xattrName xattrValue),
          ("getxattr", u6, n6, Fuse.opcodeGetxattr, .getxattr getxattrIn xattrName),
          ("listxattr", u7, n7, Fuse.opcodeListxattr, .listxattr listxattrIn),
          ("removexattr", u8, n8, Fuse.opcodeRemovexattr, .removexattr xattrName),
          ("fsyncdir", u9, n9, Fuse.opcodeFsyncdir, .fsyncdir fsyncDirIn),
          ("fallocate", u10, n10, Fuse.opcodeFallocate, .fallocate fallocateIn),
          ("readdirplus", u11, n11, Fuse.opcodeReaddirplus, .readdirplus readIn),
          ("lseek", u12, n12, Fuse.opcodeLseek, .lseek lseekIn),
          ("copy_file_range", u13, n13, Fuse.opcodeCopyFileRange,
            .copyFileRange copyIn),
          ("statx", u14, n14, Fuse.opcodeStatx, .statx statxIn) ]
      let expectedReplies : List (String × UInt64 × Except Fuse.Errno Fuse.Reply) :=
        [ ("link", u1, .ok (.entry entryLink)),
          ("symlink", u2, .ok (.entry entrySym)),
          ("readlink", u3, .ok (.data readlinkData)),
          ("mknod", u4, .ok (.entry entryMk)),
          ("setxattr", u5, .ok .empty),
          ("getxattr", u6, .ok (.data xattrValue)),
          ("listxattr", u7, .ok (.data xattrNamesPayload)),
          ("removexattr", u8, .ok .empty),
          ("fsyncdir", u9, .ok .empty),
          ("fallocate", u10, .ok .empty),
          ("readdirplus", u11, .ok (.readdirplus dirents)),
          ("lseek", u12, .ok (.lseek lseekOut)),
          ("copy_file_range", u13, .ok (.write writeOut)),
          ("statx", u14, .ok (.statx statxOut)) ]
      let expectedUniques : List (String × UInt64) :=
        [ ("INIT", u0), ("link", u1), ("symlink", u2), ("readlink", u3),
          ("mknod", u4), ("setxattr", u5), ("getxattr", u6), ("listxattr", u7),
          ("removexattr", u8), ("fsyncdir", u9), ("fallocate", u10),
          ("readdirplus", u11), ("lseek", u12), ("copy_file_range", u13),
          ("statx", u14) ]
      let requesting := expectedUniques.map (fun pair => pair.2)
      let allRequesting :=
        uniques.foldl (fun ok u => ok && requesting.contains u) true
      let requestChecks := expectedRequests.map fun (op, u, n, opcode, body) =>
        checkEq s!"{op} request observation binds decoded body and opcode"
          [(u, n, opcode, body)] (observationsOf u recorded)
      let replyChecks := expectedReplies.map fun (op, u, reply) =>
        checkOptBytes s!"{op} reply frame equals Fuse.encodeReply byte-for-byte"
          (some (Fuse.encodeReply u reply)) (findFrame? u frames)
      let uniqueChecks := expectedUniques.map fun (op, u) =>
        checkEq s!"{op} reply unique {u} appears exactly once" (1 : Nat) (countU u uniques)
      let decodedReaddir? := (findFrame? u11 frames).bind decodeReaddirPlusListOf
      let decodedStatx? := (findFrame? u14 frames).bind decodeStatxOutOf
      let statxValidity? :=
        Option.map (fun s => (s.attrValid, s.attrValidNsec)) decodedStatx?
      let cases : List CheckCase :=
        [ checkEq "recorded request observations count is fourteen"
            (14 : Nat) recorded.length ]
        ++ requestChecks
        ++ [ checkCond "pump returns ok" (pumpSucceeded result)
               (describePumpResult result)
           , checkEq "exactly fifteen complete reply frames are written" (15 : Nat) frames.length
           , checkEq "final inFlight is 0" (0 : Nat) snap.inFlight
           , checkEq "final pendingUniques is empty" ([] : List UInt64) snap.pendingUniques
           , checkEq "final queuedReplies is 0" (0 : Nat) snap.queuedReplies
           , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
           , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
        ++ uniqueChecks
        ++ [ checkCond "every reply frame unique is a requesting unique"
               allRequesting (describeReplyFrames frames)
           , checkCond "every reply frame is whole-framed" (framesFramingOk frames)
               (describeReplyFrames frames)
           , checkCond "every success reply carries error 0" (framesSuccessOk frames)
               (describeReplyFrames frames) ]
        ++ replyChecks
        ++ [ checkEq "READDIRPLUS reply payload decodes to zero-validity dirent records"
               (some dirents) decodedReaddir?
           , checkEq "STATX reply payload decodes to zero-validity statx fixture"
               (some statxOut) decodedStatx?
           , checkEq "STATX decoded validity fields are both zero"
               (some ((0 : UInt64), (0 : UInt32))) statxValidity? ]
      pure cases
  pure cases

private def pump26BoundedCases (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x2701
  let u1 : UInt64 := 0x2702
  let u2 : UInt64 := 0x2703
  let n1 : UInt64 := 0x171
  let n2 : UInt64 := 0x172
  let fallocateIn : Fuse.FallocateIn :=
    { fh := 0xC1, offset := 16, length := 32, mode := 0, padding := 0 }
  let copyIn : Fuse.CopyFileRangeIn :=
    { fhIn := 0xC2, offIn := 8, nodeidOut := 0x1C5, fhOut := 0xC3, offOut := 24,
      len := 40, flags := 1 }
  let copyReply : Fuse.WriteOut := { size := 40, padding := 0 }
  let entered1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let release1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let entered2 ← LeanIn.Task.Async.ofIO newJoinUnit
  let active ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let maxActive ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let entries ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new ([] : List (UInt64 × Nat × Nat × List UInt64 × Nat)))
  let bodies ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List RequestObservation))
  let sourcesCell ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new (none : Option (ScriptedSource × Pump)))
  let handler : Pump.Handler :=
    { handle := fun request _ctx => do
        let u := request.header.unique
        let activeNow ← LeanIn.Task.Async.ofIO (active.atomically do
          let n ← get
          set (n + 1)
          pure (n + 1))
        LeanIn.Task.Async.ofIO (maxActive.atomically do
          let m ← get
          if activeNow > m then set activeNow)
        let snap? ← LeanIn.Task.Async.ofIO (sourcesCell.atomically do pure (← get))
        let (reads, inFlight, pending) ← match snap? with
          | some (fuseS, pump) => do
              let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
              let ps ← LeanIn.Task.Async.ofIO pump.snapshot
              pure (fs.readCalls.length, ps.inFlight, ps.pendingUniques)
          | none => pure ((0 : Nat), (0 : Nat), ([] : List UInt64))
        LeanIn.Task.Async.ofIO (entries.atomically do
          let xs ← get
          set (xs ++ [(u, reads, inFlight, pending, activeNow)]))
        LeanIn.Task.Async.ofIO (bodies.atomically do
          let xs ← get
          set (xs ++ [(request.header.unique, request.header.nodeid,
            request.header.opcode, request.body)]))
        if u == u1 then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst entered1 sharedRoute ())
          let _ ← awaitJoin release1
          LeanIn.Task.Async.ofIO (active.atomically do
            let n ← get
            set (n - 1))
          pure (.ok .empty)
        else if u == u2 then
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst entered2 sharedRoute ())
          LeanIn.Task.Async.ofIO (active.atomically do
            let n ← get
            set (n - 1))
          pure (.ok (.write copyReply))
        else
          LeanIn.Task.Async.ofIO (active.atomically do
            let n ← get
            set (n - 1))
          pure (.error .inval) }
  let cases ← withFreshPump sharedRoute { maxInFlight := 1, maxQueuedReplies := 16 } handler {} false
    fun fuseS stopS probe pump task => do
      LeanIn.Task.Async.ofIO (sourcesCell.atomically do set (some (fuseS, pump)))
      let _ ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute (do
        let _ ← probe.tracker.awaitAtLeast 2
        LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst entered1 sharedRoute ())))
      let _ ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute (do
        let _ ← probe.tracker.awaitAtLeast 3
        LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst entered2 sharedRoute ())))
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u1 n1 (.fallocate fallocateIn)))
      let _ ← awaitJoin entered1
      let fsMid ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let pMid ← LeanIn.Task.Async.ofIO pump.snapshot
      let activeMid ← LeanIn.Task.Async.ofIO (active.atomically do pure (← get))
      let maxMid ← LeanIn.Task.Async.ofIO (maxActive.atomically do pure (← get))
      let entriesMid ← LeanIn.Task.Async.ofIO (entries.atomically do pure (← get))
      let _ ← LeanIn.Task.Async.ofIO
        (fuseS.pushRead (Fuse.encodeRequest (mkRequest u2 n2 (.copyFileRange copyIn))))
      let fsQueued ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let pQueued ← LeanIn.Task.Async.ofIO pump.snapshot
      let entriesQueued ← LeanIn.Task.Async.ofIO (entries.atomically do pure (← get))
      LeanIn.Task.Join.resolveFirst release1 sharedRoute ()
      let _ ← awaitJoin entered2
      let entriesAfter ← LeanIn.Task.Async.ofIO (entries.atomically do pure (← get))
      let _ ← probe.tracker.awaitAtLeast 3
      let _ ← LeanIn.Task.Async.ofIO fuseS.clearReady
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let snap ← LeanIn.Task.Async.ofIO pump.snapshot
      let recorded ← LeanIn.Task.Async.ofIO (entries.atomically do pure (← get))
      let recordedBodies ← LeanIn.Task.Async.ofIO (bodies.atomically do pure (← get))
      let maxFinal ← LeanIn.Task.Async.ofIO (maxActive.atomically do pure (← get))
      let writesAfter ← probe.writesAfterCloseCount
      let frames := fs.writes
      let uniques := uniquesOfFrames frames
      let allRequesting :=
        uniques.foldl (fun ok u => ok && (u == u0 || u == u1 || u == u2)) true
      let u2InMid := (entriesMid.filter (fun e => e.1 == u2)).length
      pure
        [ checkEq "U1 handler-entry observation binds reads=2, inFlight=1, pending=[U1], active=1"
            [(u1, (2 : Nat), (1 : Nat), [u1], (1 : Nat))]
            (recorded.filter (fun e => e.1 == u1))
        , checkEq "U2 is absent from recorded entries before U1 settles"
            (0 : Nat) u2InMid
        , checkEq "at bound: active handlers is 1" (1 : Nat) activeMid
        , checkEq "at bound: maximum active handlers is 1" (1 : Nat) maxMid
        , checkEq "at bound: fuse read calls stayed at INIT + U1 (2)"
            (2 : Nat) fsMid.readCalls.length
        , checkEq "at bound: pump inFlight is 1" (1 : Nat) pMid.inFlight
        , checkEq "at bound: pending uniques are [U1]" [u1] pMid.pendingUniques
        , checkEq "before U1 settles: no read issued for queued U2 (still 2 reads)"
            (2 : Nat) fsQueued.readCalls.length
        , checkEq "before U1 settles: queued U2 outcome remains unread (1)"
            (1 : Nat) fsQueued.queuedReadOutcomes
        , checkEq "before U1 settles: U2 is not dispatched"
            ([] : List (UInt64 × Nat × Nat × List UInt64 × Nat))
            (entriesQueued.filter (fun e => e.1 == u2))
        , checkEq "before U1 settles: pump still holds only U1" [u1] pQueued.pendingUniques
        , checkEq "U2 handler-entry observation binds reads=3, inFlight=1, pending=[U2], active=1"
            [(u2, (3 : Nat), (1 : Nat), [u2], (1 : Nat))]
            (entriesAfter.filter (fun e => e.1 == u2))
        , checkEq "exactly one recorded observation per unique" (2 : Nat) recorded.length
        , checkEq "U1 observation binds decoded fallocate body"
            [(u1, n1, Fuse.opcodeFallocate, .fallocate fallocateIn)]
            (observationsOf u1 recordedBodies)
        , checkEq "U2 observation binds decoded copy_file_range body"
            [(u2, n2, Fuse.opcodeCopyFileRange, .copyFileRange copyIn)]
            (observationsOf u2 recordedBodies)
        , checkEq "max active handlers over the run is 1" (1 : Nat) maxFinal
        , checkEq "exactly three complete reply frames are written" (3 : Nat) frames.length
        , checkEq "INIT reply U0 appears exactly once" (1 : Nat) (countU u0 uniques)
        , checkEq "FALLOCATE reply U1 appears exactly once" (1 : Nat) (countU u1 uniques)
        , checkEq "COPY_FILE_RANGE reply U2 appears exactly once" (1 : Nat) (countU u2 uniques)
        , checkCond "every reply frame unique is a requesting unique"
            allRequesting (describeReplyFrames frames)
        , checkCond "every reply frame is whole-framed" (framesFramingOk frames)
            (describeReplyFrames frames)
        , checkCond "every success reply carries error 0" (framesSuccessOk frames)
            (describeReplyFrames frames)
        , checkEq "FALLOCATE reply frame length is outHeaderSize"
            (some Fuse.outHeaderSize) ((findFrame? u1 frames).map ByteArray.size)
        , checkOptBytes "FALLOCATE reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u1 (.ok .empty))) (findFrame? u1 frames)
        , checkEq "COPY_FILE_RANGE reply payload decodes to typed write reply"
            (some copyReply) ((findFrame? u2 frames).bind decodeWriteOutOf)
        , checkOptBytes "COPY_FILE_RANGE reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u2 (.ok (.write copyReply)))) (findFrame? u2 frames)
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "final inFlight is 0" (0 : Nat) snap.inFlight
        , checkEq "final pendingUniques is empty" ([] : List UInt64) snap.pendingUniques
        , checkEq "final queuedReplies is 0" (0 : Nat) snap.queuedReplies
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls
        , checkEq "no write after close" (0 : Nat) writesAfter ]
  pure cases

private def pump26InterruptCases (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x2801
  let u1 : UInt64 := 0x2802
  let ui : UInt64 := 0x2803
  let n1 : UInt64 := 0x181
  let fallocateIn : Fuse.FallocateIn :=
    { fh := 0xD1, offset := 4, length := 8, mode := 0, padding := 0 }
  let entered ← LeanIn.Task.Async.ofIO newJoinUnit
  let release ← LeanIn.Task.Async.ofIO newJoinUnit
  let calls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let observed ← LeanIn.Task.Async.ofIO (Std.Mutex.new (none : Option Bool))
  let handler : Pump.Handler :=
    { handle := fun request ctx => do
        if request.header.unique == u1 then
          LeanIn.Task.Async.ofIO (calls.atomically do
            let n ← get
            set (n + 1))
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst entered sharedRoute ())
          let _ ← awaitJoin release
          let interrupted ← LeanIn.Task.Async.ofIO ctx.interrupted
          LeanIn.Task.Async.ofIO (observed.atomically do set (some interrupted))
          pure (.ok .empty)
        else
          pure (.error .inval) }
  let cases ← withFreshPump sharedRoute { maxInFlight := 4, maxQueuedReplies := 16 } handler {} false
    fun fuseS stopS probe pump task => do
      let _ ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute (do
        let _ ← probe.tracker.awaitAtLeast 2
        LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst entered sharedRoute ())))
      signalFuseReady fuseS stopS
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (initRequestFrame u0)
      let _ ← probe.tracker.awaitAtLeast 1
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (Fuse.encodeRequest (mkRequest u1 n1 (.fallocate fallocateIn)))
      let _ ← awaitJoin entered
      let _ ← fuseS.awaitReadPending
      pushReadIO fuseS (interruptRequestFrame ui u1)
      let _ ← fuseS.awaitReadPending
      let mid ← LeanIn.Task.Async.ofIO pump.snapshot
      let fsInterrupt ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let _ ← LeanIn.Task.Async.ofIO fuseS.clearReady
      LeanIn.Task.Join.resolveFirst release sharedRoute ()
      let _ ← probe.tracker.awaitAtLeast 2
      let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
      pushEofIO fuseS
      let result ← LeanIn.Task.Async.await task
      let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
      let snap ← LeanIn.Task.Async.ofIO pump.snapshot
      let callCount ← LeanIn.Task.Async.ofIO (calls.atomically do pure (← get))
      let interrupted ← LeanIn.Task.Async.ofIO (observed.atomically do pure (← get))
      let frames := fs.writes
      let uniques := uniquesOfFrames frames
      let initFrame := findFrame? u0 frames |>.getD ByteArray.empty
      let u1Frame := findFrame? u1 frames |>.getD ByteArray.empty
      let uiFrames := uniques.filter (fun u => u == ui)
      pure
        [ checkEq "U1 handler invoked exactly once" (1 : Nat) callCount
        , checkEq "U1 handler observes interrupted = true" (some true) interrupted
        , checkCond "U1 remains pending at interrupt time" (mid.pendingUniques.contains u1)
            s!"pending {repr mid.pendingUniques}"
        , checkEq "at interrupt time writes contain only the INIT reply"
            [u0] (uniquesOfFrames fsInterrupt.writes)
        , checkEq "no reply frame binds the interrupt unique Ui"
            (0 : Nat) uiFrames.length
        , checkEq "exactly two reply frames are written (INIT and U1)"
            (2 : Nat) frames.length
        , checkEq "INIT reply U0 appears exactly once" (1 : Nat) (countU u0 uniques)
        , checkEq "FALLOCATE reply U1 appears exactly once" (1 : Nat) (countU u1 uniques)
        , checkCond "both present reply frames carry error 0"
            (replySuccessOk initFrame && replySuccessOk u1Frame)
            s!"init {describeOutHeader initFrame}, u1 {describeOutHeader u1Frame}"
        , checkEq "FALLOCATE reply frame length is outHeaderSize"
            (some Fuse.outHeaderSize) (some u1Frame.size)
        , checkOptBytes "FALLOCATE reply frame equals Fuse.encodeReply byte-for-byte"
            (some (Fuse.encodeReply u1 (.ok .empty))) (some u1Frame)
        , checkCond "every reply frame is whole-framed" (framesFramingOk frames)
            (describeReplyFrames frames)
        , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
        , checkEq "final inFlight is 0" (0 : Nat) snap.inFlight
        , checkEq "final pendingUniques is empty" ([] : List UInt64) snap.pendingUniques
        , checkEq "final queuedReplies is 0" (0 : Nat) snap.queuedReplies
        , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
        , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
  pure cases

private def pump26MemCases (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let uid : UInt32 := 1000
  let gid : UInt32 := 1000
  let dataAttr : Fuse.Projection.NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := uid, gid := gid,
      mtime := 1, mtimeNsec := 0 }
  let prepared : Fuse.Mem.State :=
    Fuse.Mem.putBaseEntry Fuse.Mem.empty
      { path := ["data"], kind := .directory, attr := dataAttr, openPolicy := .mode, writable := true }
  let (memHandler, _memCell) ← LeanIn.Task.Async.ofIO (Pump.newMemHandler prepared)
  let u0 : UInt64 := 0x2901
  let u1 : UInt64 := 0x2902
  let u2 : UInt64 := 0x2903
  let u3 : UInt64 := 0x2904
  let u4 : UInt64 := 0x2905
  let u5 : UInt64 := 0x2906
  let u6 : UInt64 := 0x2907
  let u7 : UInt64 := 0x2908
  let u8 : UInt64 := 0x2909
  let u9 : UInt64 := 0x290A
  let u10 : UInt64 := 0x290B
  let u11 : UInt64 := 0x290C
  let dataName := bytesOf [0x64, 0x61, 0x74, 0x61]
  let symName := bytesOf [0x73, 0x79, 0x6d]
  let target := bytesOf [0x74, 0x31]
  let fileName := bytesOf [0x66, 0x69, 0x6c, 0x65]
  let xattrName := bytesOf [0x75, 0x73, 0x65, 0x72, 0x2e, 0x6b]
  let xattrValue := bytesOf [0x76, 0x61, 0x6c]
  let xattrNamesPayload := bytesOf [0x75, 0x73, 0x65, 0x72, 0x2e, 0x6b, 0x00]
  let metadataName :=
    bytesOf [0x2e, 0x6d, 0x65, 0x74, 0x61, 0x64, 0x61, 0x74, 0x61, 0x2e,
      0x6a, 0x73, 0x6f, 0x6e]
  let inputs : List ByteArray :=
    [ setxattrInitRequestFrame u0,
      Fuse.encodeRequest (mkRequest u1 1 (.lookup dataName)),
      Fuse.encodeRequest (mkRequest u2 2 (.symlink symName target)),
      Fuse.encodeRequest (mkRequest u3 3 .readlink),
      Fuse.encodeRequest (mkRequest u4 2
        (.mknod { mode := 0o100644, rdev := 0, umask := 0, padding := 0 } fileName)),
      Fuse.encodeRequest (mkRequest u5 4
        (.setxattr { size := UInt32.ofNat xattrValue.size, flags := 0, setxattrFlags := 0, padding := 0 } xattrName xattrValue)),
      Fuse.encodeRequest (mkRequest u6 4
        (.getxattr { size := 16, padding := 0 } xattrName)),
      Fuse.encodeRequest (mkRequest u7 4 (.listxattr { size := 64, padding := 0 })),
      Fuse.encodeRequest (mkRequest u8 4 (.removexattr xattrName)),
      Fuse.encodeRequest (mkRequest u9 4
        (.statx { getattrFlags := 0, reserved := 0, fh := 0, sxFlags := 0, sxMask := 0x7ff })),
      Fuse.encodeRequest (mkRequest u10 2 (.opendir { flags := 0, openFlags := 0 })),
      Fuse.encodeRequest (mkRequest u11 2
        (.readdirplus { fh := 1, offset := 0, size := 4096, readFlags := 0, lockOwner := 0, flags := 0, padding := 0 })) ]
  let cases ← withFreshPump sharedRoute
      { maxInFlight := 1, maxQueuedReplies := 16
        sessionConfig := { supportedFlags := Fuse.setxattrExt } }
      memHandler {} false fun fuseS stopS probe pump task => do
    signalFuseReady fuseS stopS
    let _ ← inputs.forM fun input => do
      let _ ← fuseS.awaitReadPending
      let _ ← pushReadIO fuseS input
    let _ ← probe.tracker.awaitAtLeast 12
    let _ ← fuseS.awaitReadPending
    let _ ← LeanIn.Task.Async.ofIO stopS.signalReadable
    pushEofIO fuseS
    let result ← LeanIn.Task.Async.await task
    let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
    let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
    let snap ← LeanIn.Task.Async.ofIO pump.snapshot
    let frames := fs.writes
    let uniques := uniquesOfFrames frames
    let expectedUniques : List (String × UInt64) :=
      [ ("INIT", u0), ("lookup", u1), ("symlink", u2), ("readlink", u3),
        ("mknod", u4), ("setxattr", u5), ("getxattr", u6), ("listxattr", u7),
        ("removexattr", u8), ("statx", u9), ("opendir", u10),
        ("readdirplus", u11) ]
    let requesting := expectedUniques.map (fun pair => pair.2)
    let allRequesting :=
      uniques.foldl (fun ok u => ok && requesting.contains u) true
    let uniqueChecks := expectedUniques.map fun (op, u) =>
      checkEq s!"{op} reply unique {u} appears exactly once" (1 : Nat) (countU u uniques)
    let lookupEntry? := (findFrame? u1 frames).bind decodeEntryOutOf
    let symEntry? := (findFrame? u2 frames).bind decodeEntryOutOf
    let mknodEntry? := (findFrame? u4 frames).bind decodeEntryOutOf
    let readlinkPayload? := Option.map framePayload (findFrame? u3 frames)
    let getxattrPayload? := Option.map framePayload (findFrame? u6 frames)
    let listxattrPayload? := Option.map framePayload (findFrame? u7 frames)
    let statxOut? := (findFrame? u9 frames).bind decodeStatxOutOf
    let openOut? := (findFrame? u10 frames).bind decodeOpenOutOf
    let readdirEntries? := (findFrame? u11 frames).bind decodeReaddirPlusListOf
    let readdirNames? :=
      Option.map (fun xs => xs.map (fun d => bytesData d.name)) readdirEntries?
    let fileRec? :=
      Option.bind readdirEntries? (fun xs => xs.find? (fun d => d.name == fileName))
    let symRec? :=
      Option.bind readdirEntries? (fun xs => xs.find? (fun d => d.name == symName))
    let fileFields? :=
      Option.map (fun d => (d.entry.nodeid, d.entry.attr.mode, d.entry.attr.size))
        fileRec?
    let symFields? :=
      Option.map (fun d => (d.entry.nodeid, d.entry.attr.mode, d.entry.attr.size))
        symRec?
    let cases : List CheckCase :=
      [ checkEq "lookup reply binds data nodeid 2"
          (some (2 : UInt64)) (Option.map (fun e => e.nodeid) lookupEntry?)
      , checkEq "lookup reply binds data directory mode"
          (some (0x41ed : UInt32)) (Option.map (fun e => e.attr.mode) lookupEntry?)
      , checkEq "symlink reply binds nodeid 3"
          (some (3 : UInt64)) (Option.map (fun e => e.nodeid) symEntry?)
      , checkEq "symlink reply binds symlink mode 0xA1FF"
          (some (0xa1ff : UInt32)) (Option.map (fun e => e.attr.mode) symEntry?)
      , checkEq "symlink reply binds target length 2"
          (some (2 : UInt64)) (Option.map (fun e => e.attr.size) symEntry?)
      , checkOptBytes "readlink reply payload equals symlink target"
          (some target) readlinkPayload?
      , checkEq "mknod reply binds nodeid 4"
          (some (4 : UInt64)) (Option.map (fun e => e.nodeid) mknodEntry?)
      , checkEq "mknod reply binds regular file mode 0x81A4"
          (some (0x81a4 : UInt32)) (Option.map (fun e => e.attr.mode) mknodEntry?)
      , checkEq "mknod reply binds empty size 0"
          (some (0 : UInt64)) (Option.map (fun e => e.attr.size) mknodEntry?)
      , checkEq "setxattr reply is an empty frame of outHeaderSize"
          (some Fuse.outHeaderSize) ((findFrame? u5 frames).map ByteArray.size)
      , checkOptBytes "getxattr reply payload equals stored value"
          (some xattrValue) getxattrPayload?
      , checkOptBytes "listxattr reply payload equals name plus NUL terminator"
          (some xattrNamesPayload) listxattrPayload?
      , checkEq "removexattr reply is an empty frame of outHeaderSize"
          (some Fuse.outHeaderSize) ((findFrame? u8 frames).map ByteArray.size)
      , checkEq "statx reply binds inode 4"
          (some (4 : UInt64)) (Option.map (fun s => s.stat.ino) statxOut?)
      , checkEq "statx reply binds regular file mode 0x81A4"
          (some (0x81a4 : UInt16)) (Option.map (fun s => s.stat.mode) statxOut?)
      , checkEq "statx reply binds size 0"
          (some (0 : UInt64)) (Option.map (fun s => s.stat.size) statxOut?)
      , checkEq "statx reply binds nlink 1"
          (some (1 : UInt32)) (Option.map (fun s => s.stat.nlink) statxOut?)
      , checkEq "statx reply binds mask 0x7ff"
          (some (0x7ff : UInt32)) (Option.map (fun s => s.stat.mask) statxOut?)
      , checkEq "statx reply binds blksize 4096"
          (some (4096 : UInt32)) (Option.map (fun s => s.stat.blksize) statxOut?)
      , checkEq "statx reply binds zero attrValid"
          (some (0 : UInt64)) (Option.map (fun s => s.attrValid) statxOut?)
      , checkEq "statx reply binds zero attrValidNsec"
          (some (0 : UInt32)) (Option.map (fun s => s.attrValidNsec) statxOut?)
      , checkEq "opendir reply binds fh 1"
          (some (1 : UInt64)) (Option.map (fun o => o.fh) openOut?)
      , checkEq "opendir reply binds zero open flags and backing id"
          (some ((0 : UInt32), (0 : Int32)))
          (Option.map (fun o => (o.openFlags, o.backingId)) openOut?)
      , checkEq "readdirplus reply names are metadata, file, sym"
          (some [bytesData metadataName, bytesData fileName, bytesData symName])
          readdirNames?
      , checkEq "readdirplus file record binds nodeid 4, mode 0x81A4, size 0"
          (some ((4 : UInt64), (0x81a4 : UInt32), (0 : UInt64))) fileFields?
      , checkEq "readdirplus sym record binds nodeid 3, mode 0xA1FF, size 2"
          (some ((3 : UInt64), (0xa1ff : UInt32), (2 : UInt64))) symFields?
      , checkCond "pump returns ok" (pumpSucceeded result) (describePumpResult result)
      , checkEq "exactly twelve complete reply frames are written" (12 : Nat) frames.length ]
      ++ uniqueChecks
      ++ [ checkCond "every reply frame unique is a requesting unique"
             allRequesting (describeReplyFrames frames)
         , checkCond "every reply frame is whole-framed" (framesFramingOk frames)
             (describeReplyFrames frames)
         , checkCond "every success reply carries error 0" (framesSuccessOk frames)
             (describeReplyFrames frames)
         , checkEq "final inFlight is 0" (0 : Nat) snap.inFlight
         , checkEq "final pendingUniques is empty" ([] : List UInt64) snap.pendingUniques
         , checkEq "final queuedReplies is 0" (0 : Nat) snap.queuedReplies
         , checkEq "fuse closed once" (1 : Nat) fs.closeCalls
         , checkEq "stop closed once" (1 : Nat) ss.closeCalls ]
    pure cases
  pure cases

private def pump26Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PUMP26 extended requests through Pump.Handler, Pump.newMemHandler, bounded, interrupt, drain"
  let dispatch ← pump26DispatchCases sharedRoute
  let bounded ← pump26BoundedCases sharedRoute
  let interrupt ← pump26InterruptCases sharedRoute
  let mem ← pump26MemCases sharedRoute
  pure { name, cases := dispatch ++ bounded ++ interrupt ++ mem }

-- PUMP27: shared-runtime Device entries on caller-owned runtimes -------------------------------

private def pump27RunFresh {α : Type} (carriers : Nat) (a : LeanIn.Task.Async α) : IO α := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 carriers
  let (_, result) ← LeanIn.Runtime.runCarriersWait e carriers a
  pure result

private def pump27Record (order : Std.Mutex (List String)) (name : String) : IO Unit := do
  order.atomically do
    let xs ← get
    set (xs ++ [name])

private def pump27Count (cell : Std.Mutex Nat) : IO Unit := do
  cell.atomically do
    let n ← get
    set (n + 1)

private def pump27CountGet (cell : Std.Mutex Nat) : IO Nat :=
  cell.atomically do pure (← get)

private def pump27Index? (needle : String) (xs : List String) : Option Nat :=
  let rec go : List String → Nat → Option Nat
    | [], _ => none
    | y :: ys, i => if y == needle then some i else go ys (i + 1)
  go xs 0

private def pump27AllHookCount (cell : Std.Mutex Nat) : Pump.Hooks :=
  { onFuseSource := fun _ => pump27Count cell
    onPump := fun _ => pump27Count cell
    onStart := do
      LeanIn.Task.Async.ofIO (pump27Count cell)
      pure (.ok ())
    onBeforeClose := do
      pump27Count cell
      pure (.ok ())
    onShutdown := do
      pump27Count cell
      pure (.ok ()) }

private def pump27CountingHandler (cell : Std.Mutex Nat) : Pump.Handler :=
  Pump.Handler.ofIO (fun _ _ => do
    pump27Count cell
    pure (.ok .empty))

private def pump27ProgramA (push : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x2701
  let config : Pump.Config := { maxInFlight := 4, maxQueuedReplies := 8 }
  let order ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List String))
  let onPumpJoin ← LeanIn.Task.Async.ofIO newJoinUnit
  let fuseCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let pumpCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let shutdownCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let handlerCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let pumpCell ← LeanIn.Task.Async.ofIO (Std.Mutex.new (none : Option Pump))
  let pumpSnapAtHook ← LeanIn.Task.Async.ofIO (Std.Mutex.new (none : Option Pump.Snapshot))
  let fuseSourceCell ← LeanIn.Task.Async.ofIO (Std.Mutex.new (none : Option Source))
  let hooks : Pump.Hooks :=
    { onFuseSource := fun source => do
        pump27Count fuseCalls
        fuseSourceCell.atomically do set (some source)
        pump27Record order "onFuseSource"
      onPump := fun pump => do
        pump27Count pumpCalls
        let snap ← Pump.snapshot pump
        pumpSnapAtHook.atomically do set (some snap)
        pumpCell.atomically do set (some pump)
        pump27Record order "onPump"
        LeanIn.Task.Join.resolveFirst onPumpJoin push ()
      onShutdown := do
        pump27Count shutdownCalls
        pump27Record order "onShutdown"
        pure (.ok ()) }
  let handler := pump27CountingHandler handlerCalls
  let fuseS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
  let stopS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
  let pumpTask ← LeanIn.Task.Async.spawn
    (Device.runSourcesAsync config fuseS.source stopS.source handler hooks)
  let peerTask ← LeanIn.Task.Async.spawn do
    let _ ← awaitJoin onPumpJoin
    LeanIn.Task.Async.ofIO (pump27Record order "peer")
    pure "peer-completed"
  let _ ← fuseS.awaitWaitersAtLeast 1
  let _ ← stopS.awaitWaitersAtLeast 1
  pushReadIO fuseS (initRequestFrame u0)
  pushEofIO fuseS
  let _ ← LeanIn.Task.Async.ofIO fuseS.signalReadable
  let pumpResult ← LeanIn.Task.Async.await pumpTask
  let peerResult ← LeanIn.Task.Async.await peerTask
  let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
  let orderNow ← LeanIn.Task.Async.ofIO (order.atomically do pure (← get))
  let fCalls ← LeanIn.Task.Async.ofIO (pump27CountGet fuseCalls)
  let pCalls ← LeanIn.Task.Async.ofIO (pump27CountGet pumpCalls)
  let sCalls ← LeanIn.Task.Async.ofIO (pump27CountGet shutdownCalls)
  let hCalls ← LeanIn.Task.Async.ofIO (pump27CountGet handlerCalls)
  let pumpOpt ← LeanIn.Task.Async.ofIO (pumpCell.atomically do pure (← get))
  let snapAtOpt ← LeanIn.Task.Async.ofIO (pumpSnapAtHook.atomically do pure (← get))
  let liveOk ← match pumpOpt, snapAtOpt with
    | some pump, some snapAt => do
        let after ← Pump.snapshot pump
        pure (pump.config == config && !snapAt.fuseClosed && !snapAt.stopClosed &&
          snapAt.negotiatedProtocol.isNone && after.fuseClosed && after.stopClosed &&
          after.inFlight == 0)
    | _, _ => pure false
  let fuseSrcOpt ← LeanIn.Task.Async.ofIO (fuseSourceCell.atomically do pure (← get))
  let capturedFuseClosed ← match fuseSrcOpt with
    | some src => do
        let closed ← src.isClosed
        let raw ← src.rawFd?
        pure (closed && raw.isNone)
    | none => pure false
  let onPumpBeforePeer :=
    match pump27Index? "onPump" orderNow, pump27Index? "peer" orderNow with
    | some ip, some iq => ip < iq
    | _, _ => false
  let fuseBeforePump :=
    match pump27Index? "onFuseSource" orderNow, pump27Index? "onPump" orderNow with
    | some ifu, some ip => ifu < ip
    | _, _ => false

  -- Invalid configuration on the same caller-owned runtime: zero source/hook/handler contact.
  let badHookCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let badHandlerCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let badFuseS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
  let badStopS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
  let badConfig : Pump.Config := { maxInFlight := 0, maxQueuedReplies := 16 }
  let badResult ← Device.runSourcesAsync badConfig badFuseS.source badStopS.source
    (pump27CountingHandler badHandlerCalls) (pump27AllHookCount badHookCalls)
  let bf ← LeanIn.Task.Async.ofIO badFuseS.snapshot
  let bs ← LeanIn.Task.Async.ofIO badStopS.snapshot
  let badHooks ← LeanIn.Task.Async.ofIO (pump27CountGet badHookCalls)
  let badHandler ← LeanIn.Task.Async.ofIO (pump27CountGet badHandlerCalls)
  let badContact :=
    bf.waitCalls + bf.readCalls.length + bf.writes.length + bf.closeCalls +
      bs.waitCalls + bs.readCalls.length + bs.writes.length + bs.closeCalls
  pure
    [ checkEq "A: runSourcesAsync on caller runtime returns ok" (Except.ok () : Except Pump.Error Unit)
        pumpResult
    , checkEq "A: concurrent peer task completes after pump signal" "peer-completed" peerResult
    , checkCond "A: onPump signals before peer completes" onPumpBeforePeer s!"{repr orderNow}"
    , checkCond "A: onFuseSource runs before onPump" fuseBeforePump s!"{repr orderNow}"
    , checkEq "A: onFuseSource called once" (1 : Nat) fCalls
    , checkEq "A: onPump called once" (1 : Nat) pCalls
    , checkEq "A: onShutdown called once" (1 : Nat) sCalls
    , checkEq "A: handler called zero times for INIT-only run" (0 : Nat) hCalls
    , checkCond "A: onPump receives the live pump (config and live snapshots match)"
        liveOk "onPump did not observe the matching live pump handle"
    , checkCond "A: captured fuse source is closed with no live descriptor after run"
        capturedFuseClosed "captured fuse source still open or missing"
    , checkEq "A: fuse source closes exactly once" (1 : Nat) fs.closeCalls
    , checkEq "A: stop source closes exactly once" (1 : Nat) ss.closeCalls
    , checkCond "A: both scripted sources report closed" (fs.closed && ss.closed)
        s!"fuse closed {fs.closed}, stop closed {ss.closed}"
    , checkEq "A: invalid config returns typed invalidConfig"
        (Except.error (Pump.Error.invalidConfig 0 16)) badResult
    , checkEq "A: invalid config performs zero source wait/read/write/close" (0 : Nat) badContact
    , checkEq "A: invalid config performs zero hook contact" (0 : Nat) badHooks
    , checkEq "A: invalid config performs zero handler contact" (0 : Nat) badHandler ]

private def pump27ProgramB : LeanIn.Task.Async (List CheckCase) := do
  let config : Pump.Config := { maxInFlight := 4, maxQueuedReplies := 8 }
  let badConfig : Pump.Config := { maxInFlight := 16, maxQueuedReplies := 0 }
  let mut cases : List CheckCase := []

  -- Invalid config refuses before descriptor adoption and leaves real descriptors untouched.
  match ← LeanIn.Task.Async.ofIO Shim.pipePair with
  | .error err =>
      cases := cases ++ [failCase "B: Shim.pipePair succeeds for invalid-config case"
        s!"observed {repr err}"]
  | .ok (readEnd, writeEnd) =>
      match ← LeanIn.Task.Async.ofIO Shim.StopDescriptor.create with
      | .error errno =>
          cases := cases ++ [failCase "B: stop descriptor creation succeeds"
            s!"errno {errno}"]
      | .ok stop =>
          let readRaw? ← LeanIn.Task.Async.ofIO readEnd.rawFd?
          let writeRaw? ← LeanIn.Task.Async.ofIO writeEnd.rawFd?
          let stopRaw? ← LeanIn.Task.Async.ofIO stop.rawFd?
          match readRaw?, writeRaw?, stopRaw? with
          | some readRaw, some _writeRaw, some stopRaw =>
              let hookCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
              let handlerCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
              let result ← Device.runDescriptorsAsync readRaw.toNat stopRaw.toNat badConfig
                (pump27CountingHandler handlerCalls) (pump27AllHookCount hookCalls)
              let hooks ← LeanIn.Task.Async.ofIO (pump27CountGet hookCalls)
              let hCalls ← LeanIn.Task.Async.ofIO (pump27CountGet handlerCalls)
              let readStillOpen ← LeanIn.Task.Async.ofIO readEnd.isOpen
              let writeStillOpen ← LeanIn.Task.Async.ofIO writeEnd.isOpen
              let stopStillRaw ← LeanIn.Task.Async.ofIO stop.rawFd?
              let close1 ← LeanIn.Task.Async.ofIO readEnd.close
              let close2 ← LeanIn.Task.Async.ofIO writeEnd.close
              let close3 ← LeanIn.Task.Async.ofIO stop.close
              cases := cases ++
                [ checkEq "B: invalid config returns typed invalidConfig"
                    (Except.error (Pump.Error.invalidConfig 16 0)) result
                , checkEq "B: invalid config performs zero hook contact" (0 : Nat) hooks
                , checkEq "B: invalid config performs zero handler contact" (0 : Nat) hCalls
                , checkCond "B: real descriptors remain live after invalid config"
                    (readStillOpen && writeStillOpen && stopStillRaw == some stopRaw)
                    s!"read {readStillOpen}, write {writeStillOpen}, stop {repr stopStillRaw}"
                , checkCond "B: real descriptors close cleanly after invalid config"
                    (close1 == Except.ok () && close2 == Except.ok () &&
                      close3 == Except.ok ())
                    s!"close results {repr close1}, {repr close2}, {repr close3}" ]
          | _, _, _ =>
              let _ ← LeanIn.Task.Async.ofIO readEnd.close
              let _ ← LeanIn.Task.Async.ofIO writeEnd.close
              let _ ← LeanIn.Task.Async.ofIO stop.close
              cases := cases ++ [failCase "B: descriptors report live raw fds"
                s!"read {repr readRaw?}, write {repr writeRaw?}, stop {repr stopRaw?}"]

  -- Valid run on real descriptors with EOF: adopts on calling carrier, closes sources once.
  match ← LeanIn.Task.Async.ofIO Shim.pipePair with
  | .error err =>
      cases := cases ++ [failCase "B: Shim.pipePair succeeds for valid case"
        s!"observed {repr err}"]
  | .ok (readEnd, writeEnd) =>
      match ← LeanIn.Task.Async.ofIO writeEnd.close with
      | .error errno =>
          let _ ← LeanIn.Task.Async.ofIO readEnd.close
          cases := cases ++ [failCase "B: pipe write-end close succeeds"
            s!"errno {errno}"]
      | .ok () =>
          match ← LeanIn.Task.Async.ofIO readEnd.rawFd? with
          | none =>
              cases := cases ++ [failCase "B: pipe read-end has a live raw fd" "observed none"]
          | some fuseRaw =>
              match ← LeanIn.Task.Async.ofIO Shim.StopDescriptor.create with
              | .error errno =>
                  cases := cases ++ [failCase "B: stop descriptor creation succeeds"
                    s!"errno {errno}"]
              | .ok stop =>
                  match ← LeanIn.Task.Async.ofIO stop.rawFd? with
                  | none =>
                      cases := cases ++ [failCase "B: stop descriptor has a live raw fd"
                        "observed none"]
                  | some stopRaw =>
                      let order ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List String))
                      let fuseCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
                      let pumpCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
                      let shutdownCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
                      let handlerCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
                      let sourceCell ← LeanIn.Task.Async.ofIO
                        (Std.Mutex.new (none : Option Source))
                      let hooks : Pump.Hooks :=
                        { onFuseSource := fun src => do
                            pump27Count fuseCalls
                            sourceCell.atomically do set (some src)
                            pump27Record order "onFuseSource"
                          onPump := fun _ => do
                            pump27Count pumpCalls
                            pump27Record order "onPump"
                          onShutdown := do
                            pump27Count shutdownCalls
                            pump27Record order "onShutdown"
                            pure (.ok ()) }
                      let result ← Device.runDescriptorsAsync fuseRaw.toNat stopRaw.toNat
                        config (pump27CountingHandler handlerCalls) hooks
                      let srcOpt ← LeanIn.Task.Async.ofIO
                        (sourceCell.atomically do pure (← get))
                      let srcClosed ← match srcOpt with
                        | some src => do
                            let closed ← src.isClosed
                            let raw ← src.rawFd?
                            pure (closed && raw.isNone)
                        | none => pure false
                      let fCalls ← LeanIn.Task.Async.ofIO (pump27CountGet fuseCalls)
                      let pCalls ← LeanIn.Task.Async.ofIO (pump27CountGet pumpCalls)
                      let sCalls ← LeanIn.Task.Async.ofIO (pump27CountGet shutdownCalls)
                      let hCalls ← LeanIn.Task.Async.ofIO (pump27CountGet handlerCalls)
                      let orderNow ← LeanIn.Task.Async.ofIO
                        (order.atomically do pure (← get))
                      let fusedBeforePump :=
                        match pump27Index? "onFuseSource" orderNow,
                            pump27Index? "onPump" orderNow with
                        | some i, some j => i < j
                        | _, _ => false
                      cases := cases ++
                        [ checkEq "B: valid descriptor run returns ok"
                            (Except.ok () : Except Pump.Error Unit) result
                        , checkEq "B: onFuseSource called once" (1 : Nat) fCalls
                        , checkEq "B: onPump called once" (1 : Nat) pCalls
                        , checkEq "B: onShutdown called once" (1 : Nat) sCalls
                        , checkEq "B: handler called zero times for EOF-only run" (0 : Nat) hCalls
                        , checkCond "B: captured adopted fuse source is closed with no live fd"
                            srcClosed "onFuseSource source still open or missing"
                        , checkCond "B: onFuseSource runs before onPump" fusedBeforePump
                            s!"{repr orderNow}" ]

  -- Invalid/huge raw descriptor maps to typed invalidDescriptor with no hooks/handler contact.
  let hugeHookCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let hugeHandlerCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let hugeResult ← Device.runDescriptorsAsync 1000000000 1000000001 config
    (pump27CountingHandler hugeHandlerCalls) (pump27AllHookCount hugeHookCalls)
  let hugeHooks ← LeanIn.Task.Async.ofIO (pump27CountGet hugeHookCalls)
  let hugeHandler ← LeanIn.Task.Async.ofIO (pump27CountGet hugeHandlerCalls)
  let hugeTyped := match hugeResult with
    | .error (.invalidDescriptor detail) => !detail.isEmpty
    | _ => false
  cases := cases ++
    [ checkCond "B: huge raw descriptors map to typed invalidDescriptor"
        hugeTyped s!"observed {describePumpResult hugeResult}"
    , checkEq "B: invalid descriptor touches zero hooks" (0 : Nat) hugeHooks
    , checkEq "B: invalid descriptor touches zero handler" (0 : Nat) hugeHandler ]
  pure cases

private def pump27ProgramC : LeanIn.Task.Async (List CheckCase) := do
  let config : Pump.Config := { maxInFlight := 4, maxQueuedReplies := 8 }
  let badConfig : Pump.Config := { maxInFlight := 0, maxQueuedReplies := 16 }
  let mountpoint := ""
  let options : Device.MountOptions := { mountpoint := mountpoint }
  let mut cases : List CheckCase := []

  -- Invalid config refuses before any mount, descriptor, or hook contact.
  match ← LeanIn.Task.Async.ofIO Shim.StopDescriptor.create with
  | .error errno =>
      cases := cases ++ [failCase "C: stop descriptor creation succeeds (invalid config)"
        s!"errno {errno}"]
  | .ok stop =>
      let rawBefore ← LeanIn.Task.Async.ofIO stop.rawFd?
      let hookCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
      let handlerCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
      let badResult ← Device.runMountedAsync options stop badConfig
        (pump27CountingHandler handlerCalls) (pump27AllHookCount hookCalls)
      let rawAfter ← LeanIn.Task.Async.ofIO stop.rawFd?
      let hooks ← LeanIn.Task.Async.ofIO (pump27CountGet hookCalls)
      let hCalls ← LeanIn.Task.Async.ofIO (pump27CountGet handlerCalls)
      let close1 ← LeanIn.Task.Async.ofIO stop.close
      let rawClosed ← LeanIn.Task.Async.ofIO stop.rawFd?
      let close2 ← LeanIn.Task.Async.ofIO stop.close
      cases := cases ++
        [ checkEq "C: invalid config returns typed invalidConfig"
            (Except.error (Pump.Error.invalidConfig 0 16)) badResult
        , checkEq "C: invalid config performs zero hook contact" (0 : Nat) hooks
        , checkEq "C: invalid config performs zero handler contact" (0 : Nat) hCalls
        , checkCond "C: invalid config leaves stop descriptor live"
            (rawBefore.isSome && rawAfter == rawBefore)
            s!"before {repr rawBefore}, after {repr rawAfter}"
        , checkCond "C: stop descriptor closes once and second close is idempotent"
            (close1 == Except.ok () && close2 == Except.ok () && rawClosed.isNone)
            s!"close1 {repr close1}, close2 {repr close2}, raw {repr rawClosed}" ]

  -- Empty mountpoint maps to typed mountFailed, closes stop once, no hooks, no unmount.
  match ← LeanIn.Task.Async.ofIO Shim.StopDescriptor.create with
  | .error errno =>
      cases := cases ++ [failCase "C: stop descriptor creation succeeds (mount failure)"
        s!"errno {errno}"]
  | .ok stop =>
      let hookCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
      let handlerCalls ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
      let result ← Device.runMountedAsync options stop config
        (pump27CountingHandler handlerCalls) (pump27AllHookCount hookCalls)
      let rawAfter ← LeanIn.Task.Async.ofIO stop.rawFd?
      let hooks ← LeanIn.Task.Async.ofIO (pump27CountGet hookCalls)
      let hCalls ← LeanIn.Task.Async.ofIO (pump27CountGet handlerCalls)
      let close2 ← LeanIn.Task.Async.ofIO stop.close
      let typedOk := match result with
        | .error (.mountFailed detail) =>
            !detail.isEmpty && (Pump.Error.describe (.mountFailed detail)).contains detail
        | _ => false
      cases := cases ++
        [ checkCond "C: empty mountpoint returns typed mountFailed with nonempty detail"
            typedOk s!"observed {describePumpResult result}"
        , checkCond "C: mountFailed describe includes the detail"
            (match result with
             | .error (.mountFailed detail) =>
                 let text := Pump.Error.describe (.mountFailed detail)
                 text.contains detail && text.contains "mount failed"
             | _ => false)
            s!"observed {describePumpResult result}"
        , checkEq "C: mount failure closes stop descriptor once" true rawAfter.isNone
        , checkEq "C: second stop close is idempotent" true (close2 == Except.ok ())
        , checkEq "C: mount failure performs zero hook contact" (0 : Nat) hooks
        , checkEq "C: mount failure performs zero handler contact" (0 : Nat) hCalls ]

  -- MountOptions defaults and custom field retention.
  let defaults : Device.MountOptions := { mountpoint := mountpoint }
  let custom : Device.MountOptions :=
    { mountpoint := "/tmp/leanin-fuse-custom", fsname := "custom-fs", writable := true }
  cases := cases ++
    [ checkEq "C: MountOptions default fsname is leanin-fuse" "leanin-fuse" defaults.fsname
    , checkEq "C: MountOptions default writable is false" false defaults.writable
    , checkEq "C: MountOptions retains custom mountpoint" "/tmp/leanin-fuse-custom"
        custom.mountpoint
    , checkEq "C: MountOptions retains custom fsname" "custom-fs" custom.fsname
    , checkEq "C: MountOptions retains custom writable" true custom.writable ]
  pure cases

private def pump27Group : IO CheckGroup := do
  let name := "PUMP27 shared-runtime Device entries on caller-owned runtimes"
  let eA ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let pushA := LeanIn.Runtime.sharedPush eA
  let (_, casesA) ← LeanIn.Runtime.runCarriersWait eA 2 (pump27ProgramA pushA)
  let casesB ← pump27RunFresh 2 pump27ProgramB
  let casesC ← pump27RunFresh 2 pump27ProgramC
  pure { name, cases := casesA ++ casesB ++ casesC }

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
  let g17 ← pump17Group sharedRoute
  let g18 ← pump18Group sharedRoute
  let g19 ← pump19Group sharedRoute
  let g20 ← pump20Group sharedRoute
  let g21 ← pump21Group sharedRoute
  let g22 ← pump22Group sharedRoute
  let g23 ← pump23Group sharedRoute
  let g24 ← pump24Group sharedRoute
  let g25 ← pump25Group sharedRoute
  let g26 ← pump26Group sharedRoute
  let g27 ← LeanIn.Task.Async.ofIO pump27Group
  pure [g1, g2, g3, g4, g5, g6, g7, g8, g10, g11, g12, g13, g14, g15, g16,
    g17, g18, g19, g20, g21, g22, g23, g24, g25, g26, g27]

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
