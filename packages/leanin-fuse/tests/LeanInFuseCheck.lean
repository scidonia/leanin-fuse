import LeanIn
import LeanInFuse
import Fuse.Op
import Fuse.Wire

/-!
# `leanin-fuse-check`

Deterministic in-memory checks for the public `LeanInFuse.Device` boundary and
`LeanInFuse.FakeDevice` fake device. Each group is named by its scenario ID and runs as a LeanIn task
on a multi-carrier LeanIn runtime. The checks use no sleep, timeout, clock, filesystem, network, or
OS thread; the write-gate rendezvous uses `awaitWriteParked` and a LeanIn `Join`.
-/

namespace LeanInFuseCheck

open LeanInFuse

private def bytesOf (xs : List Nat) : ByteArray :=
  ByteArray.mk (xs.map (fun n => UInt8.ofNat n)).toArray

/-- Fixed scripted request frames, distinct in every byte-marked field. -/
private def frameA : ByteArray := bytesOf [0xA1, 0x00, 0x11, 0x22, 0x33]
private def frameB : ByteArray := bytesOf [0xB2, 0x44, 0x55, 0x66, 0x77, 0x88]
private def frameC : ByteArray := bytesOf [0xC3, 0x99]

/-- Fixed complete reply frames, distinct in length and content. -/
private def replyA : ByteArray := bytesOf [0x10, 0x11, 0x12, 0x13]
private def replyB : ByteArray := bytesOf [0x20, 0x21, 0x22, 0x23, 0x24, 0x25]
private def replyC : ByteArray := bytesOf [0x30, 0x31, 0x32]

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
    failCase label s!"expected bytes {describeBytes expected}, observed bytes {describeBytes observed}"

private def describeOptBytes : Option ByteArray → String
  | none => "none"
  | some b => s!"some {describeBytes b}"

private def checkOptBytes (label : String) (expected observed : Option ByteArray) : CheckCase :=
  match expected, observed with
  | none, none => okCase label
  | some e, some o => checkBytes label e o
  | _, _ => failCase label s!"expected {describeOptBytes expected}, observed {describeOptBytes observed}"

private def checkBytesList (label : String) (expected observed : List ByteArray) : CheckCase :=
  if expected == observed then
    okCase label
  else
    failCase label s!"expected {describeBytesList expected}, observed {describeBytesList observed}"

private def describeSnapshot (s : FakeSnapshot) : String :=
  s!"\{ replies := {describeBytesList s.replies}, reads := {s.reads}, writes := {s.writes}, \
      closes := {s.closes}, inputRemaining := {s.inputRemaining}, inputStopped := {s.inputStopped}, \
      closed := {s.closed}, writeGateOpen := {s.writeGateOpen}, \
      blockedWriters := {s.blockedWriters} }"

private def checkSnapshotEq (label : String) (expected observed : FakeSnapshot) : CheckCase :=
  if expected == observed then
    okCase label
  else
    failCase label s!"expected {describeSnapshot expected}, observed {describeSnapshot observed}"

private def didThrowIOError (act : IO Unit) : IO Bool := do
  try
    act
    pure false
  catch _ =>
    pure true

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
    if groupFailures == 0 then
      IO.println s!"ok   {group.name} ({count} cases)"
    else
      IO.println s!"FAIL {group.name} ({groupFailures}/{count} cases failed)"
  if failures == 0 then
    IO.println s!"all checks passed ({total} cases)"
    pure true
  else
    IO.println s!"{failures} of {total} checks failed"
    pure false

-- ADP1 ------------------------------------------------------------------------------------------

private def adp1Cases : IO (List CheckCase) := do
  -- Primary device: scripted [frameA, frameB], read to exhaustion with one read through toDevice.
  let d1 ← FakeDevice.new [frameA, frameB]
  let s0 ← d1.snapshot
  let r1 ← d1.readMessage
  let s1 ← d1.snapshot
  let r2 ← d1.toDevice.readMessage
  let s2 ← d1.snapshot
  let r3 ← d1.readMessage
  let s3 ← d1.snapshot
  let r4 ← d1.toDevice.readMessage
  let s4 ← d1.snapshot
  -- Device created already stopped, with one still-unread scripted frame.
  let dStopped ← FakeDevice.new [frameA] (inputStopped := true)
  let sStopped0 ← dStopped.snapshot
  let rStopped ← dStopped.readMessage
  let sStopped1 ← dStopped.snapshot
  let enqueueAfterStopThrew ← didThrowIOError (dStopped.enqueue frameB)
  let sStopped2 ← dStopped.snapshot
  -- Device stopped explicitly after one of two scripted frames.
  let d3 ← FakeDevice.new [frameA, frameB]
  let r3a ← d3.readMessage
  let s3a ← d3.snapshot
  d3.stopInput
  let s3b ← d3.snapshot
  let r3b ← d3.readMessage
  let s3c ← d3.snapshot
  -- Enqueue before stop appends at the end of the scripted queue.
  let d4 ← FakeDevice.new [frameA]
  let enqueueBeforeStopThrew ←
    try
      d4.enqueue frameB
      pure false
    catch _ =>
      pure true
  let s4a ← d4.snapshot
  let r4a ← d4.readMessage
  let r4b ← d4.readMessage
  let r4c ← d4.readMessage
  let s4b ← d4.snapshot
  -- Enqueue after close is refused and leaves the queue unchanged.
  let d5 ← FakeDevice.new [frameA, frameB]
  let _ ← d5.readMessage
  d5.close
  let s5a ← d5.snapshot
  let enqueueAfterCloseThrew ← didThrowIOError (d5.enqueue frameC)
  let s5b ← d5.snapshot
  pure
    [ checkOptBytes "first read returns scripted frameA in order" (some frameA) r1
    , checkOptBytes "second read through toDevice returns frameB in order" (some frameB) r2
    , checkOptBytes "exhausted scripted input returns none" none r3
    , checkOptBytes "none read through toDevice returns none" none r4
    , checkEq "reads counter starts at zero" (0 : Nat) s0.reads
    , checkEq "first read increments reads to 1" (1 : Nat) s1.reads
    , checkEq "toDevice read increments reads to 2" (2 : Nat) s2.reads
    , checkEq "none read increments reads to 3" (3 : Nat) s3.reads
    , checkEq "toDevice none read increments reads to 4" (4 : Nat) s4.reads
    , checkEq "initial inputRemaining equals scripted frame count" (2 : Nat) s0.inputRemaining
    , checkEq "first read decrements inputRemaining to 1" (1 : Nat) s1.inputRemaining
    , checkEq "second read exhausts inputRemaining to 0" (0 : Nat) s2.inputRemaining
    , checkEq "exhaustion leaves inputStopped true" true s3.inputStopped
    , checkEq "toDevice read observes shared inputStopped state" true s4.inputStopped
    , checkEq "created-stopped device starts with inputStopped" true sStopped0.inputStopped
    , checkEq "created-stopped device keeps unread frame count" (1 : Nat) sStopped0.inputRemaining
    , checkOptBytes "created-stopped read returns none" none rStopped
    , checkEq "created-stopped read increments reads" (1 : Nat) sStopped1.reads
    , checkEq "created-stopped read keeps unread frame" (1 : Nat) sStopped1.inputRemaining
    , checkEq "created-stopped read keeps inputStopped true" true sStopped1.inputStopped
    , checkEq "enqueue after stop throws an IO error" true enqueueAfterStopThrew
    , checkSnapshotEq "enqueue after stop leaves queue unchanged" sStopped1 sStopped2
    , checkOptBytes "stop-after-one device returns first frameA" (some frameA) r3a
    , checkEq "stop-after-one snapshot has one remaining frame" (1 : Nat) s3a.inputRemaining
    , checkEq "stopInput sets inputStopped true" true s3b.inputStopped
    , checkEq "stopInput preserves unread second frame count" (1 : Nat) s3b.inputRemaining
    , checkOptBytes "stopped device returns none without consuming second frame" none r3b
    , checkEq "stopped read increments reads to 2" (2 : Nat) s3c.reads
    , checkEq "stopped read leaves second frame unread" (1 : Nat) s3c.inputRemaining
    , checkEq "enqueue before stop succeeds" false enqueueBeforeStopThrew
    , checkEq "enqueue before stop appends inputRemaining to 2" (2 : Nat) s4a.inputRemaining
    , checkOptBytes "appended frame read first returns frameA" (some frameA) r4a
    , checkOptBytes "appended frame read second returns frameB" (some frameB) r4b
    , checkOptBytes "appended frame read third returns none" none r4c
    , checkEq "appended frames all consumed" (0 : Nat) s4b.inputRemaining
    , checkEq "enqueue after close throws an IO error" true enqueueAfterCloseThrew
    , checkSnapshotEq "enqueue after close leaves queue unchanged" s5a s5b
    , checkEq "closed device snapshot records closed true" true s5b.closed
    , checkEq "closed device retains unread scripted frame" (1 : Nat) s5b.inputRemaining
    ]

