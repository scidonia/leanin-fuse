import Std
import LeanIn
import Fuse
import Fuse.Op
import Fuse.Wire
import Fuse.Session
import Fuse.Provider
import Fuse.Mem
import LeanInFuse
import LeanInFuse.Dynamic
import LeanInFuseDevice

/-!
# `leanin-fuse-dynamic-slice3-contract-check`

Independent deterministic behavior contract executable for slice 3 of the dynamic adapter work:
end-to-end refresh through the adapter and pump via `Refresher`/`StateCell`/`toSink`, concurrent
listing atomicity, and shutdown during an in-flight refresh. Groups DYNAD8, DYNAD9, DYNPUMP5, and
DYNPUMP6 exercise only the public package APIs.

The executable uses no clock, sleep, timeout, network, mount, or external process. Each scenario
group prints `ok <group> (<n> cases)` or `FAIL` details and the process exits nonzero on any
failure.
-/

namespace Slice3ContractCheck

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

private def describeBytes (b : ByteArray) : String :=
  s!"{repr (b.data.toList.map (fun x => x.toNat))}"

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

-- Deterministic common fixture ----------------------------------------------------------------

private def scopeA : Fuse.Provider.UserScope := { uid := 1000, gid := 2000 }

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
private def keepV1 : Fuse.Provider.Entry := virtualEntry ["dir", "keep"] 1 [1, 2, 3] 12 4
private def changeV1 : Fuse.Provider.Entry :=
  virtualEntry ["dir", "change"] 1 [10, 11, 12] 13 5
private def removeV1 : Fuse.Provider.Entry :=
  virtualEntry ["dir", "remove"] 1 [20, 21, 22] 14 6
private def deepV1 : Fuse.Provider.Entry :=
  virtualEntry ["dir", "sub", "deep"] 1 [30] 15 7
private def changeV2 : Fuse.Provider.Entry :=
  virtualEntry ["dir", "change"] 2 [40, 41, 42, 43] 13 8
private def addedV1 : Fuse.Provider.Entry := virtualEntry ["dir", "added"] 1 [50, 51] 16 9

private def baseProvider : Fuse.Provider.State :=
  providerOf [rootEntry, dirEntryRoot, subEntryRoot, keepV1, changeV1, removeV1, deepV1]

private def changedProvider : Fuse.Provider.State :=
  providerOf [rootEntry, dirEntryRoot, subEntryRoot, keepV1, changeV2, addedV1]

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

private def initialCellState : Fuse.Mem.State := fixtureOpen.state

private def bytesChangeV1 : ByteArray := bytesOf [10, 11, 12]

private def bytesChangeV2 : ByteArray := bytesOf [40, 41, 42, 43]

private def insertPair (item : UInt64 × String) :
    List (UInt64 × String) → List (UInt64 × String)
  | [] => [item]
  | other :: rest =>
    let before :=
      if item.1 < other.1 then true
      else if other.1 < item.1 then false
      else match String.compare item.2 other.2 with
        | .lt => true
        | _ => false
    if before then item :: other :: rest else other :: insertPair item rest

private def sortPairs (items : List (UInt64 × String)) : List (UInt64 × String) :=
  items.foldl (fun acc item => insertPair item acc) []

private def insertId (id : UInt64) : List UInt64 → List UInt64
  | [] => [id]
  | existing :: rest =>
    if id == existing then existing :: rest
    else if id < existing then id :: existing :: rest
    else existing :: insertId id rest

private def sortIds (ids : List UInt64) : List UInt64 :=
  ids.foldl (fun acc id => insertId id acc) []

private def idOr0 (state : Fuse.Mem.State) (path : List String) : UInt64 :=
  match Fuse.Mem.nodeId? state path with
  | some id => id
  | none => 0

/-- Derive the expected invalidation list from the pre-refresh fixture bindings, entries sorted by
parent id then name and inodes ascending, entries before inodes. -/
private def expectedInvalidationsFrom (oldState : Fuse.Mem.State) : List Fuse.Invalidation :=
  let dirId := idOr0 oldState ["dir"]
  let subId := idOr0 oldState ["dir", "sub"]
  let changeId := idOr0 oldState ["dir", "change"]
  let removeId := idOr0 oldState ["dir", "remove"]
  let deepId := idOr0 oldState ["dir", "sub", "deep"]
  let entries := sortPairs [(dirId, "change"), (dirId, "remove"), (subId, "deep")]
  let entryInvalidations :=
    entries.map (fun pair => Fuse.Invalidation.entry pair.1 pair.2.toUTF8)
  let inodeIds := sortIds [dirId, changeId, removeId, subId, deepId]
  let inodeInvalidations := inodeIds.map (fun id => Fuse.Invalidation.inode id 0 0)
  entryInvalidations ++ inodeInvalidations

private def literalExpectedInvalidations : List Fuse.Invalidation :=
  [ Fuse.Invalidation.entry 2 "change".toUTF8
  , Fuse.Invalidation.entry 2 "remove".toUTF8
  , Fuse.Invalidation.entry 6 "deep".toUTF8
  , Fuse.Invalidation.inode 2 0 0
  , Fuse.Invalidation.inode 4 0 0
  , Fuse.Invalidation.inode 5 0 0
  , Fuse.Invalidation.inode 6 0 0
  , Fuse.Invalidation.inode 7 0 0 ]

private def fixtureIdsPinned (state : Fuse.Mem.State) : Bool :=
  idOr0 state ["dir"] == 2 && idOr0 state ["dir", "keep"] == 3 &&
    idOr0 state ["dir", "change"] == 4 && idOr0 state ["dir", "remove"] == 5 &&
    idOr0 state ["dir", "sub"] == 6 && idOr0 state ["dir", "sub", "deep"] == 7

private def expectedInvalidations : List Fuse.Invalidation :=
  expectedInvalidationsFrom initialCellState

-- Request and frame helpers ---------------------------------------------------------------------

