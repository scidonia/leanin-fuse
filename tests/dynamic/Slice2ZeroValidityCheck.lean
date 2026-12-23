import Std
import LeanIn
import Fuse
import Fuse.Op
import Fuse.Wire
import Fuse.Session
import LeanInFuse
import LeanInFuseDevice

/-!
# `leanin-fuse-dynamic-slice2-zerovalidity-check`

Independent deterministic behavior contract executable for the existing-boundary zero-validity
staleness scenarios of slice 2: DYNAD6 (adapter entry/attribute replies) and DYNPUMP3 (pump
entry/attribute replies). It uses only APIs present before the slice so the same bytes compile and
fail their own bounded-reply assertions at the pre-slice revision and pass once the reply path
applies the zero-validity staleness policy.

The executable uses no clock, sleep, timeout, network, mount, or external process. Each scenario
group prints `ok <group> (<n> cases)` or `FAIL` details and the process exits nonzero on any
failure.
-/

namespace Slice2ZeroValidityCheck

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

private def mkRequest (unique nodeid : UInt64) (body : Fuse.RequestBody) : Fuse.Request :=
  { header :=
      { len := 0, opcode := 0, unique := unique, nodeid := nodeid
        uid := 1000, gid := 2000, pid := 4321, totalExtlen := 0, padding := 0 }
    body := body }

private def initFrame (unique : UInt64) (minor : UInt32) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0
    (.init { major := 7, minor := minor, maxReadahead := 262144, flags := 0, flags2 := 0 }))

private def lookupFrame (unique nodeid : UInt64) (name : String) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique nodeid (.lookup name.toUTF8))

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

private def replyOkFor (frame : ByteArray) (unique : UInt64) : Bool :=
  match headerOf? frame with
  | some header => header.error == 0 && header.unique == unique && header.len.toNat == frame.size
  | none => false

private def decodeEntryFrame? (frame : ByteArray) : Option Fuse.EntryOut :=
  match headerOf? frame with
  | some header =>
    if header.error != 0 then
      none
    else
      match Fuse.decodeEntryOut (frame.extract Fuse.outHeaderSize frame.size) with
      | .ok entry => some entry
      | .error _ => none
  | none => none

private def decodeAttrFrame? (frame : ByteArray) : Option Fuse.AttrOut :=
  match headerOf? frame with
  | some header =>
    if header.error != 0 then
      none
    else
      match Fuse.decodeAttrOut (frame.extract Fuse.outHeaderSize frame.size) with
      | .ok attr => some attr
      | .error _ => none
  | none => none

private def describeFrame (frame : ByteArray) : String :=
  match headerOf? frame with
  | some header =>
      s!"len={header.len.toNat} error={header.error} unique={header.unique} size={frame.size}"
  | none => s!"decode-failed size={frame.size}"

private def describeFrames (frames : List ByteArray) : String :=
  "[" ++ String.intercalate "; " (frames.map describeFrame) ++ "]"

-- LeanIn harness helpers -----------------------------------------------------------------------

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

private def adapterRunOk : Except LeanInFuse.Adapter.Error Unit → Bool
  | .ok () => true
  | .error _ => false

private def pumpRunOk : Except LeanInFuseDevice.Pump.Error Unit → Bool
  | .ok () => true
  | .error _ => false

-- DYNAD6 ---------------------------------------------------------------------------------------

private def dynad6Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x6701
  let u1 : UInt64 := 0x6702
  let u2 : UInt64 := 0x6703
  let fake ← LeanIn.Task.Async.ofIO
    (LeanInFuse.FakeDevice.new
      [initFrame u0 50, lookupFrame u1 10 "name", getattrFrame u2 10 1])
  let handler : LeanInFuse.Adapter.Handler :=
    { handle := fun request _ =>
        match request.body with
        | .lookup _ => pure (.ok (.entry entryWithValid))
        | .getattr _ => pure (.ok (.attr attrWithValid))
        | _ => pure (.error .inval) }
  let adapter ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Adapter.new {} fake.toDevice handler)
  let adapterTask ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute adapter.runAsync)
  let result ← LeanIn.Task.Async.await adapterTask
  let snap ← LeanIn.Task.Async.ofIO fake.snapshot
  let frames := snap.replies
  let entryFrame? := frameWithUnique? frames u1
  let attrFrame? := frameWithUnique? frames u2
  let entryDecoded? := entryFrame?.bind decodeEntryFrame?
  let attrDecoded? := attrFrame?.bind decodeAttrFrame?
  pure
    [ checkEq "adapter run completes ok" true (adapterRunOk result)
    , checkCond "LOOKUP frame is complete and carries requesting unique and success"
        (entryFrame?.any (fun frame => replyOkFor frame u1))
        s!"observed frames {describeFrames frames}"
    , checkCond "GETATTR frame is complete and carries requesting unique and success"
        (attrFrame?.any (fun frame => replyOkFor frame u2))
        s!"observed frames {describeFrames frames}"
    , checkEq "decoded LOOKUP entry equals bounded entry with zero validity fields"
        (some entryBounded) entryDecoded?
    , checkEq "decoded GETATTR attr equals bounded attr with zero validity fields"
        (some attrBounded) attrDecoded?
    , checkCond "all adapter outbound frames are complete" (framesComplete frames)
        s!"observed frames {describeFrames frames}"
    ]