-- ADP2 ------------------------------------------------------------------------------------------

private def adp2Cases : IO (List CheckCase) := do
  let d ← FakeDevice.new []
  let s0 ← d.snapshot
  d.writeReply replyA
  let s1 ← d.snapshot
  d.writeReply replyB
  let s2 ← d.snapshot
  d.toDevice.writeReply replyC
  let s3 ← d.snapshot
  d.close
  let s4 ← d.snapshot
  d.toDevice.close
  let s5 ← d.snapshot
  let writeAfterCloseThrew ← didThrowIOError (d.writeReply replyA)
  let s6 ← d.snapshot
  pure
    [ checkBytesList "initial replies list is empty" [] s0.replies
    , checkEq "initial writes counter is zero" (0 : Nat) s0.writes
    , checkEq "initial closes counter is zero" (0 : Nat) s0.closes
    , checkEq "initial closed flag is false" false s0.closed
    , checkBytesList "first write captures replyA exactly" [replyA] s1.replies
    , checkEq "first write increments writes to 1" (1 : Nat) s1.writes
    , checkBytesList "second write captures frames in write order" [replyA, replyB] s2.replies
    , checkEq "second write increments writes to 2" (2 : Nat) s2.writes
    , checkBytesList "toDevice write captures third frame in write order"
        [replyA, replyB, replyC] s3.replies
    , checkEq "three accepted writes counted" (3 : Nat) s3.writes
    , checkEq "writes equals accepted complete reply count" s3.writes s3.replies.length
    , checkEq "first close increments closes to 1" (1 : Nat) s4.closes
    , checkEq "first close sets closed true" true s4.closed
    , checkBytesList "first close leaves replies unchanged"
        [replyA, replyB, replyC] s4.replies
    , checkEq "toDevice close increments closes to 2" (2 : Nat) s5.closes
    , checkEq "toDevice close leaves closed true" true s5.closed
    , checkEq "toDevice close leaves writes unchanged" (3 : Nat) s5.writes
    , checkEq "writeReply after close throws an IO error" true writeAfterCloseThrew
    , checkSnapshotEq "writeReply after close leaves state unchanged" s5 s6
    , checkBytesList "replies remain the three written frames after refused write"
        [replyA, replyB, replyC] s6.replies
    , checkEq "writes remain 3 after refused write" (3 : Nat) s6.writes
    ]

-- ADP3 ------------------------------------------------------------------------------------------

/-- Await a `Join` cell inside a LeanIn task. -/
private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx k⟩

private def adp3Cases : LeanIn.Task.Async (List CheckCase) := do
  -- Open-gate device: writeReady via the Device view completes directly.
  let dOpen ← FakeDevice.new []
  let sOpen0 ← dOpen.snapshot
  let _ ← dOpen.toDevice.writeReady
  let sOpen1 ← dOpen.snapshot

  -- Closed-gate device: a spawned writer parks, the controller observes it, then opens the gate.
  let dGate ← FakeDevice.new []
  let sGate0 ← dGate.snapshot
  let _ ← dGate.closeWriteGate
  let sGateClosed ← dGate.snapshot
  let done ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let writer : LeanIn.Task.Async Unit := do
    let _ ← dGate.toDevice.writeReady
    let push ← LeanIn.Task.Async.push
    LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve done push ())
  let writerTask ← LeanIn.Task.Async.spawn writer
  let _ ← dGate.awaitWriteParked
  let sParked ← dGate.snapshot
  let doneBefore? ← LeanIn.Task.Join.value? done
  let _ ← dGate.openWriteGate
  let _ ← awaitJoin done
  let _ ← LeanIn.Task.Async.await writerTask
  let doneAfter? ← LeanIn.Task.Join.value? done
  let sResumed ← dGate.snapshot

  -- Closed-device case: gate closed then device closed; writeReady completes instead of parking.
  let dClosedDev ← FakeDevice.new []
  let _ ← dClosedDev.closeWriteGate
  dClosedDev.close
  let sClosedDev0 ← dClosedDev.snapshot
  let _ ← dClosedDev.toDevice.writeReady
  let sClosedDev1 ← dClosedDev.snapshot

  let writerJoinUnresolved :=
    match doneBefore? with
    | none => true
    | some _ => false
  let writerJoinResolved :=
    match doneAfter? with
    | some () => true
    | none => false
  pure
    [ checkEq "default open gate starts writeGateOpen true" true sOpen0.writeGateOpen
    , checkEq "default open gate starts with zero blocked writers" (0 : Nat) sOpen0.blockedWriters
    , checkEq "open-gate writeReady completes with gate still open" true sOpen1.writeGateOpen
    , checkEq "open-gate writeReady leaves zero blocked writers" (0 : Nat) sOpen1.blockedWriters
    , checkEq "closed-gate device starts open before closing" true sGate0.writeGateOpen
    , checkEq "closeWriteGate closes the gate" false sGateClosed.writeGateOpen
    , checkEq "closeWriteGate parks nobody yet" (0 : Nat) sGateClosed.blockedWriters
    , checkEq "parked snapshot sees gate closed" false sParked.writeGateOpen
    , checkCond "parked writer counted in blockedWriters"
        (sParked.blockedWriters >= 1)
        s!"expected blockedWriters >= 1, observed {sParked.blockedWriters}"
    , checkCond "writer completion Join unresolved while parked"
        writerJoinUnresolved s!"expected unresolved Join, observed {repr doneBefore?}"
    , checkEq "openWriteGate leaves gate open" true sResumed.writeGateOpen
    , checkEq "resumed writer clears blockedWriters to 0" (0 : Nat) sResumed.blockedWriters
    , checkCond "writer completion Join resolved after openWriteGate"
        writerJoinResolved s!"expected resolved Join, observed {repr doneAfter?}"
    , checkEq "closed device starts closed" true sClosedDev0.closed
    , checkEq "closed device gate stays closed" false sClosedDev0.writeGateOpen
    , checkEq "closed device has zero blocked writers before writeReady"
        (0 : Nat) sClosedDev0.blockedWriters
    , checkEq "closed-device writeReady returns without parking"
        (0 : Nat) sClosedDev1.blockedWriters
    , checkEq "closed-device writeReady leaves gate closed" false sClosedDev1.writeGateOpen
    , checkEq "closed-device writeReady leaves device closed" true sClosedDev1.closed
    ]

private def adp1Group : LeanIn.Task.Async CheckGroup := do
  let cases ← LeanIn.Task.Async.ofIO
    (try adp1Cases catch e => pure [failCase "unexpected IO error" (toString e)])
  pure { name := "ADP1", cases := cases }

private def adp2Group : LeanIn.Task.Async CheckGroup := do
  let cases ← LeanIn.Task.Async.ofIO
    (try adp2Cases catch e => pure [failCase "unexpected IO error" (toString e)])
  pure { name := "ADP2", cases := cases }

private def adp3Group : LeanIn.Task.Async CheckGroup := do
  let cases ← adp3Cases
  pure { name := "ADP3", cases := cases }

-- S2 helpers ------------------------------------------------------------------------------------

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

private def framesSuccessOk (frames : List ByteArray) : Bool :=
  frames.foldl (fun ok frame => ok && replySuccessOk frame) true

private def describeRunResult : Except Adapter.Error Unit → String
  | .ok () => "ok ()"
  | .error e => s!"error {repr e}"

private def runSucceeded : Except Adapter.Error Unit → Bool
  | .ok () => true
  | .error _ => false

/-- Await a LeanIn `Join` from a synchronous `IO` handler by registering a continuation that
wakes a condition variable; the calling handler's carrier parks until the Join resolves. -/
private def joinWaitIO (j : LeanIn.Task.Join Unit) : IO Unit := do
  let signal ← Std.Mutex.new (false : Bool)
  let cv ← Std.Condvar.new
  let cancel ← LeanIn.Task.Cancel.new
  let ctx := LeanIn.Task.Ctx.unbound cancel
    (fun (_ : LeanIn.Task.Item) => (pure () : BaseIO Unit))
  LeanIn.Task.Join.onReady j ctx (fun () _ => do
    signal.atomically do
      set true
    cv.notifyAll)
  let _ ← signal.atomicallyOnce cv
    (pred := do return (← get))
    (k := do return ())

