import Std
import LeanIn
import Fuse
import Fuse.Op
import Fuse.Wire
import Fuse.Session
import LeanInFuse
import LeanInFuse.Dynamic
import LeanInFuseDevice

/-!
# `leanin-fuse-dynamic-slice2-contract-check`

Independent deterministic behavior contract executable for slice 2 of the dynamic adapter work:
validated invalidation emission through the adapter and device pump outbound write paths, the
`onPump` hook, bounded reply queues, and active-emitter shutdown. Groups DYNAD5, DYNAD7, DYNPUMP1,
DYNPUMP2, and DYNPUMP4 exercise only the public `LeanInFuse`, `LeanInFuse.Dynamic`, and
`LeanInFuseDevice` APIs.

The executable uses no clock, sleep, timeout, network, mount, or external process. Each scenario
group prints `ok <group> (<n> cases)` or `FAIL` details and the process exits nonzero on any
failure.
-/

namespace Slice2ContractCheck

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
      IO.println s!"ok {group.name} ({count} cases)"
    else
      IO.println s!"FAIL {group.name} ({groupFailures}/{count} cases failed)"
  if failures == 0 then
    IO.println s!"all contract checks passed ({total} cases)"
    pure true
  else
    IO.println s!"{failures} of {total} contract checks failed"
    pure false

-- Deterministic fixtures -----------------------------------------------------------------------

private def sampleAttr : Fuse.Attr :=
  { ino := 77
    size := 12
    blocks := 3
    atime := 1
    mtime := 2
    ctime := 3
    atimensec := 4
    mtimensec := 5
    ctimensec := 6
    mode := 0x1a4
    nlink := 1
    uid := 1000
    gid := 2000
    rdev := 0
    blksize := 4096
    flags := 0 }

private def entryWithValid : Fuse.EntryOut :=
  { nodeid := 77, generation := 9, entryValid := 11, attrValid := 12
    entryValidNsec := 13, attrValidNsec := 14, attr := sampleAttr }

private def entryBounded : Fuse.EntryOut :=
  { nodeid := 77, generation := 9, entryValid := 0, attrValid := 0
    entryValidNsec := 0, attrValidNsec := 0, attr := sampleAttr }

private def attrWithValid : Fuse.AttrOut :=
  { attrValid := 15, attrValidNsec := 16, dummy := 17, attr := sampleAttr }

private def attrBounded : Fuse.AttrOut :=
  { attrValid := 0, attrValidNsec := 0, dummy := 17, attr := sampleAttr }

private def invEntryA : Fuse.Invalidation := .entry 2 "a".toUTF8
private def invEntryB : Fuse.Invalidation := .entry 2 "b".toUTF8
private def invInode3 : Fuse.Invalidation := .inode 3 0 0
private def invInode9 : Fuse.Invalidation := .inode 9 0x10 0x20
private def invBadParent : Fuse.Invalidation := .entry 0 "bad".toUTF8
private def invBadEmpty : Fuse.Invalidation := .entry 2 "".toUTF8

private def mkRequest (unique nodeid : UInt64) (body : Fuse.RequestBody) : Fuse.Request :=
  { header :=
      { len := 0, opcode := 0, unique := unique, nodeid := nodeid
        uid := 1000, gid := 2000, pid := 4321, totalExtlen := 0, padding := 0 }
    body := body }

private def initFrame (unique : UInt64) (minor : UInt32) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0
    (.init { major := 7, minor := minor, maxReadahead := 262144, flags := 0, flags2 := 0 }))

private def getattrFrame (unique nodeid fh : UInt64) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique nodeid
    (.getattr { getattrFlags := 0, dummy := 0, fh := fh }))

-- Frame helpers --------------------------------------------------------------------------------

private def headerOf? (frame : ByteArray) : Option Fuse.OutHeader :=
  match Fuse.decodeOutHeader frame with
  | .ok header => some header
  | .error _ => none

private def uniqueOfFrame (frame : ByteArray) : Option UInt64 :=
  (headerOf? frame).map (fun header => header.unique)

private def frameComplete (frame : ByteArray) : Bool :=
  match headerOf? frame with
  | some header => header.len.toNat == frame.size
  | none => false

private def framesComplete (frames : List ByteArray) : Bool :=
  frames.all frameComplete

private def frameWithUnique? (frames : List ByteArray) (unique : UInt64) :
    Option ByteArray :=
  frames.find? (fun frame => uniqueOfFrame frame == some unique)

private def replySuccessOk (frame : ByteArray) (unique : UInt64) : Bool :=
  match headerOf? frame with
  | some header => header.error == 0 && header.unique == unique && header.len.toNat == frame.size
  | none => false

private def notificationFrames (frames : List ByteArray) : List ByteArray :=
  frames.filter (fun frame => uniqueOfFrame frame == some (0 : UInt64))

private def notificationValue? (frame : ByteArray) : Option Fuse.Invalidation :=
  match headerOf? frame with
  | some header =>
    if header.unique == 0 && header.len.toNat == frame.size then
      match Fuse.decodeNotification frame with
      | .ok invalidation => some invalidation
      | .error _ => none
    else
      none
  | none => none

