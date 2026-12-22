import LeanIn
import LeanInFuse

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

private def allGroups : LeanIn.Task.Async (List CheckGroup) := do
  let h1 ← LeanIn.Task.Async.spawn adp1Group
  let h2 ← LeanIn.Task.Async.spawn adp2Group
  let h3 ← LeanIn.Task.Async.spawn adp3Group
  let g1 ← LeanIn.Task.Async.await h1
  let g2 ← LeanIn.Task.Async.await h2
  let g3 ← LeanIn.Task.Async.await h3
  pure [g1, g2, g3]

def main : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let (_, groups) ← LeanIn.Runtime.runCarriersWait e 3 allGroups
  let ok ← runGroups groups
  if ok then return 0 else return 1

end LeanInFuseCheck

def main : IO UInt32 := LeanInFuseCheck.main
