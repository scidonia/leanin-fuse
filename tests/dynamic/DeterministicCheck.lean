import LeanIn
import LeanIn.Runtime.Blocking
import Fuse
import Fuse.Op
import Fuse.Session
import Fuse.Mem
import LeanInFuse
import LeanInFuseDevice
import LeanInFuse.Dynamic

/-!
# `leanin-fuse-dynamic-contract-check`

Deterministic in-process checks for `LeanInFuse.Dynamic`: `StateCell` atomic refresh and
generation-checked cache fills, pure invalidation derivation from logical bindings and the
refresh report, open handle pinning across refresh, and `Refresher` off-carrier orchestration
through `BlockingPool` and a `Sink`. No case uses a clock, sleep, timeout, network, or mount.
Each failing case prints `FAIL` and each group prints `ok` or `FAIL`; the process exits nonzero
on any failure.
-/

namespace DeterministicCheck

open Fuse
open Fuse.Projection
open Fuse.Provider
open LeanInFuse.Dynamic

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
  if expected == observed then okCase label
  else failCase label s!"expected {repr expected}, observed {repr observed}"

private def checkCond (label : String) (condition : Bool) (detail : String) : CheckCase :=
  if condition then okCase label else failCase label detail

private def checkContent (label : String) (expected observed : Option (UInt64 × ByteArray)) :
    CheckCase :=
  if expected == observed then okCase label
  else
    let describe (value : Option (UInt64 × ByteArray)) : String :=
      match value with
      | none => "none"
      | some (version, data) =>
        s!"some ({version}, {repr (data.data.toList.map fun b => b.toNat)})"
    failCase label s!"expected {describe expected}, observed {describe observed}"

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

private def scopeA : UserScope := { uid := 1000, gid := 2000 }
private def scopeB : UserScope := { uid := 1001, gid := 2001 }
private def credA : Credential := { uid := 1000, gid := 2000, pid := 0 }

private def rootEntry : Entry :=
  { path := []
    kind := .directory
    attr :=
      { ino := 1
        size := 0
        mode := 0x1ed
        nlink := 2
        uid := 0
        gid := 0
        mtime := 0
        mtimeNsec := 0 }
    openPolicy := .mode }

private def dirEntry (path : Path) : Entry :=
  { path := path
    kind := .directory
    attr :=
      { ino := 0
        size := 0
        mode := 0x1ed
        nlink := 2
        uid := 1000
        gid := 2000
        mtime := 0
        mtimeNsec := 0 }
    openPolicy := .allow }

private def virtualEntry (path : Path) (version : UInt64) (data : ByteArray) : Entry :=
  { path := path
    kind := .virtual { version := version, data := data }
    attr :=
      { ino := 0
        size := UInt64.ofNat data.size
        mode := 0x124
        nlink := 1
        uid := 1000
        gid := 2000
        mtime := 0
        mtimeNsec := 0 }
    openPolicy := .allow }

private def bytesKeep : ByteArray := bytesOf [1, 2, 3]
private def bytesChangeV1 : ByteArray := bytesOf [10, 11, 12]
private def bytesChangeV2 : ByteArray := bytesOf [40, 41, 42, 43]
private def bytesRemove : ByteArray := bytesOf [20, 21, 22]
private def bytesDeep : ByteArray := bytesOf [30]
private def bytesAdded : ByteArray := bytesOf [50, 51]

private def dirDir : Entry := dirEntry ["dir"]
private def subDir : Entry := dirEntry ["dir", "sub"]
private def keepEntry : Entry := virtualEntry ["dir", "keep"] 1 bytesKeep
private def changeEntryV1 : Entry := virtualEntry ["dir", "change"] 1 bytesChangeV1
private def changeEntryV2 : Entry := virtualEntry ["dir", "change"] 2 bytesChangeV2
private def removeEntry : Entry := virtualEntry ["dir", "remove"] 1 bytesRemove
private def deepEntry : Entry := virtualEntry ["dir", "sub", "deep"] 1 bytesDeep
private def baseEntries : List Entry :=
  [dirDir, subDir, keepEntry, changeEntryV1, removeEntry, deepEntry]

private def mkProvider (entries : List Entry) : Provider.State :=
  { baseEntries := rootEntry :: entries }

private def mkMemState (entries : List Entry) : Fuse.Mem.State :=
  entries.foldl (fun st entry => Fuse.Mem.putBaseEntry st entry) Fuse.Mem.empty

private def bindPaths (state : Fuse.Mem.State) (paths : List Path) : Fuse.Mem.State :=
  paths.foldl (fun st path => (Fuse.Mem.resolveNode st scopeA path).1) state

private def initialProvider : Provider.State := mkProvider baseEntries

private def initialBoundState : Fuse.Mem.State :=
  let st := mkMemState baseEntries
  let st :=
    bindPaths st
      [["dir"], ["dir", "keep"], ["dir", "change"], ["dir", "remove"], ["dir", "sub"],
        ["dir", "sub", "deep"]]
  Fuse.Mem.installSnapshot st (Provider.Snapshot.ofState st.provider scopeA 0)

private def initialOpen : Fuse.Mem.OpenResult :=
  Fuse.Mem.openPath initialBoundState scopeA credA ["dir", "change"]

private def initialCellState : Fuse.Mem.State := initialOpen.state

private def initialHandleFh : UInt64 := initialOpen.fh.getD 0

private def changedProvider : Provider.State :=
  mkProvider [dirDir, subDir, keepEntry, changeEntryV2]

private def expectedInvalidations : List Fuse.Invalidation :=
  [ .entry 2 "change".toUTF8
  , .entry 2 "remove".toUTF8
  , .entry 6 "deep".toUTF8
  , .inode 2 0 0
  , .inode 4 0 0
  , .inode 5 0 0
  , .inode 6 0 0
  , .inode 7 0 0 ]

private def foundNodeId? : Fuse.Mem.ResolveResult → Option NodeId
  | .found node _ => some node.id
  | _ => none

private def handleContent? (handle : Handle) : Option (UInt64 × ByteArray) :=
  match handle.payload with
  | .virtual content => some (content.version, content.data)
  | .passthrough _ => none
  | .writableVirtual _ => none

private def openContent? (result : Fuse.Mem.OpenResult) : Option (UInt64 × ByteArray) :=
  match result.outcome with
  | .virtual content => some (content.version, content.data)
  | _ => none

private def newCell (state : Fuse.Mem.State) : IO StateCell := do
  let mutex ← Std.Mutex.new state
  pure (StateCell.ofMutex mutex)

-- DYNS1: refresh generation/report, stable and retired node ids, pinned handles -----------------

private def dyns1Group : IO CheckGroup := do
  let cell ← newCell initialCellState
  let outcome ← StateCell.refresh cell scopeA changedProvider
  let after ← StateCell.state cell
  let snapshot? ← StateCell.snapshotFor? cell scopeA
  let keptHandle := after.handles.findHandle? initialHandleFh
  let newOpen := Fuse.Mem.openPath after scopeA credA ["dir", "change"]
  let (_, keepRes) := Fuse.Mem.resolveNode after scopeA ["dir", "keep"]
  let (_, changeRes) := Fuse.Mem.resolveNode after scopeA ["dir", "change"]
  let (_, removeRes) := Fuse.Mem.resolveNode after scopeA ["dir", "remove"]
  let newChangeId? := foundNodeId? changeRes
  let cases :=
    [ checkEq "initial handle granted with fh 1" (1 : UInt64) initialHandleFh
    , checkEq "changed refresh advances generation to 1" (1 : UInt64) outcome.report.generation
    , checkEq "changed refresh reports changed path"
        ([["dir", "change"]] : List Path) outcome.report.changed
    , checkEq "changed refresh reports removed paths"
        ([["dir", "remove"], ["dir", "sub", "deep"]] : List Path) outcome.report.removed
    , checkEq "installed snapshot carries generation 1" (some (1 : UInt64))
        (snapshot?.map (fun snapshot => snapshot.generation))
    , checkEq "stable directory node id preserved" (some (2 : NodeId))
        (Fuse.Mem.nodeId? after ["dir"])
    , checkEq "stable file node id preserved" (some (3 : NodeId))
        (Fuse.Mem.nodeId? after ["dir", "keep"])
    , checkEq "stable nested directory node id preserved" (some (6 : NodeId))
        (Fuse.Mem.nodeId? after ["dir", "sub"])
    , checkCond "changed node id 4 retired forever" (Fuse.Mem.isRetiredNodeId after 4)
        "expected node id 4 retired"
    , checkCond "removed node id 5 retired forever" (Fuse.Mem.isRetiredNodeId after 5)
        "expected node id 5 retired"
    , checkCond "removed nested node id 7 retired forever" (Fuse.Mem.isRetiredNodeId after 7)
        "expected node id 7 retired"
    , checkEq "changed path binding dropped" (none : Option NodeId)
        (Fuse.Mem.nodeId? after ["dir", "change"])
    , checkEq "removed path binding dropped" (none : Option NodeId)
        (Fuse.Mem.nodeId? after ["dir", "remove"])
    , checkEq "removed nested path binding dropped" (none : Option NodeId)
        (Fuse.Mem.nodeId? after ["dir", "sub", "deep"])
    , checkContent "old open handle remains pinned to old content version and bytes"
        (some ((1 : UInt64), bytesChangeV1))
        (keptHandle.bind handleContent?)
    , checkContent "new open after refresh sees new content version and bytes"
        (some ((2 : UInt64), bytesChangeV2)) (openContent? newOpen)
    , checkEq "new open of changed path allocates fresh node id 8"
        (some (8 : NodeId)) newChangeId?
    , checkCond "fresh node id differs from retired id" (newChangeId? != some 4)
        "expected fresh node id distinct from retired 4"
    , checkEq "stable path resolves to preserved node id" (some (3 : NodeId))
        (foundNodeId? keepRes)
    , checkEq "removed path no longer resolves" true
        (match removeRes with | .notFound => true | _ => false)
    ]
  pure { name := "DYNS1 StateCell refresh generation, ids, pinned handles", cases }

