import Std
import LeanIn
import Fuse.Op
import Fuse.Mem
import LeanInFuse.Dynamic

/-!
# `leanin-fuse-dynamic-slice1-contract-check`

Independent deterministic behavior contract executable for slice 1 of the dynamic adapter work:
the dynamic state cell, invalidation derivation, generation-checked cache fills, and the
blocking-pool refresher. Groups DYNAD1 through DYNAD4 exercise only the public
`LeanInFuse.Dynamic` API over `Fuse.Mem.State` and `Fuse.Provider` values.

The executable uses no clock, sleep, timeout, network, mount, or external process. Each scenario
group prints `ok <group> (<n> cases)` or `FAIL` details and the process exits nonzero on any
failure.
-/

namespace Slice1ContractCheck

open Fuse.Projection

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

private def bytesOf (xs : List Nat) : ByteArray :=
  ByteArray.mk (xs.map (fun n => UInt8.ofNat n)).toArray

private def bytesData (b : ByteArray) : List Nat :=
  b.data.toList.map (fun x => x.toNat)

private def describeBytes (b : ByteArray) : String :=
  s!"{repr (bytesData b)}"

private def checkBytes (label : String) (expected observed : ByteArray) : CheckCase :=
  if expected == observed then
    okCase label
  else
    failCase label s!"expected {describeBytes expected}, observed {describeBytes observed}"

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

-- Deterministic fixture ------------------------------------------------------------------------

private def scopeA : Fuse.Provider.UserScope := { uid := 1000, gid := 2000 }

private def scopeB : Fuse.Provider.UserScope := { uid := 1001, gid := 2001 }

private def credA : Credential := { uid := 1000, gid := 2000, pid := 0 }

private def dirAttr (ino : UInt64) (mtime : UInt64) : NodeAttr :=
  { ino := ino
    size := 0
    mode := 0x1ed
    nlink := 2
    uid := scopeA.uid
    gid := scopeA.gid
    mtime := mtime
    mtimeNsec := 0 }

private def fileAttr (ino : UInt64) (size : Nat) (mtime : UInt64) : NodeAttr :=
  { ino := ino
    size := UInt64.ofNat size
    mode := 0x1a4
    nlink := 1
    uid := scopeA.uid
    gid := scopeA.gid
    mtime := mtime
    mtimeNsec := 0 }

private def dirEntry (path : List String) (ino : UInt64) (mtime : UInt64) :
    Fuse.Provider.Entry :=
  { path := path, kind := .directory, attr := dirAttr ino mtime }

private def virtualEntry (path : List String) (version : UInt64) (bytes : List Nat)
    (ino : UInt64) (mtime : UInt64) : Fuse.Provider.Entry :=
  let content : VirtualContent := { version := version, data := bytesOf bytes }
  { path := path
    kind := .virtual content
    attr := fileAttr ino content.data.size mtime }

private def providerOf (entries : List Fuse.Provider.Entry) : Fuse.Provider.State :=
  entries.foldl (fun state entry => Fuse.Provider.putBaseEntry state entry) {}

private def rootEntry : Fuse.Provider.Entry := dirEntry [] 1 1
private def dirEntryRoot : Fuse.Provider.Entry := dirEntry ["dir"] 10 2
private def subEntryRoot : Fuse.Provider.Entry := dirEntry ["dir", "sub"] 11 3
private def keepV1 : Fuse.Provider.Entry :=
  virtualEntry ["dir", "keep"] 1 [1, 2, 3] 12 4
private def changeV1 : Fuse.Provider.Entry :=
  virtualEntry ["dir", "change"] 1 [10, 11, 12] 13 5
private def removeV1 : Fuse.Provider.Entry :=
  virtualEntry ["dir", "remove"] 1 [20, 21, 22] 14 6
private def deepV1 : Fuse.Provider.Entry :=
  virtualEntry ["dir", "sub", "deep"] 1 [30] 15 7