private def notificationValues (frames : List ByteArray) : List Fuse.Invalidation :=
  (notificationFrames frames).filterMap notificationValue?

private def describeFrame (frame : ByteArray) : String :=
  match headerOf? frame with
  | some header =>
      s!"len={header.len.toNat} error={header.error} unique={header.unique} size={frame.size}"
  | none => s!"decode-failed size={frame.size}"

private def describeFrames (frames : List ByteArray) : String :=
  "[" ++ String.intercalate "; " (frames.map describeFrame) ++ "]"

-- LeanIn harness helpers -----------------------------------------------------------------------

private def newJoinUnit : IO (LeanIn.Task.Join Unit) :=
  (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))

private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx k⟩

private def joinWaitIO (j : LeanIn.Task.Join Unit) : IO Unit := do
  let signal ← Std.Mutex.new (false : Bool)
  let cv ← Std.Condvar.new
  let cancel ← LeanIn.Task.Cancel.new
  let ctx := LeanIn.Task.Ctx.unbound cancel
    (fun (_ : LeanIn.Task.Item) => (pure () : BaseIO Unit))
  LeanIn.Task.Join.onReady j ctx (fun () _ => do
    signal.atomically do set true
    cv.notifyAll)
  let _ ← signal.atomicallyOnce cv
    (pred := do return (← get))
    (k := do return ())

private def sharedSpawnRoute {α : Type} (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (a : LeanIn.Task.Async α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => a.step k { ctx with resume := sharedRoute }⟩

private def withCarriers {α : Type}
    (action : (LeanIn.Task.Item → BaseIO Unit) → LeanIn.Task.Async α) :
    IO (Except String α) := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 6
  let sharedRoute := LeanIn.Runtime.sharedPush e
  try
    let (_, result) ← LeanIn.Runtime.runCarriersWait e 6 (action sharedRoute)
    pure (.ok result)
  catch err => pure (.error (toString err))

/-- Run the harness program on a dedicated single-carrier executor while adapter or pump tasks use a
separate multi-carrier executor. Blocking gate IO on the multi-carrier side can therefore occupy its
carriers without delaying the coordinator, and the coordinator and its emitter share one carrier, so
an emitter step that resolves the coordinator's join runs to its reply-capacity wait before the
coordinator can resume. -/
private def withAdapterCarriers {α : Type}
    (action : (LeanIn.Sched.Executor LeanIn.Task.Item 256) →
      (LeanIn.Task.Item → BaseIO Unit) → LeanIn.Task.Async α) :
    IO (Except String α) := do
  let adapterExec ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 6
  let carriers ← LeanIn.Runtime.startCarriers adapterExec 6
  let sharedRoute := LeanIn.Runtime.sharedPush adapterExec
  let result ←
    try
      let programExec ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
      let (_, result) ← LeanIn.Runtime.runCarriersWait programExec 1 (action adapterExec sharedRoute)
      pure (.ok result)
    catch err => pure (.error (toString err))
  try
    carriers.stop
  finally
    carriers.join
  pure result

private def gatedDevice (fake : LeanInFuse.FakeDevice) (openFrames : Nat)
    (gate : LeanIn.Task.Join Unit) : IO LeanInFuse.Device := do
  let reads ← IO.mkRef (0 : Nat)
  let base := fake.toDevice
  pure
    { readMessage := do
        let n ← reads.modifyGet fun n => (n, n + 1)
        if n < openFrames then
          base.readMessage
        else
          joinWaitIO gate
          pure none
      writeReady := base.writeReady
      writeReply := base.writeReply
      close := base.close }

/-- Emit after resolving `ready` on this task's own route, so the waiting coordinator resumes only
after this task has entered `emitInvalidations` and parked on reply capacity. -/
private def emitAfterReady (adapter : LeanInFuse.Adapter)
    (ready : LeanIn.Task.Join Unit) (invalidations : List Fuse.Invalidation) :
    LeanIn.Task.Async LeanInFuse.Dynamic.EmissionSummary := do
  let push ← LeanIn.Task.Async.push
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? ready push ())
  LeanInFuse.Adapter.emitInvalidations adapter invalidations

private def emitPumpAfterReady (pump : LeanInFuseDevice.Pump)
    (ready : LeanIn.Task.Join Unit) (invalidations : List Fuse.Invalidation) :
    LeanIn.Task.Async LeanInFuse.Dynamic.EmissionSummary := do
  let push ← LeanIn.Task.Async.push
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? ready push ())
  LeanInFuseDevice.Pump.emitInvalidations pump invalidations

private def adapterRunOk : Except LeanInFuse.Adapter.Error Unit → Bool
  | .ok () => true
  | .error _ => false

private def pumpRunOk : Except LeanInFuseDevice.Pump.Error Unit → Bool
  | .ok () => true
  | .error _ => false

private def pumpResultIsInvalidConfig (maxInFlight maxQueued : Nat) :
    Except LeanInFuseDevice.Pump.Error Unit → Bool
  | .error (.invalidConfig m q) => m == maxInFlight && q == maxQueued
  | _ => false