-- DYNS2: deterministic deduplicated entry/inode derivation --------------------------------

private def dyns2Group : IO CheckGroup := do
  let cell ← newCell initialBoundState
  let outcome ← StateCell.refresh cell scopeA changedProvider
  let (nextState, report) := Fuse.Mem.refreshSnapshot initialBoundState scopeA changedProvider
  let cases :=
    [ checkEq "derived invalidations are sorted, deduplicated entries then inodes"
        expectedInvalidations outcome.invalidations
    , checkEq "entries sorted by parent id then name"
        [ .entry 2 "change".toUTF8, .entry 2 "remove".toUTF8, .entry 6 "deep".toUTF8 ]
        (outcome.invalidations.filter (fun invalidation =>
          match invalidation with | .entry _ _ => true | _ => false))
    , checkEq "inodes ascending with parent deduplicated"
        [ .inode 2 0 0, .inode 4 0 0, .inode 5 0 0, .inode 6 0 0, .inode 7 0 0 ]
        (outcome.invalidations.filter (fun invalidation =>
          match invalidation with | .inode _ _ _ => true | _ => false))
    , checkEq "direct pure derivation matches StateCell refresh"
        outcome.invalidations
        (deriveInvalidations initialBoundState nextState report)
    ]
  pure { name := "DYNS2 deterministic deduplicated derivation", cases }

-- DYNS3: empty invalidation for no-op and add-only refresh --------------------------------

private def dyns3Group : IO CheckGroup := do
  let noopCell ← newCell initialBoundState
  let noop ← StateCell.refresh noopCell scopeA initialProvider
  let addOnlyProvider :=
    mkProvider (baseEntries ++ [virtualEntry ["dir", "added"] 1 bytesAdded])
  let addCell ← newCell initialBoundState
  let addOnly ← StateCell.refresh addCell scopeA addOnlyProvider
  let afterAdd ← StateCell.state addCell
  let cases :=
    [ checkEq "no-op refresh keeps generation 0" (0 : UInt64) noop.report.generation
    , checkEq "no-op refresh reports no changed paths" ([] : List Path) noop.report.changed
    , checkEq "no-op refresh reports no removed paths" ([] : List Path) noop.report.removed
    , checkEq "no-op refresh derives no invalidations" ([] : List Fuse.Invalidation)
        noop.invalidations
    , checkEq "add-only refresh advances generation to 1" (1 : UInt64)
        addOnly.report.generation
    , checkEq "add-only refresh reports added path as changed"
        ([["dir", "added"]] : List Path) addOnly.report.changed
    , checkEq "add-only refresh reports nothing removed" ([] : List Path)
        addOnly.report.removed
    , checkEq "add-only refresh derives no invalidations" ([] : List Fuse.Invalidation)
        addOnly.invalidations
    , checkEq "add-only refresh keeps existing bindings" (some (3 : NodeId))
        (Fuse.Mem.nodeId? afterAdd ["dir", "keep"])
    , checkEq "add-only refresh does not bind the new path" (none : Option NodeId)
        (Fuse.Mem.nodeId? afterAdd ["dir", "added"])
    ]
  pure { name := "DYNS3 empty invalidations for no-op and add-only refresh", cases }

-- DYNS4: stale-generation cache fill refusal ----------------------------------------------

private def dyns4Group : IO CheckGroup := do
  let cell ← newCell initialBoundState
  let staleBefore ← StateCell.fillCache cell scopeA 5 ["dir", "keep"] 1
  let accepted0 ← StateCell.fillCache cell scopeA 0 ["dir", "keep"] 1
  let snap0? ← StateCell.snapshotFor? cell scopeA
  let _ ← StateCell.refresh cell scopeA changedProvider
  let staleAfter ← StateCell.fillCache cell scopeA 0 ["dir", "keep"] 1
  let snapAfterStale? ← StateCell.snapshotFor? cell scopeA
  let accepted1 ← StateCell.fillCache cell scopeA 1 ["dir", "change"] 2
  let snapAfterFill? ← StateCell.snapshotFor? cell scopeA
  let noSnapshot ← StateCell.fillCache cell scopeB 0 ["dir", "keep"] 1
  let cases :=
    [ checkEq "fill before refresh at mismatched generation rejected" true
        (!staleBefore.accepted && staleBefore.generation == 0)
    , checkEq "fill at current generation 0 accepted" true
        (accepted0.accepted && accepted0.generation == 0)
    , checkEq "accepted generation-0 fill records cache entry"
        (some { scope := scopeA, path := ["dir", "keep"], version := 1, generation := 0 :
          CacheEntry })
        (match snap0? with
         | some snapshot => Provider.Snapshot.cacheEntry? snapshot ["dir", "keep"]
         | none => none)
    , checkEq "stale generation-0 fill after refresh to generation 1 rejected" true
        (!staleAfter.accepted && staleAfter.generation == 1)
    , checkEq "stale fill leaves snapshot cache unchanged"
        (some { scope := scopeA, path := ["dir", "keep"], version := 1, generation := 0 :
          CacheEntry })
        (match snapAfterStale? with
         | some snapshot => Provider.Snapshot.cacheEntry? snapshot ["dir", "keep"]
         | none => none)
    , checkEq "current generation-1 fill accepted" true
        (accepted1.accepted && accepted1.generation == 1)
    , checkEq "accepted generation-1 fill records cache entry at generation 1"
        (some { scope := scopeA, path := ["dir", "change"], version := 2, generation := 1 :
          CacheEntry })
        (match snapAfterFill? with
         | some snapshot => Provider.Snapshot.cacheEntry? snapshot ["dir", "change"]
         | none => none)
    , checkEq "fill with no installed snapshot refused" true
        (!noSnapshot.accepted)
    ]
  pure { name := "DYNS4 generation-checked cache fills", cases }

-- DYNS5: Refresher blocking-pool orchestration, sink emission, serialization ---------------