private def changeV2 : Fuse.Provider.Entry :=
  virtualEntry ["dir", "change"] 2 [40, 41, 42, 43] 13 8
private def addedV1 : Fuse.Provider.Entry :=
  virtualEntry ["dir", "added"] 1 [50, 51] 16 9

private def baseProvider : Fuse.Provider.State :=
  providerOf [rootEntry, dirEntryRoot, subEntryRoot, keepV1, changeV1, removeV1, deepV1]

private def changedProvider : Fuse.Provider.State :=
  providerOf [rootEntry, dirEntryRoot, subEntryRoot, keepV1, changeV2, addedV1]

private def addOnlyProvider : Fuse.Provider.State :=
  Fuse.Provider.putBaseEntry baseProvider addedV1

private def cachedBaseProvider : Fuse.Provider.State :=
  let p1 := Fuse.Provider.markCached baseProvider scopeA ["dir", "keep"] 1
  Fuse.Provider.markCached p1 scopeA ["dir", "change"] 1

private def boundStateFor (provider : Fuse.Provider.State) : Fuse.Mem.State :=
  let state0 : Fuse.Mem.State := { Fuse.Mem.empty with provider := provider }
  let paths : List (List String) :=
    [["dir"], ["dir", "keep"], ["dir", "change"], ["dir", "remove"], ["dir", "sub"],
      ["dir", "sub", "deep"]]
  let resolved :=
    paths.foldl (fun state path => (Fuse.Mem.resolveNode state scopeA path).1) state0
  Fuse.Mem.installSnapshot resolved (Fuse.Provider.Snapshot.ofState provider scopeA 0)

private def initialBoundState : Fuse.Mem.State := boundStateFor baseProvider

private def fixtureOpen : Fuse.Mem.OpenResult :=
  Fuse.Mem.openPath initialBoundState scopeA credA ["dir", "change"]

private def fixtureFh : UInt64 :=
  match fixtureOpen.fh with
  | some fh => fh
  | none => 0

private def initialFixtureState : Fuse.Mem.State := fixtureOpen.state

private def freshCellFromState (state : Fuse.Mem.State) :
    IO LeanInFuse.Dynamic.StateCell := do
  let mutex ← Std.Mutex.new state
  pure (LeanInFuse.Dynamic.StateCell.ofMutex mutex)

private def idOr0 (state : Fuse.Mem.State) (path : List String) : UInt64 :=
  match Fuse.Mem.nodeId? state path with
  | some id => id
  | none => 0

private def insertEntryPair (item : UInt64 × String) :
    List (UInt64 × String) → List (UInt64 × String)
  | [] => [item]
  | existing :: rest =>
    let before :=
      if item.1 < existing.1 then true
      else if existing.1 < item.1 then false
      else match String.compare item.2 existing.2 with
        | .lt => true
        | _ => false
    if before then item :: existing :: rest
    else existing :: insertEntryPair item rest

private def sortEntryPairs (items : List (UInt64 × String)) : List (UInt64 × String) :=
  items.foldl (fun acc item => insertEntryPair item acc) []

private def insertIdSorted (id : UInt64) : List UInt64 → List UInt64
  | [] => [id]
  | existing :: rest =>
    if id == existing then existing :: rest
    else if id < existing then id :: existing :: rest
    else existing :: insertIdSorted id rest

private def sortIdsUnique (ids : List UInt64) : List UInt64 :=
  ids.foldl (fun acc id => insertIdSorted id acc) []