private def suppressionUnavailable (invs : List Fuse.Invalidation) :
    List LeanInFuse.Dynamic.Suppression :=
  invs.map fun invalidation =>
    { invalidation := invalidation
      reason := LeanInFuse.Dynamic.SuppressionReason.unavailable }

-- DYNAD5 ---------------------------------------------------------------------------------------

private def dynad5Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  -- Uninitialized adapter: every supplied invalidation is suppressed as unavailable, no write.
  let fake0 ← LeanIn.Task.Async.ofIO (LeanInFuse.FakeDevice.new [])
  let handler0 : LeanInFuse.Adapter.Handler :=
    { handle := fun _ _ => pure (.ok .empty) }
  let adapter0 ← LeanIn.Task.Async.ofIO (LeanInFuse.Adapter.new {} fake0.toDevice handler0)
  let initInvs : List Fuse.Invalidation := [invEntryA, invInode3]
  let summary0 ← LeanInFuse.Adapter.emitInvalidations adapter0 initInvs
  let snap0 ← LeanIn.Task.Async.ofIO fake0.snapshot

  -- Minor-50 initialized adapter kept active by a parked read gate with INIT reply held closed.
  let u0 : UInt64 := 0x6001
  let u1 : UInt64 := 0x6002
  let fake ← LeanIn.Task.Async.ofIO
    (LeanInFuse.FakeDevice.new [initFrame u0 50, getattrFrame u1 10 1])
  let _ ← fake.closeWriteGate
  let readGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let handlerSeen ← LeanIn.Task.Async.ofIO newJoinUnit
  let handler : LeanInFuse.Adapter.Handler :=
    { handle := fun request _ => do
        let _ ← LeanIn.Task.Join.resolveFirst? handlerSeen sharedRoute ()
        match request.body with
        | .getattr _ => pure (.ok .empty)
        | _ => pure (.error .inval) }
  let device ← LeanIn.Task.Async.ofIO (gatedDevice fake 2 readGate)
  let adapter ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Adapter.new { maxInFlight := 16, maxQueuedReplies := 16 } device handler)
  let adapterTask ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute adapter.runAsync)
  let _ ← awaitJoin handlerSeen
  let _ ← fake.awaitWriteParked

  let validInvs : List Fuse.Invalidation := [invEntryA, invInode3]
  let validSummary ← LeanInFuse.Adapter.emitInvalidations adapter validInvs
  let badInvs : List Fuse.Invalidation := [invBadParent, invBadEmpty]
  let badSummary ← LeanInFuse.Adapter.emitInvalidations adapter badInvs
  let sink := LeanInFuse.Adapter.toSink adapter
  let sinkSummary ← sink.emit [invEntryB]

  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? readGate sharedRoute ())
  let _ ← fake.openWriteGate
  let runResult ← LeanIn.Task.Async.await adapterTask
  let fakeSnap ← LeanIn.Task.Async.ofIO fake.snapshot
  let frames := fakeSnap.replies

  -- Minor-11 initialized adapter refuses emission as protocolUnsupported.
  let v0 : UInt64 := 0x6101
  let v1 : UInt64 := 0x6102
  let fake11 ← LeanIn.Task.Async.ofIO
    (LeanInFuse.FakeDevice.new [initFrame v0 11, getattrFrame v1 10 1])
  let _ ← fake11.closeWriteGate
  let readGate11 ← LeanIn.Task.Async.ofIO newJoinUnit
  let handlerSeen11 ← LeanIn.Task.Async.ofIO newJoinUnit
  let handler11 : LeanInFuse.Adapter.Handler :=
    { handle := fun request _ => do
        let _ ← LeanIn.Task.Join.resolveFirst? handlerSeen11 sharedRoute ()
        match request.body with
        | .getattr _ => pure (.ok .empty)
        | _ => pure (.error .inval) }
  let device11 ← LeanIn.Task.Async.ofIO (gatedDevice fake11 2 readGate11)
  let adapter11 ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Adapter.new { maxInFlight := 16, maxQueuedReplies := 16 } device11 handler11)
  let adapterTask11 ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute adapter11.runAsync)
  let _ ← awaitJoin handlerSeen11
  let _ ← fake11.awaitWriteParked
  let summary11 ← LeanInFuse.Adapter.emitInvalidations adapter11 [invEntryA]
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? readGate11 sharedRoute ())
  let _ ← fake11.openWriteGate
  let runResult11 ← LeanIn.Task.Async.await adapterTask11
  let fakeSnap11 ← LeanIn.Task.Async.ofIO fake11.snapshot
  let frames11 := fakeSnap11.replies

  let expectedBad : List LeanInFuse.Dynamic.Suppression :=
    [ { invalidation := invBadParent, reason := .invalid .zeroParent }
    , { invalidation := invBadEmpty, reason := .invalid .emptyName } ]
  let expectedNotifs : List Fuse.Invalidation := [invEntryA, invInode3, invEntryB]
  let notifFrames := notificationFrames frames
  let notifFrames11 := notificationFrames frames11
  let initFrame50? := frameWithUnique? frames u0
  let replyFrame? := frameWithUnique? frames u1
  let initFrame11? := frameWithUnique? frames11 v0
  let replyFrame11? := frameWithUnique? frames11 v1
  pure
    [ checkEq "uninitialized emission reports emitted 0" (0 : Nat) summary0.emitted
    , checkEq "uninitialized emission suppresses each request as unavailable"
        (suppressionUnavailable initInvs) summary0.suppressed
    , checkCond "uninitialized emission writes no frame" snap0.replies.isEmpty
        s!"observed writes {describeFrames snap0.replies}"
    , checkEq "minor-50 valid emission reports emitted 2" (2 : Nat) validSummary.emitted
    , checkEq "minor-50 valid emission has no suppressions"
        ([] : List LeanInFuse.Dynamic.Suppression) validSummary.suppressed
    , checkEq "minor-50 invalid emission reports emitted 0" (0 : Nat) badSummary.emitted
    , checkEq "minor-50 invalid emission binds exact typed validation suppressions"
        expectedBad badSummary.suppressed
    , checkEq "minor-50 toSink emission reports emitted 1" (1 : Nat) sinkSummary.emitted
    , checkEq "minor-50 toSink emission has no suppressions"
        ([] : List LeanInFuse.Dynamic.Suppression) sinkSummary.suppressed
    , checkEq "minor-50 adapter run completes ok" true (adapterRunOk runResult)
    , checkCond "all minor-50 outbound frames are complete" (framesComplete frames)
        s!"observed frames {describeFrames frames}"
    , checkEq "minor-50 notification frames decode to the supplied requests in exact order"
        expectedNotifs (notificationValues frames)
    , checkCond "every minor-50 unique-0 frame decodes as a complete notification"
        (notifFrames.length == (notificationValues frames).length && notifFrames.length == 3)
        s!"notification frames {describeFrames notifFrames}"
    , checkCond "minor-50 INIT reply remains bound to its unique with success"
        (initFrame50?.any (fun frame => replySuccessOk frame u0))
        s!"init frame {repr (initFrame50?.map describeFrame)}"
    , checkCond "minor-50 GETATTR reply remains bound to its unique with success"
        (replyFrame?.any (fun frame => replySuccessOk frame u1))
        s!"reply frame {repr (replyFrame?.map describeFrame)}"
    , checkEq "minor-50 device closes once after writing every frame"
        true (fakeSnap.closes == 1 && fakeSnap.writes == frames.length && fakeSnap.closed)
    , checkEq "minor-11 emission reports emitted 0" (0 : Nat) summary11.emitted
    , checkEq "minor-11 emission suppresses as protocolUnsupported"
        [ { invalidation := invEntryA
            reason := LeanInFuse.Dynamic.SuppressionReason.protocolUnsupported } ]
        summary11.suppressed
    , checkCond "minor-11 writes no unique-0 notification frame" notifFrames11.isEmpty
        s!"observed notification frames {describeFrames notifFrames11}"
    , checkEq "minor-11 adapter run completes ok" true (adapterRunOk runResult11)
    , checkCond "minor-11 frames are complete and carry INIT and request replies"
        (framesComplete frames11 && (initFrame11?.any (fun frame => replySuccessOk frame v0))
          && (replyFrame11?.any (fun frame => replySuccessOk frame v1)))
        s!"observed frames {describeFrames frames11}"
    ]