private def dyns5Group : IO CheckGroup := do
  let cell ← newCell initialBoundState
  let calls ← IO.mkRef ([] : List (List Fuse.Invalidation))
  let sink : Sink :=
    { emit := fun invalidations => do
        calls.modify (fun xs => xs ++ [invalidations])
        pure { emitted := invalidations.length, suppressed := [] } }
  let refresher ← Refresher.new cell sink 1
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let (_, result) ← LeanIn.Runtime.runCarriersWait e 2 do
    Refresher.refresh refresher scopeA changedProvider
  Refresher.close refresher
  let recorded ← calls.get
  let outcomeCases :=
    match result with
    | .error err =>
      [ failCase "Refresher refresh succeeds" s!"observed error {repr err}" ]
    | .ok outcome =>
      [ checkEq "Refresher refresh advances generation to 1" (1 : UInt64)
          outcome.report.generation
      , checkEq "Refresher refresh derives expected invalidations"
          expectedInvalidations outcome.invalidations
      , checkEq "Refresher sink emission summary counts emitted frames"
          expectedInvalidations.length outcome.emission.emitted
      , checkEq "Refresher sink emission summary has no suppressions"
          ([] : List Suppression) outcome.emission.suppressed
      , checkEq "Refresher sink received derived invalidation list once"
          [expectedInvalidations] recorded
      ]

  -- Two concurrent refreshes against the same desired state serialize: the first installs
  -- generation 1, the second observes it as a no-op at generation 1.
  let cell2 ← newCell initialBoundState
  let calls2 ← IO.mkRef ([] : List (List Fuse.Invalidation))
  let sink2 : Sink :=
    { emit := fun invalidations => do
        calls2.modify (fun xs => xs ++ [invalidations])
        pure { emitted := invalidations.length, suppressed := [] } }
  let refresher2 ← Refresher.new cell2 sink2 2
  let e2 ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let (_, pair) ← LeanIn.Runtime.runCarriersWait e2 2 do
    let task1 ← LeanIn.Task.Async.spawn (Refresher.refresh refresher2 scopeA changedProvider)
    let task2 ← LeanIn.Task.Async.spawn (Refresher.refresh refresher2 scopeA changedProvider)
    let r1 ← LeanIn.Task.Async.await task1
    let r2 ← LeanIn.Task.Async.await task2
    pure (r1, r2)
  Refresher.close refresher2
  let finalSnap? ← StateCell.snapshotFor? cell2 scopeA
  let recorded2 ← calls2.get
  let concurrentCases :=
    let (r1, r2) := pair
    match r1, r2 with
    | .ok a, .ok b =>
      let results := [a, b]
      let gens := results.map (fun (r : RefreshOutcome) => r.report.generation)
      let invalidationLists := results.map (fun (r : RefreshOutcome) => r.invalidations)
      let allInvalidations := invalidationLists.foldl (· ++ ·) []
      [ checkEq "concurrent refreshes both observe generation 1" [1, 1] gens
      , checkEq "exactly one concurrent refresh derived invalidations"
          expectedInvalidations
          (allInvalidations)
      , checkEq "one concurrent refresh was a no-op" true
          (invalidationLists.any (fun xs => xs.isEmpty))
      , checkEq "final snapshot generation is 1" (some (1 : UInt64))
          (finalSnap?.map (fun snapshot => snapshot.generation))
      , checkEq "sink recorded both refresh emissions" true
          (recorded2.length == 2)
      ]
    | _, _ => [ failCase "both concurrent refreshes succeed" s!"observed {repr pair}" ]
  let cases := outcomeCases ++ concurrentCases
  pure { name := "DYNS5 Refresher blocking-pool refresh, sink emission, serialization", cases }

-- Slice 2 helpers ------------------------------------------------------------------------------

private def mkRequest (unique nodeid : UInt64) (body : Fuse.RequestBody) : Fuse.Request :=
  { header :=
      { len := 0
        opcode := 0
        unique := unique
        nodeid := nodeid
        uid := 1000
        gid := 2000
        pid := 4321
        totalExtlen := 0
        padding := 0 }
    body := body }

private def initFrame (unique : UInt64) (minor : UInt32 := 50) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0
    (.init { major := 7, minor := minor, maxReadahead := 262144, flags := 7, flags2 := 28 }))

private def lookupFrame (unique nodeid : UInt64) (name : String) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique nodeid (.lookup name.toUTF8))

private def getattrFrame (unique nodeid fh : UInt64) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique nodeid
    (.getattr { getattrFlags := 1, dummy := 2, fh := fh }))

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
  { nodeid := 77
    generation := 9
    entryValid := 11
    attrValid := 12
    entryValidNsec := 13
    attrValidNsec := 14
    attr := sampleAttr }

private def entryBounded : Fuse.EntryOut :=
  { nodeid := 77
    generation := 9
    entryValid := 0
    attrValid := 0
    entryValidNsec := 0
    attrValidNsec := 0
    attr := sampleAttr }

private def attrWithValid : Fuse.AttrOut :=
  { attrValid := 15, attrValidNsec := 16, dummy := 17, attr := sampleAttr }

private def attrBounded : Fuse.AttrOut :=
  { attrValid := 0, attrValidNsec := 0, dummy := 17, attr := sampleAttr }

private def sampleEntryInv : Fuse.Invalidation := Fuse.Invalidation.entry 2 "a".toUTF8
private def sampleInodeInv : Fuse.Invalidation := Fuse.Invalidation.inode 3 0 0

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

private def frameHeader? (frame : ByteArray) : Option Fuse.OutHeader :=
  match Fuse.decodeOutHeader frame with
  | .ok header => some header
  | .error _ => none

private def frameUnique? (frame : ByteArray) : Option UInt64 :=
  (frameHeader? frame).map (fun header => header.unique)

private def frameComplete (frame : ByteArray) : Bool :=
  match frameHeader? frame with
  | some header => header.len.toNat == frame.size
  | none => false

private def framesComplete (frames : List ByteArray) : Bool :=
  frames.all frameComplete

private def notificationOfFrame? (frame : ByteArray) : Option Fuse.Invalidation :=
  match Fuse.decodeNotification frame with
  | .ok invalidation => some invalidation
  | .error _ => none

private def notificationFrames (frames : List ByteArray) : List ByteArray :=
  frames.filter (fun frame => frameUnique? frame == some (0 : UInt64))

private def frameWithUnique? (frames : List ByteArray) (unique : UInt64) : Option ByteArray :=
  frames.find? (fun frame => frameUnique? frame == some unique)

private def decodeEntryFrame? (frame : ByteArray) : Option Fuse.EntryOut :=
  match frameHeader? frame with
  | some header =>
    if header.error != 0 then none
    else
      match Fuse.decodeEntryOut (frame.extract Fuse.outHeaderSize frame.size) with
      | .ok entry => some entry
      | .error _ => none
  | none => none

private def decodeAttrFrame? (frame : ByteArray) : Option Fuse.AttrOut :=
  match frameHeader? frame with
  | some header =>
    if header.error != 0 then none
    else
      match Fuse.decodeAttrOut (frame.extract Fuse.outHeaderSize frame.size) with
      | .ok attr => some attr
      | .error _ => none
  | none => none

-- DYNS6: Adapter notification emission, suppression, zero validity, gated flush -----------------

private def dyns6Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  -- Uninitialized session refuses every notification with unavailable and writes nothing.
  let fake0 ← LeanIn.Task.Async.ofIO (LeanInFuse.FakeDevice.new [])
  let handler0 : LeanInFuse.Adapter.Handler :=
    { handle := fun _ _ => pure (.ok .empty) }
  let adapter0 ← LeanIn.Task.Async.ofIO (LeanInFuse.Adapter.new {} fake0.toDevice handler0)
  let summary0 ← LeanInFuse.Adapter.emitInvalidations adapter0 [sampleEntryInv]
  let snap0 ← LeanIn.Task.Async.ofIO fake0.snapshot

  let u0 : UInt64 := 0x5001
  let u1 : UInt64 := 0x5002
  let u2 : UInt64 := 0x5003
  let fake ← LeanIn.Task.Async.ofIO
    (LeanInFuse.FakeDevice.new [initFrame u0 50, lookupFrame u1 10 "name", getattrFrame u2 10 1])
  let _ ← fake.closeWriteGate
  let readGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let handledJoin ← LeanIn.Task.Async.ofIO newJoinUnit
  let handledCount ← LeanIn.Task.Async.ofIO (IO.mkRef (0 : Nat))
  let handler : LeanInFuse.Adapter.Handler :=
    { handle := fun request _ => do
        let n ← handledCount.modifyGet fun n => (n, n + 1)
        if n + 1 == 2 then
          let _ ← LeanIn.Task.Join.resolveFirst? handledJoin sharedRoute ()
          pure ()
        match request.body with
        | .lookup _ => pure (.ok (.entry entryWithValid))
        | .getattr _ => pure (.ok (.attr attrWithValid))
        | _ => pure (.error .inval) }
  let device ← LeanIn.Task.Async.ofIO (gatedDevice fake 3 readGate)
  let adapter ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Adapter.new { maxInFlight := 16, maxQueuedReplies := 16 } device handler)
  let adapterTask ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute adapter.runAsync)
  let _ ← awaitJoin handledJoin
  let summary ← LeanInFuse.Adapter.emitInvalidations adapter [sampleEntryInv, sampleInodeInv]
  let badInvs : List Fuse.Invalidation :=
    [ .entry 0 "bad".toUTF8, .entry 2 "".toUTF8 ]
  let summaryBad ← LeanInFuse.Adapter.emitInvalidations adapter badInvs
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? readGate sharedRoute ())
  let _ ← fake.openWriteGate
  let runResult ← LeanIn.Task.Async.await adapterTask
  let fakeSnap ← LeanIn.Task.Async.ofIO fake.snapshot
  let frames := fakeSnap.replies
  let notifFrames := notificationFrames frames
  let notifValues := notifFrames.filterMap notificationOfFrame?
  let entryReply? := (frameWithUnique? frames u1).bind decodeEntryFrame?
  let attrReply? := (frameWithUnique? frames u2).bind decodeAttrFrame?
  let expectedBadSuppressions : List Suppression :=
    [ { invalidation := .entry 0 "bad".toUTF8, reason := .invalid .zeroParent }
    , { invalidation := .entry 2 "".toUTF8, reason := .invalid .emptyName } ]
  pure
    [ checkEq "uninitialized emission reports no emitted frames" (0 : Nat) summary0.emitted
    , checkEq "uninitialized emission suppresses request as unavailable"
        [ { invalidation := sampleEntryInv, reason := .unavailable } ] summary0.suppressed
    , checkCond "uninitialized emission writes nothing" snap0.replies.isEmpty
        "expected no device writes"
    , checkEq "adapter run completes ok with gated writer flush" true
        (match runResult with | .ok () => true | .error _ => false)
    , checkEq "valid emission reports two emitted frames" (2 : Nat) summary.emitted
    , checkEq "valid emission has no suppressions" ([] : List Suppression) summary.suppressed
    , checkEq "invalid emission reports no emitted frames" (0 : Nat) summaryBad.emitted
    , checkEq "invalid emission reports typed validation suppressions"
        expectedBadSuppressions summaryBad.suppressed
    , checkEq "all adapter outbound frames are complete"
        true (framesComplete frames)
    , checkEq "notification frames are complete unique-0 frames in derivation order"
        [sampleEntryInv, sampleInodeInv]
        (notifValues)
    , checkEq "entry reply has zero validity with other fields preserved"
        (some entryBounded) entryReply?
    , checkEq "attr reply has zero validity with other fields preserved"
        (some attrBounded) attrReply?
    , checkEq "writer flushed all queued frames before closing device once"
        true (fakeSnap.writes == frames.length && fakeSnap.closes == 1)
    ]