private def mkRequest (unique nodeid : UInt64) (body : Fuse.RequestBody) : Fuse.Request :=
  { header :=
      { len := 0, opcode := 0, unique := unique, nodeid := nodeid
        uid := 1000, gid := 2000, pid := 0, totalExtlen := 0, padding := 0 }
    body := body }

private def initFrame (unique : UInt64) (minor : UInt32) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0
    (.init { major := 7, minor := minor, maxReadahead := 262144, flags := 0, flags2 := 0 }))

private def readFrame (unique fh off : UInt64) (size : UInt32) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0
    (.read { fh := fh, offset := off, size := size, readFlags := 0, lockOwner := 0,
             flags := 0, padding := 0 }))

private def lookupFrame (unique nodeid : UInt64) (name : String) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique nodeid (.lookup name.toUTF8))

private def opendirFrame (unique nodeid : UInt64) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique nodeid (.opendir { flags := 0, openFlags := 0 }))

private def readdirFrame (unique fh off : UInt64) (size : UInt32) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique fh
    (.readdir { fh := fh, offset := off, size := size, readFlags := 0, lockOwner := 0,
                flags := 0, padding := 0 }))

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

private def replyOk (frame : ByteArray) (unique : UInt64) : Bool :=
  match headerOf? frame with
  | some header =>
    header.error == 0 && header.unique == unique && header.len.toNat == frame.size
  | none => false

private def notificationFrames (frames : List ByteArray) : List ByteArray :=
  frames.filter (fun frame => uniqueOfFrame frame == some (0 : UInt64))

private def decodeNotificationFrame? (frame : ByteArray) : Option Fuse.Invalidation :=
  match headerOf? frame with
  | some header =>
    let notificationCode :=
      header.error == Int32.ofUInt32 Fuse.notifyInvalInode ||
        header.error == Int32.ofUInt32 Fuse.notifyInvalEntry
    if header.unique == 0 && header.len.toNat == frame.size && notificationCode then
      match Fuse.decodeNotification frame with
      | .ok invalidation => some invalidation
      | .error _ => none
    else
      none
  | none => none

private def notificationValues (frames : List ByteArray) : List Fuse.Invalidation :=
  (notificationFrames frames).filterMap decodeNotificationFrame?

private def decodeDataFrame? (frame : ByteArray) : Option ByteArray :=
  match headerOf? frame with
  | some header =>
    if header.error == 0 && header.len.toNat == frame.size then
      some (frame.extract Fuse.outHeaderSize frame.size)
    else
      none
  | none => none

private def decodeEntryFrame? (frame : ByteArray) : Option Fuse.EntryOut :=
  match headerOf? frame with
  | some header =>
    if header.error == 0 && header.len.toNat == frame.size then
      match Fuse.decodeEntryOut (frame.extract Fuse.outHeaderSize frame.size) with
      | .ok entry => some entry
      | .error _ => none
    else
      none
  | none => none

private partial def direntNamesFrom (payload : ByteArray) (off : Nat)
    (acc : List String) : Option (List String) :=
  if off >= payload.size then
    some acc.reverse
  else
    match Fuse.decodeDirent payload off with
    | .error _ => none
    | .ok (dirent, consumed) =>
      match String.fromUTF8? dirent.name with
      | none => none
      | some name =>
        if consumed == 0 then none
        else direntNamesFrom payload (off + consumed) (name :: acc)

private def decodeDirentFrame? (frame : ByteArray) : Option (List String) :=
  match headerOf? frame with
  | some header =>
    if header.error == 0 && header.len.toNat == frame.size then
      direntNamesFrom (frame.extract Fuse.outHeaderSize frame.size) 0 []
    else
      none
  | none => none

private def describeFrame (frame : ByteArray) : String :=
  match headerOf? frame with
  | some header =>
    s!"len={header.len.toNat} error={header.error} unique={header.unique} size={frame.size}"
  | none => s!"decode-failed size={frame.size}"

private def describeFrames (frames : List ByteArray) : String :=
  "[" ++ String.intercalate "; " (frames.map describeFrame) ++ "]"

private def suppressionUnavailable (invs : List Fuse.Invalidation) :
    List LeanInFuse.Dynamic.Suppression :=
  invs.map fun invalidation =>
    { invalidation := invalidation
      reason := LeanInFuse.Dynamic.SuppressionReason.unavailable }

-- Deterministic runtime and rendezvous helpers ------------------------------------------------

private def newJoinUnit : IO (LeanIn.Task.Join Unit) :=
  (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))

private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx k⟩

private def blockOnJoin (j : LeanIn.Task.Join Unit) : IO Unit := do
  let flag ← Std.Mutex.new (false : Bool)
  let cv ← Std.Condvar.new
  let cancel ← LeanIn.Task.Cancel.new
  let ctx := LeanIn.Task.Ctx.unbound cancel
    (fun (_ : LeanIn.Task.Item) => (pure () : BaseIO Unit))
  LeanIn.Task.Join.onReady j ctx (fun () _ => do
    flag.atomically do set true
    cv.notifyAll)
  let _ ← flag.atomicallyOnce cv
    (pred := do return (← get))
    (k := do return ())

private def resolveOn (j : LeanIn.Task.Join Unit)
    (push : LeanIn.Task.Item → BaseIO Unit) : IO Unit := do
  let _ ← LeanIn.Task.Join.resolveFirst? j push ()
  pure ()