private def dynad5Group : IO CheckGroup := do
  match ← withCarriers dynad5Program with
  | .ok cases =>
    pure { name := "DYNAD5 Adapter emission, suppressions, session gating, toSink", cases }
  | .error detail =>
    pure { name := "DYNAD5 Adapter emission, suppressions, session gating, toSink"
           cases := [failCase "DYNAD5 adapter program completes" detail] }

-- DYNAD7 ---------------------------------------------------------------------------------------

private def dynad7Program (adapterExec : LeanIn.Sched.Executor LeanIn.Task.Item 256) (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x6201
  let u1 : UInt64 := 0x6202
  let fake ← LeanIn.Task.Async.ofIO
    (LeanInFuse.FakeDevice.new [initFrame u0 50, getattrFrame u1 10 1])
  let _ ← fake.closeWriteGate
  let readGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let releaseHandler ← LeanIn.Task.Async.ofIO newJoinUnit
  let handlerSeen ← LeanIn.Task.Async.ofIO newJoinUnit
  let handler : LeanInFuse.Adapter.Handler :=
    { handle := fun request _ => do
        let _ ← LeanIn.Task.Join.resolveFirst? handlerSeen sharedRoute ()
        joinWaitIO releaseHandler
        match request.body with
        | .getattr _ => pure (.ok .empty)
        | _ => pure (.error .inval) }
  let device ← LeanIn.Task.Async.ofIO (gatedDevice fake 2 readGate)
  let adapter ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Adapter.new { maxInFlight := 16, maxQueuedReplies := 1 } device handler)
  let adapterTask ← LeanIn.Task.Async.ofIO
    (LeanIn.Runtime.spawnShared adapterExec (sharedSpawnRoute sharedRoute adapter.runAsync))
  let _ ← awaitJoin handlerSeen
  let _ ← fake.awaitWriteParked
  -- An emitter admitted while the single reply slot is occupied by the queued INIT reply.
  let emitterReady ← LeanIn.Task.Async.ofIO newJoinUnit
  let emitterTask ← LeanIn.Task.Async.spawn
    (emitAfterReady adapter emitterReady [invEntryA])
  let _ ← awaitJoin emitterReady
  -- Input ends (adapter shutdown) while the emitter is admitted and waiting on capacity.
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? readGate sharedRoute ())
  let _ ← fake.openWriteGate
  let summary ← LeanIn.Task.Async.await emitterTask
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? releaseHandler sharedRoute ())
  let runResult ← LeanIn.Task.Async.await adapterTask
  let fakeSnap ← LeanIn.Task.Async.ofIO fake.snapshot
  let adapterSnap ← LeanIn.Task.Async.ofIO (LeanInFuse.Adapter.snapshot adapter)
  let writesBeforePost ← LeanIn.Task.Async.ofIO (fake.snapshot)
  let afterClose ← LeanInFuse.Adapter.emitInvalidations adapter [invEntryA]
  let fakeSnapAfter ← LeanIn.Task.Async.ofIO fake.snapshot
  let frames := fakeSnap.replies
  let notifFrames := notificationFrames frames
  let uniques := frames.map uniqueOfFrame
  pure
    [ checkEq "adapter run completes ok" true (adapterRunOk runResult)
    , checkCond "exactly INIT reply, notification frame, and request reply are written in order"
        (uniques == [some u0, some (0 : UInt64), some u1])
        s!"observed frames {describeFrames frames}"
    , checkCond "every written frame is whole" (framesComplete frames)
        s!"observed frames {describeFrames frames}"
    , checkEq "the single notification frame decodes to the supplied invalidation"
        [invEntryA] (notificationValues frames)
    , checkCond "the unique-0 frame is complete and decodes" (notifFrames.length == 1)
        s!"notification frames {describeFrames notifFrames}"
    , checkCond "INIT reply remains a complete success frame for its unique"
        ((frameWithUnique? frames u0).any (fun frame => replySuccessOk frame u0))
        s!"observed frames {describeFrames frames}"
    , checkCond "request reply remains a complete success frame for its unique"
        ((frameWithUnique? frames u1).any (fun frame => replySuccessOk frame u1))
        s!"observed frames {describeFrames frames}"
    , checkEq "device closed exactly once after every queued frame was written"
        true (fakeSnap.closes == 1 && fakeSnap.writes == frames.length && fakeSnap.closed)
    , checkEq "first emission summary reports emitted 1 with no suppressions"
        ({ emitted := 1, suppressed := [] } : LeanInFuse.Dynamic.EmissionSummary) summary
    , checkEq "post-completion emission reports emitted 0 suppressed unavailable"
        ({ emitted := 0, suppressed := suppressionUnavailable [invEntryA] } :
          LeanInFuse.Dynamic.EmissionSummary)
        afterClose
    , checkEq "post-completion emission adds no write"
        writesBeforePost.writes fakeSnapAfter.writes
    , checkEq "adapter final snapshot has empty pending and queued state"
        ({ inFlight := 0, queuedReplies := 0, pendingUniques := [] } :
          LeanInFuse.Adapter.Snapshot)
        ({ inFlight := adapterSnap.inFlight
           queuedReplies := adapterSnap.queuedReplies
           pendingUniques := adapterSnap.pendingUniques } :
          LeanInFuse.Adapter.Snapshot)
    ]