private def dyns6Group : IO CheckGroup := do
  match ← withCarriers dyns6Program with
  | .ok cases =>
    pure { name := "DYNS6 Adapter emission, suppression, zero validity, gated flush", cases }
  | .error detail =>
    pure { name := "DYNS6 Adapter emission, suppression, zero validity, gated flush"
           cases := [ failCase "adapter program completes" detail ] }

-- DYNS7: Adapter protocol-minor suppression ------------------------------------------------

private def dyns7Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x5101
  let u1 : UInt64 := 0x5102
  let fake ← LeanIn.Task.Async.ofIO
    (LeanInFuse.FakeDevice.new [initFrame u0 11, lookupFrame u1 10 "name"])
  let readGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let handledJoin ← LeanIn.Task.Async.ofIO newJoinUnit
  let handler : LeanInFuse.Adapter.Handler :=
    { handle := fun _ _ => do
        let _ ← LeanIn.Task.Join.resolveFirst? handledJoin sharedRoute ()
        pure (.ok .empty) }
  let device ← LeanIn.Task.Async.ofIO (gatedDevice fake 2 readGate)
  let adapter ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Adapter.new { maxInFlight := 16, maxQueuedReplies := 16 } device handler)
  let adapterTask ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute adapter.runAsync)
  let _ ← awaitJoin handledJoin
  let summary ← LeanInFuse.Adapter.emitInvalidations adapter [sampleEntryInv]
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? readGate sharedRoute ())
  let runResult ← LeanIn.Task.Async.await adapterTask
  let afterClose ← LeanInFuse.Adapter.emitInvalidations adapter [sampleEntryInv]
  let fakeSnap ← LeanIn.Task.Async.ofIO fake.snapshot
  let frames := fakeSnap.replies
  pure
    [ checkEq "minor-11 adapter run completes ok" true
        (match runResult with | .ok () => true | .error _ => false)
    , checkEq "minor-11 emission suppressed with protocolUnsupported"
        [ { invalidation := sampleEntryInv, reason := .protocolUnsupported } ] summary.suppressed
    , checkEq "minor-11 emission emits no frames" (0 : Nat) summary.emitted
    , checkCond "minor-11 writes no unique-0 notification frame"
        (notificationFrames frames).isEmpty
        "expected no unique-0 notification frame"
    , checkEq "minor-11 still writes init and lookup replies"
        true (frames.length == 2 && (frameWithUnique? frames u0).isSome &&
          (frameWithUnique? frames u1).isSome)
    , checkEq "emission after adapter finish suppressed as unavailable"
        [ { invalidation := sampleEntryInv, reason := .unavailable } ] afterClose.suppressed ]

private def dyns7Group : IO CheckGroup := do
  match ← withCarriers dyns7Program with
  | .ok cases =>
    pure { name := "DYNS7 Adapter minor-11 and closed-emission suppression", cases }
  | .error detail =>
    pure { name := "DYNS7 Adapter minor-11 and closed-emission suppression"
           cases := [ failCase "adapter minor-11 program completes" detail ] }

-- DYNS8: Pump notification emission, onPump hook, zero validity, Source.write path ------------

private def dyns8Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x5201
  let u1 : UInt64 := 0x5202
  let u2 : UInt64 := 0x5203
  let fuseS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let stopS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (initFrame u0 50))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (lookupFrame u1 10 "name"))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (getattrFrame u2 10 1))
  LeanIn.Task.Async.ofIO fuseS.signalReadable
  let enteredJoin ← LeanIn.Task.Async.ofIO newJoinUnit
  let releaseJoin ← LeanIn.Task.Async.ofIO newJoinUnit
  let enteredCount ← LeanIn.Task.Async.ofIO (IO.mkRef (0 : Nat))
  let handler : LeanInFuseDevice.Pump.Handler :=
    { handle := fun request _ => do
        let n ← enteredCount.modifyGet fun n => (n, n + 1)
        if n + 1 == 2 then
          let _ ← LeanIn.Task.Join.resolveFirst? enteredJoin sharedRoute ()
          pure ()
        let _ ← awaitJoin releaseJoin
        match request.body with
        | .lookup _ => pure (.ok (.entry entryWithValid))
        | .getattr _ => pure (.ok (.attr attrWithValid))
        | _ => pure (.error .inval) }
  let onPumpCount ← LeanIn.Task.Async.ofIO (IO.mkRef (0 : Nat))
  let captured ← LeanIn.Task.Async.ofIO (IO.mkRef (none : Option LeanInFuseDevice.Pump))
  let hooks : LeanInFuseDevice.Pump.Hooks :=
    { onPump := fun pump => do
        onPumpCount.modify fun n => n + 1
        captured.set (some pump) }
  let pump ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new { maxInFlight := 16, maxQueuedReplies := 16 }
      fuseS.source stopS.source handler hooks)
  let pumpTask ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute pump.runAsync)
  let _ ← awaitJoin enteredJoin
  let _ ← fuseS.awaitReadPending
  let summary ← LeanInFuseDevice.Pump.emitInvalidations pump
    [sampleEntryInv, sampleInodeInv, .entry 0 "bad".toUTF8]
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? releaseJoin sharedRoute ())
  LeanIn.Task.Async.ofIO stopS.signalReadable
  let _ ← LeanIn.Task.Async.ofIO fuseS.pushEof
  let pumpResult ← LeanIn.Task.Async.await pumpTask
  let afterClose ← LeanInFuseDevice.Pump.emitInvalidations pump [sampleEntryInv]
  let fuseSnap ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let stopSnap ← LeanIn.Task.Async.ofIO stopS.snapshot
  let onPumpHits ← LeanIn.Task.Async.ofIO (onPumpCount.get)
  let capturedPump ← LeanIn.Task.Async.ofIO (captured.get)
  let frames := fuseSnap.writes
  let notifValues := (notificationFrames frames).filterMap notificationOfFrame?
  let entryReply? := (frameWithUnique? frames u1).bind decodeEntryFrame?
  let attrReply? := (frameWithUnique? frames u2).bind decodeAttrFrame?
  let expectedSummary : EmissionSummary :=
    { emitted := 2
      suppressed :=
        [ { invalidation := .entry 0 "bad".toUTF8, reason := .invalid .zeroParent } ] }
  pure
    [ checkEq "onPump hook runs once after pump construction" (1 : Nat) onPumpHits
    , checkEq "onPump receives the live pump handle" true capturedPump.isSome
    , checkEq "pump run completes ok" true
        (match pumpResult with | .ok () => true | .error _ => false)
    , checkEq "pump emission summary reports valid frames and typed suppression"
        expectedSummary { emitted := summary.emitted, suppressed := summary.suppressed }
    , checkEq "all pump outbound writes are complete frames"
        true (framesComplete frames)
    , checkEq "pump writes validated notification frames in input order"
        [sampleEntryInv, sampleInodeInv] notifValues
    , checkEq "pump entry reply has zero validity with fields preserved"
        (some entryBounded) entryReply?
    , checkEq "pump attr reply has zero validity with fields preserved"
        (some attrBounded) attrReply?
    , checkEq "pump closes both sources once"
        true (fuseSnap.closeCalls == 1 && stopSnap.closeCalls == 1)
    , checkEq "emission after pump finish suppressed as unavailable"
        [ { invalidation := sampleEntryInv, reason := .unavailable } ] afterClose.suppressed ]