private def sharedSpawnRoute {α : Type}
    (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (a : LeanIn.Task.Async α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => a.step k { ctx with resume := sharedRoute }⟩

private def withCarriers {α : Type}
    (action : (LeanIn.Task.Item → BaseIO Unit) → LeanIn.Task.Async α) :
    IO (Except String α) := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 8
  let sharedRoute := LeanIn.Runtime.sharedPush e
  try
    let (_, result) ← LeanIn.Runtime.runCarriersWait e 8 (action sharedRoute)
    pure (.ok result)
  catch err => pure (.error (toString err))

private def withAdapterCarriers {α : Type}
    (action : (LeanIn.Sched.Executor LeanIn.Task.Item 256) →
      (LeanIn.Task.Item → BaseIO Unit) → LeanIn.Task.Async α) :
    IO (Except String α) := do
  let adapterExec ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 8
  let carriers ← LeanIn.Runtime.startCarriers adapterExec 8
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
          blockOnJoin gate
          base.readMessage
      writeReady := base.writeReady
      writeReply := base.writeReply
      close := base.close }

private def memHandle (mutex : Std.Mutex Fuse.Mem.State) (request : Fuse.Request) :
    IO (Except Fuse.Errno Fuse.Reply) :=
  mutex.atomically do
    let current ← get
    let (next, result) := Fuse.Mem.handleRequest current request
    set next
    pure result

private def makeCell (state : Fuse.Mem.State) :
    IO (LeanInFuse.Dynamic.StateCell × Std.Mutex Fuse.Mem.State) := do
  let mutex ← Std.Mutex.new state
  pure (LeanInFuse.Dynamic.StateCell.ofMutex mutex, mutex)

private def makeCellOnly (state : Fuse.Mem.State) :
    IO LeanInFuse.Dynamic.StateCell := do
  let mutex ← Std.Mutex.new state
  pure (LeanInFuse.Dynamic.StateCell.ofMutex mutex)

private def adapterOk : Except LeanInFuse.Adapter.Error Unit → Bool
  | .ok () => true
  | .error _ => false

private def pumpOk : Except LeanInFuseDevice.Pump.Error Unit → Bool
  | .ok () => true
  | .error _ => false

private def expectedLookupAttr (freshId : UInt64) : Fuse.Attr :=
  { ino := freshId
    size := 4
    blocks := 0
    atime := 0
    mtime := 8
    ctime := 0
    atimensec := 0
    mtimensec := 0
    ctimensec := 0
    mode := 0x81a4
    nlink := 1
    uid := 1000
    gid := 2000
    rdev := 0
    blksize := 4096
    flags := 0 }

-- DYNAD8 ---------------------------------------------------------------------------------------

private def dynad8Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x7001
  let u1 : UInt64 := 0x7002
  let u2 : UInt64 := 0x7003
  let u3 : UInt64 := 0x7004
  let (cell, memMutex) ← LeanIn.Task.Async.ofIO (makeCell initialCellState)
  let fake ← LeanIn.Task.Async.ofIO
    (LeanInFuse.FakeDevice.new
      [initFrame u0 50, readFrame u1 fixtureFh 0 64, readFrame u2 fixtureFh 0 64,
        lookupFrame u3 2 "change"])
  let readGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let firstReadHandled ← LeanIn.Task.Async.ofIO newJoinUnit
  let handler : LeanInFuse.Adapter.Handler :=
    { handle := fun request _ => do
        let result ← memHandle memMutex request
        if request.header.unique == u1 then
          resolveOn firstReadHandled sharedRoute
        pure result }
  let device ← LeanIn.Task.Async.ofIO (gatedDevice fake 2 readGate)
  let adapter ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Adapter.new { maxInFlight := 16, maxQueuedReplies := 16 } device handler)
  let refresher ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.Refresher.new cell (LeanInFuse.Adapter.toSink adapter) 1)
  let adapterTask ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute adapter.runAsync)
  let _ ← awaitJoin firstReadHandled
  let fillKeep0 ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.fillCache cell scopeA 0 ["dir", "keep"] 1)
  let fillChange0 ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.fillCache cell scopeA 0 ["dir", "change"] 1)
  let refreshResult ← LeanInFuse.Dynamic.Refresher.refresh refresher scopeA changedProvider
  let snapRefresh? ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA)
  let staleFill ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.fillCache cell scopeA 0 ["dir", "change"] 2)
  let snapStale? ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA)
  let currentFill ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.fillCache cell scopeA 1 ["dir", "change"] 2)
  let snapFilled? ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA)
  let _ ← LeanIn.Task.Async.ofIO (resolveOn readGate sharedRoute)
  let runResult ← LeanIn.Task.Async.await adapterTask
  let fakeSnap ← LeanIn.Task.Async.ofIO fake.snapshot
  let stateAfter ← LeanIn.Task.Async.ofIO (LeanInFuse.Dynamic.StateCell.state cell)
  LeanIn.Task.Async.ofIO (LeanInFuse.Dynamic.Refresher.close refresher)
  let frames := fakeSnap.replies
  let notifFrames := notificationFrames frames
  let notifValues := notificationValues frames
  let read1 := (frameWithUnique? frames u1).bind decodeDataFrame?
  let read2 := (frameWithUnique? frames u2).bind decodeDataFrame?
  let lookupReply? := (frameWithUnique? frames u3).bind decodeEntryFrame?
  let oldChangedId := idOr0 initialCellState ["dir", "change"]
  let oldRemoveId := idOr0 initialCellState ["dir", "remove"]
  let oldDeepId := idOr0 initialCellState ["dir", "sub", "deep"]
  let cacheKeep? := snapRefresh?.bind fun snap =>
    Fuse.Provider.Snapshot.cacheEntry? snap ["dir", "keep"]
  let cacheChange? := snapRefresh?.bind fun snap =>
    Fuse.Provider.Snapshot.cacheEntry? snap ["dir", "change"]
  let cacheFilled? := snapFilled?.bind fun snap =>
    Fuse.Provider.Snapshot.cacheEntry? snap ["dir", "change"]
  let expectedKeep : Fuse.Provider.CacheEntry :=
    { scope := scopeA, path := ["dir", "keep"], version := 1, generation := 0 }
  let expectedFilled : Fuse.Provider.CacheEntry :=
    { scope := scopeA, path := ["dir", "change"], version := 2, generation := 1 }
  let summaryCases :=
    match refreshResult with
    | .error err =>
      [ failCase "adapter refresh succeeds" s!"observed error {repr err}" ]
    | .ok outcome =>
      [ checkEq "adapter refresh report generation" (1 : UInt64) outcome.report.generation
      , checkEq "adapter refresh report changed"
          ([["dir", "added"], ["dir", "change"]] : List (List String)) outcome.report.changed
      , checkEq "adapter refresh report removed"
          ([["dir", "remove"], ["dir", "sub", "deep"]] : List (List String))
          outcome.report.removed
      , checkEq "adapter refresh derives expected invalidations"
          expectedInvalidations outcome.invalidations
      , checkEq "adapter refresh invalidations match pinned fixture list"
          literalExpectedInvalidations outcome.invalidations
      , checkEq "adapter refresh sink emits every derived frame"
          expectedInvalidations.length outcome.emission.emitted
      , checkEq "adapter refresh sink has no suppressions"
          ([] : List LeanInFuse.Dynamic.Suppression) outcome.emission.suppressed
      ]
  let freshNodeId? := lookupReply?.map (fun entry => entry.nodeid)
  let freshDistinct :=
    match freshNodeId? with
    | some freshId =>
      freshId != oldChangedId && freshId != oldRemoveId && freshId != oldDeepId &&
        !Fuse.Mem.isRetiredNodeId stateAfter freshId
    | none => false
  let freshBound :=
    match freshNodeId? with
    | some freshId => Fuse.Mem.nodeId? stateAfter ["dir", "change"] == some freshId
    | none => false
  let lookupPreserved :=
    match lookupReply? with
    | some entry =>
      entry.generation == 0 && entry.entryValid == 0 && entry.attrValid == 0 &&
        entry.entryValidNsec == 0 && entry.attrValidNsec == 0 &&
        entry.attr == expectedLookupAttr entry.nodeid &&
        (entry.nodeid != oldChangedId) &&
        Fuse.Mem.isRetiredNodeId stateAfter oldChangedId &&
        freshBound
    | none => false
  pure
    (summaryCases ++
      [ checkEq "fixture binding ids pinned" true (fixtureIdsPinned initialCellState)
      , checkEq "adapter generation-0 cache fills accepted"
          true (fillKeep0.accepted && fillKeep0.generation == 0 &&
            fillChange0.accepted && fillChange0.generation == 0)
      , checkEq "adapter refresh snapshot generation 1" (some (1 : UInt64))
          (snapRefresh?.map (fun snapshot => snapshot.generation))
      , checkEq "adapter refresh retains keep generation-0 cache entry" (some expectedKeep)
          cacheKeep?
      , checkEq "adapter refresh drops changed path cache entry"
          (none : Option Fuse.Provider.CacheEntry) cacheChange?
      , checkEq "adapter stale generation-0 fill rejected with current generation 1"
          true (!staleFill.accepted && staleFill.generation == 1)
      , checkEq "adapter stale fill leaves snapshot unchanged" snapRefresh? snapStale?
      , checkEq "adapter current generation-1 fill accepted"
          true (currentFill.accepted && currentFill.generation == 1)
      , checkEq "adapter current fill records expected cache entry" (some expectedFilled)
          cacheFilled?
      , checkEq "adapter run completes ok" true (adapterOk runResult)
      , checkCond "all adapter written frames are complete" (framesComplete frames)
          s!"observed frames {describeFrames frames}"
      , checkEq "adapter notification frames decode to derived list in exact order"
          expectedInvalidations notifValues
      , checkCond "every adapter unique-0 frame is a complete notification"
          (notifFrames.length == notifValues.length &&
            notifFrames.length == expectedInvalidations.length)
          s!"notification frames {describeFrames notifFrames}"
      , checkCond "adapter read before refresh returns pinned v1 bytes"
          (read1 == some bytesChangeV1)
          s!"observed read bytes {repr (read1.map describeBytes)}"
      , checkCond "adapter read after refresh returns pinned v1 bytes"
          (read2 == some bytesChangeV1)
          s!"observed read bytes {repr (read2.map describeBytes)}"
      , checkCond "adapter lookup binds fresh non-retired node id distinct from retired ids"
          freshDistinct
          s!"observed fresh node id {repr freshNodeId?}, old change {oldChangedId}, remove {oldRemoveId}, deep {oldDeepId}"
      , checkCond "adapter lookup reply has v2 size, zero validity, preserved identity/attr"
          lookupPreserved
          s!"observed lookup reply {repr lookupReply?}"
      , checkEq "adapter live state retires old changed node id" true
          (Fuse.Mem.isRetiredNodeId stateAfter oldChangedId)
      , checkEq "adapter live state binds fresh changed node id" true freshBound
      , checkEq "adapter closes device exactly once after all queued frames"
          true (fakeSnap.closes == 1 && fakeSnap.closed && fakeSnap.writes == frames.length)
      ])