private def dynad7Group : IO CheckGroup := do
  match ← withAdapterCarriers dynad7Program with
  | .ok cases =>
    pure { name := "DYNAD7 Adapter bounded queue and active-emitter shutdown", cases }
  | .error detail =>
    pure { name := "DYNAD7 Adapter bounded queue and active-emitter shutdown"
           cases := [failCase "DYNAD7 adapter program completes" detail] }

-- DYNPUMP1 -------------------------------------------------------------------------------------

private def dynpump1Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  -- Valid pump: hooks record ordered calls and onPump binds the live handle through a snapshot.
  let fuseS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let stopS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  LeanIn.Task.Async.ofIO stopS.signalReadable
  let log ← LeanIn.Task.Async.ofIO (IO.mkRef ([] : List String))
  let captured ← LeanIn.Task.Async.ofIO (IO.mkRef (none : Option LeanInFuseDevice.Pump.Snapshot))
  let hooks : LeanInFuseDevice.Pump.Hooks :=
    { onFuseSource := fun _ => log.modify (fun xs => xs ++ ["onFuseSource"])
      onPump := fun p => do
        log.modify (fun xs => xs ++ ["onPump"])
        let snap ← LeanInFuseDevice.Pump.snapshot p
        captured.set (some snap) }
  let handler : LeanInFuseDevice.Pump.Handler :=
    { handle := fun _ _ => pure (.ok .empty) }
  let pump ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new {} fuseS.source stopS.source handler hooks)
  let task ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute pump.runAsync)
  let validResult ← LeanIn.Task.Async.await task
  let calls ← LeanIn.Task.Async.ofIO log.get
  let cap ← LeanIn.Task.Async.ofIO captured.get

  -- Invalid configuration: neither hook nor any source operation runs.
  let fuseBad ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let stopBad ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let logBad ← LeanIn.Task.Async.ofIO (IO.mkRef ([] : List String))
  let hooksBad : LeanInFuseDevice.Pump.Hooks :=
    { onFuseSource := fun _ => logBad.modify (fun xs => xs ++ ["onFuseSource"])
      onPump := fun _ => logBad.modify (fun xs => xs ++ ["onPump"]) }
  let pumpBad ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new { maxInFlight := 0 } fuseBad.source stopBad.source
      handler hooksBad)
  let badResult ← sharedSpawnRoute sharedRoute pumpBad.runAsync
  let badCalls ← LeanIn.Task.Async.ofIO logBad.get
  let fuseBadSnap ← LeanIn.Task.Async.ofIO fuseBad.snapshot
  let stopBadSnap ← LeanIn.Task.Async.ofIO stopBad.snapshot
  let sourceContact (s : LeanInFuseDevice.ScriptedSnapshot) : Nat :=
    s.waitCalls + s.readCalls.length + s.writes.length + s.closeCalls
  pure
    [ checkEq "valid pump run completes ok" true (pumpRunOk validResult)
    , checkEq "valid pump calls onFuseSource then onPump exactly once each"
        ["onFuseSource", "onPump"] calls
    , checkCond "onPump receives a live handle whose snapshot call succeeds"
        (match cap with
         | some snap =>
             snap.inFlight == 0 && snap.queuedReplies == 0 &&
               snap.pendingUniques.isEmpty && !snap.fuseClosed && !snap.stopClosed &&
               snap.kernelInitMinor.isNone && snap.negotiatedProtocol.isNone &&
               snap.abort.isNone
         | none => false)
        s!"captured snapshot {repr cap}"
    , checkEq "invalid pump returns typed invalidConfig with zero-bound field and other bound"
        true (pumpResultIsInvalidConfig 0 16 badResult)
    , checkEq "invalid pump invokes neither hook" ([] : List String) badCalls
    , checkEq "invalid pump performs no fuse source contact" (0 : Nat) (sourceContact fuseBadSnap)
    , checkEq "invalid pump performs no stop source contact" (0 : Nat)
        (sourceContact stopBadSnap)
    ]