private def dyns8Group : IO CheckGroup := do
  match ← withCarriers dyns8Program with
  | .ok cases =>
    pure { name := "DYNS8 Pump emission, onPump, zero validity, Source.write path", cases }
  | .error detail =>
    pure { name := "DYNS8 Pump emission, onPump, zero validity, Source.write path"
           cases := [ failCase "pump program completes" detail ] }

-- DYNS9: Pump protocol-minor suppression ------------------------------------------------

private def dyns9Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x5301
  let fuseS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let stopS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (initFrame u0 11))
  LeanIn.Task.Async.ofIO fuseS.signalReadable
  let handler : LeanInFuseDevice.Pump.Handler :=
    { handle := fun _ _ => pure (.ok .empty) }
  let pump ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new {} fuseS.source stopS.source handler)
  let pumpTask ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute pump.runAsync)
  let _ ← fuseS.awaitReadPending
  let summary ← LeanInFuseDevice.Pump.emitInvalidations pump [sampleEntryInv]
  LeanIn.Task.Async.ofIO stopS.signalReadable
  let _ ← LeanIn.Task.Async.ofIO fuseS.pushEof
  let pumpResult ← LeanIn.Task.Async.await pumpTask
  let fuseSnap ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let frames := fuseSnap.writes
  pure
    [ checkEq "minor-11 pump run completes ok" true
        (match pumpResult with | .ok () => true | .error _ => false)
    , checkEq "minor-11 pump emission suppressed with protocolUnsupported"
        [ { invalidation := sampleEntryInv, reason := .protocolUnsupported } ] summary.suppressed
    , checkEq "minor-11 pump emission emits no frames" (0 : Nat) summary.emitted
    , checkEq "minor-11 pump writes only the init reply"
        true (frames.length == 1 && (frameWithUnique? frames u0).isSome)
    , checkCond "minor-11 pump writes no unique-0 notification frame"
        (notificationFrames frames).isEmpty
        "expected no unique-0 notification frame" ]

private def dyns9Group : IO CheckGroup := do
  match ← withCarriers dyns9Program with
  | .ok cases =>
    pure { name := "DYNS9 Pump minor-11 suppression", cases }
  | .error detail =>
    pure { name := "DYNS9 Pump minor-11 suppression"
           cases := [ failCase "pump minor-11 program completes" detail ] }

-- Slice 3 helpers ------------------------------------------------------------------------------

private def readFrame (unique fh offset : UInt64) (size : UInt32) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0
    (.read { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0,
             flags := 0, padding := 0 }))

private def readdirFrame (unique fh offset : UInt64) (size : UInt32) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0
    (.readdir { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0,
                flags := 0, padding := 0 }))

private def stagedDevice (fake : LeanInFuse.FakeDevice)
    (readGates : List (Option (LeanIn.Task.Join Unit))) : IO LeanInFuse.Device := do
  let reads ← IO.mkRef (0 : Nat)
  let base := fake.toDevice
  pure
    { readMessage := do
        let n ← reads.modifyGet fun n => (n, n + 1)
        match readGates[n]? with
        | some (some gate) =>
          joinWaitIO gate
          base.readMessage
        | some none => base.readMessage
        | none => pure none
      writeReady := base.writeReady
      writeReply := base.writeReply
      close := base.close }

private def adapterMemoryHandler (mutex : Std.Mutex Fuse.Mem.State) :
    LeanInFuse.Adapter.Handler :=
  { handle := fun request _ => do
      mutex.atomically do
        let current ← get
        let (next, result) := Fuse.Mem.handleRequest current request
        set next
        pure result }

private def decodeDataFrame? (frame : ByteArray) : Option ByteArray :=
  match frameHeader? frame with
  | some header =>
    if header.error == 0 then
      some (frame.extract Fuse.outHeaderSize frame.size)
    else
      none
  | none => none

private def decodeDirentNames (frame : ByteArray) : Option (List String) :=
  match frameHeader? frame with
  | some header =>
    if header.error != 0 then none
    else
      let payload := frame.extract Fuse.outHeaderSize frame.size
      let rec go (fuel : Nat) (offset : Nat) (acc : List String) : Option (List String) :=
        match fuel with
        | 0 => none
        | fuel + 1 =>
          if offset >= payload.size then
            some acc.reverse
          else
            match Fuse.decodeDirent payload offset with
            | .error _ => none
            | .ok (dirent, consumed) =>
              match String.fromUTF8? dirent.name with
              | some name =>
                if consumed == 0 then none
                else go fuel (offset + consumed) (name :: acc)
              | none => none
      go (payload.size + 1) 0 []
  | none => none

private def slice3ListingInitialState : Fuse.Mem.State :=
  let request := mkRequest 900 2 (.opendir { flags := 0, openFlags := 0 })
  (Fuse.Mem.handleRequest initialBoundState request).1

private def oldDirListing : List String :=
  [".metadata.json", "change", "keep", "remove", "sub"]

private def newDirListing : List String :=
  [".metadata.json", "change", "keep", "sub"]

-- DYNS10: Adapter end-to-end refresh through Refresher and Adapter.toSink ---------------