private def dynad6Group : IO CheckGroup := do
  match ← withCarriers dynad6Program with
  | .ok cases =>
    pure { name := "DYNAD6 Adapter zero-validity entry and attribute replies", cases }
  | .error detail =>
    pure { name := "DYNAD6 Adapter zero-validity entry and attribute replies"
           cases := [failCase "DYNAD6 adapter program completes" detail] }

-- DYNPUMP3 -------------------------------------------------------------------------------------

private def dynpump3Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x6801
  let u1 : UInt64 := 0x6802
  let u2 : UInt64 := 0x6803
  let fuseS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let stopS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let _ ← LeanIn.Task.Async.ofIO (fuseS.provideRead (.ok (some (initFrame u0 50))))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.provideRead (.ok (some (lookupFrame u1 10 "name"))))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.provideRead (.ok (some (getattrFrame u2 10 1))))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.provideRead (.ok none))
  LeanIn.Task.Async.ofIO fuseS.signalReadable
  let handler : LeanInFuseDevice.Pump.Handler :=
    { handle := fun request _ =>
        match request.body with
        | .lookup _ => pure (.ok (.entry entryWithValid))
        | .getattr _ => pure (.ok (.attr attrWithValid))
        | _ => pure (.error .inval) }
  let pump ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new {} fuseS.source stopS.source handler)
  let pumpTask ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute pump.runAsync)
  let result ← LeanIn.Task.Async.await pumpTask
  let fuseSnap ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let stopSnap ← LeanIn.Task.Async.ofIO stopS.snapshot
  let frames := fuseSnap.writes
  let entryFrame? := frameWithUnique? frames u1
  let attrFrame? := frameWithUnique? frames u2
  let entryDecoded? := entryFrame?.bind decodeEntryFrame?
  let attrDecoded? := attrFrame?.bind decodeAttrFrame?
  pure
    [ checkEq "pump run completes ok" true (pumpRunOk result)
    , checkCond "LOOKUP frame is complete and carries requesting unique and success"
        (entryFrame?.any (fun frame => replyOkFor frame u1))
        s!"observed writes {describeFrames frames}"
    , checkCond "GETATTR frame is complete and carries requesting unique and success"
        (attrFrame?.any (fun frame => replyOkFor frame u2))
        s!"observed writes {describeFrames frames}"
    , checkEq "decoded LOOKUP entry equals bounded entry with zero validity fields"
        (some entryBounded) entryDecoded?
    , checkEq "decoded GETATTR attr equals bounded attr with zero validity fields"
        (some attrBounded) attrDecoded?
    , checkCond "all pump outbound writes are complete" (framesComplete frames)
        s!"observed writes {describeFrames frames}"
    , checkEq "pump closes fuse and stop sources once"
        true (fuseSnap.closeCalls == 1 && stopSnap.closeCalls == 1)
    ]

private def dynpump3Group : IO CheckGroup := do
  match ← withCarriers dynpump3Program with
  | .ok cases =>
    pure { name := "DYNPUMP3 Pump zero-validity entry and attribute replies", cases }
  | .error detail =>
    pure { name := "DYNPUMP3 Pump zero-validity entry and attribute replies"
           cases := [failCase "DYNPUMP3 pump program completes" detail] }

def main : IO UInt32 := do
  let g1 ← dynad6Group
  let g2 ← dynpump3Group
  let ok ← runGroups [g1, g2]
  pure (if ok then 0 else 1)

end Slice2ZeroValidityCheck

def main : IO UInt32 := Slice2ZeroValidityCheck.main