private def dynpump1Group : IO CheckGroup := do
  match ← withCarriers dynpump1Program with
  | .ok cases =>
    pure { name := "DYNPUMP1 Pump onPump hook and invalid-config exclusion", cases }
  | .error detail =>
    pure { name := "DYNPUMP1 Pump onPump hook and invalid-config exclusion"
           cases := [failCase "DYNPUMP1 pump program completes" detail] }

-- DYNPUMP2 -------------------------------------------------------------------------------------

private def dynpump2Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let handler : LeanInFuseDevice.Pump.Handler :=
    { handle := fun _ _ => pure (.ok .empty) }

  -- Uninitialized pump: emits nothing and writes nothing.
  let fuse0 ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let stop0 ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let pump0 ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new {} fuse0.source stop0.source handler)
  let initInvs : List Fuse.Invalidation := [invEntryA, invInode3]
  let summary0 ← LeanInFuseDevice.Pump.emitInvalidations pump0 initInvs
  let fuse0Snap ← LeanIn.Task.Async.ofIO fuse0.snapshot

  -- Minor-50 pump: INIT processed, then parks on a second read pending.
  let u0 : UInt64 := 0x6301
  let fuse ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let stop ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let _ ← LeanIn.Task.Async.ofIO (fuse.pushRead (initFrame u0 50))
  LeanIn.Task.Async.ofIO fuse.signalReadable
  let captured ← LeanIn.Task.Async.ofIO (IO.mkRef (none : Option LeanInFuseDevice.Pump))
  let hooks : LeanInFuseDevice.Pump.Hooks :=
    { onPump := fun p => captured.set (some p) }
  let pump ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new {} fuse.source stop.source handler hooks)
  let pumpTask ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute pump.runAsync)
  let _ ← fuse.awaitReadPending
  let cap ← LeanIn.Task.Async.ofIO captured.get
  let livePump := cap.getD pump
  let validInvs : List Fuse.Invalidation := [invEntryA, invInode3]
  let validSummary ← LeanInFuseDevice.Pump.emitInvalidations livePump validInvs
  let badInvs : List Fuse.Invalidation := [invBadParent, invBadEmpty]
  let badSummary ← LeanInFuseDevice.Pump.emitInvalidations livePump badInvs
  let sink := LeanInFuseDevice.Pump.toSink livePump
  let sinkSummary ← sink.emit [invEntryB]
  LeanIn.Task.Async.ofIO stop.signalReadable
  let _ ← LeanIn.Task.Async.ofIO fuse.pushEof
  let pumpResult ← LeanIn.Task.Async.await pumpTask
  let fuseSnap ← LeanIn.Task.Async.ofIO fuse.snapshot
  let stopSnap ← LeanIn.Task.Async.ofIO stop.snapshot
  let frames := fuseSnap.writes

  -- Minor-11 pump refuses notification frames as protocolUnsupported.
  let v0 : UInt64 := 0x6401
  let fuse11 ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let stop11 ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let _ ← LeanIn.Task.Async.ofIO (fuse11.pushRead (initFrame v0 11))
  LeanIn.Task.Async.ofIO fuse11.signalReadable
  let pump11 ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new {} fuse11.source stop11.source handler)
  let pumpTask11 ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute pump11.runAsync)
  let _ ← fuse11.awaitReadPending
  let summary11 ← LeanInFuseDevice.Pump.emitInvalidations pump11 [invEntryA]
  LeanIn.Task.Async.ofIO stop11.signalReadable
  let _ ← LeanIn.Task.Async.ofIO fuse11.pushEof
  let result11 ← LeanIn.Task.Async.await pumpTask11
  let fuseSnap11 ← LeanIn.Task.Async.ofIO fuse11.snapshot
  let frames11 := fuseSnap11.writes

  let expectedBad : List LeanInFuse.Dynamic.Suppression :=
    [ { invalidation := invBadParent, reason := .invalid .zeroParent }
    , { invalidation := invBadEmpty, reason := .invalid .emptyName } ]
  let expectedNotifs : List Fuse.Invalidation := [invEntryA, invInode3, invEntryB]
  let notifFrames := notificationFrames frames
  let notifFrames11 := notificationFrames frames11
  let initFrame50? := frameWithUnique? frames u0
  let initFrame11? := frameWithUnique? frames11 v0
  pure
    [ checkEq "uninitialized pump emission reports emitted 0" (0 : Nat) summary0.emitted
    , checkEq "uninitialized pump emission suppresses each request as unavailable"
        (suppressionUnavailable initInvs) summary0.suppressed
    , checkCond "uninitialized pump emission writes nothing" fuse0Snap.writes.isEmpty
        s!"observed writes {describeFrames fuse0Snap.writes}"
    , checkEq "minor-50 onPump captured the live handle" true cap.isSome
    , checkEq "minor-50 valid emission reports emitted 2" (2 : Nat) validSummary.emitted
    , checkEq "minor-50 valid emission has no suppressions"
        ([] : List LeanInFuse.Dynamic.Suppression) validSummary.suppressed
    , checkEq "minor-50 invalid emission reports emitted 0" (0 : Nat) badSummary.emitted
    , checkEq "minor-50 invalid emission binds exact typed validation suppressions"
        expectedBad badSummary.suppressed
    , checkEq "minor-50 toSink emission reports emitted 1" (1 : Nat) sinkSummary.emitted
    , checkEq "minor-50 toSink emission has no suppressions"
        ([] : List LeanInFuse.Dynamic.Suppression) sinkSummary.suppressed
    , checkEq "minor-50 pump run completes ok" true (pumpRunOk pumpResult)
    , checkCond "every minor-50 written frame is whole" (framesComplete frames)
        s!"observed writes {describeFrames frames}"
    , checkEq "minor-50 notification frames decode to the supplied requests in exact order"
        expectedNotifs (notificationValues frames)
    , checkCond "every minor-50 unique-0 frame decodes as a complete notification"
        (notifFrames.length == (notificationValues frames).length && notifFrames.length == 3)
        s!"notification frames {describeFrames notifFrames}"
    , checkCond "minor-50 INIT reply remains bound to its unique with success"
        (initFrame50?.any (fun frame => replySuccessOk frame u0))
        s!"init frame {repr (initFrame50?.map describeFrame)}"
    , checkEq "minor-50 pump closes fuse and stop sources once"
        true (fuseSnap.closeCalls == 1 && stopSnap.closeCalls == 1)
    , checkEq "minor-11 emission reports emitted 0" (0 : Nat) summary11.emitted
    , checkEq "minor-11 emission suppresses as protocolUnsupported"
        [ { invalidation := invEntryA
            reason := LeanInFuse.Dynamic.SuppressionReason.protocolUnsupported } ]
        summary11.suppressed
    , checkEq "minor-11 pump run completes ok" true (pumpRunOk result11)
    , checkCond "minor-11 writes no unique-0 notification frame" notifFrames11.isEmpty
        s!"observed notification frames {describeFrames notifFrames11}"
    , checkCond "minor-11 writes a complete INIT reply bound to its unique"
        (framesComplete frames11 && initFrame11?.any (fun frame => replySuccessOk frame v0))
        s!"observed writes {describeFrames frames11}"
    ]