private def dyns10Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x5401
  let u1 : UInt64 := 0x5402
  let u2 : UInt64 := 0x5403
  let u3 : UInt64 := 0x5404
  let fake ← LeanIn.Task.Async.ofIO
    (LeanInFuse.FakeDevice.new
      [initFrame u0 50, readFrame u1 initialHandleFh 0 4096,
        readFrame u2 initialHandleFh 0 4096, lookupFrame u3 2 "change"])
  let gate1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let gate2 ← LeanIn.Task.Async.ofIO newJoinUnit
  let gate3 ← LeanIn.Task.Async.ofIO newJoinUnit
  let readGates : List (Option (LeanIn.Task.Join Unit)) :=
    [none, none, some gate1, some gate2, some gate3]
  let device ← LeanIn.Task.Async.ofIO (stagedDevice fake readGates)
  let memMutex ← LeanIn.Task.Async.ofIO (Std.Mutex.new initialCellState)
  let cell := StateCell.ofMutex memMutex
  let handledCount ← LeanIn.Task.Async.ofIO (IO.mkRef (0 : Nat))
  let firstDone ← LeanIn.Task.Async.ofIO newJoinUnit
  let secondDone ← LeanIn.Task.Async.ofIO newJoinUnit
  let lookupDone ← LeanIn.Task.Async.ofIO newJoinUnit
  let handler : LeanInFuse.Adapter.Handler :=
    { handle := fun request _ => do
        let result ← memMutex.atomically do
          let current ← get
          let (next, result) := Fuse.Mem.handleRequest current request
          set next
          pure result
        let n ← handledCount.modifyGet fun n => (n, n + 1)
        if n == 0 then
          let _ ← LeanIn.Task.Join.resolveFirst? firstDone sharedRoute ()
          pure ()
        else if n == 1 then
          let _ ← LeanIn.Task.Join.resolveFirst? secondDone sharedRoute ()
          pure ()
        else if n == 2 then
          let _ ← LeanIn.Task.Join.resolveFirst? lookupDone sharedRoute ()
          pure ()
        pure result }
  let adapter ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Adapter.new { maxInFlight := 16, maxQueuedReplies := 16 } device handler)
  let refresher ← LeanIn.Task.Async.ofIO
    (Refresher.new cell (LeanInFuse.Adapter.toSink adapter) 1)
  let adapterTask ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute adapter.runAsync)
  let _ ← awaitJoin firstDone
  let fillKeep0 ← LeanIn.Task.Async.ofIO
    (StateCell.fillCache cell scopeA 0 ["dir", "keep"] 1)
  let fillChange0 ← LeanIn.Task.Async.ofIO
    (StateCell.fillCache cell scopeA 0 ["dir", "change"] 1)
  let refreshResult ← Refresher.refresh refresher scopeA changedProvider
  let snapAfter? ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? cell scopeA)
  let staleFill ← LeanIn.Task.Async.ofIO
    (StateCell.fillCache cell scopeA 0 ["dir", "change"] 2)
  let currentFill ← LeanIn.Task.Async.ofIO
    (StateCell.fillCache cell scopeA 1 ["dir", "change"] 2)
  let snapFilled? ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? cell scopeA)
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? gate1 sharedRoute ())
  let _ ← awaitJoin secondDone
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? gate2 sharedRoute ())
  let _ ← awaitJoin lookupDone
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? gate3 sharedRoute ())
  let runResult ← LeanIn.Task.Async.await adapterTask
  let fakeSnap ← LeanIn.Task.Async.ofIO fake.snapshot
  let stateAfter ← LeanIn.Task.Async.ofIO (StateCell.state cell)
  LeanIn.Task.Async.ofIO (Refresher.close refresher)
  let frames := fakeSnap.replies
  let read1 := (frameWithUnique? frames u1).bind decodeDataFrame?
  let read2 := (frameWithUnique? frames u2).bind decodeDataFrame?
  let lookupReply? := (frameWithUnique? frames u3).bind decodeEntryFrame?
  let notifValues := (notificationFrames frames).filterMap notificationOfFrame?
  let cacheKeep? := snapAfter?.bind fun snap =>
    Fuse.Provider.Snapshot.cacheEntry? snap ["dir", "keep"]
  let cacheChangeAfter? := snapAfter?.bind fun snap =>
    Fuse.Provider.Snapshot.cacheEntry? snap ["dir", "change"]
  let cacheFilled? := snapFilled?.bind fun snap =>
    Fuse.Provider.Snapshot.cacheEntry? snap ["dir", "change"]
  let summaryCases :=
    match refreshResult with
    | .error err =>
      [ failCase "adapter refresh succeeds" s!"observed error {repr err}" ]
    | .ok outcome =>
      [ checkEq "adapter refresh advances generation to 1" (1 : UInt64)
          outcome.report.generation
      , checkEq "adapter refresh derives expected invalidations"
          expectedInvalidations outcome.invalidations
      , checkEq "adapter refresh sink emits every derived frame"
          expectedInvalidations.length outcome.emission.emitted
      , checkEq "adapter refresh sink reports no suppressions"
          ([] : List Suppression) outcome.emission.suppressed
      ]
  pure
    (summaryCases ++
      [ checkEq "adapter run completes ok" true
          (match runResult with | .ok () => true | .error _ => false)
      , checkEq "adapter first read before refresh returns pinned v1 bytes"
          true (read1 == some bytesChangeV1)
      , checkEq "adapter read after refresh keeps pinned v1 bytes"
          true (read2 == some bytesChangeV1)
      , checkEq "adapter lookup after refresh binds fresh node id and new content size"
          (some (8 : UInt64), some (4 : Nat))
          (lookupReply?.map (fun entry => entry.nodeid),
            lookupReply?.map (fun entry => entry.attr.size.toNat))
      , checkCond "adapter lookup reply keeps zero validity"
          (match lookupReply? with
           | some entry =>
             entry.nodeid == 8 && entry.generation == 0 &&
               entry.entryValid == 0 && entry.attrValid == 0 &&
               entry.entryValidNsec == 0 && entry.attrValidNsec == 0
           | none => false)
          "expected lookup reply with zero validity fields and preserved identity"
      , checkEq "adapter refresh notifications equal derived invalidations"
          expectedInvalidations notifValues
      , checkEq "adapter live state retires old changed node id"
          true (Fuse.Mem.isRetiredNodeId stateAfter 4)
      , checkEq "adapter live state binds new node id 8 after lookup"
          (some (8 : NodeId)) (Fuse.Mem.nodeId? stateAfter ["dir", "change"])
      , checkEq "cache fill at generation 0 accepted for unchanged and changed paths"
          true (fillKeep0.accepted && fillChange0.accepted)
      , checkEq "refresh snapshot carries generation 1" (some (1 : UInt64))
          (snapAfter?.map (fun snapshot => snapshot.generation))
      , checkEq "refresh retains unrelated cache entry"
          (some { scope := scopeA, path := ["dir", "keep"], version := 1, generation := 0 :
            Fuse.Provider.CacheEntry })
          cacheKeep?
      , checkEq "refresh invalidates changed path cache entry"
          (none : Option Fuse.Provider.CacheEntry) cacheChangeAfter?
      , checkEq "stale generation-0 fill after refresh rejected"
          true (!staleFill.accepted && staleFill.generation == 1)
      , checkEq "current generation-1 fill accepted after refresh"
          true (currentFill.accepted && currentFill.generation == 1)
      , checkEq "accepted generation-1 fill records new cache entry"
          (some { scope := scopeA, path := ["dir", "change"], version := 2, generation := 1 :
            Fuse.Provider.CacheEntry })
          cacheFilled?
      ])

private def dyns10Group : IO CheckGroup := do
  match ← withCarriers dyns10Program with
  | .ok cases =>
    pure { name := "DYNS10 Adapter end-to-end refresh, sink, pinned handles, cache", cases }
  | .error detail =>
    pure { name := "DYNS10 Adapter end-to-end refresh, sink, pinned handles, cache"
           cases := [ failCase "adapter slice-3 program completes" detail ] }

-- DYNS11: Pump end-to-end refresh through Refresher and Pump.toSink ----------------------

private def dyns11Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x5501
  let u1 : UInt64 := 0x5502
  let u2 : UInt64 := 0x5503
  let u3 : UInt64 := 0x5504
  let fuseS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let stopS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let (handler, memMutex) ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.newMemHandler initialCellState)
  let cell := StateCell.ofMutex memMutex
  let pump ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new { maxInFlight := 16, maxQueuedReplies := 16 }
      fuseS.source stopS.source handler)
  let refresher ← LeanIn.Task.Async.ofIO
    (Refresher.new cell (LeanInFuseDevice.Pump.toSink pump) 1)
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (initFrame u0 50))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (readFrame u1 initialHandleFh 0 4096))
  LeanIn.Task.Async.ofIO fuseS.signalReadable
  let pumpTask ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute pump.runAsync)
  let _ ← fuseS.awaitReadPending
  let fillKeep0 ← LeanIn.Task.Async.ofIO
    (StateCell.fillCache cell scopeA 0 ["dir", "keep"] 1)
  let fillChange0 ← LeanIn.Task.Async.ofIO
    (StateCell.fillCache cell scopeA 0 ["dir", "change"] 1)
  let refreshResult ← Refresher.refresh refresher scopeA changedProvider
  let snapAfter? ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? cell scopeA)
  let staleFill ← LeanIn.Task.Async.ofIO
    (StateCell.fillCache cell scopeA 0 ["dir", "change"] 2)
  let currentFill ← LeanIn.Task.Async.ofIO
    (StateCell.fillCache cell scopeA 1 ["dir", "change"] 2)
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (readFrame u2 initialHandleFh 0 4096))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (lookupFrame u3 2 "change"))
  let _ ← fuseS.awaitReadPending
  LeanIn.Task.Async.ofIO stopS.signalReadable
  let _ ← LeanIn.Task.Async.ofIO fuseS.pushEof
  let pumpResult ← LeanIn.Task.Async.await pumpTask
  let fuseSnap ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let stopSnap ← LeanIn.Task.Async.ofIO stopS.snapshot
  let stateAfter ← LeanIn.Task.Async.ofIO (StateCell.state cell)
  LeanIn.Task.Async.ofIO (Refresher.close refresher)
  let frames := fuseSnap.writes
  let read1 := (frameWithUnique? frames u1).bind decodeDataFrame?
  let read2 := (frameWithUnique? frames u2).bind decodeDataFrame?
  let lookupReply? := (frameWithUnique? frames u3).bind decodeEntryFrame?
  let notifValues := (notificationFrames frames).filterMap notificationOfFrame?
  let cacheKeep? := snapAfter?.bind fun snap =>
    Fuse.Provider.Snapshot.cacheEntry? snap ["dir", "keep"]
  let cacheChangeAfter? := snapAfter?.bind fun snap =>
    Fuse.Provider.Snapshot.cacheEntry? snap ["dir", "change"]
  let summaryCases :=
    match refreshResult with
    | .error err =>
      [ failCase "pump refresh succeeds" s!"observed error {repr err}" ]
    | .ok outcome =>
      [ checkEq "pump refresh advances generation to 1" (1 : UInt64)
          outcome.report.generation
      , checkEq "pump refresh derives expected invalidations"
          expectedInvalidations outcome.invalidations
      , checkEq "pump refresh sink emits every derived frame"
          expectedInvalidations.length outcome.emission.emitted
      ]
  pure
    (summaryCases ++
      [ checkEq "pump run completes ok" true
          (match pumpResult with | .ok () => true | .error _ => false)
      , checkEq "all pump writes are complete frames" true (framesComplete frames)
      , checkEq "pump read before refresh returns pinned v1 bytes"
          true (read1 == some bytesChangeV1)
      , checkEq "pump read after refresh keeps pinned v1 bytes"
          true (read2 == some bytesChangeV1)
      , checkEq "pump lookup after refresh binds fresh node id and new content size"
          (some (8 : UInt64), some (4 : Nat))
          (lookupReply?.map (fun entry => entry.nodeid),
            lookupReply?.map (fun entry => entry.attr.size.toNat))
      , checkEq "pump refresh notifications equal derived invalidations"
          expectedInvalidations notifValues
      , checkEq "pump live state retires old changed node id"
          true (Fuse.Mem.isRetiredNodeId stateAfter 4)
      , checkEq "pump live state binds new node id 8 after lookup"
          (some (8 : NodeId)) (Fuse.Mem.nodeId? stateAfter ["dir", "change"])
      , checkEq "pump cache fill at generation 0 accepted"
          true (fillKeep0.accepted && fillChange0.accepted)
      , checkEq "pump refresh snapshot carries generation 1" (some (1 : UInt64))
          (snapAfter?.map (fun snapshot => snapshot.generation))
      , checkEq "pump refresh retains unrelated cache entry"
          (some { scope := scopeA, path := ["dir", "keep"], version := 1, generation := 0 :
            Fuse.Provider.CacheEntry })
          cacheKeep?
      , checkEq "pump refresh invalidates changed path cache entry"
          (none : Option Fuse.Provider.CacheEntry) cacheChangeAfter?
      , checkEq "pump stale generation-0 fill rejected after refresh"
          true (!staleFill.accepted && staleFill.generation == 1)
      , checkEq "pump current generation-1 fill accepted after refresh"
          true (currentFill.accepted && currentFill.generation == 1)
      , checkEq "pump closes both sources once"
          true (fuseSnap.closeCalls == 1 && stopSnap.closeCalls == 1)
      ])