/-- Derive the expected invalidation list for the deterministic fixture from the pre-refresh
bindings observed in the old state. Entries are sorted by parent id then name, inodes ascending,
and entries precede inodes. -/
private def expectedInvalidationsFrom (oldState : Fuse.Mem.State) : List Fuse.Invalidation :=
  let dirId := idOr0 oldState ["dir"]
  let subId := idOr0 oldState ["dir", "sub"]
  let changeId := idOr0 oldState ["dir", "change"]
  let removeId := idOr0 oldState ["dir", "remove"]
  let deepId := idOr0 oldState ["dir", "sub", "deep"]
  let entries :=
    sortEntryPairs [(dirId, "change"), (dirId, "remove"), (subId, "deep")]
  let entryInvalidations :=
    entries.map (fun pair => Fuse.Invalidation.entry pair.1 pair.2.toUTF8)
  let inodeIds := sortIdsUnique [dirId, changeId, removeId, subId, deepId]
  let inodeInvalidations :=
    inodeIds.map (fun id => Fuse.Invalidation.inode id 0 0)
  entryInvalidations ++ inodeInvalidations

private def readRequest (unique fh offset : UInt64) (size : UInt32) : Fuse.Request :=
  { header :=
      { len := 0
        opcode := 0
        unique := unique
        nodeid := 0
        uid := scopeA.uid
        gid := scopeA.gid
        pid := 0
        totalExtlen := 0
        padding := 0 }
    body := .read
      { fh := fh
        offset := offset
        size := size
        readFlags := 0
        lockOwner := 0
        flags := 0
        padding := 0 } }

private def readBytesFromHandle (state : Fuse.Mem.State) (fh : UInt64) : ByteArray :=
  let (_, reply) := Fuse.Mem.handleRequest state (readRequest 1000 fh 0 64)
  match reply with
  | .ok (.data bytes) => bytes
  | _ => ByteArray.empty

private def oldPathList : List (List String) :=
  [["dir"], ["dir", "keep"], ["dir", "change"], ["dir", "remove"], ["dir", "sub"],
    ["dir", "sub", "deep"]]

-- DYNAD1 ---------------------------------------------------------------------------------------