private def dynpump2Group : IO CheckGroup := do
  match ← withCarriers dynpump2Program with
  | .ok cases =>
    pure { name := "DYNPUMP2 Pump emission, suppressions, session gating, toSink", cases }
  | .error detail =>
    pure { name := "DYNPUMP2 Pump emission, suppressions, session gating, toSink"
           cases := [failCase "DYNPUMP2 pump program completes" detail] }

-- DYNPUMP4 -------------------------------------------------------------------------------------

private def gatedWriteSource (base : LeanInFuseDevice.Source)
    (gate : LeanIn.Task.Join Unit) (closed : IO.Ref Bool)
    (writesAfterClose : IO.Ref Nat) : LeanInFuseDevice.Source :=
  { base with
    write := fun bytes => do
      let _ ← awaitJoin gate
      if ← closed.get then
        writesAfterClose.modify (fun n => n + 1)
      base.write bytes
    close := do
      closed.set true
      base.close }

private def dynpump4Program (adapterExec : LeanIn.Sched.Executor LeanIn.Task.Item 256) (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x6501
  let handler : LeanInFuseDevice.Pump.Handler :=
    { handle := fun _ _ => pure (.ok .empty) }
  let fuseS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let stopS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (initFrame u0 50))
  LeanIn.Task.Async.ofIO fuseS.signalReadable
  let writeGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let closed ← LeanIn.Task.Async.ofIO (IO.mkRef (false : Bool))
  let writesAfterClose ← LeanIn.Task.Async.ofIO (IO.mkRef (0 : Nat))
  let gatedFuse := gatedWriteSource fuseS.source writeGate closed writesAfterClose
  let captured ← LeanIn.Task.Async.ofIO (IO.mkRef (none : Option LeanInFuseDevice.Pump))
  let hooks : LeanInFuseDevice.Pump.Hooks :=
    { onPump := fun p => captured.set (some p) }
  let pump ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new { maxInFlight := 16, maxQueuedReplies := 1 }
      gatedFuse stopS.source handler hooks)
  let pumpTask ← LeanIn.Task.Async.ofIO
    (LeanIn.Runtime.spawnShared adapterExec (sharedSpawnRoute sharedRoute pump.runAsync))
  let _ ← fuseS.awaitReadPending
  let cap ← LeanIn.Task.Async.ofIO captured.get
  let livePump := cap.getD pump
  let emitterReady ← LeanIn.Task.Async.ofIO newJoinUnit
  let emitterTask ← LeanIn.Task.Async.spawn
    (emitPumpAfterReady livePump emitterReady [invEntryA])
  let _ ← awaitJoin emitterReady
  -- Stop/input drives shutdown while the emitter is admitted and waiting on capacity.
  LeanIn.Task.Async.ofIO stopS.signalReadable
  let _ ← LeanIn.Task.Async.ofIO fuseS.pushEof
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? writeGate sharedRoute ())
  let summary ← LeanIn.Task.Async.await emitterTask
  let pumpResult ← LeanIn.Task.Async.await pumpTask
  let fuseSnap ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let stopSnap ← LeanIn.Task.Async.ofIO stopS.snapshot
  let afterWrites ← LeanIn.Task.Async.ofIO (fuseS.snapshot)
  let afterClose ← LeanInFuseDevice.Pump.emitInvalidations livePump [invEntryA]
  let fuseSnapAfter ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let writesAfter ← LeanIn.Task.Async.ofIO writesAfterClose.get
  let frames := fuseSnap.writes
  let notifFrames := notificationFrames frames
  let uniques := frames.map uniqueOfFrame
  pure
    [ checkEq "pump onPump captured the live handle" true cap.isSome
    , checkEq "pump run completes ok" true (pumpRunOk pumpResult)
    , checkCond "captured writes are the complete INIT reply then the notification frame"
        (uniques == [some u0, some (0 : UInt64)])
        s!"observed writes {describeFrames frames}"
    , checkCond "every written frame is whole" (framesComplete frames)
        s!"observed writes {describeFrames frames}"
    , checkEq "the notification frame decodes to the supplied invalidation"
        [invEntryA] (notificationValues frames)
    , checkCond "the unique-0 frame is complete and decodes" (notifFrames.length == 1)
        s!"notification frames {describeFrames notifFrames}"
    , checkCond "INIT reply remains a complete success frame for its unique"
        ((frameWithUnique? frames u0).any (fun frame => replySuccessOk frame u0))
        s!"observed writes {describeFrames frames}"
    , checkEq "no write occurs after source close" (0 : Nat) writesAfter
    , checkEq "fuse and stop sources close exactly once"
        true (fuseSnap.closeCalls == 1 && stopSnap.closeCalls == 1 && fuseSnap.closed)
    , checkEq "first emission summary reports emitted 1 with no suppressions"
        ({ emitted := 1, suppressed := [] } : LeanInFuse.Dynamic.EmissionSummary) summary
    , checkEq "post-completion emission reports emitted 0 suppressed unavailable"
        ({ emitted := 0, suppressed := suppressionUnavailable [invEntryA] } :
          LeanInFuse.Dynamic.EmissionSummary)
        afterClose
    , checkEq "post-completion emission performs no additional write"
        afterWrites.writes.length fuseSnapAfter.writes.length
    ]

private def dynpump4Group : IO CheckGroup := do
  match ← withAdapterCarriers dynpump4Program with
  | .ok cases =>
    pure { name := "DYNPUMP4 Pump bounded queue and active-emitter shutdown", cases }
  | .error detail =>
    pure { name := "DYNPUMP4 Pump bounded queue and active-emitter shutdown"
           cases := [failCase "DYNPUMP4 pump program completes" detail] }

def main : IO UInt32 := do
  let g1 ← dynad5Group
  let g2 ← dynad7Group
  let g3 ← dynpump1Group
  let g4 ← dynpump2Group
  let g5 ← dynpump4Group
  let ok ← runGroups [g1, g2, g3, g4, g5]
  pure (if ok then 0 else 1)

end Slice2ContractCheck

def main : IO UInt32 := Slice2ContractCheck.main