private def dyns11Group : IO CheckGroup := do
  match ← withCarriers dyns11Program with
  | .ok cases =>
    pure { name := "DYNS11 Pump end-to-end refresh, sink, pinned handles, cache", cases }
  | .error detail =>
    pure { name := "DYNS11 Pump end-to-end refresh, sink, pinned handles, cache"
           cases := [ failCase "pump slice-3 program completes" detail ] }

-- DYNS12: concurrent listings during refresh stay whole and bounded ----------------------

private def dyns12Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x5601
  let u1 : UInt64 := 0x5602
  let u2 : UInt64 := 0x5603
  let u3 : UInt64 := 0x5604
  let fake ← LeanIn.Task.Async.ofIO
    (LeanInFuse.FakeDevice.new
      [initFrame u0 50, readdirFrame u1 1 0 4096, readdirFrame u2 1 0 4096,
        readdirFrame u3 1 0 4096])
  let readGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let device ← LeanIn.Task.Async.ofIO (gatedDevice fake 4 readGate)
  let memMutex ← LeanIn.Task.Async.ofIO (Std.Mutex.new slice3ListingInitialState)
  let cell := StateCell.ofMutex memMutex
  let enteredCount ← LeanIn.Task.Async.ofIO (IO.mkRef (0 : Nat))
  let allEntered ← LeanIn.Task.Async.ofIO newJoinUnit
  let go ← LeanIn.Task.Async.ofIO newJoinUnit
  let handler : LeanInFuse.Adapter.Handler :=
    { handle := fun request _ => do
        let n ← enteredCount.modifyGet fun n => (n, n + 1)
        if n + 1 == 3 then
          let _ ← LeanIn.Task.Join.resolveFirst? allEntered sharedRoute ()
          pure ()
        joinWaitIO go
        memMutex.atomically do
          let current ← get
          let (next, result) := Fuse.Mem.handleRequest current request
          set next
          pure result }
  let adapter ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Adapter.new { maxInFlight := 3, maxQueuedReplies := 16 } device handler)
  let refresher ← LeanIn.Task.Async.ofIO
    (Refresher.new cell (LeanInFuse.Adapter.toSink adapter) 1)
  let adapterTask ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute adapter.runAsync)
  let _ ← awaitJoin allEntered
  let midSnapshot ← LeanIn.Task.Async.ofIO adapter.snapshot
  let refreshTask ← LeanIn.Task.Async.spawn (Refresher.refresh refresher scopeA changedProvider)
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? go sharedRoute ())
  let refreshResult ← LeanIn.Task.Async.await refreshTask
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? readGate sharedRoute ())
  let runResult ← LeanIn.Task.Async.await adapterTask
  let fakeSnap ← LeanIn.Task.Async.ofIO fake.snapshot
  let snapAfter? ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? cell scopeA)
  LeanIn.Task.Async.ofIO (Refresher.close refresher)
  let frames := fakeSnap.replies
  let listings :=
    [u1, u2, u3].map fun unique =>
      (frameWithUnique? frames unique).bind decodeDirentNames
  let listingsWhole :=
    listings.all fun listing? =>
      match listing? with
      | some names => names == oldDirListing || names == newDirListing
      | none => false
  let notifValues := (notificationFrames frames).filterMap notificationOfFrame?
  let summaryCases :=
    match refreshResult with
    | .error err =>
      [ failCase "concurrent refresh succeeds" s!"observed error {repr err}" ]
    | .ok outcome =>
      [ checkEq "concurrent refresh advances generation to 1" (1 : UInt64)
          outcome.report.generation
      , checkEq "concurrent refresh emits derived notifications"
          expectedInvalidations.length outcome.emission.emitted
      ]
  pure
    (summaryCases ++
      [ checkEq "all three requests admitted concurrently at the configured bound"
          true (midSnapshot.inFlight == 3)
      , checkEq "adapter run completes ok after concurrent listings"
          true (match runResult with | .ok () => true | .error _ => false)
      , checkEq "every listing is the complete old or complete new snapshot"
          true listingsWhole
      , checkEq "notification frames match derived invalidations"
          expectedInvalidations notifValues
      , checkEq "live snapshot generation is 1 after concurrent refresh"
          (some (1 : UInt64)) (snapAfter?.map (fun snapshot => snapshot.generation))
      ])

private def dyns12Group : IO CheckGroup := do
  match ← withCarriers dyns12Program with
  | .ok cases =>
    pure { name := "DYNS12 concurrent requests and bounded in-flight during refresh", cases }
  | .error detail =>
    pure { name := "DYNS12 concurrent requests and bounded in-flight during refresh"
           cases := [ failCase "concurrent slice-3 program completes" detail ] }

-- DYNS13: shutdown while refresh is in flight drains and closes once ----------------------