private def dynad1Group : IO CheckGroup := do
  let cell ← freshCellFromState initialFixtureState
  let oldState ← LeanInFuse.Dynamic.StateCell.state cell
  let oldDirId := idOr0 oldState ["dir"]
  let oldKeepId := idOr0 oldState ["dir", "keep"]
  let oldSubId := idOr0 oldState ["dir", "sub"]
  let oldChangeId := idOr0 oldState ["dir", "change"]
  let oldRemoveId := idOr0 oldState ["dir", "remove"]
  let oldDeepId := idOr0 oldState ["dir", "sub", "deep"]
  let outcome ← LeanInFuse.Dynamic.StateCell.refresh cell scopeA changedProvider
  let newState ← LeanInFuse.Dynamic.StateCell.state cell
  let snap? ← LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA
  let report := outcome.report
  let handle? := newState.handles.findHandle? fixtureFh
  let handlePayload := handle?.map (fun handle => handle.payload)
  let expectedPinned : HandlePayload :=
    .virtual { version := 1, data := bytesOf [10, 11, 12] }
  let readOldBytes := readBytesFromHandle newState fixtureFh
  let newOpen := Fuse.Mem.openPath newState scopeA credA ["dir", "change"]
  let newOpenNodeId? := Fuse.Mem.nodeId? newOpen.state ["dir", "change"]
  let newOpenFresh :=
    match newOpenNodeId? with
    | some freshId =>
      !(freshId == oldChangeId || freshId == oldRemoveId || freshId == oldDeepId) &&
        !Fuse.Mem.isRetiredNodeId newOpen.state freshId
    | none => false
  let removeResolve := (Fuse.Mem.resolveNode newState scopeA ["dir", "remove"]).2
  let deepResolve := (Fuse.Mem.resolveNode newState scopeA ["dir", "sub", "deep"]).2
  let noopCell ← freshCellFromState initialFixtureState
  let noopOutcome ← LeanInFuse.Dynamic.StateCell.refresh noopCell scopeA baseProvider
  let noopSnap? ← LeanInFuse.Dynamic.StateCell.snapshotFor? noopCell scopeA
  let addCell ← freshCellFromState initialFixtureState
  let addBefore ← LeanInFuse.Dynamic.StateCell.state addCell
  let addOutcome ← LeanInFuse.Dynamic.StateCell.refresh addCell scopeA addOnlyProvider
  let addAfter ← LeanInFuse.Dynamic.StateCell.state addCell
  let addSnap? ← LeanInFuse.Dynamic.StateCell.snapshotFor? addCell scopeA
  let addBindingsBefore := oldPathList.map (fun path => (path, Fuse.Mem.nodeId? addBefore path))
  let addBindingsAfter := oldPathList.map (fun path => (path, Fuse.Mem.nodeId? addAfter path))
  let cases : List CheckCase :=
    [ checkEq "changed refresh report changed"
        ([["dir", "added"], ["dir", "change"]] : List (List String)) report.changed
    , checkEq "changed refresh report removed"
        ([["dir", "remove"], ["dir", "sub", "deep"]] : List (List String)) report.removed
    , checkEq "changed refresh report generation" (1 : UInt64) report.generation
    , checkEq "changed refresh snapshot generation" (some (1 : UInt64))
        (snap?.map (fun snapshot => snapshot.generation))
    , checkEq "survivor dir keeps node id" (some oldDirId) (Fuse.Mem.nodeId? newState ["dir"])
    , checkEq "survivor keep keeps node id" (some oldKeepId)
        (Fuse.Mem.nodeId? newState ["dir", "keep"])
    , checkEq "survivor sub keeps node id" (some oldSubId)
        (Fuse.Mem.nodeId? newState ["dir", "sub"])
    , checkEq "changed path binding absent" (none : Option NodeId)
        (Fuse.Mem.nodeId? newState ["dir", "change"])
    , checkEq "removed file binding absent" (none : Option NodeId)
        (Fuse.Mem.nodeId? newState ["dir", "remove"])
    , checkEq "removed deep binding absent" (none : Option NodeId)
        (Fuse.Mem.nodeId? newState ["dir", "sub", "deep"])
    , checkEq "changed old node id retired" true
        (Fuse.Mem.isRetiredNodeId newState oldChangeId)
    , checkEq "removed file old node id retired" true
        (Fuse.Mem.isRetiredNodeId newState oldRemoveId)
    , checkEq "removed deep old node id retired" true
        (Fuse.Mem.isRetiredNodeId newState oldDeepId)
    , checkEq "survivor dir node id not retired" false
        (Fuse.Mem.isRetiredNodeId newState oldDirId)
    , checkEq "fh1 payload remains pinned v1 content" (some expectedPinned) handlePayload
    , checkBytes "fh1 still reads exact v1 bytes" (bytesOf [10, 11, 12]) readOldBytes
    , checkEq "new open of changed path returns exact v2 content"
        (OpenOutcome.virtual { version := 2, data := bytesOf [40, 41, 42, 43] })
        newOpen.outcome
    , checkCond "new open changed path allocates fresh non-retired node id" newOpenFresh
        s!"observed node id {repr newOpenNodeId?}, old change {oldChangeId}, remove {oldRemoveId}, deep {oldDeepId}"
    , checkEq "removed file resolves notFound" Fuse.Mem.ResolveResult.notFound removeResolve
    , checkEq "removed deep resolves notFound" Fuse.Mem.ResolveResult.notFound deepResolve
    , checkEq "no-op refresh report generation" (0 : UInt64) noopOutcome.report.generation
    , checkEq "no-op refresh changed empty" ([] : List (List String)) noopOutcome.report.changed
    , checkEq "no-op refresh removed empty" ([] : List (List String)) noopOutcome.report.removed
    , checkEq "no-op refresh invalidations empty" ([] : List Fuse.Invalidation)
        noopOutcome.invalidations
    , checkEq "no-op snapshot keeps generation 0" (some (0 : UInt64))
        (noopSnap?.map (fun snapshot => snapshot.generation))
    , checkEq "add-only refresh report generation" (1 : UInt64) addOutcome.report.generation
    , checkEq "add-only refresh report changed" ([["dir", "added"]] : List (List String))
        addOutcome.report.changed
    , checkEq "add-only refresh report removed" ([] : List (List String))
        addOutcome.report.removed
    , checkEq "add-only refresh invalidations empty" ([] : List Fuse.Invalidation)
        addOutcome.invalidations
    , checkEq "add-only snapshot generation 1" (some (1 : UInt64))
        (addSnap?.map (fun snapshot => snapshot.generation))
    , checkEq "add-only keeps existing bindings unchanged"
        addBindingsBefore addBindingsAfter
    , checkEq "add-only allocates no binding for added path" (none : Option NodeId)
        (Fuse.Mem.nodeId? addAfter ["dir", "added"])
    ]
  pure { name := "DYNAD1 dynamic state cell refresh", cases }