private def dynad8Group : IO CheckGroup := do
  match ← withCarriers dynad8Program with
  | .ok cases =>
    pure { name := "DYNAD8 Adapter end-to-end refresh through Refresher and toSink", cases }
  | .error detail =>
    pure { name := "DYNAD8 Adapter end-to-end refresh through Refresher and toSink"
           cases := [failCase "DYNAD8 adapter program completes" detail] }

-- DYNAD9 ---------------------------------------------------------------------------------------

private def dynad9Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x7101
  let u1 : UInt64 := 0x7102
  let u2 : UInt64 := 0x7103
  let u3 : UInt64 := 0x7104
  let u4 : UInt64 := 0x7105
  let u5 : UInt64 := 0x7106
  let dirId := idOr0 initialBoundState ["dir"]
  let openRequest := mkRequest 0x7100 dirId (.opendir { flags := 0, openFlags := 0 })
  let (opendirState, opendirReply) := Fuse.Mem.handleRequest initialBoundState openRequest
  let dirFh : UInt64 :=
    match opendirReply with
    | .ok (.open out) => out.fh
    | _ => 0
  let (cell, memMutex) ← LeanIn.Task.Async.ofIO (makeCell opendirState)
  let fake ← LeanIn.Task.Async.ofIO
    (LeanInFuse.FakeDevice.new
      [initFrame u0 50, readdirFrame u1 dirFh 0 4096, readdirFrame u2 dirFh 0 4096,
        readdirFrame u3 dirFh 0 4096])
  let readGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let allEntered ← LeanIn.Task.Async.ofIO newJoinUnit
  let firstGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let firstDone ← LeanIn.Task.Async.ofIO newJoinUnit
  let restGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let restDone ← LeanIn.Task.Async.ofIO newJoinUnit
  let enteredCount ← LeanIn.Task.Async.ofIO (IO.mkRef (0 : Nat))
  let restCount ← LeanIn.Task.Async.ofIO (IO.mkRef (0 : Nat))
  let handler : LeanInFuse.Adapter.Handler :=
    { handle := fun request _ => do
        let unique := request.header.unique
        if unique == u1 then
          let n ← enteredCount.modifyGet fun n => (n, n + 1)
          if n + 1 == 3 then
            resolveOn allEntered sharedRoute
          blockOnJoin firstGate
          let result ← memHandle memMutex request
          resolveOn firstDone sharedRoute
          pure result
        else if unique == u2 || unique == u3 then
          let n ← enteredCount.modifyGet fun n => (n, n + 1)
          if n + 1 == 3 then
            resolveOn allEntered sharedRoute
          blockOnJoin restGate
          let result ← memHandle memMutex request
          let done ← restCount.modifyGet fun k => (k + 1, k + 1)
          if done == 2 then
            resolveOn restDone sharedRoute
          pure result
        else
          memHandle memMutex request }
  let device ← LeanIn.Task.Async.ofIO (gatedDevice fake 4 readGate)
  let adapter ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Adapter.new { maxInFlight := 3, maxQueuedReplies := 16 } device handler)
  let refresher ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.Refresher.new cell (LeanInFuse.Adapter.toSink adapter) 1)
  let adapterTask ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute adapter.runAsync)
  let _ ← awaitJoin allEntered
  let midSnapshot ← LeanIn.Task.Async.ofIO (LeanInFuse.Adapter.snapshot adapter)
  let _ ← LeanIn.Task.Async.ofIO (resolveOn firstGate sharedRoute)
  let _ ← awaitJoin firstDone
  let refreshResult ← LeanInFuse.Dynamic.Refresher.refresh refresher scopeA changedProvider
  let _ ← LeanIn.Task.Async.ofIO (resolveOn restGate sharedRoute)
  let _ ← awaitJoin restDone
  let _ ← LeanIn.Task.Async.ofIO (resolveOn readGate sharedRoute)
  let runResult ← LeanIn.Task.Async.await adapterTask
  let finalSnapshot ← LeanIn.Task.Async.ofIO (LeanInFuse.Adapter.snapshot adapter)
  let snapAfter? ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA)
  let fakeSnap ← LeanIn.Task.Async.ofIO fake.snapshot
  let liveState ← LeanIn.Task.Async.ofIO (LeanInFuse.Dynamic.StateCell.state cell)
  LeanIn.Task.Async.ofIO (LeanInFuse.Dynamic.Refresher.close refresher)
  let freshOpenRequest :=
    mkRequest u4 dirId (.opendir { flags := 0, openFlags := 0 })
  let (freshOpened, freshOpenRes) := Fuse.Mem.handleRequest liveState freshOpenRequest
  let freshFh : UInt64 :=
    match freshOpenRes with
    | .ok (.open out) => out.fh
    | _ => 0
  let freshReadRequest :=
    mkRequest u5 0
      (.readdir { fh := freshFh, offset := 0, size := 4096, readFlags := 0, lockOwner := 0,
                  flags := 0, padding := 0 })
  let (_, freshReadRes) := Fuse.Mem.handleRequest freshOpened freshReadRequest
  let frames := fakeSnap.replies
  let oldListing : List String := [".metadata.json", "change", "keep", "remove", "sub"]
  let newListing : List String := [".metadata.json", "added", "change", "keep", "sub"]
  let sameHandleListings :=
    [u1, u2, u3].map fun unique =>
      (frameWithUnique? frames unique).bind decodeDirentFrame?
  let oldCount :=
    (sameHandleListings.filter (fun item => item == some oldListing)).length
  let newCount :=
    (sameHandleListings.filter (fun item => item == some newListing)).length
  let sameHandleAllOld :=
    sameHandleListings.all fun item => item == some oldListing
  let freshListing :=
    match freshReadRes with
    | .ok (.directory entries) =>
      some (entries.map fun dirent =>
        match String.fromUTF8? dirent.name with
        | some name => name
        | none => "")
    | _ => none
  let freshOpenOk :=
    match freshOpenRes with
    | .ok (.open out) => out.fh != 0 && out.fh != dirFh
    | _ => false
  let repliesOk :=
    [u1, u2, u3].all fun unique =>
      match frameWithUnique? frames unique with
      | some frame => replyOk frame unique
      | none => false
  let notifValues := notificationValues frames
  let notifFrames := notificationFrames frames
  let summaryCases :=
    match refreshResult with
    | .error err =>
      [ failCase "concurrent refresh succeeds" s!"observed error {repr err}" ]
    | .ok outcome =>
      [ checkEq "concurrent refresh report generation" (1 : UInt64)
          outcome.report.generation
      , checkEq "concurrent refresh derives expected invalidations"
          expectedInvalidations outcome.invalidations
      , checkEq "concurrent refresh sink emits every derived frame"
          expectedInvalidations.length outcome.emission.emitted
      , checkEq "concurrent refresh sink has no suppressions"
          ([] : List LeanInFuse.Dynamic.Suppression) outcome.emission.suppressed
      ]
  pure
    (summaryCases ++
      [ checkEq "fixture binding ids pinned" true (fixtureIdsPinned initialBoundState)
      , checkEq "all three READDIR requests admitted at the configured bound"
          true (midSnapshot.inFlight == 3)
      , checkEq "pending uniques are exactly the three gated READDIR requests"
          ([u1, u2, u3] : List UInt64) midSnapshot.pendingUniques
      , checkCond "every adapter reply is a complete success frame for its unique"
          repliesOk s!"observed frames {describeFrames frames}"
      , checkCond "all same-handle post-refresh READDIRs return the pinned old listing"
          sameHandleAllOld s!"observed same-handle listings {repr sameHandleListings}"
      , checkEq "same-handle old listing count is 3" (3 : Nat) oldCount
      , checkEq "same-handle new listing count is 0" (0 : Nat) newCount
      , checkCond "fresh OPENDIR after refresh succeeds with a fresh directory handle"
          freshOpenOk s!"observed fresh open reply {repr freshOpenRes}, old fh {dirFh}"
      , checkEq "fresh OPENDIR then READDIR returns the exact complete new listing"
          (some newListing) freshListing
      , checkEq "adapter notification frames decode to derived list in exact order"
          expectedInvalidations notifValues
      , checkCond "every adapter unique-0 frame is a complete notification"
          (notifFrames.length == notifValues.length &&
            notifFrames.length == expectedInvalidations.length)
          s!"notification frames {describeFrames notifFrames}"
      , checkEq "live snapshot generation is 1" (some (1 : UInt64))
          (snapAfter?.map (fun snapshot => snapshot.generation))
      , checkEq "adapter run completes ok" true (adapterOk runResult)
      , checkEq "adapter final in-flight, pending, and queued state is empty"
          ({ inFlight := 0, queuedReplies := 0, pendingUniques := [] } :
            LeanInFuse.Adapter.Snapshot)
          ({ inFlight := finalSnapshot.inFlight
             queuedReplies := finalSnapshot.queuedReplies
             pendingUniques := finalSnapshot.pendingUniques } :
            LeanInFuse.Adapter.Snapshot)
      ])