private def dyns13Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  -- Pump path: the blocking pool worker is held so the refresh job cannot run until after
  -- pump shutdown completes.
  let u0 : UInt64 := 0x5701
  let fuseS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let stopS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let (handler, memMutex) ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.newMemHandler initialBoundState)
  let cell := StateCell.ofMutex memMutex
  let pump ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new { maxInFlight := 16, maxQueuedReplies := 16 }
      fuseS.source stopS.source handler)
  let pool ← LeanIn.Task.Async.ofIO (LeanIn.Runtime.BlockingPool.new 1)
  let hooks ← LeanIn.Task.Async.ofIO LeanIn.Runtime.Hooks.new
  let refresher ← LeanIn.Task.Async.ofIO
    (Refresher.ofPool cell pool hooks (LeanInFuseDevice.Pump.toSink pump))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (initFrame u0 50))
  LeanIn.Task.Async.ofIO fuseS.signalReadable
  let pumpTask ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute pump.runAsync)
  let _ ← fuseS.awaitReadPending
  let workerGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Runtime.BlockingPool.submit pool (joinWaitIO workerGate))
  let refreshTask ← LeanIn.Task.Async.spawn (Refresher.refresh refresher scopeA changedProvider)
  LeanIn.Task.Async.ofIO stopS.signalReadable
  let _ ← LeanIn.Task.Async.ofIO fuseS.pushEof
  let pumpResult ← LeanIn.Task.Async.await pumpTask
  let fuseSnap ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let stopSnap ← LeanIn.Task.Async.ofIO stopS.snapshot
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? workerGate sharedRoute ())
  let refreshResult ← LeanIn.Task.Async.await refreshTask
  let snapAfter? ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? cell scopeA)
  LeanIn.Task.Async.ofIO (LeanIn.Runtime.BlockingPool.shutdownAndWait pool)
  let pumpFrames := fuseSnap.writes
  let outcomeCases :=
    match refreshResult with
    | .error err =>
      [ failCase "in-flight refresh succeeds after shutdown" s!"observed error {repr err}" ]
    | .ok outcome =>
      [ checkEq "in-flight refresh still advances generation to 1" (1 : UInt64)
          outcome.report.generation
      , checkEq "in-flight refresh derives expected invalidations"
          expectedInvalidations outcome.invalidations
      , checkEq "emission after pump shutdown is suppressed as unavailable"
          true
          (outcome.emission.emitted == 0 &&
            outcome.emission.suppressed.length == expectedInvalidations.length &&
            outcome.emission.suppressed.all (fun entry =>
              entry.reason == SuppressionReason.unavailable))
      ]
  pure
    (outcomeCases ++
      [ checkEq "pump shutdown during refresh completes ok" true
          (match pumpResult with | .ok () => true | .error _ => false)
      , checkEq "pump closes both sources once during in-flight refresh"
          true (fuseSnap.closeCalls == 1 && stopSnap.closeCalls == 1)
      , checkEq "pump writes no notification frame after shutdown"
          true (notificationFrames pumpFrames).isEmpty
      , checkEq "pump still wrote the init reply before closing"
          true (pumpFrames.length == 1 && (frameWithUnique? pumpFrames u0).isSome)
      , checkEq "final snapshot generation is 1 after in-flight refresh"
          (some (1 : UInt64)) (snapAfter?.map (fun snapshot => snapshot.generation))
      ])

private def dyns13Group : IO CheckGroup := do
  match ← withCarriers dyns13Program with
  | .ok cases =>
    pure { name := "DYNS13 shutdown while refresh is in flight", cases }
  | .error detail =>
    pure { name := "DYNS13 shutdown while refresh is in flight"
           cases := [ failCase "shutdown slice-3 program completes" detail ] }

private def directoryNames? (result : Except Fuse.Errno Fuse.Reply) : Option (List String) :=
  match result with
  | .ok (.directory entries) =>
    some (entries.map (fun dirent => (String.fromUTF8? dirent.name).getD ""))
  | _ => none

private def dyns14Group : IO CheckGroup := do
  let d := dirEntry ["d"]
  let keep := virtualEntry ["d", "keep.txt"] 1 (bytesOf [1])
  let z := virtualEntry ["d", "z.txt"] 1 (bytesOf [2])
  let added := virtualEntry ["d", "a.txt"] 1 (bytesOf [3])
  let base := mkMemState [d, keep, z]
  let bound := bindPaths base [["d"]]
  let initial :=
    Fuse.Mem.installSnapshot bound (Provider.Snapshot.ofState bound.provider scopeA 0)
  let dirNode := (Fuse.Mem.nodeId? initial ["d"]).getD 0
  let opendirReq := mkRequest 1 dirNode (.opendir { flags := 0, openFlags := 0 })
  let (opened, openRes) := Fuse.Mem.handleRequest initial opendirReq
  let oldFh :=
    match openRes with
    | .ok (.open out) => out.fh
    | _ => 0
  let firstReq :=
    mkRequest 2 0
      (.readdir { fh := oldFh, offset := 0, size := 40, readFlags := 0, lockOwner := 0,
                  flags := 0, padding := 0 })
  let (afterFirst, firstRes) := Fuse.Mem.handleRequest opened firstReq
  let desired := mkProvider [d, keep, z, added]
  let (refreshed, _) := Fuse.Mem.refreshSnapshot afterFirst scopeA desired
  let nextReq :=
    mkRequest 3 0
      (.readdir { fh := oldFh, offset := 1, size := 4096, readFlags := 0, lockOwner := 0,
                  flags := 0, padding := 0 })
  let (_, nextRes) := Fuse.Mem.handleRequest refreshed nextReq
  let fullReq :=
    mkRequest 4 0
      (.readdir { fh := oldFh, offset := 0, size := 4096, readFlags := 0, lockOwner := 0,
                  flags := 0, padding := 0 })
  let (_, fullRes) := Fuse.Mem.handleRequest refreshed fullReq
  let tailReq :=
    mkRequest 5 0
      (.readdir { fh := oldFh, offset := 2, size := 4096, readFlags := 0, lockOwner := 0,
                  flags := 0, padding := 0 })
  let (_, tailRes) := Fuse.Mem.handleRequest refreshed tailReq
  let releaseReq :=
    mkRequest 6 0
      (.releasedir { fh := oldFh, flags := 0, releaseFlags := 0, lockOwner := 0 })
  let (released, _releaseRes) := Fuse.Mem.handleRequest refreshed releaseReq
  let releasedReadReq :=
    mkRequest 7 0
      (.readdir { fh := oldFh, offset := 0, size := 4096, readFlags := 0, lockOwner := 0,
                  flags := 0, padding := 0 })
  let (_, releasedReadRes) := Fuse.Mem.handleRequest released releasedReadReq
  let newOpenReq := mkRequest 8 dirNode (.opendir { flags := 0, openFlags := 0 })
  let (openedNew, newOpenRes) := Fuse.Mem.handleRequest refreshed newOpenReq
  let newFh :=
    match newOpenRes with
    | .ok (.open out) => out.fh
    | _ => 0
  let newReadReq :=
    mkRequest 9 0
      (.readdir { fh := newFh, offset := 0, size := 4096, readFlags := 0, lockOwner := 0,
                  flags := 0, padding := 0 })
  let (_, newReadRes) := Fuse.Mem.handleRequest openedNew newReadReq
  let oldNames : List String := [".metadata.json", "keep.txt", "z.txt"]
  let newNames : List String := [".metadata.json", "a.txt", "keep.txt", "z.txt"]
  let cases :=
    [ checkEq "old opendir pins one directory stream" (1 : Nat) opened.dirStreams.length
    , checkEq "bounded first readdir returns only leading metadata entry"
        (some [".metadata.json"]) (directoryNames? firstRes)
    , checkEq "readdir on pinned handle after refresh keeps old offset 1 entries"
        (some ["keep.txt", "z.txt"]) (directoryNames? nextRes)
    , checkEq "readdir on pinned handle after refresh returns full old listing"
        (some oldNames) (directoryNames? fullRes)
    , checkEq "readdir on pinned handle keeps old offset 2 tail"
        (some ["z.txt"]) (directoryNames? tailRes)
    , checkEq "refresh advances snapshot generation to 1" (some (1 : UInt64))
        ((Fuse.Mem.snapshotFor? refreshed scopeA).map (fun snapshot => snapshot.generation))
    , checkEq "releasedir removes pinned stream" (none : Option Fuse.Mem.DirStream)
        (released.dirStreams.find? (fun stream => stream.fh == oldFh))
    , checkCond "releasedir removes directory handle"
        (released.dirHandles.find? (fun handle => handle.fh == oldFh) == none)
        "expected old dir handle removed"
    , checkCond "readdir after releasedir returns badf"
        (match releasedReadRes with | .error .badf => true | _ => false)
        "expected badf after releasedir"
    , checkEq "new opendir after refresh sees new added entry before existing"
        (some newNames) (directoryNames? newReadRes)
    , checkCond "new opendir allocates fresh directory fh"
        (newFh != 0 && newFh != oldFh)
        "expected fresh directory handle"
    , checkCond "new opendir pins a new stream"
        (openedNew.dirStreams.find? (fun stream => stream.fh == newFh) != none)
        "expected pinned stream for new directory handle"
    ]
  pure { name := "DYNS14 pinned directory listing across refresh", cases }

def main : IO UInt32 := do
  let g1 ← dyns1Group
  let g2 ← dyns2Group
  let g3 ← dyns3Group
  let g4 ← dyns4Group
  let g5 ← dyns5Group
  let g6 ← dyns6Group
  let g7 ← dyns7Group
  let g8 ← dyns8Group
  let g9 ← dyns9Group
  let g10 ← dyns10Group
  let g11 ← dyns11Group
  let g12 ← dyns12Group
  let g13 ← dyns13Group
  let g14 ← dyns14Group
  let ok ← runGroups [g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14]
  pure (if ok then 0 else 1)

end DeterministicCheck

def main : IO UInt32 := DeterministicCheck.main