-- DYNAD2 ---------------------------------------------------------------------------------------

private def dynad2Group : IO CheckGroup := do
  let oldState := initialFixtureState
  let dirId := idOr0 oldState ["dir"]
  let keepId := idOr0 oldState ["dir", "keep"]
  let changeId := idOr0 oldState ["dir", "change"]
  let removeId := idOr0 oldState ["dir", "remove"]
  let subId := idOr0 oldState ["dir", "sub"]
  let deepId := idOr0 oldState ["dir", "sub", "deep"]
  let expected := expectedInvalidationsFrom oldState
  let (indepNewState, indepReport) :=
    Fuse.Mem.refreshSnapshot oldState scopeA changedProvider
  let derived :=
    LeanInFuse.Dynamic.deriveInvalidations oldState indepNewState indepReport
  let (noopNewState, noopReport) :=
    Fuse.Mem.refreshSnapshot oldState scopeA baseProvider
  let noopDerived :=
    LeanInFuse.Dynamic.deriveInvalidations oldState noopNewState noopReport
  let (addNewState, addReport) :=
    Fuse.Mem.refreshSnapshot oldState scopeA addOnlyProvider
  let addDerived :=
    LeanInFuse.Dynamic.deriveInvalidations oldState addNewState addReport
  let changedCell ← freshCellFromState oldState
  let changedOutcome ← LeanInFuse.Dynamic.StateCell.refresh changedCell scopeA changedProvider
  let noopCell ← freshCellFromState oldState
  let noopOutcome ← LeanInFuse.Dynamic.StateCell.refresh noopCell scopeA baseProvider
  let addCell ← freshCellFromState oldState
  let addOutcome ← LeanInFuse.Dynamic.StateCell.refresh addCell scopeA addOnlyProvider
  let cases : List CheckCase :=
    [ checkEq "fixture pre-refresh binding ids" ([2, 3, 4, 5, 6, 7] : List UInt64)
        [dirId, keepId, changeId, removeId, subId, deepId]
    , checkEq "changed refresh derives expected invalidation list"
        expected changedOutcome.invalidations
    , checkEq "direct deriveInvalidations equals state cell outcome"
        changedOutcome.invalidations derived
    , checkEq "direct deriveInvalidations equals expected list" expected derived
    , checkEq "no-op refresh derives empty invalidations"
        ([] : List Fuse.Invalidation) noopOutcome.invalidations
    , checkEq "direct no-op deriveInvalidations empty"
        ([] : List Fuse.Invalidation) noopDerived
    , checkEq "add-only refresh derives empty invalidations"
        ([] : List Fuse.Invalidation) addOutcome.invalidations
    , checkEq "direct add-only deriveInvalidations empty"
        ([] : List Fuse.Invalidation) addDerived
    ]
  pure { name := "DYNAD2 derived kernel invalidations", cases }

-- DYNAD3 ---------------------------------------------------------------------------------------