private def dynad9Group : IO CheckGroup := do
  match ← withCarriers dynad9Program with
  | .ok cases =>
    pure { name := "DYNAD9 Adapter concurrent listings during refresh", cases }
  | .error detail =>
    pure { name := "DYNAD9 Adapter concurrent listings during refresh"
           cases := [failCase "DYNAD9 adapter program completes" detail] }

-- DYNPUMP5 -------------------------------------------------------------------------------------

private def dynpump5Program (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x7201
  let u1 : UInt64 := 0x7202
  let u2 : UInt64 := 0x7203
  let u3 : UInt64 := 0x7204
  let fuseS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let stopS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let (baseHandler, memMutex) ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.newMemHandler initialCellState)
  let cell := LeanInFuse.Dynamic.StateCell.ofMutex memMutex
  let readBeforeDone ← LeanIn.Task.Async.ofIO newJoinUnit
  let lookupDone ← LeanIn.Task.Async.ofIO newJoinUnit
  let handler : LeanInFuseDevice.Pump.Handler :=
    { handle := fun request context => do
        let result ← baseHandler.handle request context
        if request.header.unique == u1 then
          resolveOn readBeforeDone sharedRoute
        if request.header.unique == u3 then
          resolveOn lookupDone sharedRoute
        pure result
      forget := baseHandler.forget }
  let captured ← LeanIn.Task.Async.ofIO (IO.mkRef (none : Option LeanInFuseDevice.Pump))
  let hooks : LeanInFuseDevice.Pump.Hooks :=
    { onPump := fun pump => captured.set (some pump) }
  let pump ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new { maxInFlight := 16, maxQueuedReplies := 16 }
      fuseS.source stopS.source handler hooks)
  let refresher ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.Refresher.new cell (LeanInFuseDevice.Pump.toSink pump) 1)
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (initFrame u0 50))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (readFrame u1 fixtureFh 0 64))
  LeanIn.Task.Async.ofIO fuseS.signalReadable
  let pumpTask ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute pump.runAsync)
  let _ ← awaitJoin readBeforeDone
  let fillKeep0 ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.fillCache cell scopeA 0 ["dir", "keep"] 1)
  let fillChange0 ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.fillCache cell scopeA 0 ["dir", "change"] 1)
  let refreshResult ← LeanInFuse.Dynamic.Refresher.refresh refresher scopeA changedProvider
  let snapRefresh? ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA)
  let staleFill ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.fillCache cell scopeA 0 ["dir", "change"] 2)
  let snapStale? ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA)
  let currentFill ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.fillCache cell scopeA 1 ["dir", "change"] 2)
  let snapFilled? ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA)
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (readFrame u2 fixtureFh 0 64))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (lookupFrame u3 2 "change"))
  let _ ← fuseS.awaitReadPending
  let _ ← awaitJoin lookupDone
  LeanIn.Task.Async.ofIO stopS.signalReadable
  let _ ← LeanIn.Task.Async.ofIO fuseS.pushEof
  let pumpResult ← LeanIn.Task.Async.await pumpTask
  let fuseSnap ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let stopSnap ← LeanIn.Task.Async.ofIO stopS.snapshot
  let stateAfter ← LeanIn.Task.Async.ofIO (LeanInFuse.Dynamic.StateCell.state cell)
  let capturedPump ← LeanIn.Task.Async.ofIO captured.get
  LeanIn.Task.Async.ofIO (LeanInFuse.Dynamic.Refresher.close refresher)
  let frames := fuseSnap.writes
  let notifFrames := notificationFrames frames
  let notifValues := notificationValues frames
  let read1 := (frameWithUnique? frames u1).bind decodeDataFrame?
  let read2 := (frameWithUnique? frames u2).bind decodeDataFrame?
  let read3 := (frameWithUnique? frames u3).bind decodeEntryFrame?
  let lookupReply? := read3
  let oldChangedId := idOr0 initialCellState ["dir", "change"]
  let oldRemoveId := idOr0 initialCellState ["dir", "remove"]
  let oldDeepId := idOr0 initialCellState ["dir", "sub", "deep"]
  let cacheKeep? := snapRefresh?.bind fun snap =>
    Fuse.Provider.Snapshot.cacheEntry? snap ["dir", "keep"]
  let cacheChange? := snapRefresh?.bind fun snap =>
    Fuse.Provider.Snapshot.cacheEntry? snap ["dir", "change"]
  let cacheFilled? := snapFilled?.bind fun snap =>
    Fuse.Provider.Snapshot.cacheEntry? snap ["dir", "change"]
  let expectedKeep : Fuse.Provider.CacheEntry :=
    { scope := scopeA, path := ["dir", "keep"], version := 1, generation := 0 }
  let expectedFilled : Fuse.Provider.CacheEntry :=
    { scope := scopeA, path := ["dir", "change"], version := 2, generation := 1 }
  let freshNodeId? := lookupReply?.map (fun entry => entry.nodeid)
  let freshDistinct :=
    match freshNodeId? with
    | some freshId =>
      freshId != oldChangedId && freshId != oldRemoveId && freshId != oldDeepId &&
        !Fuse.Mem.isRetiredNodeId stateAfter freshId
    | none => false
  let freshBound :=
    match freshNodeId? with
    | some freshId => Fuse.Mem.nodeId? stateAfter ["dir", "change"] == some freshId
    | none => false
  let lookupPreserved :=
    match lookupReply? with
    | some entry =>
      entry.attr.size == 4 && entry.entryValid == 0 && entry.attrValid == 0 &&
        entry.entryValidNsec == 0 && entry.attrValidNsec == 0 &&
        entry.attr == expectedLookupAttr entry.nodeid &&
        freshDistinct && freshBound &&
        Fuse.Mem.isRetiredNodeId stateAfter oldChangedId
    | none => false
  let initFirst :=
    match frames with
    | first :: _ => uniqueOfFrame first == some u0 && replyOk first u0
    | [] => false
  let summaryCases :=
    match refreshResult with
    | .error err =>
      [ failCase "pump refresh succeeds" s!"observed error {repr err}" ]
    | .ok outcome =>
      [ checkEq "pump refresh report generation" (1 : UInt64) outcome.report.generation
      , checkEq "pump refresh report changed"
          ([["dir", "added"], ["dir", "change"]] : List (List String)) outcome.report.changed
      , checkEq "pump refresh report removed"
          ([["dir", "remove"], ["dir", "sub", "deep"]] : List (List String))
          outcome.report.removed
      , checkEq "pump refresh derives expected invalidations"
          expectedInvalidations outcome.invalidations
      , checkEq "pump refresh invalidations match pinned fixture list"
          literalExpectedInvalidations outcome.invalidations
      , checkEq "pump refresh sink emits every derived frame"
          expectedInvalidations.length outcome.emission.emitted
      , checkEq "pump refresh sink has no suppressions"
          ([] : List LeanInFuse.Dynamic.Suppression) outcome.emission.suppressed
      ]
  pure
    (summaryCases ++
      [ checkEq "fixture binding ids pinned" true (fixtureIdsPinned initialCellState)
      , checkEq "pump onPump captured the live handle" true capturedPump.isSome
      , checkEq "pump generation-0 cache fills accepted"
          true (fillKeep0.accepted && fillKeep0.generation == 0 &&
            fillChange0.accepted && fillChange0.generation == 0)
      , checkEq "pump refresh snapshot generation 1" (some (1 : UInt64))
          (snapRefresh?.map (fun snapshot => snapshot.generation))
      , checkEq "pump refresh retains keep generation-0 cache entry" (some expectedKeep)
          cacheKeep?
      , checkEq "pump refresh drops changed path cache entry"
          (none : Option Fuse.Provider.CacheEntry) cacheChange?
      , checkEq "pump stale generation-0 fill rejected with current generation 1"
          true (!staleFill.accepted && staleFill.generation == 1)
      , checkEq "pump stale fill leaves snapshot unchanged" snapRefresh? snapStale?
      , checkEq "pump current generation-1 fill accepted"
          true (currentFill.accepted && currentFill.generation == 1)
      , checkEq "pump current fill records expected cache entry" (some expectedFilled)
          cacheFilled?
      , checkEq "pump run completes ok" true (pumpOk pumpResult)
      , checkCond "all pump written frames are complete" (framesComplete frames)
          s!"observed writes {describeFrames frames}"
      , checkCond "INIT reply is the first complete frame bound to its unique" initFirst
          s!"observed writes {describeFrames frames}"
      , checkEq "pump notification frames decode to derived list in exact order"
          expectedInvalidations notifValues
      , checkCond "every pump unique-0 frame is a complete notification"
          (notifFrames.length == notifValues.length &&
            notifFrames.length == expectedInvalidations.length)
          s!"notification frames {describeFrames notifFrames}"
      , checkCond "pump read before refresh returns pinned v1 bytes"
          (read1 == some bytesChangeV1)
          s!"observed read bytes {repr (read1.map describeBytes)}"
      , checkCond "pump read after refresh returns pinned v1 bytes"
          (read2 == some bytesChangeV1)
          s!"observed read bytes {repr (read2.map describeBytes)}"
      , checkCond "pump lookup binds fresh node id with v2 size and zero validity"
          lookupPreserved s!"observed lookup reply {repr lookupReply?}"
      , checkEq "pump live cell state retires old changed node id" true
          (Fuse.Mem.isRetiredNodeId stateAfter oldChangedId)
      , checkEq "pump live cell state binds fresh changed node id" true freshBound
      , checkEq "pump closes fuse and stop sources exactly once"
          true (fuseSnap.closeCalls == 1 && stopSnap.closeCalls == 1 &&
            fuseSnap.closed && stopSnap.closed)
      ])