/-- Run a computation with its child-spawning route set to the shared inject, so tasks the
adapter spawns reach any carrier rather than sitting on the spawning carrier's local queue. -/
private def sharedSpawnRoute {α : Type} (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (a : LeanIn.Task.Async α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => a.step k { ctx with resume := sharedRoute }⟩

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

-- ADP4 ------------------------------------------------------------------------------------------

private def adp4Cases (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x4001
  let u1 : UInt64 := 0x4002
  let u2 : UInt64 := 0x4003
  let fake ← FakeDevice.new
    [initRequestFrame u0, getattrRequestFrame u1 10 1, getattrRequestFrame u2 20 2]
  let entered1 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let entered2 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let release1 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let release2 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let replyU2Observed ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let handlerState ← Std.Mutex.new ((0 : Nat), (0 : Nat))
  let handler : Adapter.Handler :=
    { handle := fun request _context => do
        if request.header.unique == u1 then
          handlerState.atomically do
            let (active, completed) ← get
            set (active + 1, completed)
          LeanIn.Task.Join.resolve entered1 sharedRoute ()
          joinWaitIO release1
          handlerState.atomically do
            let (active, completed) ← get
            set (active - 1, completed + 1)
          pure (.ok .empty)
        else if request.header.unique == u2 then
          handlerState.atomically do
            let (active, completed) ← get
            set (active + 1, completed)
          LeanIn.Task.Join.resolve entered2 sharedRoute ()
          joinWaitIO release2
          handlerState.atomically do
            let (active, completed) ← get
            set (active - 1, completed + 1)
          pure (.ok .empty)
        else
          pure (.error .inval)
      forget := fun _ _ => pure () }
  let baseDevice := fake.toDevice
  let device : Device :=
    { readMessage := baseDevice.readMessage
      writeReady := baseDevice.writeReady
      writeReply := fun frame => do
        baseDevice.writeReply frame
        if frameUnique? frame == some u2 then
          LeanIn.Task.Join.resolveFirst replyU2Observed sharedRoute ()
        else
          pure ()
      close := baseDevice.close }
  let adapter ← Adapter.new
    { maxInFlight := 16, maxQueuedReplies := 16 } device handler
  let adapterTask ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute adapter.runAsync)
  let _ ← awaitJoin entered1
  let _ ← awaitJoin entered2
  let handlerBeforeRelease ← LeanIn.Task.Async.ofIO
    (handlerState.atomically do return (← get))
  let route ← LeanIn.Task.Async.push
  LeanIn.Task.Join.resolve release2 route ()
  let _ ← awaitJoin replyU2Observed
  let midSnapshot ← adapter.snapshot
  let midFake ← fake.snapshot
  let midUniques := uniquesOfFrames midFake.replies
  LeanIn.Task.Join.resolve release1 route ()
  let runResult ← LeanIn.Task.Async.await adapterTask
  let finalHandlerState ← LeanIn.Task.Async.ofIO
    (handlerState.atomically do return (← get))
  let finalSnapshot ← adapter.snapshot
  let finalFake ← fake.snapshot
  let finalFrames := finalFake.replies
  let finalUniques := uniquesOfFrames finalFrames
  let u2Index? := indexU? u2 finalUniques
  let u1Index? := indexU? u1 finalUniques
  let u2PrecedesU1 :=
    match u2Index?, u1Index? with
    | some i2, some i1 => i2 < i1
    | _, _ => false
  let allRequestingUniques :=
    finalUniques.foldl (fun ok u => ok && (u == u0 || u == u1 || u == u2)) true
  pure
    [ checkEq "both handlers entered before either completed"
        ((2 : Nat), (0 : Nat)) handlerBeforeRelease
    , checkEq "both handlers completed after adapter completion"
        ((0 : Nat), (2 : Nat)) finalHandlerState
    , checkCond "U2 reply was written before U1 was released"
        (containsU u2 midUniques && !containsU u1 midUniques)
        s!"mid reply uniques {repr midUniques}"
    , checkEq "after U2 reply pendingUniques contains U1 and not U2"
        [u1] midSnapshot.pendingUniques
    , checkEq "after U2 reply inFlight is 1" (1 : Nat) midSnapshot.inFlight
    , checkCond "adapter returns .ok () after both requests settle"
        (runSucceeded runResult) s!"observed {describeRunResult runResult}"
    , checkEq "final inFlight is 0" (0 : Nat) finalSnapshot.inFlight
    , checkEq "final pendingUniques is empty" ([] : List UInt64) finalSnapshot.pendingUniques
    , checkEq "final queuedReplies is 0" (0 : Nat) finalSnapshot.queuedReplies
    , checkEq "reply frame count is one per admitted request" (3 : Nat) finalFrames.length
    , checkEq "U0 appears exactly once across reply frames" (1 : Nat) (countU u0 finalUniques)
    , checkEq "U1 appears exactly once across reply frames" (1 : Nat) (countU u1 finalUniques)
    , checkEq "U2 appears exactly once across reply frames" (1 : Nat) (countU u2 finalUniques)
    , checkCond "every reply frame unique is a requesting unique"
        allRequestingUniques (describeReplyFrames finalFrames)
    , checkCond "U2 reply precedes U1 reply in write order" u2PrecedesU1
        s!"reply uniques {repr finalUniques}"
    , checkCond "every reply frame is a whole frame with len = size = 16 + payload"
        (framesFramingOk finalFrames) (describeReplyFrames finalFrames)
    , checkCond "every success reply frame carries error 0"
        (framesSuccessOk finalFrames) (describeReplyFrames finalFrames)
    ]

-- ADP5 ------------------------------------------------------------------------------------------

private def adp5Cases (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x5001
  let uf : UInt64 := 0x5002
  let ub : UInt64 := 0x5003
  let n1 : UInt64 := 0x5101
  let l1 : UInt64 := 0x5201
  let n2 : UInt64 := 0x5102
  let l2 : UInt64 := 0x5202
  let n3 : UInt64 := 0x5103
  let l3 : UInt64 := 0x5203
  let forgetPairs ← Std.Mutex.new ([] : List (UInt64 × UInt64))
  let handler : Adapter.Handler :=
    { handle := fun _ _ => pure (.ok .empty)
      forget := fun nodeid nlookup =>
        forgetPairs.atomically do
          let pairs ← get
          set (pairs ++ [(nodeid, nlookup)]) }
  let batchItems : List Fuse.ForgetOne :=
    [ { nodeid := n2, nlookup := l2 }, { nodeid := n3, nlookup := l3 } ]
  let fake ← FakeDevice.new
    [initRequestFrame u0, forgetRequestFrame uf n1 l1,
      batchForgetRequestFrame ub batchItems]
  let adapter ← Adapter.new
    { maxInFlight := 16, maxQueuedReplies := 16 } fake.toDevice handler
  let runResult ← sharedSpawnRoute sharedRoute adapter.runAsync
  let recorded ← LeanIn.Task.Async.ofIO
    (forgetPairs.atomically do return (← get))
  let finalSnapshot ← adapter.snapshot
  let finalFake ← fake.snapshot
  let frames := finalFake.replies
  let uniques := uniquesOfFrames frames
  let forgetValues := [uf, ub, n1, n2, n3, l1, l2, l3]
  let noForgetReply :=
    uniques.foldl (fun ok u => ok && !containsU u forgetValues) true
  pure
    [ checkEq "forget pairs arrive in exact decoded order"
        [(n1, l1), (n2, l2), (n3, l3)] recorded
    , checkEq "only the INIT reply frame is written" (1 : Nat) frames.length
    , checkEq "the only reply frame binds to U0" [u0] uniques
    , checkCond "the INIT reply frame is a whole frame with len = size = 16 + payload"
        (framesFramingOk frames) (describeReplyFrames frames)
    , checkCond "the INIT reply frame carries error 0"
        (framesSuccessOk frames) (describeReplyFrames frames)
    , checkCond "no reply frame carries a forget unique or nodeid"
        noForgetReply (describeReplyFrames frames)
    , checkCond "adapter returns .ok ()"
        (runSucceeded runResult) s!"observed {describeRunResult runResult}"
    , checkEq "final inFlight is 0" (0 : Nat) finalSnapshot.inFlight
    , checkEq "final pendingUniques is empty" ([] : List UInt64) finalSnapshot.pendingUniques
    , checkEq "final queuedReplies is 0" (0 : Nat) finalSnapshot.queuedReplies
    ]

-- ADP6 ------------------------------------------------------------------------------------------

private def adp6Cases (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x6001
  let u1 : UInt64 := 0x6002
  let entered ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let release ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let handler : Adapter.Handler :=
    { handle := fun request _context => do
        if request.header.unique == u1 then
          LeanIn.Task.Join.resolve entered sharedRoute ()
          joinWaitIO release
          pure (.ok .empty)
        else
          pure (.error .inval)
      forget := fun _ _ => pure () }
  let fake ← FakeDevice.new [initRequestFrame u0, getattrRequestFrame u1 10 1]
  let adapter ← Adapter.new
    { maxInFlight := 16, maxQueuedReplies := 16 } fake.toDevice handler
  let completion ← (LeanIn.Task.Join.new :
    IO (LeanIn.Task.Join (Except Adapter.Error Unit)))
  let adapterTask ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute adapter.runAsync)
  let watcher ← LeanIn.Task.Async.spawn (do
    let result ← LeanIn.Task.Async.await adapterTask
    let route ← LeanIn.Task.Async.push
    LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve completion route result))
  let _ ← awaitJoin entered
  let parkedSnapshot ← adapter.snapshot
  let completionBefore? ← LeanIn.Task.Join.value? completion
  let completionUnresolved :=
    match completionBefore? with
    | none => true
    | some _ => false
  let route ← LeanIn.Task.Async.push
  LeanIn.Task.Join.resolve release route ()
  let result ← awaitJoin completion
  let _ ← LeanIn.Task.Async.await watcher
  let finalSnapshot ← adapter.snapshot
  let finalFake ← fake.snapshot
  let frames := finalFake.replies
  let uniques := uniquesOfFrames frames
  let allRequestingUniques :=
    uniques.foldl (fun ok u => ok && (u == u0 || u == u1)) true
  pure
    [ checkEq "parked request keeps inFlight at 1" (1 : Nat) parkedSnapshot.inFlight
    , checkEq "parked request keeps pendingUniques at [U1]" [u1] parkedSnapshot.pendingUniques
    , checkCond "completion Join is unresolved while handler is parked"
        completionUnresolved "completion Join resolved before the handler was released"
    , checkCond "adapter returns .ok () after handler release"
        (runSucceeded result) s!"observed {describeRunResult result}"
    , checkEq "final inFlight is 0" (0 : Nat) finalSnapshot.inFlight
    , checkEq "final pendingUniques is empty" ([] : List UInt64) finalSnapshot.pendingUniques
    , checkEq "final queuedReplies is 0" (0 : Nat) finalSnapshot.queuedReplies
    , checkEq "reply frame count is two" (2 : Nat) frames.length
    , checkEq "INIT reply U0 appears exactly once" (1 : Nat) (countU u0 uniques)
    , checkEq "request reply U1 appears exactly once" (1 : Nat) (countU u1 uniques)
    , checkCond "every reply frame unique is a requesting unique"
        allRequestingUniques (describeReplyFrames frames)
    , checkCond "every reply frame is a whole frame with len = size = 16 + payload"
        (framesFramingOk frames) (describeReplyFrames frames)
    , checkCond "every success reply frame carries error 0"
        (framesSuccessOk frames) (describeReplyFrames frames)
    ]

private def adp4Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let cases ← adp4Cases sharedRoute
  pure { name := "ADP4", cases := cases }

private def adp5Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let cases ← adp5Cases sharedRoute
  pure { name := "ADP5", cases := cases }

private def adp6Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let cases ← adp6Cases sharedRoute
  pure { name := "ADP6", cases := cases }

-- S3 helpers ------------------------------------------------------------------------------------

private def interruptRequestFrame (unique target : UInt64) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0 (.interrupt { unique := target }))

private def findFrame? (unique : UInt64) (frames : List ByteArray) : Option ByteArray :=
  frames.find? (fun frame => frameUnique? frame == some unique)

private def headerOf? (frame : ByteArray) : Option Fuse.OutHeader :=
  match Fuse.decodeOutHeader frame with
  | .ok header => some header
  | .error _ => none

private def checkInvalidConfig (label : String) (maxInFlight maxQueuedReplies : Nat)
    (observed : Except Adapter.Error Unit) : CheckCase :=
  match observed with
  | .error (.invalidConfig observedInFlight observedQueued) =>
      if observedInFlight == maxInFlight && observedQueued == maxQueuedReplies then
        okCase label
      else
        failCase label
          s!"expected .error (.invalidConfig {maxInFlight} {maxQueuedReplies}), observed .error (.invalidConfig {observedInFlight} {observedQueued})"
  | .ok () =>
      failCase label
        s!"expected .error (.invalidConfig {maxInFlight} {maxQueuedReplies}), observed .ok ()"
  | .error err =>
      failCase label
        s!"expected .error (.invalidConfig {maxInFlight} {maxQueuedReplies}), observed .error {repr err}"

-- ADP7 ------------------------------------------------------------------------------------------

private def adp7Cases (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x7001
  let u1 : UInt64 := 0x7002
  let ui : UInt64 := 0x7003
  let entered ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let release ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let barrier ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let readCount ← Std.Mutex.new (0 : Nat)
  let handlerState ← Std.Mutex.new ((false : Bool), (0 : Nat))
  let handler : Adapter.Handler :=
    { handle := fun request ctx => do
        handlerState.atomically do
          let (interrupted, calls) ← get
          set (interrupted, calls + 1)
        if request.header.unique == u1 then
          LeanIn.Task.Join.resolve entered sharedRoute ()
          joinWaitIO release
          let observed ← ctx.interrupted
          handlerState.atomically do
            let (_, calls) ← get
            set (observed, calls)
          pure (.ok .empty)
        else
          pure (.error .inval)
      forget := fun _ _ => pure () }
  let fake ← FakeDevice.new
    [initRequestFrame u0, getattrRequestFrame u1 10 1, interruptRequestFrame ui u1]
  let baseDevice := fake.toDevice
  let device : Device :=
    { readMessage := do
        let message? ← baseDevice.readMessage
        let call ← readCount.atomically do
          let n ← get
          set (n + 1)
          pure (n + 1)
        if call == 4 then
          LeanIn.Task.Join.resolveFirst barrier sharedRoute ()
        pure message?
      writeReady := baseDevice.writeReady
      writeReply := baseDevice.writeReply
      close := baseDevice.close }
  let adapter ← Adapter.new
    { maxInFlight := 2, maxQueuedReplies := 16 } device handler
  let adapterTask ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute adapter.runAsync)
  let _ ← awaitJoin entered
  let _ ← awaitJoin barrier
  let route ← LeanIn.Task.Async.push
  LeanIn.Task.Join.resolve release route ()
  let result ← LeanIn.Task.Async.await adapterTask
  let (observedInterrupted, matchedCalls) ← LeanIn.Task.Async.ofIO
    (handlerState.atomically do return (← get))
  let finalSnapshot ← adapter.snapshot
  let finalFake ← fake.snapshot
  let frames := finalFake.replies
  let uniques := uniquesOfFrames frames

  -- Unmatched interrupt for an absent target.
  let u0' : UInt64 := 0x7011
  let ui' : UInt64 := 0x7012
  let absentTarget : UInt64 := 0x7013
  let unmatchedCalls ← Std.Mutex.new (0 : Nat)
  let handlerB : Adapter.Handler :=
    { handle := fun _ _ => do
        unmatchedCalls.atomically do
          let n ← get
          set (n + 1)
        pure (.ok .empty)
      forget := fun _ _ => pure () }
  let fakeB ← FakeDevice.new
    [initRequestFrame u0', interruptRequestFrame ui' absentTarget]
  let adapterB ← Adapter.new
    { maxInFlight := 16, maxQueuedReplies := 16 } fakeB.toDevice handlerB
  let resultB ← sharedSpawnRoute sharedRoute adapterB.runAsync
  let unmatchedCallCount ← LeanIn.Task.Async.ofIO
    (unmatchedCalls.atomically do return (← get))
  let finalSnapshotB ← adapterB.snapshot
  let finalFakeB ← fakeB.snapshot
  let framesB := finalFakeB.replies
  let uniquesB := uniquesOfFrames framesB
  let eagainHeader? := (findFrame? ui' framesB).bind headerOf?
  pure
    [ checkEq "matched handler observes RequestContext.interrupted = true"
        true observedInterrupted
    , checkEq "matched handler is invoked exactly once for the target"
        (1 : Nat) matchedCalls
    , checkCond "matched adapter returns .ok ()"
        (runSucceeded result) s!"observed {describeRunResult result}"
    , checkEq "matched final inFlight is 0" (0 : Nat) finalSnapshot.inFlight
    , checkEq "matched final pendingUniques is empty"
        ([] : List UInt64) finalSnapshot.pendingUniques
    , checkEq "matched final queuedReplies is 0" (0 : Nat) finalSnapshot.queuedReplies
    , checkEq "matched reply frame count is INIT plus target reply" (2 : Nat) frames.length
    , checkEq "matched INIT reply binds U0 exactly once" (1 : Nat) (countU u0 uniques)
    , checkEq "matched target reply binds U1 exactly once" (1 : Nat) (countU u1 uniques)
    , checkEq "matched no reply frame binds the interrupt unique Ui"
        (0 : Nat) (countU ui uniques)
    , checkCond "matched reply frames are whole frames with len = size = 16 + payload"
        (framesFramingOk frames) (describeReplyFrames frames)
    , checkCond "matched success replies carry error 0"
        (framesSuccessOk frames) (describeReplyFrames frames)
    , checkCond "unmatched adapter returns .ok ()"
        (runSucceeded resultB) s!"observed {describeRunResult resultB}"
    , checkEq "unmatched no handler call occurs" (0 : Nat) unmatchedCallCount
    , checkEq "unmatched final inFlight is 0" (0 : Nat) finalSnapshotB.inFlight
    , checkEq "unmatched final pendingUniques is empty"
        ([] : List UInt64) finalSnapshotB.pendingUniques
    , checkEq "unmatched final queuedReplies is 0" (0 : Nat) finalSnapshotB.queuedReplies
    , checkEq "unmatched reply frame count is INIT plus EAGAIN" (2 : Nat) framesB.length
    , checkEq "unmatched INIT reply binds U0' exactly once" (1 : Nat) (countU u0' uniquesB)
    , checkEq "unmatched EAGAIN reply binds Ui' exactly once" (1 : Nat) (countU ui' uniquesB)
    , checkEq "unmatched EAGAIN reply header binds Ui'"
        (some ui') (eagainHeader?.map fun header => header.unique)
    , checkEq "unmatched EAGAIN reply header has error -11"
        (some (-11 : Int32)) (eagainHeader?.map fun header => header.error)
    , checkEq "unmatched EAGAIN reply header declares len 16"
        (some (UInt32.ofNat Fuse.outHeaderSize))
        (eagainHeader?.map fun header => header.len)
    , checkEq "unmatched EAGAIN reply frame size is 16"
        (some Fuse.outHeaderSize) ((findFrame? ui' framesB).map ByteArray.size)
    , checkCond "unmatched INIT reply is a whole success frame"
        (match findFrame? u0' framesB with
          | some frame => replyFramingOk frame && replySuccessOk frame
          | none => false)
        (describeReplyFrames framesB)
    ]

-- ADP8 ------------------------------------------------------------------------------------------

private def adp8Cases (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x8001
  let dummyHandler : Adapter.Handler :=
    { handle := fun _ _ => pure (.error .inval)
      forget := fun _ _ => pure () }
  let fakeA ← FakeDevice.new [initRequestFrame u0]
  let adapterA ← Adapter.new
    { maxInFlight := 0, maxQueuedReplies := 16 } fakeA.toDevice dummyHandler
  let newFakeA ← fakeA.snapshot
  let newSnapA ← adapterA.snapshot
  let fakeB ← FakeDevice.new [initRequestFrame u0]
  let adapterB ← Adapter.new
    { maxInFlight := 16, maxQueuedReplies := 0 } fakeB.toDevice dummyHandler
  let newFakeB ← fakeB.snapshot
  let newSnapB ← adapterB.snapshot
  let fakeC ← FakeDevice.new [initRequestFrame u0]
  let adapterC ← Adapter.new
    { maxInFlight := 1, maxQueuedReplies := 1 } fakeC.toDevice dummyHandler
  let newFakeC ← fakeC.snapshot
  let newSnapC ← adapterC.snapshot
  let resultA ← sharedSpawnRoute sharedRoute adapterA.runAsync
  let afterFakeA ← fakeA.snapshot
  let afterSnapA ← adapterA.snapshot
  let resultB ← sharedSpawnRoute sharedRoute adapterB.runAsync
  let afterFakeB ← fakeB.snapshot
  let afterSnapB ← adapterB.snapshot
  pure
    [ checkEq "zero maxInFlight new reads zero" (0 : Nat) newFakeA.reads
    , checkEq "zero maxInFlight new writes zero" (0 : Nat) newFakeA.writes
    , checkEq "zero maxInFlight new closes zero" (0 : Nat) newFakeA.closes
    , checkEq "zero maxInFlight new leaves empty snapshot"
        ((0 : Nat), ([] : List UInt64), (0 : Nat))
        (newSnapA.inFlight, newSnapA.pendingUniques, newSnapA.queuedReplies)
    , checkEq "zero maxQueuedReplies new reads zero" (0 : Nat) newFakeB.reads
    , checkEq "zero maxQueuedReplies new writes zero" (0 : Nat) newFakeB.writes
    , checkEq "zero maxQueuedReplies new closes zero" (0 : Nat) newFakeB.closes
    , checkEq "zero maxQueuedReplies new leaves empty snapshot"
        ((0 : Nat), ([] : List UInt64), (0 : Nat))
        (newSnapB.inFlight, newSnapB.pendingUniques, newSnapB.queuedReplies)
    , checkInvalidConfig "runAsync refuses maxInFlight 0 with invalidConfig 0 16"
        (0 : Nat) (16 : Nat) resultA
    , checkEq "zero maxInFlight refusal reads zero" (0 : Nat) afterFakeA.reads
    , checkEq "zero maxInFlight refusal writes zero" (0 : Nat) afterFakeA.writes
    , checkEq "zero maxInFlight refusal closes zero" (0 : Nat) afterFakeA.closes
    , checkEq "zero maxInFlight refusal leaves empty adapter snapshot"
        ((0 : Nat), ([] : List UInt64), (0 : Nat))
        (afterSnapA.inFlight, afterSnapA.pendingUniques, afterSnapA.queuedReplies)
    , checkInvalidConfig "runAsync refuses maxQueuedReplies 0 with invalidConfig 16 0"
        (16 : Nat) (0 : Nat) resultB
    , checkEq "zero maxQueuedReplies refusal reads zero" (0 : Nat) afterFakeB.reads
    , checkEq "zero maxQueuedReplies refusal writes zero" (0 : Nat) afterFakeB.writes
    , checkEq "zero maxQueuedReplies refusal closes zero" (0 : Nat) afterFakeB.closes
    , checkEq "zero maxQueuedReplies refusal leaves empty adapter snapshot"
        ((0 : Nat), ([] : List UInt64), (0 : Nat))
        (afterSnapB.inFlight, afterSnapB.pendingUniques, afterSnapB.queuedReplies)
    , checkEq "positive-bound control new reads zero" (0 : Nat) newFakeC.reads
    , checkEq "positive-bound control new writes zero" (0 : Nat) newFakeC.writes
    , checkEq "positive-bound control new closes zero" (0 : Nat) newFakeC.closes
    , checkEq "positive-bound control new leaves empty snapshot"
        ((0 : Nat), ([] : List UInt64), (0 : Nat))
        (newSnapC.inFlight, newSnapC.pendingUniques, newSnapC.queuedReplies)
    ]

-- ADP9 ------------------------------------------------------------------------------------------

private def adp9Cases (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  -- (a) single INIT reply with maxQueuedReplies 1 and the write gate closed.
  let u0a : UInt64 := 0x9001
  let fakeA ← FakeDevice.new [initRequestFrame u0a]
  let _ ← fakeA.closeWriteGate
  let handlerA : Adapter.Handler :=
    { handle := fun _ _ => pure (.error .inval)
      forget := fun _ _ => pure () }
  let adapterA ← Adapter.new
    { maxInFlight := 16, maxQueuedReplies := 1 } fakeA.toDevice handlerA
  let taskA ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute adapterA.runAsync)
  let _ ← fakeA.awaitWriteParked
  let midSnapA ← adapterA.snapshot
  let midFakeA ← fakeA.snapshot
  let _ ← fakeA.openWriteGate
  let resultA ← LeanIn.Task.Async.await taskA
  let finalSnapA ← adapterA.snapshot
  let finalFakeA ← fakeA.snapshot
  let framesA := finalFakeA.replies

  -- (b) two pending requests behind one full queued reply slot.
  let u0b : UInt64 := 0x9011
  let u1b : UInt64 := 0x9012
  let u2b : UInt64 := 0x9013
  let fakeB ← FakeDevice.new
    [initRequestFrame u0b, getattrRequestFrame u1b 10 1, getattrRequestFrame u2b 20 2]
  let _ ← fakeB.closeWriteGate
  let done1 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let done2 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let handlerB : Adapter.Handler :=
    { handle := fun request _ctx => do
        if request.header.unique == u1b then
          LeanIn.Task.Join.resolve done1 sharedRoute ()
          pure (.ok .empty)
        else if request.header.unique == u2b then
          LeanIn.Task.Join.resolve done2 sharedRoute ()
          pure (.ok .empty)
        else
          pure (.error .inval)
      forget := fun _ _ => pure () }
  let adapterB ← Adapter.new
    { maxInFlight := 16, maxQueuedReplies := 1 } fakeB.toDevice handlerB
  let taskB ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute adapterB.runAsync)
  let _ ← fakeB.awaitWriteParked
  let _ ← awaitJoin done1
  let _ ← awaitJoin done2
  let midSnapB ← adapterB.snapshot
  let midFakeB ← fakeB.snapshot
  let _ ← fakeB.openWriteGate
  let resultB ← LeanIn.Task.Async.await taskB
  let finalSnapB ← adapterB.snapshot
  let finalFakeB ← fakeB.snapshot
  let framesB := finalFakeB.replies
  let uniquesB := uniquesOfFrames framesB
  let allRequestingB :=
    uniquesB.foldl (fun ok u => ok && (u == u0b || u == u1b || u == u2b)) true
  let u0FirstB := indexU? u0b uniquesB == some 0
  pure
    [ checkEq "parked INIT writer keeps the FIFO head counted in queuedReplies"
        (1 : Nat) midSnapA.queuedReplies
    , checkEq "parked INIT writer has made zero device writes"
        (0 : Nat) midFakeA.writes
    , checkCond "INIT-only adapter returns .ok () after gate opens"
        (runSucceeded resultA) s!"observed {describeRunResult resultA}"
    , checkEq "INIT-only final queuedReplies is 0" (0 : Nat) finalSnapA.queuedReplies
    , checkEq "INIT-only final inFlight is 0" (0 : Nat) finalSnapA.inFlight
    , checkEq "INIT-only final pendingUniques is empty"
        ([] : List UInt64) finalSnapA.pendingUniques
    , checkEq "INIT-only captures exactly one reply frame" (1 : Nat) framesA.length
    , checkEq "INIT-only captured reply binds U0" [u0a] (uniquesOfFrames framesA)
    , checkCond "INIT-only reply is a whole success frame"
        (framesFramingOk framesA && framesSuccessOk framesA)
        (describeReplyFrames framesA)
    , checkEq "queued reply bound holds queuedReplies at 1 while handlers are blocked"
        (1 : Nat) midSnapB.queuedReplies
    , checkEq "queued reply bound keeps both producers inFlight at 2"
        (2 : Nat) midSnapB.inFlight
    , checkEq "queued reply bound keeps both producer uniques pending"
        [u1b, u2b] midSnapB.pendingUniques
    , checkEq "closed write gate has made zero device writes while bound holds"
        (0 : Nat) midFakeB.writes
    , checkCond "bounded adapter returns .ok () after gate opens"
        (runSucceeded resultB) s!"observed {describeRunResult resultB}"
    , checkEq "bounded final queuedReplies is 0" (0 : Nat) finalSnapB.queuedReplies
    , checkEq "bounded final inFlight is 0" (0 : Nat) finalSnapB.inFlight
    , checkEq "bounded final pendingUniques is empty"
        ([] : List UInt64) finalSnapB.pendingUniques
    , checkEq "bounded reply frame count is three" (3 : Nat) framesB.length
    , checkEq "bounded captures accepted writes equal to reply count"
        (3 : Nat) finalFakeB.writes
    , checkEq "bounded INIT reply is written first" true u0FirstB
    , checkEq "bounded U0 appears exactly once" (1 : Nat) (countU u0b uniquesB)
    , checkEq "bounded U1 appears exactly once" (1 : Nat) (countU u1b uniquesB)
    , checkEq "bounded U2 appears exactly once" (1 : Nat) (countU u2b uniquesB)
    , checkCond "bounded every reply frame unique is a requesting unique"
        allRequestingB (describeReplyFrames framesB)
    , checkCond "bounded every reply frame is a whole frame with len = size = 16 + payload"
        (framesFramingOk framesB) (describeReplyFrames framesB)
    , checkCond "bounded every success reply carries error 0"
        (framesSuccessOk framesB) (describeReplyFrames framesB)
    ]

-- ADP10 -----------------------------------------------------------------------------------------

private def adp10Cases : IO (List CheckCase) := do
  let u0 : UInt64 := 0xA001
  let u1 : UInt64 := 0xA002
  let u2 : UInt64 := 0xA003
  let fake ← FakeDevice.new
    [initRequestFrame u0, getattrRequestFrame u1 10 1, getattrRequestFrame u2 20 2]
  let observations ← Std.Mutex.new
    ([] : List (UInt64 × Nat × Nat × Nat × List UInt64))
  let adapterCell ← Std.Mutex.new (none : Option Adapter)
  let entry1 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let entry2 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let e10 ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let push10 := LeanIn.Runtime.sharedPush e10
  let handler : Adapter.Handler :=
    { handle := fun request _ctx => do
        let fakeSnap ← fake.snapshot
        let adapter? ← adapterCell.atomically do return (← get)
        let adapterSnap ←
          match adapter? with
          | some adapter => adapter.snapshot
          | none => pure ({ inFlight := 0, queuedReplies := 0, pendingUniques := [] } : Adapter.Snapshot)
        observations.atomically do
          let xs ← get
          set (xs ++ [(request.header.unique, fakeSnap.reads, fakeSnap.inputRemaining,
            adapterSnap.inFlight, adapterSnap.pendingUniques)])
        if request.header.unique == u1 then
          LeanIn.Task.Join.resolve entry1 push10 ()
        else if request.header.unique == u2 then
          LeanIn.Task.Join.resolve entry2 push10 ()
        else
          pure ()
        pure (.ok .empty)
      forget := fun _ _ => pure () }
  let adapter ← Adapter.new
    { maxInFlight := 1, maxQueuedReplies := 16 } fake.toDevice handler
  adapterCell.atomically do
    set (some adapter)
  let (_, result) ← LeanIn.Runtime.runCarriersWait e10 1 adapter.runAsync
  let recorded ← observations.atomically do return (← get)
  let obsOf (u : UInt64) : Option (Nat × Nat × Nat × List UInt64) :=
    match recorded.find? (fun entry => entry.1 == u) with
    | none => none
    | some (_, reads, remaining, inFlight, pending) =>
        some (reads, remaining, inFlight, pending)
  let finalSnapshot ← adapter.snapshot
  let finalFake ← fake.snapshot
  let frames := finalFake.replies
  let uniques := uniquesOfFrames frames
  let allRequesting :=
    uniques.foldl (fun ok u => ok && (u == u0 || u == u1 || u == u2)) true
  pure
    [ checkEq "U1 handler entry observes only INIT and U1 read (reads 2, inputRemaining 1)"
        (some ((2 : Nat), (1 : Nat)))
        (obsOf u1 |>.map fun (reads, remaining, _, _) => (reads, remaining))
    , checkEq "U1 handler entry observes pendingUniques [U1] and inFlight 1"
        (some ((1 : Nat), [u1]))
        (obsOf u1 |>.map fun (_, _, inFlight, pending) => (inFlight, pending))
    , checkEq "U2 handler entry observes reads 3 and inputRemaining 0"
        (some ((3 : Nat), (0 : Nat)))
        (obsOf u2 |>.map fun (reads, remaining, _, _) => (reads, remaining))
    , checkEq "U2 handler entry observes pendingUniques [U2] and inFlight 1"
        (some ((1 : Nat), [u2]))
        (obsOf u2 |>.map fun (_, _, inFlight, pending) => (inFlight, pending))
    , checkCond "bounded admission adapter returns .ok ()"
        (runSucceeded result) s!"observed {describeRunResult result}"
    , checkEq "final inFlight is 0" (0 : Nat) finalSnapshot.inFlight
    , checkEq "final pendingUniques is empty" ([] : List UInt64) finalSnapshot.pendingUniques
    , checkEq "final queuedReplies is 0" (0 : Nat) finalSnapshot.queuedReplies
    , checkEq "reply frame count is three" (3 : Nat) frames.length
    , checkEq "U0 appears exactly once across reply frames" (1 : Nat) (countU u0 uniques)
    , checkEq "U1 appears exactly once across reply frames" (1 : Nat) (countU u1 uniques)
    , checkEq "U2 appears exactly once across reply frames" (1 : Nat) (countU u2 uniques)
    , checkCond "every reply frame unique is a requesting unique"
        allRequesting (describeReplyFrames frames)
    , checkCond "every reply frame is a whole frame with len = size = 16 + payload"
        (framesFramingOk frames) (describeReplyFrames frames)
    , checkCond "every success reply carries error 0"
        (framesSuccessOk frames) (describeReplyFrames frames)
    , checkEq "final inputRemaining is 0" (0 : Nat) finalFake.inputRemaining
    , checkEq "final inputStopped is true" true finalFake.inputStopped
    ]

private def adp7Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let cases ← adp7Cases sharedRoute
  pure { name := "ADP7", cases := cases }

private def adp8Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let cases ← adp8Cases sharedRoute
  pure { name := "ADP8", cases := cases }

private def adp9Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let cases ← adp9Cases sharedRoute
  pure { name := "ADP9", cases := cases }

private def adp10GroupIO : IO CheckGroup := do
  let cases ← adp10Cases
  pure { name := "ADP10", cases := cases }

-- S4 helpers ------------------------------------------------------------------------------------

private structure CloseRecord where
  closes : Nat := 0
  closed : Bool := false
  writesAtFirstClose : Option Nat := none
  writesAfterClose : Nat := 0
  deriving Repr, BEq, Inhabited

private abbrev CapturedRun := Except String (Except Adapter.Error Unit)

private def describeCapturedRun : CapturedRun → String
  | .ok (.ok ()) => "returned ok ()"
  | .ok (.error e) => s!"returned error {repr e}"
  | .error detail => s!"escaped IO exception: {detail}"

private def checkWriteFailedOutcome (label : String) (expectedDetail : String)
    (observed : CapturedRun) : CheckCase :=
  match observed with
  | .ok (.error (.writeFailed detail)) =>
      if detail == expectedDetail then
        okCase label
      else
        failCase label
          s!"expected .error (.writeFailed {repr expectedDetail}), observed .error (.writeFailed {repr detail})"
  | .ok (.ok ()) =>
      failCase label
        s!"expected .error (.writeFailed {repr expectedDetail}), observed .ok ()"
  | .ok (.error err) =>
      failCase label
        s!"expected .error (.writeFailed {repr expectedDetail}), observed .error {repr err}"
  | .error escaped =>
      failCase label
        s!"expected .error (.writeFailed {repr expectedDetail}), observed escaped IO exception: {escaped}"

private def recordDeviceClose (fake : FakeDevice) (record : Std.Mutex CloseRecord) : IO Unit := do
  let snapshot ← fake.snapshot
  record.atomically do
    let st ← get
    let st := { st with closes := st.closes + 1, closed := true }
    let st :=
      match st.writesAtFirstClose with
      | some _ => st
      | none => { st with writesAtFirstClose := some snapshot.replies.length }
    set st

private def destroyRequestFrame (unique : UInt64) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0 .destroy)

-- ADP11 -----------------------------------------------------------------------------------------

private def adp11Cases (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0xB001
  let u1 : UInt64 := 0xB002
  let entered ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let release ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let barrier ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let readCount ← Std.Mutex.new (0 : Nat)
  let handler : Adapter.Handler :=
    { handle := fun request _ctx => do
        if request.header.unique == u1 then
          LeanIn.Task.Join.resolve entered sharedRoute ()
          joinWaitIO release
          pure (.ok .empty)
        else
          pure (.error .inval)
      forget := fun _ _ => pure () }
  let fake ← FakeDevice.new [initRequestFrame u0, getattrRequestFrame u1 10 1]
  let baseDevice := fake.toDevice
  let closeRecord ← Std.Mutex.new
    ({ closes := 0, closed := false, writesAtFirstClose := none, writesAfterClose := 0 } :
      CloseRecord)
  let device : Device :=
    { readMessage := do
        let message? ← baseDevice.readMessage
        let call ← readCount.atomically do
          let n ← get
          set (n + 1)
          pure (n + 1)
        if call == 3 then
          LeanIn.Task.Join.resolveFirst barrier sharedRoute ()
        pure message?
      writeReady := baseDevice.writeReady
      writeReply := fun frame => do
        closeRecord.atomically do
          let st ← get
          if st.closed then
            set { st with writesAfterClose := st.writesAfterClose + 1 }
        baseDevice.writeReply frame
      close := do
        recordDeviceClose fake closeRecord
        baseDevice.close }
  let adapter ← Adapter.new
    { maxInFlight := 16, maxQueuedReplies := 16 } device handler
  let completion ← (LeanIn.Task.Join.new :
    IO (LeanIn.Task.Join (Except Adapter.Error Unit)))
  let adapterTask ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute adapter.runAsync)
  let watcher ← LeanIn.Task.Async.spawn (do
    let result ← LeanIn.Task.Async.await adapterTask
    let route ← LeanIn.Task.Async.push
    LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve completion route result))
  let _ ← awaitJoin entered
  let _ ← awaitJoin barrier
  let parkedSnapshot ← adapter.snapshot
  let completionBefore? ← LeanIn.Task.Join.value? completion
  let completionUnresolved :=
    match completionBefore? with
    | none => true
    | some _ => false
  let route ← LeanIn.Task.Async.push
  LeanIn.Task.Join.resolve release route ()
  let result ← awaitJoin completion
  let _ ← LeanIn.Task.Async.await watcher
  let finalSnapshot ← adapter.snapshot
  let finalFake ← fake.snapshot
  let closeInfo ← LeanIn.Task.Async.ofIO (closeRecord.atomically do return (← get))
  let frames := finalFake.replies
  let uniques := uniquesOfFrames frames
  let allRequesting :=
    uniques.foldl (fun ok u => ok && (u == u0 || u == u1)) true
  pure
    [ checkCond "completion Join is unresolved while the handler is parked"
        completionUnresolved "completion Join resolved before the handler was released"
    , checkEq "parked EOF request keeps inFlight at 1" (1 : Nat) parkedSnapshot.inFlight
    , checkEq "parked EOF request keeps pendingUniques at [U1]"
        [u1] parkedSnapshot.pendingUniques
    , checkCond "adapter returns .ok () after release"
        (runSucceeded result) s!"observed {describeRunResult result}"
    , checkEq "final inFlight is 0" (0 : Nat) finalSnapshot.inFlight
    , checkEq "final pendingUniques is empty"
        ([] : List UInt64) finalSnapshot.pendingUniques
    , checkEq "final queuedReplies is 0" (0 : Nat) finalSnapshot.queuedReplies
    , checkEq "reply frame count is two" (2 : Nat) frames.length
    , checkEq "INIT reply U0 appears exactly once" (1 : Nat) (countU u0 uniques)
    , checkEq "request reply U1 appears exactly once" (1 : Nat) (countU u1 uniques)
    , checkCond "every reply frame unique is a requesting unique"
        allRequesting (describeReplyFrames frames)
    , checkCond "every reply frame is a whole frame with len = size = 16 + payload"
        (framesFramingOk frames) (describeReplyFrames frames)
    , checkCond "every success reply frame carries error 0"
        (framesSuccessOk frames) (describeReplyFrames frames)
    , checkEq "device close is called exactly once" (1 : Nat) closeInfo.closes
    , checkEq "both reply frames are written before close"
        (some (2 : Nat)) closeInfo.writesAtFirstClose
    , checkEq "no reply frame is written after close" (0 : Nat) closeInfo.writesAfterClose
    , checkEq "fake device records closed true" true finalFake.closed
    , checkEq "fake device records one close" (1 : Nat) finalFake.closes
    ]

-- ADP12 -----------------------------------------------------------------------------------------

private def adp12Cases : IO (List CheckCase) := do
  let u0 : UInt64 := 0xB011
  let u1 : UInt64 := 0xB012
  let ud : UInt64 := 0xB013
  let u2 : UInt64 := 0xB014
  let u1Calls ← Std.Mutex.new (0 : Nat)
  let u2Calls ← Std.Mutex.new (0 : Nat)
  let u1Interrupted ← Std.Mutex.new (false : Bool)
  let handler : Adapter.Handler :=
    { handle := fun request ctx => do
        if request.header.unique == u1 then
          let interrupted ← ctx.interrupted
          u1Interrupted.atomically do set interrupted
          u1Calls.atomically do
            let n ← get
            set (n + 1)
          pure (.ok .empty)
        else if request.header.unique == u2 then
          u2Calls.atomically do
            let n ← get
            set (n + 1)
          pure (.ok .empty)
        else
          pure (.error .inval)
      forget := fun _ _ => pure () }
  let fake ← FakeDevice.new
    [initRequestFrame u0, getattrRequestFrame u1 10 1, destroyRequestFrame ud,
      getattrRequestFrame u2 20 2]
  let baseDevice := fake.toDevice
  let closeRecord ← Std.Mutex.new
    ({ closes := 0, closed := false, writesAtFirstClose := none, writesAfterClose := 0 } :
      CloseRecord)
  let device : Device :=
    { readMessage := baseDevice.readMessage
      writeReady := baseDevice.writeReady
      writeReply := fun frame => do
        closeRecord.atomically do
          let st ← get
          if st.closed then
            set { st with writesAfterClose := st.writesAfterClose + 1 }
        baseDevice.writeReply frame
      close := do
        recordDeviceClose fake closeRecord
        baseDevice.close }
  let adapter ← Adapter.new
    { maxInFlight := 16, maxQueuedReplies := 16 } device handler
  let e12 ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let (_, result) ← LeanIn.Runtime.runCarriersWait e12 1 adapter.runAsync
  let finalSnapshot ← adapter.snapshot
  let finalFake ← fake.snapshot
  let closeInfo ← closeRecord.atomically do return (← get)
  let calls1 ← u1Calls.atomically do return (← get)
  let calls2 ← u2Calls.atomically do return (← get)
  let interrupted1 ← u1Interrupted.atomically do return (← get)
  let frames := finalFake.replies
  let uniques := uniquesOfFrames frames
  pure
    [ checkEq "U1 handler is invoked exactly once" (1 : Nat) calls1
    , checkEq "U1 handler observes RequestContext.interrupted = true" true interrupted1
    , checkEq "U2 handler is never invoked" (0 : Nat) calls2
    , checkCond "adapter returns .ok ()"
        (runSucceeded result) s!"observed {describeRunResult result}"
    , checkEq "reply frame count is INIT plus DESTROY" (2 : Nat) frames.length
    , checkEq "INIT reply U0 appears exactly once" (1 : Nat) (countU u0 uniques)
    , checkEq "DESTROY reply UD appears exactly once" (1 : Nat) (countU ud uniques)
    , checkEq "no reply frame binds U1" (0 : Nat) (countU u1 uniques)
    , checkEq "no reply frame binds U2" (0 : Nat) (countU u2 uniques)
    , checkCond "every reply frame is a whole frame with len = size = 16 + payload"
        (framesFramingOk frames) (describeReplyFrames frames)
    , checkCond "every success reply frame carries error 0"
        (framesSuccessOk frames) (describeReplyFrames frames)
    , checkEq "final inFlight is 0" (0 : Nat) finalSnapshot.inFlight
    , checkEq "final pendingUniques is empty"
        ([] : List UInt64) finalSnapshot.pendingUniques
    , checkEq "final queuedReplies is 0" (0 : Nat) finalSnapshot.queuedReplies
    , checkEq "fake device read exactly INIT, U1, and DESTROY" (3 : Nat) finalFake.reads
    , checkEq "post-DESTROY U2 frame remains unread" (1 : Nat) finalFake.inputRemaining
    , checkEq "device close is called exactly once" (1 : Nat) closeInfo.closes
    , checkEq "both reply frames are written before close"
        (some (2 : Nat)) closeInfo.writesAtFirstClose
    , checkEq "no reply frame is written after close" (0 : Nat) closeInfo.writesAfterClose
    , checkEq "fake device records closed true" true finalFake.closed
    , checkEq "fake device records one close" (1 : Nat) finalFake.closes
    ]

-- ADP13 -----------------------------------------------------------------------------------------

private def adp13Cases : IO (List CheckCase) := do
  let u0 : UInt64 := 0xB021
  let u1 : UInt64 := 0xB022
  let u2 : UInt64 := 0xB023
  let injectedError : IO.Error := IO.userError "injected write failure marker"
  let expectedDetail : String := toString injectedError
  let u1Calls ← Std.Mutex.new (0 : Nat)
  let u2Calls ← Std.Mutex.new (0 : Nat)
  let u1Interrupted ← Std.Mutex.new (false : Bool)
  let handler : Adapter.Handler :=
    { handle := fun request ctx => do
        if request.header.unique == u1 then
          let interrupted ← ctx.interrupted
          u1Interrupted.atomically do set interrupted
          u1Calls.atomically do
            let n ← get
            set (n + 1)
          pure (.ok .empty)
        else if request.header.unique == u2 then
          u2Calls.atomically do
            let n ← get
            set (n + 1)
          pure (.ok .empty)
        else
          pure (.error .inval)
      forget := fun _ _ => pure () }
  let fake ← FakeDevice.new
    [initRequestFrame u0, getattrRequestFrame u1 10 1, getattrRequestFrame u2 20 2]
  let baseDevice := fake.toDevice
  let closeRecord ← Std.Mutex.new
    ({ closes := 0, closed := false, writesAtFirstClose := none, writesAfterClose := 0 } :
      CloseRecord)
  let writeAttempts ← Std.Mutex.new (0 : Nat)
  let device : Device :=
    { readMessage := baseDevice.readMessage
      writeReady := baseDevice.writeReady
      writeReply := fun _frame => do
        writeAttempts.atomically do
          let n ← get
          set (n + 1)
        throw injectedError
      close := do
        recordDeviceClose fake closeRecord
        baseDevice.close }
  let adapter ← Adapter.new
    { maxInFlight := 1, maxQueuedReplies := 16 } device handler
  let e13 ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let push13 := LeanIn.Runtime.sharedPush e13
  let outcome : CapturedRun ←
    try
      let (_, result) ← LeanIn.Runtime.runCarriersWait e13 1
        (sharedSpawnRoute push13 adapter.runAsync)
      pure (.ok result)
    catch err =>
      pure (.error (toString err))
  let finalSnapshot ← adapter.snapshot
  let finalFake ← fake.snapshot
  let closeInfo ← closeRecord.atomically do return (← get)
  let attempts ← writeAttempts.atomically do return (← get)
  let calls1 ← u1Calls.atomically do return (← get)
  let calls2 ← u2Calls.atomically do return (← get)
  let interrupted1 ← u1Interrupted.atomically do return (← get)
  pure
    [ checkWriteFailedOutcome "adapter returns typed .error (.writeFailed thrown detail)"
        expectedDetail outcome
    , checkCond "adapter did not allow the write IO exception to escape"
        (match outcome with
          | .ok _ => true
          | .error _ => false)
        (describeCapturedRun outcome)
    , checkEq "failing writeReply is attempted exactly once" (1 : Nat) attempts
    , checkBytesList "no reply frame is written" ([] : List ByteArray) finalFake.replies
    , checkEq "fake device records zero writes" (0 : Nat) finalFake.writes
    , checkEq "U1 handler observes RequestContext.interrupted = true" true interrupted1
    , checkCond "U1 handler is invoked at most once" (calls1 <= 1)
        s!"observed U1 handler calls {calls1}"
    , checkEq "U2 handler is never invoked" (0 : Nat) calls2
    , checkEq "fake device read exactly INIT and U1" (2 : Nat) finalFake.reads
    , checkEq "U2 frame remains unread after abort" (1 : Nat) finalFake.inputRemaining
    , checkEq "device close is called exactly once" (1 : Nat) closeInfo.closes
    , checkEq "zero reply frames are written before close"
        (some (0 : Nat)) closeInfo.writesAtFirstClose
    , checkEq "no reply frame is written after close" (0 : Nat) closeInfo.writesAfterClose
    , checkEq "fake device records closed true" true finalFake.closed
    , checkEq "fake device records one close" (1 : Nat) finalFake.closes
    , checkEq "final inFlight is 0" (0 : Nat) finalSnapshot.inFlight
    , checkEq "final pendingUniques is empty"
        ([] : List UInt64) finalSnapshot.pendingUniques
    , checkEq "final queuedReplies is 0" (0 : Nat) finalSnapshot.queuedReplies
    ]

private def adp11Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let cases ← adp11Cases sharedRoute
  pure { name := "ADP11", cases := cases }

private def adp12GroupIO : IO CheckGroup := do
  let cases ← adp12Cases
  pure { name := "ADP12", cases := cases }

private def adp13GroupIO : IO CheckGroup := do
  let cases ← adp13Cases
  pure { name := "ADP13", cases := cases }

private def allGroups (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckGroup) := do
  let h1 ← LeanIn.Task.Async.spawn adp1Group
  let h2 ← LeanIn.Task.Async.spawn adp2Group
  let h3 ← LeanIn.Task.Async.spawn adp3Group
  let g1 ← LeanIn.Task.Async.await h1
  let g2 ← LeanIn.Task.Async.await h2
  let g3 ← LeanIn.Task.Async.await h3
  let h4 ← LeanIn.Task.Async.spawn (adp4Group sharedRoute)
  let g4 ← LeanIn.Task.Async.await h4
  let h5 ← LeanIn.Task.Async.spawn (adp5Group sharedRoute)
  let g5 ← LeanIn.Task.Async.await h5
  let h6 ← LeanIn.Task.Async.spawn (adp6Group sharedRoute)
  let g6 ← LeanIn.Task.Async.await h6
  let h7 ← LeanIn.Task.Async.spawn (adp7Group sharedRoute)
  let g7 ← LeanIn.Task.Async.await h7
  let h8 ← LeanIn.Task.Async.spawn (adp8Group sharedRoute)
  let g8 ← LeanIn.Task.Async.await h8
  let h9 ← LeanIn.Task.Async.spawn (adp9Group sharedRoute)
  let g9 ← LeanIn.Task.Async.await h9
  let h11 ← LeanIn.Task.Async.spawn (adp11Group sharedRoute)
  let g11 ← LeanIn.Task.Async.await h11
  pure [g1, g2, g3, g4, g5, g6, g7, g8, g9, g11]

def main : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let (_, groups) ← LeanIn.Runtime.runCarriersWait e 3
    (allGroups (LeanIn.Runtime.sharedPush e))
  let g10 ← (try
      adp10GroupIO
    catch err =>
      let cases := [failCase "unexpected IO error" (toString err)]
      pure { name := "ADP10", cases := cases })
  let g12 ← (try
      adp12GroupIO
    catch err =>
      let cases := [failCase "unexpected IO error" (toString err)]
      pure { name := "ADP12", cases := cases })
  let g13 ← (try
      adp13GroupIO
    catch err =>
      let cases := [failCase "unexpected IO error" (toString err)]
      pure { name := "ADP13", cases := cases })
  let ok ← runGroups (groups ++ [g10, g12, g13])
  if ok then return 0 else return 1

end LeanInFuseCheck

def main : IO UInt32 := LeanInFuseCheck.main