private def dynad3Group : IO CheckGroup := do
  let cachedState := (Fuse.Mem.openPath (boundStateFor cachedBaseProvider) scopeA credA
    ["dir", "change"]).state
  let cell ← freshCellFromState cachedState
  let snapshot0? ← LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA
  let cacheKeep0 :=
    snapshot0?.bind (fun snapshot => Fuse.Provider.Snapshot.cacheEntry? snapshot ["dir", "keep"])
  let cacheChange0 :=
    snapshot0?.bind (fun snapshot =>
      Fuse.Provider.Snapshot.cacheEntry? snapshot ["dir", "change"])
  let stale5 ← LeanInFuse.Dynamic.StateCell.fillCache cell scopeA 5 ["dir", "keep"] 1
  let snapshot1? ← LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA
  let cacheKeep1 :=
    snapshot1?.bind (fun snapshot => Fuse.Provider.Snapshot.cacheEntry? snapshot ["dir", "keep"])
  let cacheChange1 :=
    snapshot1?.bind (fun snapshot =>
      Fuse.Provider.Snapshot.cacheEntry? snapshot ["dir", "change"])
  let current0 ← LeanInFuse.Dynamic.StateCell.fillCache cell scopeA 0 ["dir", "keep"] 1
  let snapshot2? ← LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA
  let cacheKeep2 :=
    snapshot2?.bind (fun snapshot => Fuse.Provider.Snapshot.cacheEntry? snapshot ["dir", "keep"])
  let expectedKeep : Fuse.Provider.CacheEntry :=
    { scope := scopeA, path := ["dir", "keep"], version := 1, generation := 0 }
  let _refreshOutcome ← LeanInFuse.Dynamic.StateCell.refresh cell scopeA changedProvider
  let snapshot3? ← LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA
  let cacheKeep3 :=
    snapshot3?.bind (fun snapshot => Fuse.Provider.Snapshot.cacheEntry? snapshot ["dir", "keep"])
  let cacheChange3 :=
    snapshot3?.bind (fun snapshot =>
      Fuse.Provider.Snapshot.cacheEntry? snapshot ["dir", "change"])
  let stale0 ← LeanInFuse.Dynamic.StateCell.fillCache cell scopeA 0 ["dir", "keep"] 1
  let snapshot4? ← LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA
  let cacheKeep4 :=
    snapshot4?.bind (fun snapshot => Fuse.Provider.Snapshot.cacheEntry? snapshot ["dir", "keep"])
  let current1 ← LeanInFuse.Dynamic.StateCell.fillCache cell scopeA 1 ["dir", "change"] 2
  let snapshot5? ← LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA
  let cacheChange5 :=
    snapshot5?.bind (fun snapshot =>
      Fuse.Provider.Snapshot.cacheEntry? snapshot ["dir", "change"])
  let expectedChange : Fuse.Provider.CacheEntry :=
    { scope := scopeA, path := ["dir", "change"], version := 2, generation := 1 }
  let snapshotB? ← LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeB
  let scopeBFill ← LeanInFuse.Dynamic.StateCell.fillCache cell scopeB 0 ["dir", "keep"] 1
  let snapshotBAfter? ← LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeB
  let cases : List CheckCase :=
    [ checkEq "stale generation-5 fill rejected" false stale5.accepted
    , checkEq "stale generation-5 fill reports current generation 0" (0 : UInt64)
        stale5.generation
    , checkEq "stale generation-5 fill leaves snapshot cache unchanged" snapshot0? snapshot1?
    , checkEq "stale generation-5 fill leaves keep entry unchanged" cacheKeep0 cacheKeep1
    , checkEq "stale generation-5 fill leaves change entry unchanged" cacheChange0 cacheChange1
    , checkEq "current generation-0 fill accepted" true current0.accepted
    , checkEq "current generation-0 fill reports generation 0" (0 : UInt64)
        current0.generation
    , checkEq "current generation-0 fill records keep entry" (some expectedKeep) cacheKeep2
    , checkEq "refresh advances snapshot generation to 1" (some (1 : UInt64))
        (snapshot3?.map (fun snapshot => snapshot.generation))
    , checkEq "refresh invalidates changed path cache entry" (none : Option Fuse.Provider.CacheEntry)
        cacheChange3
    , checkEq "refresh retains unaffected keep cache entry" (some expectedKeep) cacheKeep3
    , checkEq "stale generation-0 fill after refresh rejected" false stale0.accepted
    , checkEq "stale generation-0 fill reports generation 1" (1 : UInt64) stale0.generation
    , checkEq "stale generation-0 fill leaves snapshot unchanged" snapshot3? snapshot4?
    , checkEq "stale generation-0 fill leaves keep cache entry unchanged" cacheKeep3 cacheKeep4
    , checkEq "current generation-1 fill for changed path accepted" true current1.accepted
    , checkEq "current generation-1 fill reports generation 1" (1 : UInt64) current1.generation
    , checkEq "current generation-1 fill records changed entry" (some expectedChange)
        cacheChange5
    , checkEq "scope B initially has no installed snapshot" (none : Option Fuse.Provider.Snapshot)
        snapshotB?
    , checkEq "scope B fill with no snapshot rejected" false scopeBFill.accepted
    , checkEq "scope B still has no installed snapshot" (none : Option Fuse.Provider.Snapshot)
        snapshotBAfter?
    ]
  pure { name := "DYNAD3 generation-checked cache fills", cases }