private def dynpump5Group : IO CheckGroup := do
  match ← withCarriers dynpump5Program with
  | .ok cases =>
    pure { name := "DYNPUMP5 Pump end-to-end refresh through Refresher and toSink", cases }
  | .error detail =>
    pure { name := "DYNPUMP5 Pump end-to-end refresh through Refresher and toSink"
           cases := [failCase "DYNPUMP5 pump program completes" detail] }

-- DYNPUMP6 -------------------------------------------------------------------------------------

private def dynpump6Program
    (adapterExec : LeanIn.Sched.Executor LeanIn.Task.Item 256)
    (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0x7301
  let fuseS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let stopS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new)
  let (handler, memMutex) ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.newMemHandler initialBoundState)
  let cell := LeanInFuse.Dynamic.StateCell.ofMutex memMutex
  let capturedCount ← LeanIn.Task.Async.ofIO (IO.mkRef (0 : Nat))
  let hooks : LeanInFuseDevice.Pump.Hooks :=
    { onPump := fun _ => capturedCount.modify fun n => n + 1 }
  let pump ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new { maxInFlight := 16, maxQueuedReplies := 16 }
      fuseS.source stopS.source handler hooks)
  let pool ← LeanIn.Task.Async.ofIO (LeanIn.Runtime.BlockingPool.new 1)
  let runtimeHooks ← LeanIn.Task.Async.ofIO LeanIn.Runtime.Hooks.new
  let refresher ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.Refresher.ofPool cell pool runtimeHooks
      (LeanInFuseDevice.Pump.toSink pump))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (initFrame u0 50))
  LeanIn.Task.Async.ofIO fuseS.signalReadable
  let pumpTask ← LeanIn.Task.Async.ofIO
    (LeanIn.Runtime.spawnShared adapterExec
      (sharedSpawnRoute sharedRoute pump.runAsync))
  let _ ← fuseS.awaitReadPending
  let workerGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let _ ← LeanIn.Task.Async.ofIO
    (LeanIn.Runtime.BlockingPool.submit pool (blockOnJoin workerGate))
  let refreshTask ← LeanIn.Task.Async.spawn
    (LeanInFuse.Dynamic.Refresher.refresh refresher scopeA changedProvider)
  -- Deterministic handoff: the helper is queued behind the refresh task on this single-carrier
  -- program, so when its join resolves the refresh has submitted its pool job and is parked.
  let turn ← LeanIn.Task.Async.ofIO newJoinUnit
  let _helper ← LeanIn.Task.Async.spawn do
    let push ← LeanIn.Task.Async.push
    let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? turn push ())
    pure ()
  let _ ← awaitJoin turn
  LeanIn.Task.Async.ofIO stopS.signalReadable
  let _ ← LeanIn.Task.Async.ofIO fuseS.pushEof
  let pumpResult ← LeanIn.Task.Async.await pumpTask
  let fuseBefore ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let stopBefore ← LeanIn.Task.Async.ofIO stopS.snapshot
  let _ ← LeanIn.Task.Async.ofIO (resolveOn workerGate sharedRoute)
  let refreshResult ← LeanIn.Task.Async.await refreshTask
  let snapAfter? ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Dynamic.StateCell.snapshotFor? cell scopeA)
  let fuseAfter ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let hookCount ← LeanIn.Task.Async.ofIO capturedCount.get
  LeanIn.Task.Async.ofIO (LeanIn.Runtime.BlockingPool.shutdownAndWait pool)
  let frames := fuseBefore.writes
  let framesAfter := fuseAfter.writes
  let expectedPumpInvalidations := expectedInvalidationsFrom initialBoundState
  let notifFrames := notificationFrames frames
  let initOnly :=
    frames.length == 1 &&
      match frames with
      | [first] => uniqueOfFrame first == some u0 && replyOk first u0
      | _ => false
  let outcomeCases :=
    match refreshResult with
    | .error err =>
      [ failCase "in-flight refresh succeeds after pump shutdown" s!"observed error {repr err}" ]
    | .ok outcome =>
      [ checkEq "in-flight refresh report generation" (1 : UInt64)
          outcome.report.generation
      , checkEq "in-flight refresh report changed"
          ([["dir", "added"], ["dir", "change"]] : List (List String)) outcome.report.changed
      , checkEq "in-flight refresh report removed"
          ([["dir", "remove"], ["dir", "sub", "deep"]] : List (List String))
          outcome.report.removed
      , checkEq "in-flight refresh derives expected invalidations"
          expectedPumpInvalidations outcome.invalidations
      , checkEq "in-flight refresh invalidations match pinned fixture list"
          literalExpectedInvalidations outcome.invalidations
      , checkEq "in-flight refresh emission emits nothing" (0 : Nat) outcome.emission.emitted
      , checkEq "in-flight refresh suppresses every derived invalidation as unavailable"
          (suppressionUnavailable expectedPumpInvalidations) outcome.emission.suppressed
      ]
  pure
    (outcomeCases ++
      [ checkEq "fixture binding ids pinned" true (fixtureIdsPinned initialBoundState)
      , checkEq "pump onPump hook ran once" (1 : Nat) hookCount
      , checkEq "pump completes ok before the worker gate is released"
          true (pumpOk pumpResult)
      , checkEq "both sources close exactly once during shutdown"
          true (fuseBefore.closeCalls == 1 && stopBefore.closeCalls == 1 &&
            fuseBefore.closed && stopBefore.closed)
      , checkCond "the only pump write is the complete INIT reply bound to its unique"
          initOnly s!"observed writes {describeFrames frames}"
      , checkEq "no unique-0 notification frame is written before source close"
          (0 : Nat) notifFrames.length
      , checkCond "no late notification frame is added after refresh"
          (framesAfter.length == frames.length && (notificationFrames framesAfter).isEmpty)
          s!"observed writes after {describeFrames framesAfter}"
      , checkEq "no write occurs after source close" fuseBefore.writes.length
          fuseAfter.writes.length
      , checkEq "final cell snapshot carries generation 1" (some (1 : UInt64))
          (snapAfter?.map (fun snapshot => snapshot.generation))
      ])

private def dynpump6Group : IO CheckGroup := do
  match ← withAdapterCarriers dynpump6Program with
  | .ok cases =>
    pure { name := "DYNPUMP6 Pump shutdown during in-flight refresh", cases }
  | .error detail =>
    pure { name := "DYNPUMP6 Pump shutdown during in-flight refresh"
           cases := [failCase "DYNPUMP6 pump program completes" detail] }

def main : IO UInt32 := do
  let g1 ← dynad8Group
  let g2 ← dynad9Group
  let g3 ← dynpump5Group
  let g4 ← dynpump6Group
  let ok ← runGroups [g1, g2, g3, g4]
  pure (if ok then 0 else 1)

end Slice3ContractCheck

def main : IO UInt32 := Slice3ContractCheck.main