-- DYNAD4 ---------------------------------------------------------------------------------------

private structure RecordingSink where
  calls : Std.Mutex (List (List Fuse.Invalidation))
  sink : LeanInFuse.Dynamic.Sink

private def RecordingSink.new : IO RecordingSink := do
  let calls ← Std.Mutex.new ([] : List (List Fuse.Invalidation))
  let sink : LeanInFuse.Dynamic.Sink :=
    { emit := fun invalidations => LeanIn.Task.Async.ofIO do
        calls.atomically do
          set ((← get) ++ [invalidations])
        pure ({ emitted := invalidations.length, suppressed := [] } :
          LeanInFuse.Dynamic.EmissionSummary) }
  pure { calls := calls, sink := sink }

private def RecordingSink.callsList (recording : RecordingSink) :
    IO (List (List Fuse.Invalidation)) :=
  recording.calls.atomically do
    pure (← get)

private def dynad4Program : LeanIn.Task.Async CheckGroup := do
  let mut cases : List CheckCase := []
  -- Single refresh with one blocking worker.
  let cell1 ← LeanIn.Task.Async.ofIO (freshCellFromState initialFixtureState)
  let oldState1 ← LeanIn.Task.Async.ofIO (LeanInFuse.Dynamic.StateCell.state cell1)
  let expected1 := expectedInvalidationsFrom oldState1
  let recording1 ← LeanIn.Task.Async.ofIO RecordingSink.new
  let refresher1 ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.Refresher.new cell1 recording1.sink 1)
  let single ← LeanInFuse.Dynamic.Refresher.refresh refresher1 scopeA changedProvider
  let _ ← LeanIn.Task.Async.ofIO (LeanInFuse.Dynamic.Refresher.close refresher1)
  let calls1 ← LeanIn.Task.Async.ofIO recording1.callsList
  let snap1? ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.snapshotFor? cell1 scopeA)
  match single with
  | .error err =>
      cases := cases ++ [failCase "single refresh succeeds" s!"{repr err}"]
  | .ok outcome =>
      cases := cases ++
        [ checkEq "single refresh report generation" (1 : UInt64)
            outcome.report.generation
        , checkEq "single refresh derives expected invalidations"
            expected1 outcome.invalidations
        , checkEq "single refresh emission count matches derived list length"
            expected1.length outcome.emission.emitted
        , checkEq "single refresh has no suppressions"
            ([] : List LeanInFuse.Dynamic.Suppression) outcome.emission.suppressed
        , checkEq "single refresh sink received exactly one derived emission"
            ([expected1] : List (List Fuse.Invalidation)) calls1
        , checkEq "single refresh final snapshot generation 1" (some (1 : UInt64))
            (snap1?.map (fun snapshot => snapshot.generation))
        ]
  -- Two concurrent refreshes with two blocking workers.
  let cell2 ← LeanIn.Task.Async.ofIO (freshCellFromState initialFixtureState)
  let oldState2 ← LeanIn.Task.Async.ofIO (LeanInFuse.Dynamic.StateCell.state cell2)
  let expected2 := expectedInvalidationsFrom oldState2
  let recording2 ← LeanIn.Task.Async.ofIO RecordingSink.new
  let refresher2 ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.Refresher.new cell2 recording2.sink 2)
  let taskA ← LeanIn.Task.Async.spawn
    (LeanInFuse.Dynamic.Refresher.refresh refresher2 scopeA changedProvider)
  let taskB ← LeanIn.Task.Async.spawn
    (LeanInFuse.Dynamic.Refresher.refresh refresher2 scopeA changedProvider)
  let resultA ← LeanIn.Task.Async.await taskA
  let resultB ← LeanIn.Task.Async.await taskB
  let _ ← LeanIn.Task.Async.ofIO (LeanInFuse.Dynamic.Refresher.close refresher2)
  let calls2 ← LeanIn.Task.Async.ofIO recording2.callsList
  let snap2? ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.snapshotFor? cell2 scopeA)
  match resultA, resultB with
  | .error err, _ =>
      cases := cases ++ [failCase "concurrent refreshes both succeed"
        s!"first task failed with {repr err}"]
  | _, .error err =>
      cases := cases ++ [failCase "concurrent refreshes both succeed"
        s!"second task failed with {repr err}"]
  | .ok outA, .ok outB =>
      let empty : List Fuse.Invalidation := []
      let bothGenerations :=
        outA.report.generation == 1 && outB.report.generation == 1
      let partition :=
        (outA.invalidations == expected2 && outB.invalidations == empty) ||
        (outA.invalidations == empty && outB.invalidations == expected2)
      let emissionsOk :=
        outA.emission.emitted == outA.invalidations.length &&
        outB.emission.emitted == outB.invalidations.length &&
        outA.emission.suppressed == [] &&
        outB.emission.suppressed == []
      let sinkCallsOk :=
        calls2.length == 2 &&
        (calls2.filter (fun call => call == expected2)).length == 1 &&
        (calls2.filter (fun call => call == empty)).length == 1
      cases := cases ++
        [ checkCond "concurrent refreshes both report generation 1" bothGenerations
            s!"A generation {outA.report.generation}, B generation {outB.report.generation}"
        , checkCond "concurrent outcomes partition expected non-empty and empty invalidations"
            partition
            s!"A {repr outA.invalidations}, B {repr outB.invalidations}"
        , checkCond "concurrent emissions match derived lengths and have no suppressions"
            emissionsOk
            s!"A emission {repr outA.emission}, B emission {repr outB.emission}"
        , checkCond "concurrent sink recorded expected list once and empty once"
            sinkCallsOk s!"recorded calls {repr calls2}"
        , checkEq "concurrent final snapshot generation 1" (some (1 : UInt64))
            (snap2?.map (fun snapshot => snapshot.generation))
        ]
  pure { name := "DYNAD4 blocking-pool refresher", cases }

-- Main -----------------------------------------------------------------------------------------

def main : IO UInt32 := do
  let g1 ← dynad1Group
  let g2 ← dynad2Group
  let g3 ← dynad3Group
  let g4 ← try
      let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
      let (_, group) ← LeanIn.Runtime.runCarriersWait executor 3 dynad4Program
      pure group
    catch err =>
      pure { name := "DYNAD4 blocking-pool refresher",
             cases := [failCase "DYNAD4 runtime program completes" (toString err)] }
  let ok ← runGroups [g1, g2, g3, g4]
  pure (if ok then 0 else 1)

end Slice1ContractCheck

def main : IO UInt32 := Slice1ContractCheck.main
