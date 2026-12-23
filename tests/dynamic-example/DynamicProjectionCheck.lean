import Std
import LeanIn
import LeanIn.Runtime.Io
import Fuse
import Fuse.Op
import Fuse.Wire
import Fuse.Session
import Fuse.Mem
import Fuse.Provider
import Fuse.Projection
import LeanInFuse
import LeanInFuseDevice
import LeanInFuse.Dynamic
import DynamicProjection

/-!
# `dynamic-projection-check`

Deterministic in-process behavior checks for the `examples/dynamic-projection` package.
Groups DP1 through DP8 print `ok` or `FAIL` with case counts and the process exits nonzero on
any failure. No case uses a clock, sleep, timeout, network, socket, mount, process spawn, or
thread; the cache root is supplied by `DYNAMIC_PROJECTION_CACHE_ROOT` and each group works only
under its own subdirectory.
-/

set_option maxRecDepth 4000

namespace DynamicProjectionCheck

open DynamicProjection
open Fuse
open Fuse.Provider
open Fuse.Projection
open LeanInFuse.Dynamic

-- Result/groups -----------------------------------------------------------------------------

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

class DetailText (α : Type) where
  detailText : α → String

private instance : DetailText String where
  detailText := fun s => s

private instance : DetailText Std.Format where
  detailText := fun f => toString f

private def checkBool (label : String) (condition : Bool) {α : Type} [DetailText α]
    (detail : α) : CheckCase :=
  if condition then okCase label else failCase label (DetailText.detailText detail)

private def emptyOpenRecord : OpenRecord :=
  { scope := { uid := 0, gid := 0 }, fh := 0, nodeId := 0, path := [], storagePath := [] }

private def emptyRefreshResult : RefreshResult :=
  { report := {}, invalidations := [], emission := {}, effects := {} }

private def describeBytes (b : ByteArray) : String :=
  s!"[{String.intercalate ", " (b.toList.map (fun x => toString x.toNat))}]"

private instance : Repr ByteArray where
  reprPrec b _ := Std.Format.text (describeBytes b)

private def checkBytesEq (label : String) (expected observed : ByteArray) : CheckCase :=
  if expected == observed then
    okCase label
  else
    failCase label s!"expected bytes {describeBytes expected}, observed bytes {describeBytes observed}"

private def resultEq (a b : Except Fuse.Errno Fuse.Reply) : Bool :=
  match a, b with
  | .ok x, .ok y => x == y
  | .error x, .error y => x == y
  | _, _ => false

private def describeResult : Except Fuse.Errno Fuse.Reply → String
  | .ok r => s!"ok {repr r}"
  | .error e => s!"error {repr e}"

private def checkResultEq (label : String) (expected observed : Except Fuse.Errno Fuse.Reply) :
    CheckCase :=
  if resultEq expected observed then
    okCase label
  else
    failCase label s!"expected {describeResult expected}, observed {describeResult observed}"

private def checkErr (label : String) (expected : Fuse.Errno)
    (observed : Except Fuse.Errno Fuse.Reply) : CheckCase :=
  match observed with
  | .error e => checkEq label expected e
  | .ok r => failCase label s!"expected error {repr expected}, observed ok {repr r}"

private def checkDataEq (label : String) (expected : ByteArray)
    (observed : Except Fuse.Errno Fuse.Reply) : CheckCase :=
  match observed with
  | .ok (.data data) => checkBytesEq label expected data
  | other => failCase label s!"expected data {describeBytes expected}, observed {describeResult other}"

private def replyOkEmpty : Except Fuse.Errno Fuse.Reply := .ok .empty

private def checkOpenErr (label : String) (expected : Fuse.Errno)
    (observed : Except Fuse.Errno OpenRecord) : CheckCase :=
  match observed with
  | .error e => checkEq label expected e
  | .ok rec => failCase label s!"expected error {repr expected}, observed ok {repr rec}"

private def checkBoolResult (label : String) (expected : Bool)
    (observed : Except Fuse.Errno Bool) : CheckCase :=
  match observed with
  | .ok b => checkEq label expected b
  | .error e => failCase label s!"expected ok {expected}, observed error {repr e}"

private def entryNodeId? : Except Fuse.Errno Fuse.Reply → Option UInt64
  | .ok (.entry e) => some e.nodeid
  | _ => none

private def entryOut? : Except Fuse.Errno Fuse.Reply → Option EntryOut
  | .ok (.entry e) => some e
  | _ => none

private def attrOut? : Except Fuse.Errno Fuse.Reply → Option AttrOut
  | .ok (.attr a) => some a
  | _ => none

private def openOut? : Except Fuse.Errno Fuse.Reply → Option OpenOut
  | .ok (.open o) => some o
  | _ => none

private def dataOut? : Except Fuse.Errno Fuse.Reply → Option ByteArray
  | .ok (.data b) => some b
  | _ => none

private def dirOut? : Except Fuse.Errno Fuse.Reply → Option (List Dirent)
  | .ok (.directory entries) => some entries
  | _ => none

private def emitGroup (group : CheckGroup) : IO (Nat × Nat) := do
  let mut groupFailures := 0
  for c in group.cases do
    if !c.passed then
      groupFailures := groupFailures + 1
      IO.println s!"FAIL {group.name}/{c.label}: {c.detail}"
  let count := group.cases.length
  if count == 0 then
    IO.println s!"FAIL {group.name} (no cases ran)"
  else if groupFailures == 0 then
    IO.println s!"ok   {group.name} ({count} cases)"
  else
    IO.println s!"FAIL {group.name} ({groupFailures}/{count} cases failed)"
  pure (count, groupFailures)

-- Byte/string/path helpers -----------------------------------------------------------------

private def bytesOf (xs : List Nat) : ByteArray :=
  ByteArray.mk (xs.map (fun n => UInt8.ofNat n)).toArray

private def filledBytes (n : Nat) (marker : Nat) : ByteArray :=
  ByteArray.mk (Array.replicate n (UInt8.ofNat marker))

private def utf8Bytes (s : String) : ByteArray := s.toUTF8

private def strStartsWith (s pre : String) : Bool :=
  let sl := s.toList
  let pl := pre.toList
  sl.take pl.length == pl

private def strEndsWith (s suffix : String) : Bool :=
  let sl := s.toList
  let xl := suffix.toList
  if xl.length > sl.length then false
  else sl.drop (sl.length - xl.length) == xl

private def strContains (s sub : String) : Bool :=
  (s.splitOn sub).length > 1

private def distinctStrings (xs : List String) : Bool :=
  match xs with
  | [] => true
  | x :: rest => !rest.contains x && distinctStrings rest

private def insertSorted (s : String) : List String → List String
  | [] => [s]
  | x :: rest =>
    match String.compare s x with
    | .lt => s :: x :: rest
    | _ => x :: insertSorted s rest

private def sortStrings (xs : List String) : List String :=
  xs.foldl (fun acc x => insertSorted x acc) []

-- File helpers -----------------------------------------------------------------------------

private def pathMetadata? (p : System.FilePath) : IO (Option IO.FS.Metadata) := do
  try
    pure (some (← System.FilePath.symlinkMetadata p))
  catch e =>
    match e with
    | .noFileOrDirectory .. => pure none
    | _ => throw e

private def pathAbsent (p : System.FilePath) : IO Bool := do
  pure (← pathMetadata? p).isNone

private def isDirectory (p : System.FilePath) : IO Bool := do
  match ← pathMetadata? p with
  | some md => pure (md.type == .dir)
  | none => pure false

private def readFileBytes? (p : System.FilePath) : IO (Option ByteArray) := do
  try
    pure (some (← IO.FS.readBinFile p))
  catch e =>
    match e with
    | .noFileOrDirectory .. => pure none
    | _ => throw e

private def fileHasBytes (p : System.FilePath) (expected : ByteArray) : IO Bool := do
  match ← readFileBytes? p with
  | some b => pure (b == expected)
  | none => pure false

private def ensureDir (p : System.FilePath) : IO Unit := IO.FS.createDirAll p

private partial def walkFiles (p : System.FilePath) (acc : List String) : IO (List String) := do
  match ← pathMetadata? p with
  | none => pure acc
  | some md =>
    if md.type == .dir then
      let entries ← System.FilePath.readDir p
      let mut acc' := acc
      for entry in entries do
        acc' ← walkFiles entry.path acc'
      pure acc'
    else
      pure (p.toString :: acc)

private def fileSet (p : System.FilePath) : IO (List String) := do
  let xs ← walkFiles p []
  pure (sortStrings xs)

private def noTmpUnder (p : System.FilePath) : IO Bool := do
  let xs ← fileSet p
  pure (!xs.any (fun s => strEndsWith s ".~tmp"))

-- Cache path helpers ------------------------------------------------------------------------

private def cachePathOrEmpty (config : Config) (scope : UserScope)
    (path : Provider.Path) (version : UInt64) : System.FilePath :=
  (contentCachePath? config scope path version).getD (System.FilePath.mk "")

private def cacheFileBytes? (config : Config) (scope : UserScope)
    (path : Provider.Path) (version : UInt64) : IO (Option ByteArray) := do
  match contentCachePath? config scope path version with
  | none => pure none
  | some file => readFileBytes? file

private def cacheFileAbsent (config : Config) (scope : UserScope)
    (path : Provider.Path) (version : UInt64) : IO Bool := do
  match contentCachePath? config scope path version with
  | none => pure false
  | some file => pathAbsent file

private def cacheFileHasBytes (config : Config) (scope : UserScope)
    (path : Provider.Path) (version : UInt64) (expected : ByteArray) : IO Bool := do
  match contentCachePath? config scope path version with
  | none => pure false
  | some file => fileHasBytes file expected

-- Scopes, credentials, and requests ---------------------------------------------------------

private def scopeA : UserScope := { uid := 1000, gid := 1000 }
private def scopeB : UserScope := { uid := 2000, gid := 1000 }
private def credA : Credential := { uid := 1000, gid := 1000, pid := 0 }
private def credB : Credential := { uid := 2000, gid := 1000, pid := 0 }

private def mkRequest (unique : UInt64) (scope : UserScope) (nodeid : UInt64)
    (body : RequestBody) : Request :=
  { header :=
      { len := 0
        opcode := 0
        unique := unique
        nodeid := nodeid
        uid := scope.uid
        gid := scope.gid
        pid := 1234
        totalExtlen := 0
        padding := 0 }
    body := body }

private def lookupReq (scope : UserScope) (unique nodeid : UInt64) (name : String) : Request :=
  mkRequest unique scope nodeid (.lookup (utf8Bytes name))

private def getattrReq (scope : UserScope) (unique nodeid : UInt64) : Request :=
  mkRequest unique scope nodeid (.getattr { getattrFlags := 0, dummy := 0, fh := 0 })

private def openReq (scope : UserScope) (unique nodeid : UInt64) (flags : UInt32) : Request :=
  mkRequest unique scope nodeid (.open { flags := flags, openFlags := 0 })

private def opendirReq (scope : UserScope) (unique nodeid : UInt64) : Request :=
  mkRequest unique scope nodeid (.opendir { flags := 0, openFlags := 0 })

private def readReq (scope : UserScope) (unique nodeid fh : UInt64) (offset : UInt64)
    (size : UInt32) : Request :=
  mkRequest unique scope nodeid
    (.read { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0,
             flags := 0, padding := 0 })

private def readdirReq (scope : UserScope) (unique nodeid fh : UInt64) (offset : UInt64)
    (size : UInt32) : Request :=
  mkRequest unique scope nodeid
    (.readdir { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0,
                flags := 0, padding := 0 })

private def releaseReq (scope : UserScope) (unique nodeid fh : UInt64) : Request :=
  mkRequest unique scope nodeid
    (.release { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 })

private def releasedirReq (scope : UserScope) (unique nodeid fh : UInt64) : Request :=
  mkRequest unique scope nodeid
    (.releasedir { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 })

-- LeanIn/Pump context capture ----------------------------------------------------------------

private def runPumpWithReads (pump : LeanInFuseDevice.Pump) (fuseS : LeanInFuseDevice.ScriptedSource)
    (reads : List (Except LeanInFuseDevice.SourceFailure (Option ByteArray))) :
    LeanIn.Task.Async (Except LeanInFuseDevice.Pump.Error Unit) := do
  for r in reads do
    let _ ← LeanIn.Task.Async.ofIO (fuseS.provideRead r)
  let _ ← LeanIn.Task.Async.ofIO fuseS.signalReadable
  LeanIn.Task.Async.ofIO pump.run

private def captureInterruptContext :
    LeanIn.Task.Async (Option LeanInFuseDevice.Pump.InterruptContext) := do
  let ctxCell ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new (none : Option LeanInFuseDevice.Pump.InterruptContext))
  let captureHandler : LeanInFuseDevice.Pump.Handler :=
    { handle := fun _ ctx => do
        ctxCell.atomically do
          let current ← get
          if current.isNone then
            set (some ctx)
        pure (.ok .empty) }
  let fuseS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new (some 7))
  let stopS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new (some 9))
  let pump ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new {} fuseS.source stopS.source captureHandler)
  let initFrame := Fuse.encodeRequest
    (mkRequest 0x9001 scopeA 0
      (.init { major := 7, minor := 50, maxReadahead := 262144, flags := 0, flags2 := 0 }))
  let lookupFrame := Fuse.encodeRequest
    (mkRequest 0x9002 scopeA 1 (.lookup (utf8Bytes "x")))
  let reads : List (Except LeanInFuseDevice.SourceFailure (Option ByteArray)) :=
    [.ok (some initFrame), .ok (some lookupFrame), .ok none]
  let _ ← runPumpWithReads pump fuseS reads
  LeanIn.Task.Async.ofIO (ctxCell.atomically do pure (← get))

-- Fakes ------------------------------------------------------------------------------------

structure FetchCall where
  scope : UserScope
  path : Provider.Path
  size : UInt64
  deriving Repr, BEq

structure FakeFetcher where
  calls : Std.Mutex (List FetchCall)
  core : FetchCall → Nat → IO (Except Fuse.Errno ByteArray)

namespace FakeFetcher

private def new (core : FetchCall → Nat → IO (Except Fuse.Errno ByteArray)) : IO FakeFetcher := do
  pure { calls := ← Std.Mutex.new [], core := core }

private def record (f : FakeFetcher) (scope : UserScope) (path : Provider.Path)
    (size : UInt64) : IO (Except Fuse.Errno ByteArray) := do
  let call : FetchCall := { scope := scope, path := path, size := size }
  let index ← f.calls.atomically do
    let xs ← get
    set (xs ++ [call])
    let prior := xs.filter (fun c => c.scope == scope && c.path == path)
    pure (prior.length + 1)
  f.core call index

def asFetcher (f : FakeFetcher) : Fetcher :=
  { fetch := fun scope path size => f.record scope path size }

def callList (f : FakeFetcher) : IO (List FetchCall) :=
  f.calls.atomically do pure (← get)

end FakeFetcher

structure MetaCall where
  scope : UserScope
  dir : Provider.Path
  deriving Repr, BEq

structure FakeMetadataSource where
  calls : Std.Mutex (List MetaCall)
  core : MetaCall → Nat → IO (Except Fuse.Errno (Option Provider.Metadata))

namespace FakeMetadataSource

private def new (core : MetaCall → Nat → IO (Except Fuse.Errno (Option Provider.Metadata))) :
    IO FakeMetadataSource := do
  pure { calls := ← Std.Mutex.new [], core := core }

private def record (m : FakeMetadataSource) (scope : UserScope) (dir : Provider.Path) :
    IO (Except Fuse.Errno (Option Provider.Metadata)) := do
  let call : MetaCall := { scope := scope, dir := dir }
  let index ← m.calls.atomically do
    let xs ← get
    set (xs ++ [call])
    let prior := xs.filter (fun c => c.scope == scope && c.dir == dir)
    pure (prior.length + 1)
  m.core call index

def asSource (m : FakeMetadataSource) : MetadataSource :=
  { load := fun scope dir => m.record scope dir }

def callList (m : FakeMetadataSource) : IO (List MetaCall) :=
  m.calls.atomically do pure (← get)

end FakeMetadataSource

structure AcquireCall where
  scope : UserScope
  path : Provider.Path
  backingId : Int32
  version : UInt64
  resource : Nat
  deriving Repr, BEq

structure FakeBackingResources where
  state : Std.Mutex (Nat × List AcquireCall × List Nat)

namespace FakeBackingResources

private def new : IO FakeBackingResources := do
  pure { state := ← Std.Mutex.new (1, [], []) }

private def acquire (r : FakeBackingResources) (scope : UserScope) (path : Provider.Path)
    (backingId : Int32) (version : UInt64) : IO Nat := do
  r.state.atomically do
    let (nextId, acquires, retires) ← get
    let call : AcquireCall :=
      { scope := scope, path := path, backingId := backingId, version := version,
        resource := nextId }
    set (nextId + 1, acquires ++ [call], retires)
    pure nextId

private def retire (r : FakeBackingResources) (resource : Nat) : IO Unit := do
  r.state.atomically do
    let (nextId, acquires, retires) ← get
    set (nextId, acquires, retires ++ [resource])

def asResources (r : FakeBackingResources) : BackingResources :=
  { acquire := fun scope path backingId version => r.acquire scope path backingId version
    retire := fun resource => r.retire resource }

def acquireList (r : FakeBackingResources) : IO (List AcquireCall) :=
  r.state.atomically do
    let (_, acquires, _) ← get
    pure acquires

def retireList (r : FakeBackingResources) : IO (List Nat) :=
  r.state.atomically do
    let (_, _, retires) ← get
    pure retires

end FakeBackingResources

private def countRetire (retires : List Nat) (id : Nat) : Nat :=
  (retires.filter (fun x => x == id)).length

-- Provider/refresh helpers ------------------------------------------------------------------

private def findBaseEntry? (state : Provider.State) (path : Provider.Path) :
    Option Provider.Entry :=
  state.baseEntries.find? (fun entry => entry.path == path)

private def noMetadataBaseEntry (state : Provider.State) : Bool :=
  !state.baseEntries.any fun entry =>
    match entry.path.reverse with
    | name :: _ => name == Provider.metadataFileName
    | [] => false

private def describeRefreshError : LeanInFuse.Dynamic.RefreshError → String
  | err => s!"{repr err}"

private def refreshResult? (result : Except LeanInFuse.Dynamic.RefreshError RefreshResult) :
    Option RefreshResult :=
  match result with
  | .ok r => some r
  | .error _ => none

private def refreshOkCase (label : String)
    (result : Except LeanInFuse.Dynamic.RefreshError RefreshResult) : CheckCase :=
  match result with
  | .ok _ => okCase label
  | .error err => failCase label s!"refresh error {describeRefreshError err}"

structure SnapshotObs where
  path : Provider.Path
  nodeId : Option UInt64
  version : Option UInt64
  resolution : Provider.Resolution
  deriving Repr, BEq

private def observeSnapshotPath (state : Fuse.Mem.State) (scope : UserScope)
    (path : Provider.Path) : SnapshotObs :=
  match Fuse.Mem.snapshotFor? state scope with
  | none =>
    { path := path, nodeId := Fuse.Mem.nodeId? state path, version := none
      resolution := Provider.Resolution.notFound }
  | some snap =>
    { path := path
      nodeId := Fuse.Mem.nodeId? state path
      version := (Provider.Snapshot.contentVersion? snap path).1
      resolution := (Provider.Snapshot.resolve snap path).1 }

private def observeSnapshotPaths (state : Fuse.Mem.State) (scope : UserScope)
    (paths : List Provider.Path) : List SnapshotObs :=
  paths.map (fun path => observeSnapshotPath state scope path)

private def obsFor (observations : List SnapshotObs) (path : Provider.Path) :
    Option SnapshotObs :=
  observations.find? (fun item => item.path == path)

private def direntSummary (d : Dirent) : Option String × UInt32 :=
  (String.fromUTF8? d.name, d.direntType)

-- DP1 --------------------------------------------------------------------------------------

private def dp1Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let r := root / "DP1"
  LeanIn.Task.Async.ofIO (ensureDir r)
  let config : Config := { cacheRoot := r, blockingWorkers := 2 }
  let invalidWorkers : Config := { cacheRoot := r, blockingWorkers := 0 }
  let invalidRoot : Config := { cacheRoot := "", blockingWorkers := 2 }
  let dirDocs : DirSpec := { path := ["docs"], mode := 0o755, openPolicy := .allow }
  let dirSecret : DirSpec := { path := ["secret"], mode := 0o700, openPolicy := .allow }
  let dirDenied : DirSpec := { path := ["denied"], mode := 0o755, openPolicy := .allow }
  let backingDocs : BackingSpec :=
    { path := ["docs", "file"], backingId := 7, size := 11, version := 3,
      mode := 0o444, openPolicy := .allow }
  let backingDenied : BackingSpec :=
    { path := ["denied", "file"], backingId := 8, size := 5, version := 1,
      mode := 0o444, openPolicy := .deny .perm }
  let metaDocs : MetadataSpec := { dir := ["docs"], version := 1, fields := [("a", "1")] }
  let layout : Layout :=
    { dirs := [dirDocs, dirSecret, dirDenied]
      backings := [backingDocs, backingDenied]
      metadata := [metaDocs]
      remaps := [] }
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ =>
    pure (.ok (filledBytes 5 0x5A))
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let resources ← LeanIn.Task.Async.ofIO FakeBackingResources.new

  let tryInvalid (cfg : Config) : LeanIn.Task.Async String :=
    LeanIn.Task.Async.ofIO <| (do
      try
        let p ← Projector.new cfg layout fetcher.asFetcher metaSrc.asSource resources.asResources
        Projector.close p
        pure "new succeeded"
      catch err =>
        match err with
        | .userError m => pure m
        | other => pure (toString other))
  let workerMsg ← tryInvalid invalidWorkers
  let rootMsg ← tryInvalid invalidRoot
  let fetchAfterInvalid ← LeanIn.Task.Async.ofIO fetcher.callList
  let metaAfterInvalid ← LeanIn.Task.Async.ofIO metaSrc.callList
  let usersAbsent ← LeanIn.Task.Async.ofIO (pathAbsent (r / "users"))

  let p ← LeanIn.Task.Async.ofIO
    (Projector.new config layout fetcher.asFetcher metaSrc.asSource resources.asResources)
  let stats0 ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let outcome ← LeanIn.Task.Async.ofIO (Projector.installScope p scopeA)
  let stats1 ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let usersFilesBefore ← LeanIn.Task.Async.ofIO (fileSet (r / "users"))
  let denied ← LeanIn.Task.Async.ofIO (Projector.openFile p scopeA credA ["denied", "file"])
  let usersFilesAfter ← LeanIn.Task.Async.ofIO (fileSet (r / "users"))
  let stats2 ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let fetchCalls ← LeanIn.Task.Async.ofIO fetcher.callList
  let acquires ← LeanIn.Task.Async.ofIO resources.acquireList
  let deniedCacheAbsent ← LeanIn.Task.Async.ofIO
    (cacheFileAbsent config scopeA ["denied", "file"] 1)
  let deniedCachePathStr : String :=
    ((contentCachePath? config scopeA ["denied", "file"] 1).map (fun fp => fp.toString)).getD ""
  let closeOk ← LeanIn.Task.Async.ofIO <| (try
      Projector.close p
      Projector.close p
      pure true
    catch _ => pure false)

  let planA := ProviderPlan.ofLayout layout scopeA
  let planB := ProviderPlan.ofLayout layout scopeB
  let planAPaths := planA.baseEntries.map (fun entry => entry.path)
  let expectedPlanPaths : List Provider.Path :=
    [[], ["docs"], ["secret"], ["denied"], ["docs", "file"], ["denied", "file"]]
  let rootOk :=
    match findBaseEntry? planA [] with
    | some entry =>
      entry.kind == .directory && entry.attr.ino == 1 && entry.attr.mode == 0o755
    | none => false
  let dirOkay (plan : Provider.State) (path : Provider.Path) (uid gid mode : UInt32) : Bool :=
    match findBaseEntry? plan path with
    | some entry =>
      entry.kind == .directory && entry.attr.uid == uid && entry.attr.gid == gid &&
        entry.attr.mode == mode && entry.openPolicy == .allow
    | none => false
  let backingOkay (plan : Provider.State) (path : Provider.Path) (uid gid : UInt32)
      (backingId : Int32) (size : UInt64) (version : UInt64) (mode : UInt32)
      (policy : OpenPolicy) : Bool :=
    match findBaseEntry? plan path with
    | some entry =>
      entry.kind == .backing backingId && entry.attr.uid == uid && entry.attr.gid == gid &&
        entry.attr.size == size && entry.attr.mode == mode && entry.attr.nlink == 1 &&
        entry.openPolicy == policy && entry.contentVersion == version
    | none => false
  let expectedMetaA : List Provider.MetadataRecord :=
    [{ scope := scopeA, path := ["docs"],
       metadata := { version := 1, entries := [("a", "1")] } }]
  let expectedMetaB : List Provider.MetadataRecord :=
    [{ scope := scopeB, path := ["docs"],
       metadata := { version := 1, entries := [("a", "1")] } }]
  let planBScopeOk :=
    planB.baseEntries.all (fun entry =>
      entry.path.isEmpty || (entry.attr.uid == 2000 && entry.attr.gid == 1000))
  let planBPathsOk := planB.baseEntries.map (fun entry => entry.path) == planAPaths
  let encoded :=
    [percentEncodeComponent "a/b", percentEncodeComponent "x%y",
      percentEncodeComponent "a..b", percentEncodeComponent ".metadata.json",
      percentEncodeComponent "é"]
  let encodedNoSlash := !encoded.any (fun s => strContains s "/")
  let nonNormal : List Provider.Path := [[".",], [".."], ["a", "", "b"]]
  let expectedWeird : System.FilePath :=
    r / "users" / "1000" / "1000" / "content" / "weird" / "a%2Fb" / "x%25y" / "a..b~v2"
  let expectedFileV3 : System.FilePath :=
    r / "users" / "1000" / "1000" / "content" / "docs" / "file~v3"
  let expectedFileV4 : System.FilePath :=
    r / "users" / "1000" / "1000" / "content" / "docs" / "file~v4"
  let expectedBFileV3 : System.FilePath :=
    r / "users" / "2000" / "1000" / "content" / "docs" / "file~v3"

  let cases : List CheckCase :=
    [ checkEq "valid config is valid" true (Config.valid config)
    , checkEq "zero workers config is invalid" false (Config.valid invalidWorkers)
    , checkEq "empty cache root config is invalid" false (Config.valid invalidRoot)
    , checkEq "scopeDir A" (r / "users" / "1000" / "1000") (Config.scopeDir config scopeA)
    , checkEq "scopeDir B" (r / "users" / "2000" / "1000") (Config.scopeDir config scopeB)
    , checkEq "metadataPaths layout"
        [["docs", ".metadata.json"], ["secret", ".metadata.json"],
          ["denied", ".metadata.json"]] (Layout.metadataPaths layout)
    , checkEq "metadataSpec? docs" (some metaDocs) (Layout.metadataSpec? layout ["docs"])
    , checkEq "metadataSpec? secret" (none : Option MetadataSpec)
        (Layout.metadataSpec? layout ["secret"])
    , checkEq "plan A base entry paths" expectedPlanPaths planAPaths
    , checkBool "plan A root entry inode mode kind" rootOk (repr (findBaseEntry? planA []))
    , checkBool "plan A docs directory entry" (dirOkay planA ["docs"] 1000 1000 0o755)
        (repr (findBaseEntry? planA ["docs"]))
    , checkBool "plan A secret directory entry" (dirOkay planA ["secret"] 1000 1000 0o700)
        (repr (findBaseEntry? planA ["secret"]))
    , checkBool "plan A denied directory entry" (dirOkay planA ["denied"] 1000 1000 0o755)
        (repr (findBaseEntry? planA ["denied"]))
    , checkBool "plan A docs file backing entry"
        (backingOkay planA ["docs", "file"] 1000 1000 7 11 3 0o444 .allow)
        (repr (findBaseEntry? planA ["docs", "file"]))
    , checkBool "plan A denied file backing entry with deny perm policy"
        (backingOkay planA ["denied", "file"] 1000 1000 8 5 1 0o444 (.deny .perm))
        (repr (findBaseEntry? planA ["denied", "file"]))
    , checkEq "plan A metadata records" expectedMetaA planA.metadata
    , checkEq "plan A has no cache entries" ([] : List Provider.CacheEntry) planA.cache
    , checkBool "plan A emits no stored metadata base entry" (noMetadataBaseEntry planA)
        (repr planAPaths)
    , checkEq "plan B same base path structure" planAPaths
        (planB.baseEntries.map (fun e => e.path))
    , checkBool "plan B entries carry scope B uid and gid" planBScopeOk
        (repr (planB.baseEntries.map (fun e => (e.path, e.attr.uid, e.attr.gid))))
    , checkBool "plan B paths match plan A" planBPathsOk "plan B paths differ"
    , checkEq "plan B metadata records" expectedMetaB planB.metadata
    , checkEq "plan B has no cache entries" ([] : List Provider.CacheEntry) planB.cache
    , checkEq "percent encode a/b" "a%2Fb" (percentEncodeComponent "a/b")
    , checkEq "percent encode x%y" "x%25y" (percentEncodeComponent "x%y")
    , checkEq "percent encode a..b" "a..b" (percentEncodeComponent "a..b")
    , checkEq "percent encode .metadata.json" ".metadata.json"
        (percentEncodeComponent ".metadata.json")
    , checkEq "percent encode é" "%C3%A9" (percentEncodeComponent "é")
    , checkEq "encoded components are distinct" true (distinctStrings encoded)
    , checkEq "encoded components contain no slash" true encodedNoSlash
    , checkEq "contentCachePath? A docs/file v3" (some expectedFileV3)
        (contentCachePath? config scopeA ["docs", "file"] 3)
    , checkEq "contentCachePath? B docs/file v3" (some expectedBFileV3)
        (contentCachePath? config scopeB ["docs", "file"] 3)
    , checkEq "contentCachePath? A docs/file v4" (some expectedFileV4)
        (contentCachePath? config scopeA ["docs", "file"] 4)
    , checkEq "contentCachePath? A weird encoded path v2" (some expectedWeird)
        (contentCachePath? config scopeA ["weird", "a/b", "x%y", "a..b"] 2)
    , checkEq "contentCachePath? root path is none" (none : Option System.FilePath)
        (contentCachePath? config scopeA [] 1)
    , checkBool "contentCachePath? non-normal paths are none"
        (nonNormal.all (fun p => (contentCachePath? config scopeA p 1).isNone))
        (repr (nonNormal.map fun p => (p, contentCachePath? config scopeA p 1)))
    , checkEq "CacheKey.encode A docs/file v3" (some "users/1000/1000/content/docs/file~v3")
        (CacheKey.encode { scope := scopeA, path := ["docs", "file"], version := 3 })
    , checkBool "invalid workers error identifies config and workers"
        (strContains workerMsg "DynamicProjection: invalid configuration:" &&
          strContains workerMsg "blockingWorkers=0") workerMsg
    , checkBool "invalid empty root error identifies config and detail"
        (strContains rootMsg "DynamicProjection: invalid configuration:" &&
          strContains rootMsg
            "cacheRoot must be non-empty and blockingWorkers positive (blockingWorkers=2)")
        rootMsg
    , checkEq "invalid constructors call no fetcher" ([] : List FetchCall) fetchAfterInvalid
    , checkEq "invalid constructors call no metadata source" ([] : List MetaCall)
        metaAfterInvalid
    , checkEq "invalid constructors create no users directory" true usersAbsent
    , checkEq "stats before install are all zero" ({} : Stats) stats0
    , checkEq "installScope A generation 0" (0 : UInt64) outcome.report.generation
    , checkEq "installScope increments refreshes" (1 : Nat) stats1.refreshes
    , checkOpenErr "denied open returns perm" .perm denied
    , checkEq "denied open performs no fetch call" ([] : List FetchCall) fetchCalls
    , checkEq "denied open acquires no resource" ([] : List AcquireCall) acquires
    , checkEq "denied open fetches stat zero" (0 : Nat) stats2.fetches
    , checkBool "denied open writes no cache file" deniedCacheAbsent
        (repr (contentCachePath? config scopeA ["denied", "file"] 1))
    , checkEq "denied open leaves R/users file set unchanged" usersFilesBefore
        usersFilesAfter
    , checkBool "no R/users file was written for denied path"
        (!usersFilesAfter.any fun s =>
          s == deniedCachePathStr || strContains s "/denied/")
        (repr usersFilesAfter)
    , checkBool "projector closes twice" closeOk "Projector.close threw"
    ]
  pure { name := "DP1", cases := cases }

-- DP2 --------------------------------------------------------------------------------------

private def dp2Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let r := root / "DP2"
  LeanIn.Task.Async.ofIO (ensureDir r)
  let ctx? ← captureInterruptContext
  match ctx? with
  | none =>
    pure { name := "DP2", cases :=
      [failCase "obtain handler context" "no request reached the capturing handler"] }
  | some ctx =>
    let config : Config := { cacheRoot := r, blockingWorkers := 2 }
    let l1 : Layout :=
      { dirs := [{ path := ["docs"], mode := 0o755, openPolicy := .allow }]
        backings := [{ path := ["docs", "file"], backingId := 7, size := 4, version := 1,
                       mode := 0o444, openPolicy := .allow }] }
    let l2 : Layout :=
      { dirs := [{ path := ["docs"], mode := 0o755, openPolicy := .allow }]
        backings := [{ path := ["docs", "file"], backingId := 7, size := 4, version := 2,
                       mode := 0o444, openPolicy := .allow }] }
    let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ =>
      pure (.ok (filledBytes 4 0x44))
    let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
    let resources ← LeanIn.Task.Async.ofIO FakeBackingResources.new
    let p ← LeanIn.Task.Async.ofIO
      (Projector.new config l1 fetcher.asFetcher metaSrc.asSource resources.asResources)
    let handler := LeanInFuseDevice.Pump.memHandler p.mutex

    let refresh0 ← LeanIn.Task.Async.ofIO
      (StateCell.refresh p.cell scopeA (ProviderPlan.ofLayout l1 scopeA))
    let docsStatic ← LeanIn.Task.Async.ofIO
      (handler.handle (lookupReq scopeA 0x7201 1 "docs") ctx)
    let docsProjector ← LeanIn.Task.Async.ofIO
      (Projector.handleRequest p (lookupReq scopeA 0x7202 1 "docs"))
    let docsCases : List CheckCase :=
      match entryOut? docsStatic, entryOut? docsProjector with
      | some e1, some e2 =>
        [ checkEq "both docs lookups return same node id" e1.nodeid e2.nodeid
        , checkEq "both docs lookups return same attr" e1.attr e2.attr
        , checkEq "docs node id is 2" (2 : UInt64) e1.nodeid
        , checkEq "docs attr ino equals node id" e1.nodeid e1.attr.ino
        , checkEq "docs attr size" (0 : UInt64) e1.attr.size
        , checkEq "docs attr mode" (0o755 ||| 0x4000) e1.attr.mode
        , checkEq "docs attr uid" (1000 : UInt32) e1.attr.uid
        , checkEq "docs attr gid" (1000 : UInt32) e1.attr.gid ]
      | _, _ =>
        [ failCase "both docs lookups return entries"
            s!"static={describeResult docsStatic}, projector={describeResult docsProjector}" ]
    let docsNode := ((entryOut? docsStatic).map (fun e => e.nodeid)).getD 0
    let fileStatic ← LeanIn.Task.Async.ofIO
      (handler.handle (lookupReq scopeA 0x7203 docsNode "file") ctx)
    let fileProjector ← LeanIn.Task.Async.ofIO
      (Projector.handleRequest p (lookupReq scopeA 0x7204 docsNode "file"))
    let oldFileId := ((entryOut? fileStatic).map (fun e => e.nodeid)).getD 0
    let fileCases : List CheckCase :=
      match entryOut? fileStatic, entryOut? fileProjector with
      | some f1, some f2 =>
        [ checkEq "both file lookups return same node id" f1.nodeid f2.nodeid
        , checkEq "both file lookups return same attr" f1.attr f2.attr
        , checkEq "file attr ino equals node id" f1.nodeid f1.attr.ino
        , checkEq "file attr size" (4 : UInt64) f1.attr.size
        , checkEq "file attr mode" (0o444 ||| 0x8000) f1.attr.mode
        , checkEq "file attr uid" (1000 : UInt32) f1.attr.uid
        , checkEq "file attr gid" (1000 : UInt32) f1.attr.gid ]
      | _, _ =>
        [ failCase "both file lookups return entries"
            s!"static={describeResult fileStatic}, projector={describeResult fileProjector}" ]
    let st3 ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
    let snap3 ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
    let step3Cases : List CheckCase :=
      [ checkEq "state cell refresh generation 0" (0 : UInt64) refresh0.report.generation
      , checkEq "file binding equals handler node id" (some oldFileId)
          (Fuse.Mem.nodeId? st3 ["docs", "file"])
      , checkEq "installed snapshot generation 0" (some (0 : UInt64))
          (snap3.map (fun snap => snap.generation))
      , checkBool "no handles open before refresh" st3.handles.handles.isEmpty
          (repr st3.handles.handles) ]

    let refresh1 ← LeanIn.Task.Async.ofIO
      (StateCell.refresh p.cell scopeA (ProviderPlan.ofLayout l2 scopeA))
    let fileStatic2 ← LeanIn.Task.Async.ofIO
      (handler.handle (lookupReq scopeA 0x7205 docsNode "file") ctx)
    let fileProjector2 ← LeanIn.Task.Async.ofIO
      (Projector.handleRequest p (lookupReq scopeA 0x7206 docsNode "file"))
    let freshFileId := ((entryOut? fileStatic2).map (fun e => e.nodeid)).getD 0
    let st4 ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
    let cellFileId ← LeanIn.Task.Async.ofIO (StateCell.nodeId? p.cell ["docs", "file"])
    let step4Cases : List CheckCase :=
      [ checkEq "refresh generation advances to 1" (1 : UInt64) refresh1.report.generation
      , checkBool "refresh changed contains docs/file"
          (refresh1.report.changed.contains ["docs", "file"])
          (repr refresh1.report.changed)
      , checkEq "static and projector lookups return same fresh node id" freshFileId
          (((entryOut? fileProjector2).map (fun e => e.nodeid)).getD 0)
      , checkEq "static and projector lookups return same fresh attr"
          ((entryOut? fileStatic2).map (fun e => e.attr))
          ((entryOut? fileProjector2).map (fun e => e.attr))
      , checkBool "fresh file node id differs from old" (freshFileId != oldFileId)
          s!"fresh={freshFileId}, old={oldFileId}"
      , checkBool "old file node id is retired" (st4.retiredNodeIds.contains oldFileId)
          (repr st4.retiredNodeIds)
      , checkBool "old file node id is permanently retired" (Fuse.Mem.isRetiredNodeId st4 oldFileId)
          s!"retired={repr st4.retiredNodeIds}, old={oldFileId}"
      , checkEq "StateCell reports fresh file node id" (some freshFileId) cellFileId ]
    let openStatic ← LeanIn.Task.Async.ofIO
      (handler.handle (openReq scopeA 0x7207 freshFileId 0) ctx)
    let o1? := openOut? openStatic
    let o1Fh := (o1?.map (fun o => o.fh)).getD 0
    let st5 ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
    let releaseViaProjector ← LeanIn.Task.Async.ofIO
      (Projector.handleRequest p (releaseReq scopeA 0x7208 freshFileId o1Fh))
    let st5b ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
    let step5Cases : List CheckCase :=
      [ checkBool "static handler open returns open reply" o1?.isSome
          (describeResult openStatic)
      , checkBool "static handler open grants backing id 7"
          (match o1? with | some o => o.backingId == 7 | none => false)
          (describeResult openStatic)
      , checkBool "StateCell state contains opened handle at fresh node id"
          (match st5.handles.findHandle? o1Fh with
           | some h => h.nodeId == freshFileId
           | none => false)
          (repr st5.handles.handles)
      , checkResultEq "projector release returns empty" replyOkEmpty releaseViaProjector
      , checkBool "released handle is gone from shared state"
          (st5b.handles.findHandle? o1Fh).isNone (repr st5b.handles.handles) ]
    let openProjector ← LeanIn.Task.Async.ofIO
      (Projector.handleRequest p (openReq scopeA 0x7209 freshFileId 0))
    let o2? := openOut? openProjector
    let o2Fh := (o2?.map (fun o => o.fh)).getD 0
    let readViaStatic ← LeanIn.Task.Async.ofIO
      (handler.handle (readReq scopeA 0x720A freshFileId o2Fh 0 4) ctx)
    let releaseStatic ← LeanIn.Task.Async.ofIO
      (handler.handle (releaseReq scopeA 0x720B freshFileId o2Fh) ctx)
    let st6 ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
    let step6Cases : List CheckCase :=
      [ checkBool "projector open returns open reply" o2?.isSome
          (describeResult openProjector)
      , checkBool "projector open grants backing id 7"
          (match o2? with | some o => o.backingId == 7 | none => false)
          (describeResult openProjector)
      , checkBool "projector open allocates distinct fresh handle" (o2Fh != o1Fh)
          s!"first={o1Fh}, second={o2Fh}"
      , checkErr "static handler read of backing handle returns nosys" .nosys readViaStatic
      , checkResultEq "static handler release returns empty" replyOkEmpty releaseStatic
      , checkBool "released handle is gone from shared state after static release"
          (st6.handles.findHandle? o2Fh).isNone (repr st6.handles.handles) ]
    let closeOk ← LeanIn.Task.Async.ofIO <| (try
        Projector.close p
        pure true
      catch _ => pure false)
    let cases := docsCases ++ fileCases ++ step3Cases ++ step4Cases ++ step5Cases ++
      step6Cases ++ [checkBool "projector closes" closeOk "Projector.close threw"]
    pure { name := "DP2", cases := cases }

-- DP3 --------------------------------------------------------------------------------------

private def dp3Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let r := root / "DP3"
  LeanIn.Task.Async.ofIO (ensureDir r)
  let config : Config := { cacheRoot := r, blockingWorkers := 2 }
  let a1 : Layout :=
    { dirs := [{ path := ["a"], mode := 0o755, openPolicy := .allow }]
      backings := [{ path := ["a", "file"], backingId := 7, size := 4, version := 1,
                     mode := 0o444, openPolicy := .allow }]
      metadata := [{ dir := ["a"], version := 1, fields := [("k", "A")] }] }
  let b1 : Layout :=
    { dirs := [{ path := ["b"], mode := 0o755, openPolicy := .allow }]
      backings := [{ path := ["b", "file"], backingId := 9, size := 6, version := 1,
                     mode := 0o444, openPolicy := .allow }]
      metadata := [{ dir := ["b"], version := 1, fields := [("k", "B")] }] }
  let a2 : Layout :=
    { dirs := [{ path := ["a"], mode := 0o755, openPolicy := .allow }]
      backings := [{ path := ["a", "file"], backingId := 7, size := 4, version := 2,
                     mode := 0o444, openPolicy := .allow }]
      metadata := [{ dir := ["a"], version := 2, fields := [("k", "A2")] }] }
  let b2 : Layout :=
    { dirs := [{ path := ["b"], mode := 0o755, openPolicy := .allow }]
      backings := [{ path := ["b", "file"], backingId := 9, size := 6, version := 2,
                     mode := 0o444, openPolicy := .allow }]
      metadata := [{ dir := ["b"], version := 2, fields := [("k", "B2")] }] }
  let bytesA := bytesOf [0x61, 0x62, 0x63, 0x64]
  let bytesB := bytesOf [0x31, 0x32, 0x33, 0x34, 0x35, 0x36]
  let bytesAA := bytesOf [0x41, 0x41]
  let bytesBB := bytesOf [0x42, 0x42]
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ => do
    if call.scope == scopeA && call.path == ["a", "file"] && call.size == 4 then
      pure (.ok bytesA)
    else if call.scope == scopeB && call.path == ["b", "file"] && call.size == 6 then
      pure (.ok bytesB)
    else
      pure (.error .noent)
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let resources ← LeanIn.Task.Async.ofIO FakeBackingResources.new
  let p ← LeanIn.Task.Async.ofIO
    (Projector.new config a1 fetcher.asFetcher metaSrc.asSource resources.asResources)

  LeanIn.Task.Async.ofIO (Projector.setLayout p scopeA a1)
  LeanIn.Task.Async.ofIO (Projector.setLayout p scopeB b1)
  let _ ← LeanIn.Task.Async.ofIO (Projector.installScope p scopeA)
  let _ ← LeanIn.Task.Async.ofIO (Projector.installScope p scopeB)
  let layoutA ← LeanIn.Task.Async.ofIO (Projector.layoutFor p scopeA)
  let layoutB ← LeanIn.Task.Async.ofIO (Projector.layoutFor p scopeB)
  let snapAStep1 ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
  let snapBStep1 ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeB)
  let statsStep1 ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let expectedMetaA1 : List Provider.MetadataRecord :=
    [{ scope := scopeA, path := ["a"],
       metadata := { version := 1, entries := [("k", "A")] } }]
  let expectedMetaB1 : List Provider.MetadataRecord :=
    [{ scope := scopeB, path := ["b"],
       metadata := { version := 1, entries := [("k", "B")] } }]
  let cases1 : List CheckCase :=
    [ checkEq "layoutFor A is A1" a1 layoutA
    , checkEq "layoutFor B is B1" b1 layoutB
    , checkEq "A snapshot metadata only A" (some expectedMetaA1)
        (snapAStep1.map (fun s => s.metadata))
    , checkBool "A snapshot has no B metadata record"
        (match snapAStep1 with
         | some s => !s.metadata.any (fun rec => rec.scope == scopeB)
         | none => false) "no A snapshot"
    , checkEq "B snapshot metadata only B" (some expectedMetaB1)
        (snapBStep1.map (fun s => s.metadata))
    , checkBool "B snapshot has no A metadata record"
        (match snapBStep1 with
         | some s => !s.metadata.any (fun rec => rec.scope == scopeA)
         | none => false) "no B snapshot"
    , checkEq "stats refreshes after two installs" (2 : Nat) statsStep1.refreshes ]

  let fillA ← LeanIn.Task.Async.ofIO
    (Projector.fillCache p scopeA 0 ["shared", "file"] 1 bytesAA)
  let fillB ← LeanIn.Task.Async.ofIO
    (Projector.fillCache p scopeB 0 ["shared", "file"] 1 bytesBB)
  let sharedPathA := cachePathOrEmpty config scopeA ["shared", "file"] 1
  let sharedPathB := cachePathOrEmpty config scopeB ["shared", "file"] 1
  let snapAStep2 ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
  let snapBStep2 ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeB)
  let statsStep2 ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let expectedSharedA : Provider.CacheEntry :=
    { scope := scopeA, path := ["shared", "file"], version := 1, generation := 0 }
  let expectedSharedB : Provider.CacheEntry :=
    { scope := scopeB, path := ["shared", "file"], version := 1, generation := 0 }
  let sharedABytes ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["shared", "file"] 1 bytesAA)
  let sharedBBytes ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeB ["shared", "file"] 1 bytesBB)
  let cases2 : List CheckCase :=
    [ checkBool "fill A accepted generation 0 written"
        (fillA.accepted && fillA.generation == 0 && fillA.written) (repr fillA)
    , checkBool "fill B accepted generation 0 written"
        (fillB.accepted && fillB.generation == 0 && fillB.written) (repr fillB)
    , checkEq "fill A cache path under scope A" (some sharedPathA) fillA.cachePath
    , checkEq "fill B cache path under scope B" (some sharedPathB) fillB.cachePath
    , checkBool "shared cache paths for A and B are distinct" (sharedPathA != sharedPathB)
        s!"A={sharedPathA}, B={sharedPathB}"
    , checkBool "A shared cache file holds AA" sharedABytes (repr sharedPathA)
    , checkBool "B shared cache file holds BB" sharedBBytes (repr sharedPathB)
    , checkEq "A snapshot cache contains only A entry" (some expectedSharedA)
        (snapAStep2.bind (fun s => Provider.Snapshot.cacheEntry? s ["shared", "file"]))
    , checkEq "B snapshot cache contains only B entry" (some expectedSharedB)
        (snapBStep2.bind (fun s => Provider.Snapshot.cacheEntry? s ["shared", "file"]))
    , checkEq "A snapshot cache has one entry"
        (some (1 : Nat)) (snapAStep2.map (fun s => s.cache.length))
    , checkEq "B snapshot cache has one entry"
        (some (1 : Nat)) (snapBStep2.map (fun s => s.cache.length))
    , checkEq "stats cacheWrites after two fills" (2 : Nat) statsStep2.cacheWrites ]

  let openA ← LeanIn.Task.Async.ofIO (Projector.openFile p scopeA credA ["a", "file"])
  let openB ← LeanIn.Task.Async.ofIO (Projector.openFile p scopeB credB ["b", "file"])
  let recA := (match openA with | .ok rec => some rec | .error _ => none).getD emptyOpenRecord
  let recB := (match openB with | .ok rec => some rec | .error _ => none).getD emptyOpenRecord
  let statsStep3 ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let fetchStep3 ← LeanIn.Task.Async.ofIO fetcher.callList
  let acquiresStep3 ← LeanIn.Task.Async.ofIO resources.acquireList
  let retiresStep3 ← LeanIn.Task.Async.ofIO resources.retireList
  let aCacheBytes ← LeanIn.Task.Async.ofIO (cacheFileHasBytes config scopeA ["a", "file"] 1 bytesA)
  let bCacheBytes ← LeanIn.Task.Async.ofIO (cacheFileHasBytes config scopeB ["b", "file"] 1 bytesB)
  let expectedFetches3 : List FetchCall :=
    [{ scope := scopeA, path := ["a", "file"], size := 4 },
     { scope := scopeB, path := ["b", "file"], size := 6 }]
  let expectedAcquires3 : List AcquireCall :=
    [{ scope := scopeA, path := ["a", "file"], backingId := 7, version := 1, resource := 1 },
     { scope := scopeB, path := ["b", "file"], backingId := 9, version := 1, resource := 2 }]
  let cases3 : List CheckCase :=
    [ checkBool "A open succeeds" (match openA with | .ok _ => true | .error _ => false)
        (repr openA)
    , checkBool "B open succeeds" (match openB with | .ok _ => true | .error _ => false)
        (repr openB)
    , checkEq "fetcher calls are A then B with exact sizes" expectedFetches3 fetchStep3
    , checkEq "stats fetches after two opens" (2 : Nat) statsStep3.fetches
    , checkEq "stats opens after two opens" (2 : Nat) statsStep3.opens
    , checkEq "A open scope" scopeA recA.scope
    , checkEq "A open version" (1 : UInt64) recA.version
    , checkEq "A open backing id" (some (7 : Int32)) recA.backingId
    , checkEq "A open resource" (some (1 : Nat)) recA.resource
    , checkEq "A open retired false" false recA.retired
    , checkEq "A open resourceRetired false" false recA.resourceRetired
    , checkEq "A open node id 2" (2 : UInt64) recA.nodeId
    , checkEq "B open scope" scopeB recB.scope
    , checkEq "B open version" (1 : UInt64) recB.version
    , checkEq "B open backing id" (some (9 : Int32)) recB.backingId
    , checkEq "B open resource" (some (2 : Nat)) recB.resource
    , checkEq "B open retired false" false recB.retired
    , checkEq "B open resourceRetired false" false recB.resourceRetired
    , checkEq "B open node id 3" (3 : UInt64) recB.nodeId
    , checkBool "A and B open node ids are distinct" (recA.nodeId != recB.nodeId)
        s!"A={recA.nodeId}, B={recB.nodeId}"
    , checkBool "A cache file holds 4 fetched bytes" aCacheBytes "cache mismatch"
    , checkBool "B cache file holds 6 fetched bytes" bCacheBytes "cache mismatch"
    , checkEq "resource acquire ledger exact" expectedAcquires3 acquiresStep3
    , checkEq "no resource retired yet" ([] : List Nat) retiresStep3 ]

  let snapB_before ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeB)
  let stBeforeB ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
  let bDirIdBefore := Fuse.Mem.nodeId? stBeforeB ["b"]
  let bFileIdBefore := Fuse.Mem.nodeId? stBeforeB ["b", "file"]
  let bSharedBefore ← LeanIn.Task.Async.ofIO
    (cacheFileBytes? config scopeB ["shared", "file"] 1)
  let bFileBefore ← LeanIn.Task.Async.ofIO (cacheFileBytes? config scopeB ["b", "file"] 1)
  let bRecordBefore ← LeanIn.Task.Async.ofIO (Projector.openRecord? p recB.fh)

  LeanIn.Task.Async.ofIO (Projector.setLayout p scopeA a2)
  let refreshA ← Projector.refreshScope p scopeA
  let resA := (refreshResult? refreshA).getD emptyRefreshResult
  let snapAAfter5 ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
  let snapBAfterA ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeB)
  let stAfterA ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
  let aRecordAfterA ← LeanIn.Task.Async.ofIO (Projector.openRecord? p recA.fh)
  let bRecordAfterA ← LeanIn.Task.Async.ofIO (Projector.openRecord? p recB.fh)
  let retiresAfterA ← LeanIn.Task.Async.ofIO resources.retireList
  let fetchAfterA ← LeanIn.Task.Async.ofIO fetcher.callList
  let aOldCacheAbsent ← LeanIn.Task.Async.ofIO
    (cacheFileAbsent config scopeA ["a", "file"] 1)
  let aSharedAfterA ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["shared", "file"] 1 bytesAA)
  let bSharedAfterA ← LeanIn.Task.Async.ofIO
    (cacheFileBytes? config scopeB ["shared", "file"] 1)
  let bFileAfterA ← LeanIn.Task.Async.ofIO
    (cacheFileBytes? config scopeB ["b", "file"] 1)
  let layoutBAfterA ← LeanIn.Task.Async.ofIO (Projector.layoutFor p scopeB)
  let statsAfterA ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let expectedChangedA : List Provider.Path := [["a", ".metadata.json"], ["a", "file"]]
  let expectedBackingA2 : BackingSpec :=
    { path := ["a", "file"], backingId := 7, size := 4, version := 2,
      mode := 0o444, openPolicy := .allow }
  let expectedMetaA2 : List Provider.MetadataRecord :=
    [{ scope := scopeA, path := ["a"],
       metadata := { version := 2, entries := [("k", "A2")] } }]
  let cases45 : List CheckCase :=
    [ refreshOkCase "refreshScope A succeeds" refreshA
    , checkEq "A refresh report generation 1" (1 : UInt64) resA.report.generation
    , checkBool "A refresh changed contains metadata path"
        (resA.effects.changed.contains ["a", ".metadata.json"])
        (repr resA.effects.changed)
    , checkBool "A refresh changed contains backing path"
        (resA.effects.changed.contains ["a", "file"]) (repr resA.effects.changed)
    , checkBool "A refresh changed lists both expected paths"
        (expectedChangedA.all (fun p => resA.effects.changed.contains p))
        (repr resA.effects.changed)
    , checkEq "A refresh changedBackings is A2 backing" [expectedBackingA2]
        resA.effects.changedBackings
    , checkBool "A refresh metadataChanged contains docs metadata"
        (resA.effects.metadataChanged.contains ["a", ".metadata.json"])
        (repr resA.effects.metadataChanged)
    , checkEq "A snapshot generation after refresh" (some (1 : UInt64))
        (snapAAfter5.map (fun s => s.generation))
    , checkEq "A snapshot metadata after refresh" (some expectedMetaA2)
        (snapAAfter5.map (fun s => s.metadata))
    , checkBool "A old open record retired" (aRecordAfterA.map (fun r => r.retired) == some true)
        (repr aRecordAfterA)
    , checkBool "A old open record resource retired"
        (aRecordAfterA.map (fun r => r.resourceRetired) == some true) (repr aRecordAfterA)
    , checkBool "B captured open record retired false after A refresh"
        (bRecordAfterA.map (fun r => r.retired) == some false) (repr bRecordAfterA)
    , checkBool "B captured open record resourceRetired false after A refresh"
        (bRecordAfterA.map (fun r => r.resourceRetired) == some false) (repr bRecordAfterA)
    , checkEq "resource retire ledger after A refresh" [1] retiresAfterA
    , checkBool "A old cache file removed" aOldCacheAbsent "old A cache still present"
    , checkBool "A shared cache file remains AA" aSharedAfterA "shared A cache changed"
    , checkEq "B snapshot unchanged by A refresh" snapB_before snapBAfterA
    , checkEq "B directory node id unchanged" bDirIdBefore
        (Fuse.Mem.nodeId? stAfterA ["b"])
    , checkEq "B file node id unchanged" bFileIdBefore
        (Fuse.Mem.nodeId? stAfterA ["b", "file"])
    , checkEq "B open record unchanged by A refresh" bRecordBefore bRecordAfterA
    , checkEq "B shared cache bytes unchanged" bSharedBefore bSharedAfterA
    , checkEq "B b file cache bytes unchanged" bFileBefore bFileAfterA
    , checkEq "B fetcher call count unchanged at one"
        (1 : Nat) ((fetchAfterA.filter (fun c => c.scope == scopeB)).length)
    , checkEq "B retire unaffected by A refresh" [1] retiresAfterA
    , checkEq "layoutFor B still B1" b1 layoutBAfterA
    , checkEq "stats refreshes after A refresh" (3 : Nat) statsAfterA.refreshes
    , checkEq "stats retiredHandles after A refresh" (1 : Nat) statsAfterA.retiredHandles
    , checkEq "stats retiredBackings after A refresh" (1 : Nat) statsAfterA.retiredBackings
    , checkEq "stats fetches after A refresh" (2 : Nat) statsAfterA.fetches
    , checkEq "stats cacheWrites after A refresh" (4 : Nat) statsAfterA.cacheWrites ]

  let aRecordBeforeB := aRecordAfterA
  LeanIn.Task.Async.ofIO (Projector.setLayout p scopeB b2)
  let refreshB ← Projector.refreshScope p scopeB
  let resB := (refreshResult? refreshB).getD emptyRefreshResult
  let snapAAfterB ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
  let snapBAfterB ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeB)
  let aRecordAfterB ← LeanIn.Task.Async.ofIO (Projector.openRecord? p recA.fh)
  let bRecordAfterB ← LeanIn.Task.Async.ofIO (Projector.openRecord? p recB.fh)
  let retiresAfterB ← LeanIn.Task.Async.ofIO resources.retireList
  let bOldCacheAbsent ← LeanIn.Task.Async.ofIO
    (cacheFileAbsent config scopeB ["b", "file"] 1)
  let aOldCacheStillAbsent ← LeanIn.Task.Async.ofIO
    (cacheFileAbsent config scopeA ["a", "file"] 1)
  let aSharedAfterB ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["shared", "file"] 1 bytesAA)
  let statsAfterB ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let noTmpAfterB ← LeanIn.Task.Async.ofIO (noTmpUnder r)
  let expectedMetaB2 : List Provider.MetadataRecord :=
    [{ scope := scopeB, path := ["b"],
       metadata := { version := 2, entries := [("k", "B2")] } }]
  let closeOk ← LeanIn.Task.Async.ofIO <| (try
      Projector.close p
      pure true
    catch _ => pure false)
  let cases6 : List CheckCase :=
    [ refreshOkCase "refreshScope B succeeds" refreshB
    , checkEq "B refresh report generation 1" (1 : UInt64) resB.report.generation
    , checkEq "B snapshot metadata after refresh" (some expectedMetaB2)
        (snapBAfterB.map (fun s => s.metadata))
    , checkEq "resource retire ledger after B refresh" [1, 2] retiresAfterB
    , checkBool "B open record retired after B refresh"
        (bRecordAfterB.map (fun r => r.retired) == some true) (repr bRecordAfterB)
    , checkBool "B open record resource retired after B refresh"
        (bRecordAfterB.map (fun r => r.resourceRetired) == some true) (repr bRecordAfterB)
    , checkBool "B old cache file removed" bOldCacheAbsent "old B cache still present"
    , checkEq "A snapshot unchanged by B refresh" snapAAfter5 snapAAfterB
    , checkEq "A open record retirement flags unchanged by B refresh"
        aRecordBeforeB aRecordAfterB
    , checkBool "A old cache still absent after B refresh" aOldCacheStillAbsent
        "A cache reappeared"
    , checkBool "A shared cache unchanged after B refresh" aSharedAfterB
        "shared A cache changed"
    , checkEq "stats refreshes after B refresh" (4 : Nat) statsAfterB.refreshes
    , checkEq "stats retiredHandles after B refresh" (2 : Nat) statsAfterB.retiredHandles
    , checkEq "stats retiredBackings after B refresh" (2 : Nat) statsAfterB.retiredBackings
    , checkBool "no temporary files remain after B refresh" noTmpAfterB
        "temporary file present"
    , checkBool "projector closes" closeOk "Projector.close threw" ]
  pure { name := "DP3", cases := cases1 ++ cases2 ++ cases3 ++ cases45 ++ cases6 }

private def expectedFillResult (accepted : Bool) (generation : UInt64) (written : Bool)
    (cachePath : Option System.FilePath) : FillResult :=
  { accepted := accepted, generation := generation, written := written, cachePath := cachePath }

private def findOpenRecord? (records : List OpenRecord) (fh : UInt64) : Option OpenRecord :=
  records.find? (fun record => record.fh == fh)

private def readDataSizeEquals (observed : Except Fuse.Errno Fuse.Reply)
    (expected : ByteArray) : Bool :=
  match dataOut? observed with
  | some data => data == expected && data.size == expected.size
  | none => false

private def metadataSpec? (layout : Layout) (dir : Provider.Path) : Option MetadataSpec :=
  Layout.metadataSpec? layout dir

-- DP4 --------------------------------------------------------------------------------------

private def dp4Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let r := root / "DP4"
  LeanIn.Task.Async.ofIO (ensureDir r)
  let config : Config := { cacheRoot := r, blockingWorkers := 2 }
  let v1 : Layout :=
    { dirs :=
        [{ path := ["keep"], mode := 0o755, openPolicy := .allow },
         { path := ["chg"], mode := 0o755, openPolicy := .allow },
         { path := ["rem"], mode := 0o755, openPolicy := .allow }]
      backings :=
        [{ path := ["keep", "file"], backingId := 11, size := 3, version := 1,
           mode := 0o444, openPolicy := .allow },
         { path := ["chg", "file"], backingId := 12, size := 3, version := 1,
           mode := 0o444, openPolicy := .allow },
         { path := ["rem", "file"], backingId := 13, size := 3, version := 1,
           mode := 0o444, openPolicy := .allow }] }
  let v2 : Layout :=
    { dirs := v1.dirs
      backings :=
        [{ path := ["keep", "file"], backingId := 11, size := 3, version := 1,
           mode := 0o444, openPolicy := .allow },
         { path := ["chg", "file"], backingId := 12, size := 3, version := 2,
           mode := 0o444, openPolicy := .allow }] }
  let bytesKeep := bytesOf [0x4B, 0x4B, 0x4B]
  let bytesChg := bytesOf [0x43, 0x43, 0x43]
  let bytesRem := bytesOf [0x52, 0x52, 0x52]
  let staleBytes := bytesOf [0x53, 0x53, 0x53]
  let staleNew := bytesOf [0x54]
  let newBytes := bytesOf [0x4E, 0x4E, 0x4E]
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.error .noent)
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let resources ← LeanIn.Task.Async.ofIO FakeBackingResources.new
  let p ← LeanIn.Task.Async.ofIO
    (Projector.new config v1 fetcher.asFetcher metaSrc.asSource resources.asResources)
  let _ ← LeanIn.Task.Async.ofIO (Projector.installScope p scopeA)

  let keepPath := cachePathOrEmpty config scopeA ["keep", "file"] 1
  let chgPath := cachePathOrEmpty config scopeA ["chg", "file"] 1
  let remPath := cachePathOrEmpty config scopeA ["rem", "file"] 1
  let fillKeep ← LeanIn.Task.Async.ofIO
    (Projector.fillCache p scopeA 0 ["keep", "file"] 1 bytesKeep)
  let fillChg ← LeanIn.Task.Async.ofIO
    (Projector.fillCache p scopeA 0 ["chg", "file"] 1 bytesChg)
  let fillRem ← LeanIn.Task.Async.ofIO
    (Projector.fillCache p scopeA 0 ["rem", "file"] 1 bytesRem)
  let statsInitial ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let snapInitial ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
  let keepFileInitial ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["keep", "file"] 1 bytesKeep)
  let chgFileInitial ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["chg", "file"] 1 bytesChg)
  let remFileInitial ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["rem", "file"] 1 bytesRem)
  let expectedKeepEntry : Provider.CacheEntry :=
    { scope := scopeA, path := ["keep", "file"], version := 1, generation := 0 }
  let expectedChgEntry : Provider.CacheEntry :=
    { scope := scopeA, path := ["chg", "file"], version := 1, generation := 0 }
  let expectedRemEntry : Provider.CacheEntry :=
    { scope := scopeA, path := ["rem", "file"], version := 1, generation := 0 }
  let initialEntriesOk :=
    match snapInitial with
    | some snap =>
      snap.generation == 0 && snap.cache.length == 3 &&
        snap.cache.all (fun entry => entry.scope == scopeA) &&
        Provider.Snapshot.cacheEntry? snap ["keep", "file"] == some expectedKeepEntry &&
        Provider.Snapshot.cacheEntry? snap ["chg", "file"] == some expectedChgEntry &&
        Provider.Snapshot.cacheEntry? snap ["rem", "file"] == some expectedRemEntry
    | none => false
  let cases1 : List CheckCase :=
    [ checkBool "initial keep fill result"
        (fillKeep == expectedFillResult true 0 true (some keepPath)) (repr fillKeep)
    , checkBool "initial chg fill result"
        (fillChg == expectedFillResult true 0 true (some chgPath)) (repr fillChg)
    , checkBool "initial rem fill result"
        (fillRem == expectedFillResult true 0 true (some remPath)) (repr fillRem)
    , checkBool "initial keep cache file exact bytes" keepFileInitial (repr keepPath)
    , checkBool "initial chg cache file exact bytes" chgFileInitial (repr chgPath)
    , checkBool "initial rem cache file exact bytes" remFileInitial (repr remPath)
    , checkEq "initial stats cacheWrites" (3 : Nat) statsInitial.cacheWrites
    , checkEq "initial stats staleFills" (0 : Nat) statsInitial.staleFills
    , checkEq "initial stats refreshes" (1 : Nat) statsInitial.refreshes
    , checkEq "initial stats fetches" (0 : Nat) statsInitial.fetches
    , checkBool "initial snapshot cache entries and generation" initialEntriesOk
        (repr snapInitial) ]

  LeanIn.Task.Async.ofIO (Projector.setLayout p scopeA v2)
  let refreshV2 ← Projector.refreshScope p scopeA
  let resV2 := (refreshResult? refreshV2).getD emptyRefreshResult
  let snapV2 ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
  let statsV2 ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let keepFileV2 ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["keep", "file"] 1 bytesKeep)
  let chgV1Absent ← LeanIn.Task.Async.ofIO (cacheFileAbsent config scopeA ["chg", "file"] 1)
  let remV1Absent ← LeanIn.Task.Async.ofIO (cacheFileAbsent config scopeA ["rem", "file"] 1)
  let noTmpV2 ← LeanIn.Task.Async.ofIO (noTmpUnder r)
  let expectedChgV2 : BackingSpec :=
    { path := ["chg", "file"], backingId := 12, size := 3, version := 2,
      mode := 0o444, openPolicy := .allow }
  let expectedRemV1 : BackingSpec :=
    { path := ["rem", "file"], backingId := 13, size := 3, version := 1,
      mode := 0o444, openPolicy := .allow }
  let cases2 : List CheckCase :=
    [ refreshOkCase "refreshScope A V2 succeeds" refreshV2
    , checkEq "V2 report generation 1" (1 : UInt64) resV2.report.generation
    , checkEq "V2 effects generation 1" (1 : UInt64) resV2.effects.generation
    , checkEq "V2 effects changed exact" [["chg", "file"]] resV2.effects.changed
    , checkEq "V2 effects removed exact" [["rem", "file"]] resV2.effects.removed
    , checkEq "V2 effects invalidatedCache exact"
        [["chg", "file"], ["rem", "file"]] resV2.effects.invalidatedCache
    , checkEq "V2 effects invalidatedCacheKeys exact"
        [(["chg", "file"], (1 : UInt64)), (["rem", "file"], (1 : UInt64))]
        resV2.effects.invalidatedCacheKeys
    , checkEq "V2 effects changedBackings exact" [expectedChgV2]
        resV2.effects.changedBackings
    , checkEq "V2 effects removedBackings exact" [expectedRemV1]
        resV2.effects.removedBackings
    , checkEq "V2 effects pendingFills exact" [(["chg", "file"], (2 : UInt64))]
        resV2.effects.pendingFills
    , checkEq "V2 effects pendingFillGeneration" (1 : UInt64)
        resV2.effects.pendingFillGeneration
    , checkEq "V2 effects retiredHandles empty" ([] : List UInt64)
        resV2.effects.retiredHandles
    , checkEq "V2 effects retiredBackings empty" ([] : List Nat)
        resV2.effects.retiredBackings
    , checkEq "V2 effects metadataChanged empty" ([] : List Provider.Path)
        resV2.effects.metadataChanged
    , checkEq "V2 snapshot generation 1" (some (1 : UInt64))
        (snapV2.map (fun s => s.generation))
    , checkBool "V2 snapshot dropped changed and removed cache entries"
        (match snapV2 with
         | some snap =>
           Provider.Snapshot.cacheEntry? snap ["chg", "file"] == none &&
             Provider.Snapshot.cacheEntry? snap ["rem", "file"] == none
         | none => false) (repr snapV2)
    , checkEq "V2 snapshot preserves unchanged keep cache entry" (some expectedKeepEntry)
        (snapV2.bind (fun snap => Provider.Snapshot.cacheEntry? snap ["keep", "file"]))
    , checkBool "V2 old chg cache file absent" chgV1Absent "chg v1 present"
    , checkBool "V2 old rem cache file absent" remV1Absent "rem v1 present"
    , checkBool "V2 keep cache file unchanged" keepFileV2 "keep cache changed"
    , checkBool "V2 no temporary files remain" noTmpV2 "temporary file present"
    , checkEq "V2 stats cacheWrites" (3 : Nat) statsV2.cacheWrites ]

  let snapBeforeStale ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
  let staleChg ← LeanIn.Task.Async.ofIO
    (Projector.fillCache p scopeA 0 ["chg", "file"] 2 staleBytes)
  let staleNew ← LeanIn.Task.Async.ofIO
    (Projector.fillCache p scopeA 0 ["new", "file"] 1 staleNew)
  let snapAfterStale ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
  let statsAfterStale ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let chgV2AbsentStale ← LeanIn.Task.Async.ofIO
    (cacheFileAbsent config scopeA ["chg", "file"] 2)
  let newV1AbsentStale ← LeanIn.Task.Async.ofIO
    (cacheFileAbsent config scopeA ["new", "file"] 1)
  let cases3 : List CheckCase :=
    [ checkBool "stale chg fill result"
        (staleChg == expectedFillResult false 1 false none) (repr staleChg)
    , checkBool "stale new fill result"
        (staleNew == expectedFillResult false 1 false none) (repr staleNew)
    , checkBool "stale chg writes no v2 file" chgV2AbsentStale "chg v2 file exists"
    , checkBool "stale new writes no v1 file" newV1AbsentStale "new v1 file exists"
    , checkEq "stale fills leave snapshot unchanged" snapBeforeStale snapAfterStale
    , checkEq "stats staleFills after stale calls" (2 : Nat) statsAfterStale.staleFills
    , checkEq "stats cacheWrites unchanged by stale calls" (3 : Nat)
        statsAfterStale.cacheWrites ]

  let chgV2Path := cachePathOrEmpty config scopeA ["chg", "file"] 2
  let fillNewV2 ← LeanIn.Task.Async.ofIO
    (Projector.fillCache p scopeA 1 ["chg", "file"] 2 newBytes)
  let snapFinal ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
  let statsFinal ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let chgV2FileFinal ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["chg", "file"] 2 newBytes)
  let keepFileFinal ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["keep", "file"] 1 bytesKeep)
  let expectedChgEntryV2 : Provider.CacheEntry :=
    { scope := scopeA, path := ["chg", "file"], version := 2, generation := 1 }
  let noTmpFinal ← LeanIn.Task.Async.ofIO (noTmpUnder r)
  let closeOk ← LeanIn.Task.Async.ofIO <| (try
      Projector.close p
      pure true
    catch _ => pure false)
  let cases4 : List CheckCase :=
    [ checkBool "current fill accepted at generation 1"
        (fillNewV2 == expectedFillResult true 1 true (some chgV2Path)) (repr fillNewV2)
    , checkBool "current fill writes new chg v2 bytes" chgV2FileFinal "chg v2 bytes differ"
    , checkEq "current fill updates snapshot chg entry" (some expectedChgEntryV2)
        (snapFinal.bind (fun snap => Provider.Snapshot.cacheEntry? snap ["chg", "file"]))
    , checkEq "current fill preserves keep cache entry" (some expectedKeepEntry)
        (snapFinal.bind (fun snap => Provider.Snapshot.cacheEntry? snap ["keep", "file"]))
    , checkBool "current fill preserves keep cache file" keepFileFinal "keep file changed"
    , checkEq "final stats staleFills" (2 : Nat) statsFinal.staleFills
    , checkEq "final stats cacheWrites" (4 : Nat) statsFinal.cacheWrites
    , checkEq "final stats fetches" (0 : Nat) statsFinal.fetches
    , checkEq "final stats refreshes" (2 : Nat) statsFinal.refreshes
    , checkBool "final no temporary files remain" noTmpFinal "temporary file present"
    , checkBool "projector closes" closeOk "Projector.close threw" ]
  pure { name := "DP4", cases := cases1 ++ cases2 ++ cases3 ++ cases4 }

-- DP5 --------------------------------------------------------------------------------------

private def dp5Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let r := root / "DP5"
  LeanIn.Task.Async.ofIO (ensureDir r)
  let config : Config := { cacheRoot := r, blockingWorkers := 2 }
  let metaV1 : Provider.Metadata := { version := 1, entries := [("k", "old")] }
  let metaV2 : Provider.Metadata := { version := 2, entries := [("k", "new")] }
  let renderedV1 := Provider.Metadata.renderJson metaV1
  let renderedV2 := Provider.Metadata.renderJson metaV2
  let expectedRenderedV1 := utf8Bytes "{\"version\":1,\"entries\":[[\"k\",\"old\"]]}"
  let expectedRenderedV2 := utf8Bytes "{\"version\":2,\"entries\":[[\"k\",\"new\"]]}"
  let v1 : Layout :=
    { dirs := [{ path := ["docs"], mode := 0o755, openPolicy := .allow }]
      backings :=
        [{ path := ["docs", "changed"], backingId := 21, size := 4, version := 1,
           mode := 0o444, openPolicy := .allow },
         { path := ["docs", "removed"], backingId := 22, size := 5, version := 1,
           mode := 0o444, openPolicy := .allow }]
      metadata := [{ dir := ["docs"], version := 1, fields := [("k", "old")] }] }
  let v2 : Layout :=
    { dirs := [{ path := ["docs"], mode := 0o755, openPolicy := .allow }]
      backings :=
        [{ path := ["docs", "changed"], backingId := 23, size := 4, version := 2,
           mode := 0o444, openPolicy := .allow }]
      metadata := [{ dir := ["docs"], version := 2, fields := [("k", "new")] }] }
  let bytesAAAA := bytesOf [0x41, 0x41, 0x41, 0x41]
  let bytesBBBB := bytesOf [0x42, 0x42, 0x42, 0x42]
  let bytesRemoved := bytesOf [0x52, 0x52, 0x52, 0x52, 0x52]
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call index => do
    if call.scope == scopeA && call.path == ["docs", "changed"] && call.size == 4 then
      if index == 1 then pure (.ok bytesAAAA)
      else if index == 2 then pure (.ok bytesBBBB)
      else pure (.error .io)
    else if call.scope == scopeA && call.path == ["docs", "removed"] && call.size == 5 then
      pure (.ok bytesRemoved)
    else
      pure (.error .noent)
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let resources ← LeanIn.Task.Async.ofIO FakeBackingResources.new
  let p ← LeanIn.Task.Async.ofIO
    (Projector.new config v1 fetcher.asFetcher metaSrc.asSource resources.asResources)
  let _ ← LeanIn.Task.Async.ofIO (Projector.installScope p scopeA)

  let openChanged ← LeanIn.Task.Async.ofIO
    (Projector.openFile p scopeA credA ["docs", "changed"])
  let openRemoved ← LeanIn.Task.Async.ofIO
    (Projector.openFile p scopeA credA ["docs", "removed"])
  let openMeta ← LeanIn.Task.Async.ofIO
    (Projector.openFile p scopeA credA ["docs", ".metadata.json"])
  let asRecord (result : Except Fuse.Errno OpenRecord) : OpenRecord :=
    (match result with | .ok rec => some rec | .error _ => none).getD emptyOpenRecord
  let recChanged := asRecord openChanged
  let recRemoved := asRecord openRemoved
  let recMeta := asRecord openMeta
  let records1 ← LeanIn.Task.Async.ofIO (Projector.openRecords p)
  let readMeta1 ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p
      (readReq scopeA 0x7501 recMeta.nodeId recMeta.fh 0
        (UInt32.ofNat renderedV1.size)))
  let fetch1 ← LeanIn.Task.Async.ofIO fetcher.callList
  let acquires1 ← LeanIn.Task.Async.ofIO resources.acquireList
  let stats1 ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let changedCache1 ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["docs", "changed"] 1 bytesAAAA)
  let removedCache1 ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["docs", "removed"] 1 bytesRemoved)
  let expectedChanged : OpenRecord :=
    { scope := scopeA, fh := 1, nodeId := 2, path := ["docs", "changed"],
      storagePath := ["docs", "changed"], version := 1, backingId := some 21,
      resource := some 1, resourceRetired := false, retired := false }
  let expectedRemoved : OpenRecord :=
    { scope := scopeA, fh := 2, nodeId := 3, path := ["docs", "removed"],
      storagePath := ["docs", "removed"], version := 1, backingId := some 22,
      resource := some 2, resourceRetired := false, retired := false }
  let expectedMeta : OpenRecord :=
    { scope := scopeA, fh := 3, nodeId := 4, path := ["docs", ".metadata.json"],
      storagePath := ["docs", ".metadata.json"], version := 1, backingId := none,
      resource := none, resourceRetired := false, retired := false }
  let expectedFetches1 : List FetchCall :=
    [{ scope := scopeA, path := ["docs", "changed"], size := 4 },
     { scope := scopeA, path := ["docs", "removed"], size := 5 }]
  let expectedAcquires1 : List AcquireCall :=
    [{ scope := scopeA, path := ["docs", "changed"], backingId := 21, version := 1,
       resource := 1 },
     { scope := scopeA, path := ["docs", "removed"], backingId := 22, version := 1,
       resource := 2 }]
  let cases1 : List CheckCase :=
    [ checkBytesEq "rendered V1 metadata matches exact bytes" expectedRenderedV1 renderedV1
    , checkBytesEq "rendered V2 metadata matches exact bytes" expectedRenderedV2 renderedV2
    , checkBool "changed open succeeds" (match openChanged with | .ok _ => true | .error _ => false)
        (repr openChanged)
    , checkBool "removed open succeeds" (match openRemoved with | .ok _ => true | .error _ => false)
        (repr openRemoved)
    , checkBool "metadata open succeeds" (match openMeta with | .ok _ => true | .error _ => false)
        (repr openMeta)
    , checkEq "old changed open record exact" expectedChanged recChanged
    , checkEq "old removed open record exact" expectedRemoved recRemoved
    , checkEq "old metadata open record exact" expectedMeta recMeta
    , checkEq "open records list exact" [expectedChanged, expectedRemoved, expectedMeta] records1
    , checkEq "first fetcher calls exact" expectedFetches1 fetch1
    , checkEq "first resource acquires exact" expectedAcquires1 acquires1
    , checkDataEq "old metadata READ returns rendered V1" renderedV1 readMeta1
    , checkBool "changed v1 cache file holds fetched bytes" changedCache1 "cache mismatch"
    , checkBool "removed v1 cache file holds fetched bytes" removedCache1 "cache mismatch"
    , checkEq "stats opens after three opens" (3 : Nat) stats1.opens
    , checkEq "stats fetches after two backing opens" (2 : Nat) stats1.fetches
    , checkEq "stats cacheWrites after two backing opens" (2 : Nat) stats1.cacheWrites
    , checkEq "stats retiredBackings initially zero" (0 : Nat) stats1.retiredBackings ]

  LeanIn.Task.Async.ofIO (Projector.setLayout p scopeA v2)
  let refreshV2 ← Projector.refreshScope p scopeA
  let resV2 := (refreshResult? refreshV2).getD emptyRefreshResult
  let records2 ← LeanIn.Task.Async.ofIO (Projector.openRecords p)
  let state2 ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
  let snap2 ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
  let retires2 ← LeanIn.Task.Async.ofIO resources.retireList
  let stats2 ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let changedV1Absent ← LeanIn.Task.Async.ofIO
    (cacheFileAbsent config scopeA ["docs", "changed"] 1)
  let removedV1Absent ← LeanIn.Task.Async.ofIO
    (cacheFileAbsent config scopeA ["docs", "removed"] 1)
  let expectedChangedV2 : BackingSpec :=
    { path := ["docs", "changed"], backingId := 23, size := 4, version := 2,
      mode := 0o444, openPolicy := .allow }
  let expectedRemovedV1 : BackingSpec :=
    { path := ["docs", "removed"], backingId := 22, size := 5, version := 1,
      mode := 0o444, openPolicy := .allow }
  let expectedMetaSpecV2 : MetadataSpec :=
    { dir := ["docs"], version := 2, fields := [("k", "new")] }
  let rChanged2? := findOpenRecord? records2 1
  let rRemoved2? := findOpenRecord? records2 2
  let rMeta2? := findOpenRecord? records2 3
  let expectedSnapshotMeta : List Provider.MetadataRecord :=
    [{ scope := scopeA, path := ["docs"], metadata := metaV2 }]
  let cases2 : List CheckCase :=
    [ refreshOkCase "refreshScope A V2 succeeds" refreshV2
    , checkEq "V2 report generation 1" (1 : UInt64) resV2.report.generation
    , checkEq "V2 effects generation 1" (1 : UInt64) resV2.effects.generation
    , checkBool "V2 effects changed contains metadata path"
        (resV2.effects.changed.contains ["docs", ".metadata.json"])
        (repr resV2.effects.changed)
    , checkBool "V2 effects changed contains changed backing path"
        (resV2.effects.changed.contains ["docs", "changed"])
        (repr resV2.effects.changed)
    , checkEq "V2 effects removed exact" [["docs", "removed"]] resV2.effects.removed
    , checkEq "V2 effects metadataChanged exact" [["docs", ".metadata.json"]]
        resV2.effects.metadataChanged
    , checkEq "V2 effects metadataUpdated exact" [expectedMetaSpecV2]
        resV2.effects.metadataUpdated
    , checkEq "V2 effects metadataRemoved empty" ([] : List Provider.Path)
        resV2.effects.metadataRemoved
    , checkEq "V2 effects changedBackings exact" [expectedChangedV2]
        resV2.effects.changedBackings
    , checkEq "V2 effects removedBackings exact" [expectedRemovedV1]
        resV2.effects.removedBackings
    , checkEq "V2 effects pendingFills exact" [(["docs", "changed"], (2 : UInt64))]
        resV2.effects.pendingFills
    , checkEq "V2 effects pendingFillGeneration" (1 : UInt64)
        resV2.effects.pendingFillGeneration
    , checkEq "V2 effects retiredHandles exact" [1, 2, 3] resV2.effects.retiredHandles
    , checkEq "V2 effects retiredBackings exact" [1, 2] resV2.effects.retiredBackings
    , checkEq "resource retire ledger after refresh" [1, 2] retires2
    , checkBool "old changed record retired and resource retired"
        (rChanged2?.map (fun r => r.retired && r.resourceRetired) == some true)
        (repr rChanged2?)
    , checkBool "old removed record retired and resource retired"
        (rRemoved2?.map (fun r => r.retired && r.resourceRetired) == some true)
        (repr rRemoved2?)
    , checkBool "old metadata record retired with no resource"
        (match rMeta2? with
         | some r => r.retired && r.resource.isNone
         | none => false) (repr rMeta2?)
    , checkBool "old changed node id 2 retired permanently"
        (state2.retiredNodeIds.contains 2 && Fuse.Mem.isRetiredNodeId state2 2)
        (repr state2.retiredNodeIds)
    , checkBool "old removed node id 3 retired permanently"
        (state2.retiredNodeIds.contains 3 && Fuse.Mem.isRetiredNodeId state2 3)
        (repr state2.retiredNodeIds)
    , checkBool "old metadata node id 4 retired permanently"
        (state2.retiredNodeIds.contains 4 && Fuse.Mem.isRetiredNodeId state2 4)
        (repr state2.retiredNodeIds)
    , checkEq "old changed path binding dropped" (none : Option UInt64)
        (Fuse.Mem.nodeId? state2 ["docs", "changed"])
    , checkEq "old removed path binding dropped" (none : Option UInt64)
        (Fuse.Mem.nodeId? state2 ["docs", "removed"])
    , checkEq "old metadata path binding dropped" (none : Option UInt64)
        (Fuse.Mem.nodeId? state2 ["docs", ".metadata.json"])
    , checkBool "old changed v1 cache file absent" changedV1Absent "still present"
    , checkBool "old removed v1 cache file absent" removedV1Absent "still present"
    , checkEq "snapshot metadata version 2 fields new" (some expectedSnapshotMeta)
        (snap2.map (fun s => s.metadata))
    , checkEq "stats retiredHandles after refresh" (3 : Nat) stats2.retiredHandles
    , checkEq "stats retiredBackings after refresh" (2 : Nat) stats2.retiredBackings ]

  let readOldMeta3 ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p
      (readReq scopeA 0x7502 recMeta.nodeId recMeta.fh 0
        (UInt32.ofNat renderedV1.size)))
  let openNewMeta ← LeanIn.Task.Async.ofIO
    (Projector.openFile p scopeA credA ["docs", ".metadata.json"])
  let recMetaV2 := asRecord openNewMeta
  let stateAfterNewMeta ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
  let readNewMeta ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p
      (readReq scopeA 0x7503 recMetaV2.nodeId recMetaV2.fh 0
        (UInt32.ofNat renderedV2.size)))
  let openNewChanged ← LeanIn.Task.Async.ofIO
    (Projector.openFile p scopeA credA ["docs", "changed"])
  let recNewChanged := asRecord openNewChanged
  let stateAfterNewChanged ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
  let fetch3 ← LeanIn.Task.Async.ofIO fetcher.callList
  let acquires3 ← LeanIn.Task.Async.ofIO resources.acquireList
  let changedV2Bytes ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["docs", "changed"] 2 bytesBBBB)
  let openRemovedAgain ← LeanIn.Task.Async.ofIO
    (Projector.openFile p scopeA credA ["docs", "removed"])
  let fetchAfterRemoved ← LeanIn.Task.Async.ofIO fetcher.callList
  let acquiresAfterRemoved ← LeanIn.Task.Async.ofIO resources.acquireList
  let recordsAfterRemoved ← LeanIn.Task.Async.ofIO (Projector.openRecords p)
  let stats3 ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let expectedFetches3 : List FetchCall :=
    [{ scope := scopeA, path := ["docs", "changed"], size := 4 },
     { scope := scopeA, path := ["docs", "removed"], size := 5 },
     { scope := scopeA, path := ["docs", "changed"], size := 4 }]
  let expectedAcquires3 : List AcquireCall :=
    expectedAcquires1 ++
      [{ scope := scopeA, path := ["docs", "changed"], backingId := 23, version := 2,
         resource := 3 }]
  let cases3 : List CheckCase :=
    [ checkDataEq "old metadata handle still reads pinned V1" renderedV1 readOldMeta3
    , checkBool "new metadata open succeeds"
        (match openNewMeta with | .ok _ => true | .error _ => false) (repr openNewMeta)
    , checkEq "new metadata version 2" (2 : UInt64) recMetaV2.version
    , checkEq "new metadata backing id none" (none : Option Int32) recMetaV2.backingId
    , checkEq "new metadata resource none" (none : Option Nat) recMetaV2.resource
    , checkEq "new metadata storage path" ["docs", ".metadata.json"] recMetaV2.storagePath
    , checkEq "new metadata fh 4" (4 : UInt64) recMetaV2.fh
    , checkBool "new metadata node id fresh and not equal old 4"
        (recMetaV2.nodeId != 4) s!"new={recMetaV2.nodeId}"
    , checkBool "new metadata node id not retired"
        (!Fuse.Mem.isRetiredNodeId stateAfterNewMeta recMetaV2.nodeId)
        (repr stateAfterNewMeta.retiredNodeIds)
    , checkBool "new metadata READ returns rendered V2 with size"
        (readDataSizeEquals readNewMeta renderedV2) (describeResult readNewMeta)
    , checkBool "new changed open succeeds"
        (match openNewChanged with | .ok _ => true | .error _ => false)
        (repr openNewChanged)
    , checkEq "new changed version 2" (2 : UInt64) recNewChanged.version
    , checkEq "new changed fh 5" (5 : UInt64) recNewChanged.fh
    , checkEq "new changed backing id 23" (some (23 : Int32)) recNewChanged.backingId
    , checkEq "new changed resource 3" (some (3 : Nat)) recNewChanged.resource
    , checkEq "new changed retired false" false recNewChanged.retired
    , checkEq "new changed resourceRetired false" false recNewChanged.resourceRetired
    , checkBool "new changed node id fresh from old 2"
        (recNewChanged.nodeId != 2) s!"new={recNewChanged.nodeId}"
    , checkBool "new changed node id not retired"
        (!Fuse.Mem.isRetiredNodeId stateAfterNewChanged recNewChanged.nodeId)
        (repr stateAfterNewChanged.retiredNodeIds)
    , checkEq "fetcher calls exact including second changed fetch" expectedFetches3 fetch3
    , checkEq "resource acquires exact including third resource" expectedAcquires3 acquires3
    , checkBool "changed v2 cache file holds BBBB" changedV2Bytes "cache mismatch"
    , checkOpenErr "removed path re-open returns noent" .noent openRemovedAgain
    , checkEq "failed removed open adds no fetch call" fetch3 fetchAfterRemoved
    , checkEq "failed removed open adds no resource acquire" acquires3 acquiresAfterRemoved
    , checkEq "failed removed open allocates no record" (5 : Nat)
        recordsAfterRemoved.length
    , checkEq "stats fetches after step 3" (3 : Nat) stats3.fetches
    , checkEq "stats opens after step 3" (5 : Nat) stats3.opens
    , checkEq "stats cacheWrites after step 3" (3 : Nat) stats3.cacheWrites
    , checkEq "stats retiredBackings after step 3" (2 : Nat) stats3.retiredBackings ]

  let retiresBeforeRelease ← LeanIn.Task.Async.ofIO resources.retireList
  LeanIn.Task.Async.ofIO (Projector.releaseFh p 1)
  let retiresAfterOldChanged ← LeanIn.Task.Async.ofIO resources.retireList
  let releaseOldRemovedReply ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (releaseReq scopeA 0x7504 3 2))
  let retiresAfterOldRemoved ← LeanIn.Task.Async.ofIO resources.retireList
  LeanIn.Task.Async.ofIO (Projector.releaseFh p 3)
  let retiresAfterOldMeta ← LeanIn.Task.Async.ofIO resources.retireList
  LeanIn.Task.Async.ofIO (Projector.releaseFh p 5)
  let retiresAfterNewChanged ← LeanIn.Task.Async.ofIO resources.retireList
  LeanIn.Task.Async.ofIO (Projector.releaseFh p 4)
  let retiresFinal ← LeanIn.Task.Async.ofIO resources.retireList
  let statsFinal ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let noTmpFinal ← LeanIn.Task.Async.ofIO (noTmpUnder r)
  let closeOk ← LeanIn.Task.Async.ofIO <| (try
      Projector.close p
      pure true
    catch _ => pure false)
  let cases4 : List CheckCase :=
    [ checkEq "retire ledger before releases" [1, 2] retiresBeforeRelease
    , checkEq "releasing old changed does not retire again" [1, 2] retiresAfterOldChanged
    , checkResultEq "releasing old removed returns empty" replyOkEmpty releaseOldRemovedReply
    , checkEq "releasing old removed does not retire again" [1, 2] retiresAfterOldRemoved
    , checkEq "releasing old metadata has no resource retire" [1, 2] retiresAfterOldMeta
    , checkEq "releasing new changed retires resource 3 once" [1, 2, 3]
        retiresAfterNewChanged
    , checkEq "releasing new metadata has no resource retire" [1, 2, 3] retiresFinal
    , checkEq "retire multiplicity of resource 1 is one" (1 : Nat)
        (countRetire retiresFinal 1)
    , checkEq "retire multiplicity of resource 2 is one" (1 : Nat)
        (countRetire retiresFinal 2)
    , checkEq "retire multiplicity of resource 3 is one" (1 : Nat)
        (countRetire retiresFinal 3)
    , checkEq "stats retiredBackings final" (3 : Nat) statsFinal.retiredBackings
    , checkEq "stats releases final" (5 : Nat) statsFinal.releases
    , checkBool "no temporary files remain" noTmpFinal "temporary file present"
    , checkBool "projector closes" closeOk "Projector.close threw" ]
  pure { name := "DP5", cases := cases1 ++ cases2 ++ cases3 ++ cases4 }

-- DP6 --------------------------------------------------------------------------------------

private def dp6Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let r := root / "DP6"
  LeanIn.Task.Async.ofIO (ensureDir r)
  let config : Config := { cacheRoot := r, blockingWorkers := 2 }
  let metadataV1 : Provider.Metadata :=
    { version := 1, entries := [("a", "1"), ("b", "2")] }
  let metadataStaticV1 : Provider.Metadata :=
    { version := 1, entries := [("s", "1")] }
  let metadataV2 : Provider.Metadata :=
    { version := 2, entries := [("a", "3"), ("b", "2"), ("c", "4")] }
  let metadataV3 : Provider.Metadata :=
    { version := 2, entries := [("a", "3"), ("b", "9")] }
  let renderedV1 := Provider.Metadata.renderJson metadataV1
  let renderedStaticV1 := Provider.Metadata.renderJson metadataStaticV1
  let renderedV2 := Provider.Metadata.renderJson metadataV2
  let renderedV3 := Provider.Metadata.renderJson metadataV3
  let v1 : Layout :=
    { dirs :=
        [{ path := ["docs"], mode := 0o750, openPolicy := .allow },
         { path := ["static"], mode := 0o755, openPolicy := .allow }]
      backings :=
        [{ path := ["docs", "file"], backingId := 31, size := 4, version := 1,
           mode := 0o444, openPolicy := .allow },
         { path := ["static", "file"], backingId := 32, size := 2, version := 1,
           mode := 0o444, openPolicy := .allow }]
      metadata :=
        [{ dir := ["docs"], version := 1, fields := [("a", "1"), ("b", "2")] },
         { dir := ["static"], version := 1, fields := [("s", "1")] }] }
  let v2 : Layout :=
    { v1 with
      backings := v1.backings ++
        [{ path := ["added", "file"], backingId := 33, size := 1, version := 1,
           mode := 0o444, openPolicy := .allow }] }
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ => do
    if call.scope == scopeA && call.path == ["docs", "file"] && call.size == 4 then
      pure (.ok (filledBytes 4 0x44))
    else if call.scope == scopeA && call.path == ["static", "file"] && call.size == 2 then
      pure (.ok (filledBytes 2 0x53))
    else
      pure (.error .noent)
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun call index => do
    if call.scope == scopeA && call.dir == ["docs"] then
      match index with
      | 1 => pure (.ok none)
      | 2 => pure (.ok (some metadataV2))
      | 3 => pure (.ok (some metadataV3))
      | _ => pure (.error .io)
    else
      pure (.ok none)
  let resources ← LeanIn.Task.Async.ofIO FakeBackingResources.new
  let p ← LeanIn.Task.Async.ofIO
    (Projector.new config v1 fetcher.asFetcher metaSrc.asSource resources.asResources)
  let _ ← LeanIn.Task.Async.ofIO (Projector.installScope p scopeA)
  let planV1 := ProviderPlan.ofLayout v1 scopeA
  let expectedPlanMeta : List Provider.MetadataRecord :=
    [{ scope := scopeA, path := ["docs"], metadata := metadataV1 },
     { scope := scopeA, path := ["static"], metadata := metadataStaticV1 }]
  let cases1 : List CheckCase :=
    [ checkEq "metadataPaths V1 exact"
        [["docs", ".metadata.json"], ["static", ".metadata.json"]]
        (Layout.metadataPaths v1)
    , checkEq "plan V1 metadata records exact" expectedPlanMeta planV1.metadata
    , checkBool "plan V1 has no stored metadata base entry" (noMetadataBaseEntry planV1)
        "metadata base entry present" ]

  let lookupDocs ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (lookupReq scopeA 0x7701 1 "docs"))
  let docsId := ((entryOut? lookupDocs).map (fun e => e.nodeid)).getD 0
  let lookupStatic ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (lookupReq scopeA 0x7702 1 "static"))
  let staticId := ((entryOut? lookupStatic).map (fun e => e.nodeid)).getD 0
  let openDocsDir ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (opendirReq scopeA 0x7703 docsId))
  let docsDirFh := ((openOut? openDocsDir).map (fun o => o.fh)).getD 0
  let readDocsDir ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (readdirReq scopeA 0x7704 docsId docsDirFh 0 4096))
  let releaseDocsDir ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (releasedirReq scopeA 0x7705 docsId docsDirFh))
  let openStaticDir ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (opendirReq scopeA 0x7706 staticId))
  let staticDirFh := ((openOut? openStaticDir).map (fun o => o.fh)).getD 0
  let readStaticDir ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (readdirReq scopeA 0x7707 staticId staticDirFh 0 4096))
  let releaseStaticDir ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (releasedirReq scopeA 0x7708 staticId staticDirFh))
  let lookupDocsMeta ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (lookupReq scopeA 0x7709 docsId ".metadata.json"))
  let docsMetaId := ((entryOut? lookupDocsMeta).map (fun e => e.nodeid)).getD 0
  let lookupStaticMeta ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (lookupReq scopeA 0x770A staticId ".metadata.json"))
  let staticMetaId := ((entryOut? lookupStaticMeta).map (fun e => e.nodeid)).getD 0
  let getattrDocsMeta ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (getattrReq scopeA 0x770B docsMetaId))
  let getattrStaticMeta ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (getattrReq scopeA 0x770C staticMetaId))
  let oldMetaReply ← LeanIn.Task.Async.ofIO
    (Projector.openFile p scopeA credA ["docs", ".metadata.json"])
  let asRecord (result : Except Fuse.Errno OpenRecord) : OpenRecord :=
    (match result with | .ok rec => some rec | .error _ => none).getD emptyOpenRecord
  let oldMeta := asRecord oldMetaReply
  let readOldMeta ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p
      (readReq scopeA 0x770D oldMeta.nodeId oldMeta.fh 0
        (UInt32.ofNat renderedV1.size)))
  let obsPaths : List Provider.Path :=
    [["docs"], ["static"], ["docs", ".metadata.json"], ["static", ".metadata.json"],
      ["static", "file"]]
  let stateStep2 ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
  let obsStep2 := observeSnapshotPaths stateStep2 scopeA obsPaths
  let expectedDirEntries : List (Option String × UInt32) :=
    [(some ".metadata.json", 8), (some "file", 8)]
  let docsMetaLookupAttrOk :=
    match entryOut? lookupDocsMeta with
    | some e =>
      e.attr.ino == docsMetaId && e.attr.mode == 0x8124 &&
        e.attr.size == UInt64.ofNat renderedV1.size && e.attr.mtime == 1
    | none => false
  let staticMetaLookupAttrOk :=
    match entryOut? lookupStaticMeta with
    | some e =>
      e.attr.ino == staticMetaId && e.attr.mode == 0x8124 &&
        e.attr.size == UInt64.ofNat renderedStaticV1.size && e.attr.mtime == 1
    | none => false
  let docsMetaAttrOk :=
    match attrOut? getattrDocsMeta with
    | some a =>
      a.attr.ino == docsMetaId && a.attr.size == UInt64.ofNat renderedV1.size &&
        a.attr.mtime == 1 && a.attr.mode == 0x8124 && a.attr.uid == 1000 &&
        a.attr.gid == 1000 && a.attr.nlink == 1
    | none => false
  let staticMetaAttrOk :=
    match attrOut? getattrStaticMeta with
    | some a =>
      a.attr.ino == staticMetaId && a.attr.size == UInt64.ofNat renderedStaticV1.size &&
        a.attr.mtime == 1 && a.attr.mode == 0x8124 && a.attr.uid == 1000 &&
        a.attr.gid == 1000 && a.attr.nlink == 1
    | none => false
  let dirSummary (result : Except Fuse.Errno Fuse.Reply) : List (Option String × UInt32) :=
    match dirOut? result with
    | some entries => entries.map direntSummary
    | none => []
  let cases2 : List CheckCase :=
    [ checkBool "lookup docs succeeds" (entryOut? lookupDocs).isSome
        (describeResult lookupDocs)
    , checkBool "lookup static succeeds" (entryOut? lookupStatic).isSome
        (describeResult lookupStatic)
    , checkEq "READDIR docs lists metadata and backing sorted" expectedDirEntries
        (dirSummary readDocsDir)
    , checkEq "READDIR static lists metadata and backing sorted" expectedDirEntries
        (dirSummary readStaticDir)
    , checkResultEq "RELEASEDIR docs returns empty" replyOkEmpty releaseDocsDir
    , checkResultEq "RELEASEDIR static returns empty" replyOkEmpty releaseStaticDir
    , checkBool "lookup docs .metadata.json returns virtual metadata entry"
        docsMetaLookupAttrOk (describeResult lookupDocsMeta)
    , checkBool "lookup static .metadata.json returns virtual metadata entry"
        staticMetaLookupAttrOk (describeResult lookupStaticMeta)
    , checkBool "docs metadata GETATTR attr fields" docsMetaAttrOk
        (describeResult getattrDocsMeta)
    , checkBool "static metadata GETATTR attr fields" staticMetaAttrOk
        (describeResult getattrStaticMeta)
    , checkBool "old metadata open succeeds"
        (match oldMetaReply with | .ok _ => true | .error _ => false)
        (repr oldMetaReply)
    , checkEq "old metadata version 1" (1 : UInt64) oldMeta.version
    , checkEq "old metadata resource none" (none : Option Nat) oldMeta.resource
    , checkEq "old metadata node id equals lookup node id" docsMetaId oldMeta.nodeId
    , checkDataEq "old metadata READ returns rendered V1" renderedV1 readOldMeta
    , checkEq "snapshot docs metadata observation carries node id" (some docsMetaId)
        ((obsFor obsStep2 ["docs", ".metadata.json"]).bind (fun o => o.nodeId))
    , checkEq "snapshot docs metadata observation carries version 1" (some (1 : UInt64))
        ((obsFor obsStep2 ["docs", ".metadata.json"]).bind (fun o => o.version)) ]

  LeanIn.Task.Async.ofIO (Projector.setLayout p scopeA v2)
  let refreshStep3 ← Projector.refreshScope p scopeA
  let res3 := (refreshResult? refreshStep3).getD emptyRefreshResult
  let snapStep3 ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
  let stateStep3 ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
  let obsPathsWithAdded := obsPaths ++ [["added", "file"]]
  let obsStep3 := observeSnapshotPaths stateStep3 scopeA obsPathsWithAdded
  let oldMetaRecord3 ← LeanIn.Task.Async.ofIO (Projector.openRecord? p oldMeta.fh)
  let readOldMeta3 ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p
      (readReq scopeA 0x770E oldMeta.nodeId oldMeta.fh 0
        (UInt32.ofNat renderedV1.size)))
  let metaCalls3 ← LeanIn.Task.Async.ofIO metaSrc.callList
  let obsUnchanged3 :=
    obsPaths.all (fun path => obsFor obsStep2 path == obsFor obsStep3 path)
  let cases3 : List CheckCase :=
    [ refreshOkCase "refreshScope A V2 succeeds" refreshStep3
    , checkEq "V2 unrelated report changed exact" [["added", "file"]] res3.report.changed
    , checkEq "V2 unrelated effects changed exact" [["added", "file"]] res3.effects.changed
    , checkEq "V2 effects metadataChanged empty" ([] : List Provider.Path)
        res3.effects.metadataChanged
    , checkEq "V2 effects metadataUpdated empty" ([] : List MetadataSpec)
        res3.effects.metadataUpdated
    , checkEq "V2 effects metadataRemoved empty" ([] : List Provider.Path)
        res3.effects.metadataRemoved
    , checkEq "V2 generation increments to 1" (1 : UInt64) res3.report.generation
    , checkEq "V2 effects generation 1" (1 : UInt64) res3.effects.generation
    , checkEq "V2 snapshot generation 1" (some (1 : UInt64))
        (snapStep3.map (fun s => s.generation))
    , checkBool "V2 preserves attrs versions node ids for unchanged paths" obsUnchanged3
        s!"before={repr obsStep2}, after={repr obsStep3}"
    , checkEq "old metadata record remains unretired after unrelated refresh"
        (some oldMeta) oldMetaRecord3
    , checkDataEq "old metadata READ still rendered V1" renderedV1 readOldMeta3
    , checkEq "no metadata source call during plain refresh" ([] : List MetaCall) metaCalls3 ]

  let reload1 ← LeanIn.Task.Async.ofIO (Projector.reloadMetadata p scopeA ["docs"])
  let layout1 ← LeanIn.Task.Async.ofIO (Projector.layoutFor p scopeA)
  let statsReload1 ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let expectedSpecV1 : MetadataSpec :=
    { dir := ["docs"], version := 1, fields := [("a", "1"), ("b", "2")] }
  let expectedSpecV2 : MetadataSpec :=
    { dir := ["docs"], version := 2, fields := [("a", "3"), ("b", "2"), ("c", "4")] }
  let reload2 ← LeanIn.Task.Async.ofIO (Projector.reloadMetadata p scopeA ["docs"])
  let layout2 ← LeanIn.Task.Async.ofIO (Projector.layoutFor p scopeA)
  let metaCallsAfter2 ← LeanIn.Task.Async.ofIO metaSrc.callList
  let statsReload2 ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let expectedMetaCalls2 : List MetaCall :=
    [{ scope := scopeA, dir := ["docs"] }, { scope := scopeA, dir := ["docs"] }]
  let cases4a : List CheckCase :=
    [ checkBoolResult "first reload returns false" false reload1
    , checkEq "first reload leaves metadata spec V1" (some expectedSpecV1)
        (metadataSpec? layout1 ["docs"])
    , checkEq "first reload metadataLoads 1" (1 : Nat) statsReload1.metadataLoads
    , checkBoolResult "second reload returns true" true reload2
    , checkEq "second reload updates metadata spec V2" (some expectedSpecV2)
        (metadataSpec? layout2 ["docs"])
    , checkEq "metadata source calls two docs loads" expectedMetaCalls2 metaCallsAfter2
    , checkEq "second reload metadataLoads 2" (2 : Nat) statsReload2.metadataLoads ]

  let refreshStep4 ← Projector.refreshScope p scopeA
  let res4 := (refreshResult? refreshStep4).getD emptyRefreshResult
  let snapStep4 ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
  let stateStep4 ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
  let obsStep4 := observeSnapshotPaths stateStep4 scopeA obsPathsWithAdded
  let oldMetaRecord4 ← LeanIn.Task.Async.ofIO (Projector.openRecord? p oldMeta.fh)
  let readOldMeta4 ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p
      (readReq scopeA 0x770F oldMeta.nodeId oldMeta.fh 0
        (UInt32.ofNat renderedV1.size)))
  let newMetaV2Reply ← LeanIn.Task.Async.ofIO
    (Projector.openFile p scopeA credA ["docs", ".metadata.json"])
  let newMetaV2 := asRecord newMetaV2Reply
  let stateAfterNewV2 ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
  let readNewV2 ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p
      (readReq scopeA 0x7710 newMetaV2.nodeId newMetaV2.fh 0
        (UInt32.ofNat renderedV2.size)))
  let getattrNewV2 ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p (getattrReq scopeA 0x7711 newMetaV2.nodeId))
  let unchangedStep4Paths : List Provider.Path :=
    [["docs"], ["static"], ["static", "file"], ["added", "file"]]
  let obsUnchanged4 :=
    unchangedStep4Paths.all (fun path => obsFor obsStep3 path == obsFor obsStep4 path)
  let newV2AttrOk :=
    match attrOut? getattrNewV2 with
    | some a =>
      a.attr.size == UInt64.ofNat renderedV2.size && a.attr.mtime == 2 &&
        a.attr.mode == 0x8124
    | none => false
  let cases4b : List CheckCase :=
    [ refreshOkCase "refreshScope after V2 metadata succeeds" refreshStep4
    , checkEq "V2 metadata report changed exact" [["docs", ".metadata.json"]]
        res4.report.changed
    , checkEq "V2 metadata effects metadataChanged exact" [["docs", ".metadata.json"]]
        res4.effects.metadataChanged
    , checkEq "V2 metadata effects metadataUpdated exact" [expectedSpecV2]
        res4.effects.metadataUpdated
    , checkEq "V2 metadata effects metadataRemoved empty" ([] : List Provider.Path)
        res4.effects.metadataRemoved
    , checkEq "V2 metadata generation increments to 2" (2 : UInt64)
        res4.report.generation
    , checkEq "V2 metadata effects generation 2" (2 : UInt64) res4.effects.generation
    , checkEq "V2 metadata snapshot generation 2" (some (2 : UInt64))
        (snapStep4.map (fun s => s.generation))
    , checkBool "V2 metadata refresh preserves unrelated paths observations"
        obsUnchanged4 s!"before={repr obsStep3}, after={repr obsStep4}"
    , checkBool "old metadata record retired on metadata refresh"
        (oldMetaRecord4.map (fun r => r.retired) == some true) (repr oldMetaRecord4)
    , checkDataEq "old metadata handle still reads rendered V1" renderedV1 readOldMeta4
    , checkBool "new metadata V2 open succeeds"
        (match newMetaV2Reply with | .ok _ => true | .error _ => false)
        (repr newMetaV2Reply)
    , checkEq "new metadata V2 version 2" (2 : UInt64) newMetaV2.version
    , checkEq "new metadata V2 resource none" (none : Option Nat) newMetaV2.resource
    , checkEq "new metadata V2 backing id none" (none : Option Int32)
        newMetaV2.backingId
    , checkBool "new metadata V2 node id fresh and not equal old"
        (newMetaV2.nodeId != oldMeta.nodeId) s!"old={oldMeta.nodeId}, new={newMetaV2.nodeId}"
    , checkBool "new metadata V2 node id not retired"
        (!Fuse.Mem.isRetiredNodeId stateAfterNewV2 newMetaV2.nodeId)
        (repr stateAfterNewV2.retiredNodeIds)
    , checkBool "new metadata V2 READ returns rendered V2 with size"
        (readDataSizeEquals readNewV2 renderedV2) (describeResult readNewV2)
    , checkBool "new metadata V2 GETATTR size mtime mode" newV2AttrOk
        (describeResult getattrNewV2) ]

  let reload3 ← LeanIn.Task.Async.ofIO (Projector.reloadMetadata p scopeA ["docs"])
  let layout3 ← LeanIn.Task.Async.ofIO (Projector.layoutFor p scopeA)
  let metaCallsFinal ← LeanIn.Task.Async.ofIO metaSrc.callList
  let statsReload3 ← LeanIn.Task.Async.ofIO (Projector.stats p)
  let expectedSpecV3 : MetadataSpec :=
    { dir := ["docs"], version := 2, fields := [("a", "3"), ("b", "9")] }
  let refreshStep5 ← Projector.refreshScope p scopeA
  let res5 := (refreshResult? refreshStep5).getD emptyRefreshResult
  let snapStep5 ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? p.cell scopeA)
  let stateStep5 ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
  let obsStep5 := observeSnapshotPaths stateStep5 scopeA obsPathsWithAdded
  let readOldMeta5 ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p
      (readReq scopeA 0x7712 oldMeta.nodeId oldMeta.fh 0
        (UInt32.ofNat renderedV1.size)))
  let readNewV2Again ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p
      (readReq scopeA 0x7713 newMetaV2.nodeId newMetaV2.fh 0
        (UInt32.ofNat renderedV2.size)))
  let newMetaV3Reply ← LeanIn.Task.Async.ofIO
    (Projector.openFile p scopeA credA ["docs", ".metadata.json"])
  let newMetaV3 := asRecord newMetaV3Reply
  let stateAfterNewV3 ← LeanIn.Task.Async.ofIO (StateCell.state p.cell)
  let readNewV3 ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest p
      (readReq scopeA 0x7714 newMetaV3.nodeId newMetaV3.fh 0
        (UInt32.ofNat renderedV3.size)))
  let staticObsUnchanged :=
    [["static"], ["static", "file"]].all
      (fun path => obsFor obsStep3 path == obsFor obsStep5 path)
  let noTmpFinal ← LeanIn.Task.Async.ofIO (noTmpUnder r)
  let closeOk ← LeanIn.Task.Async.ofIO <| (try
      Projector.close p
      pure true
    catch _ => pure false)
  let expectedMetaCalls3 : List MetaCall :=
    [{ scope := scopeA, dir := ["docs"] }, { scope := scopeA, dir := ["docs"] },
     { scope := scopeA, dir := ["docs"] }]
  let cases5 : List CheckCase :=
    [ checkBoolResult "third reload returns true for same version field change" true reload3
    , checkEq "third reload updates metadata spec V3" (some expectedSpecV3)
        (metadataSpec? layout3 ["docs"])
    , checkEq "third reload metadataLoads 3" (3 : Nat) statsReload3.metadataLoads
    , checkEq "metadata source calls all three docs loads" expectedMetaCalls3 metaCallsFinal
    , refreshOkCase "refreshScope after V3 metadata succeeds" refreshStep5
    , checkEq "V3 metadata report changed exact" [["docs", ".metadata.json"]]
        res5.report.changed
    , checkEq "V3 metadata effects metadataUpdated exact" [expectedSpecV3]
        res5.effects.metadataUpdated
    , checkEq "V3 metadata generation increments to 3" (3 : UInt64)
        res5.report.generation
    , checkEq "V3 metadata effects generation 3" (3 : UInt64) res5.effects.generation
    , checkEq "V3 metadata snapshot generation 3" (some (3 : UInt64))
        (snapStep5.map (fun s => s.generation))
    , checkDataEq "old metadata handle still reads pinned V1" renderedV1 readOldMeta5
    , checkDataEq "new metadata V2 handle still reads pinned V2" renderedV2 readNewV2Again
    , checkBool "new metadata V3 open succeeds"
        (match newMetaV3Reply with | .ok _ => true | .error _ => false)
        (repr newMetaV3Reply)
    , checkEq "new metadata V3 version 2" (2 : UInt64) newMetaV3.version
    , checkEq "new metadata V3 resource none" (none : Option Nat) newMetaV3.resource
    , checkEq "new metadata V3 backing id none" (none : Option Int32)
        newMetaV3.backingId
    , checkBool "new metadata V3 node id fresh from V2"
        (newMetaV3.nodeId != newMetaV2.nodeId)
        s!"V2={newMetaV2.nodeId}, V3={newMetaV3.nodeId}"
    , checkBool "new metadata V3 node id not retired"
        (!Fuse.Mem.isRetiredNodeId stateAfterNewV3 newMetaV3.nodeId)
        (repr stateAfterNewV3.retiredNodeIds)
    , checkBool "new metadata V3 READ returns rendered V3 with size"
        (readDataSizeEquals readNewV3 renderedV3) (describeResult readNewV3)
    , checkBool "rendered V3 size differs from rendered V2 size"
        (renderedV3.size != renderedV2.size)
        s!"V2 size={renderedV2.size}, V3 size={renderedV3.size}"
    , checkBool "static directory and backing observations unchanged throughout"
        staticObsUnchanged s!"before={repr obsStep3}, after={repr obsStep5}"
    , checkBool "no temporary files remain" noTmpFinal "temporary file present"
    , checkBool "projector closes" closeOk "Projector.close threw" ]
  pure { name := "DP6", cases := cases1 ++ cases2 ++ cases3 ++ cases4a ++ cases4b ++ cases5 }

-- Slice 2 pump/frame helpers -------------------------------------------------------------------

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

private def initFrame (scope : UserScope) (unique : UInt64) (minor : UInt32 := 50) : ByteArray :=
  Fuse.encodeRequest
    (mkRequest unique scope 0
      (.init { major := 7, minor := minor, maxReadahead := 262144, flags := 0, flags2 := 0 }))

private def lookupFrame (scope : UserScope) (unique nodeid : UInt64) (name : String) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique scope nodeid (.lookup (utf8Bytes name)))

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

private def frameWithUnique? (frames : List ByteArray) (unique : UInt64) :
    Option ByteArray :=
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

private def decodeOpenFrame? (frame : ByteArray) : Option Fuse.OpenOut :=
  match frameHeader? frame with
  | some header =>
    if header.error != 0 then none
    else
      match Fuse.decodeOpenOut (frame.extract Fuse.outHeaderSize frame.size) with
      | .ok out => some out
      | .error _ => none
  | none => none

private def openRecordOf (result : Except Fuse.Errno OpenRecord) : OpenRecord :=
  (match result with | .ok rec => some rec | .error _ => none).getD emptyOpenRecord

private def openSucceeded (result : Except Fuse.Errno OpenRecord) : Bool :=
  match result with | .ok _ => true | .error _ => false

private def captureIOErrorText {α : Type} (action : IO α) : IO String := do
  try
    let _ ← action
    pure "succeeded"
  catch err =>
    match err with
    | .userError m => pure m
    | other => pure (toString other)

-- DP7 --------------------------------------------------------------------------------------

private def dp7Group (root : System.FilePath)
    (push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let r := root / "DP7"
  LeanIn.Task.Async.ofIO (ensureDir r)
  let config : Config := { cacheRoot := r, blockingWorkers := 2 }
  let v1 : Layout :=
    { dirs := [{ path := ["docs"], mode := 0o755, openPolicy := .allow }]
      backings :=
        [{ path := ["docs", "file"], backingId := 7, size := 4, version := 1,
           mode := 0o444, openPolicy := .allow }]
      metadata := [{ dir := ["docs"], version := 1, fields := [("k", "old")] }] }
  let v2 : Layout :=
    { dirs := [{ path := ["docs"], mode := 0o755, openPolicy := .allow }]
      backings :=
        [{ path := ["docs", "file"], backingId := 7, size := 4, version := 2,
           mode := 0o444, openPolicy := .allow }]
      metadata := [{ dir := ["docs"], version := 2, fields := [("k", "new")] }] }
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ => do
    if call.scope == scopeA && call.path == ["docs", "file"] && call.size == 4 then
      pure (.ok (bytesOf [0x41, 0x41, 0x41, 0x41]))
    else
      pure (.error .noent)
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let resources ← LeanIn.Task.Async.ofIO FakeBackingResources.new
  let server ← LeanIn.Task.Async.ofIO
    (Server.new config v1 fetcher.asFetcher metaSrc.asSource resources.asResources)

  let sinkReady0 ← LeanIn.Task.Async.ofIO (Server.sinkReady server)
  let sink0? ← LeanIn.Task.Async.ofIO (Server.sink? server)
  let pump0? ← LeanIn.Task.Async.ofIO (Server.pump? server)
  let preSummary ← (Server.sink server).emit [Fuse.Invalidation.entry 2 "docs".toUTF8]

  let outcome ← LeanIn.Task.Async.ofIO (Server.installScope server scopeA)
  let stateStep2 ← LeanIn.Task.Async.ofIO
    (server.projector.mutex.atomically do pure (← get))
  let docsAfterInstall? := Fuse.Mem.nodeId? stateStep2 ["docs"]
  let fileAfterInstall? := Fuse.Mem.nodeId? stateStep2 ["docs", "file"]

  let fuseS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new (some 7))
  let stopS ← LeanIn.Task.Async.ofIO (LeanInFuseDevice.ScriptedSource.new (some 9))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (initFrame scopeA 0x7101 50))
  LeanIn.Task.Async.ofIO fuseS.signalReadable
  let onPumpCount ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let pumpHookJoin ← LeanIn.Task.Async.ofIO newJoinUnit
  let negotiatedJoin ← LeanIn.Task.Async.ofIO newJoinUnit
  let negotiatedVersion? ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new (none : Option LeanInFuseDevice.Pump.ProtocolVersion))
  let hooks : LeanInFuseDevice.Pump.Hooks :=
    { server.hooks with
      onPump := fun _pump => do
        onPumpCount.atomically do set ((← get) + 1)
        let _ ← LeanIn.Task.Join.resolveFirst? pumpHookJoin push ()
        pure ()
      onNegotiated := fun version => do
        negotiatedVersion?.atomically do set (some version)
        let _ ← LeanIn.Task.Join.resolveFirst? negotiatedJoin push ()
        pure () }
  let pump ← LeanIn.Task.Async.ofIO
    (Server.newPump server fuseS.source stopS.source hooks
      { maxInFlight := 16, maxQueuedReplies := 16 })
  let pumpAfterCtor? ← LeanIn.Task.Async.ofIO (Server.pump? server)
  let sinkReadyAfterCtor ← LeanIn.Task.Async.ofIO (Server.sinkReady server)
  let sinkAfterCtor? ← LeanIn.Task.Async.ofIO (Server.sink? server)

  let pumpTask ← LeanIn.Task.Async.spawn (sharedSpawnRoute push pump.runAsync)
  let _ ← awaitJoin pumpHookJoin
  let _ ← awaitJoin negotiatedJoin
  let _ ← fuseS.awaitReadPending
  let sinkReady1 ← LeanIn.Task.Async.ofIO (Server.sinkReady server)
  let sink1? ← LeanIn.Task.Async.ofIO (Server.sink? server)
  let pump1? ← LeanIn.Task.Async.ofIO (Server.pump? server)
  let onPumpHits ← LeanIn.Task.Async.ofIO (onPumpCount.atomically do pure (← get))
  let negotiated? ← LeanIn.Task.Async.ofIO
    (negotiatedVersion?.atomically do pure (← get))

  let _ ← LeanIn.Task.Async.ofIO (fuseS.pushRead (lookupFrame scopeA 0x7102 1 "docs"))
  let _ ← fuseS.awaitReadPending
  let stateStep5 ← LeanIn.Task.Async.ofIO
    (server.projector.mutex.atomically do pure (← get))
  let docsNode? := Fuse.Mem.nodeId? stateStep5 ["docs"]
  let docsNode := docsNode?.getD 0

  let _ ← LeanIn.Task.Async.ofIO
    (fuseS.pushRead (lookupFrame scopeA 0x7103 docsNode "file"))
  let _ ← fuseS.awaitReadPending
  let stateStep6 ← LeanIn.Task.Async.ofIO
    (server.projector.mutex.atomically do pure (← get))
  let oldFileNode? := Fuse.Mem.nodeId? stateStep6 ["docs", "file"]
  let oldFileNode := oldFileNode?.getD 0

  LeanIn.Task.Async.ofIO (Projector.setLayout server.projector scopeA v2)
  let refreshResult ← Server.refreshScope server scopeA
  let res := (refreshResult? refreshResult).getD emptyRefreshResult

  let _ ← LeanIn.Task.Async.ofIO
    (fuseS.pushRead (lookupFrame scopeA 0x7104 docsNode "file"))
  let _ ← fuseS.awaitReadPending
  let stateStep8 ← LeanIn.Task.Async.ofIO
    (server.projector.mutex.atomically do pure (← get))
  let newFileNode? := Fuse.Mem.nodeId? stateStep8 ["docs", "file"]
  let oldFileRetired := Fuse.Mem.isRetiredNodeId stateStep8 oldFileNode
  LeanIn.Task.Async.ofIO stopS.signalReadable
  let _ ← LeanIn.Task.Async.ofIO fuseS.pushEof
  let pumpResult ← LeanIn.Task.Async.await pumpTask
  let fuseSnap ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let stopSnap ← LeanIn.Task.Async.ofIO stopS.snapshot

  let frames := fuseSnap.writes
  let notifFrames := notificationFrames frames
  let notifValues := notifFrames.filterMap notificationOfFrame?
  let docsEntry? := (frameWithUnique? frames 0x7102).bind decodeEntryFrame?
  let docsReplyNode? := docsEntry?.map (fun e => e.nodeid)
  let preFileEntry? := (frameWithUnique? frames 0x7103).bind decodeEntryFrame?
  let preFileReplyNode? := preFileEntry?.map (fun e => e.nodeid)
  let postFileEntry? := (frameWithUnique? frames 0x7104).bind decodeEntryFrame?
  let postFileReplyNode? := postFileEntry?.map (fun e => e.nodeid)
  let expectedSummary : EmissionSummary := { emitted := 0, suppressed := [] }
  let expectedEntryInvalidation := Fuse.Invalidation.entry docsNode "file".toUTF8
  let expectedOldFileInode := Fuse.Invalidation.inode oldFileNode 0 0
  let expectedDocsInode := Fuse.Invalidation.inode docsNode 0 0
  let cases : List CheckCase :=
    [ checkEq "before pump sinkReady false" false sinkReady0
    , checkEq "before pump pump? none" true pump0?.isNone
    , checkEq "before pump sink? none" true sink0?.isNone
    , checkEq "before pump emission summary empty" expectedSummary preSummary
    , checkEq "installScope generation 0" (0 : UInt64) outcome.report.generation
    , checkEq "no docs binding after installScope" (none : Option UInt64)
        docsAfterInstall?
    , checkEq "no file binding after installScope" (none : Option UInt64)
        fileAfterInstall?
    , checkEq "newPump captures pump in pumpCell" true pumpAfterCtor?.isSome
    , checkEq "sinkReady false before onPump runs" false sinkReadyAfterCtor
    , checkEq "sink? none before onPump runs" true sinkAfterCtor?.isNone
    , checkEq "after hooks sinkReady true" true sinkReady1
    , checkEq "after hooks sink? some" true sink1?.isSome
    , checkEq "after hooks pump? some" true pump1?.isSome
    , checkEq "caller onPump hook ran once" (1 : Nat) onPumpHits
    , checkBool "negotiated version is 7.45"
        (match negotiated? with
         | some v => v.major == 7 && v.minor == 45
         | none => false) (repr negotiated?)
    , checkBool "docs lookup reply decodes entry matching shared docs binding"
        (match docsReplyNode?, docsNode? with
         | some reply, some binding => reply == binding
         | _, _ => false)
        s!"reply={repr docsReplyNode?}, binding={repr docsNode?}, frame={repr (frameWithUnique? frames 0x7102)}"
    , checkBool "pre-refresh file lookup reply decodes entry matching shared old file binding"
        (match preFileReplyNode?, oldFileNode? with
         | some reply, some binding => reply == binding
         | _, _ => false)
        s!"reply={repr preFileReplyNode?}, binding={repr oldFileNode?}, frame={repr (frameWithUnique? frames 0x7103)}"
    , checkBool "docsNode and oldFileNode recorded and distinct"
        (match docsNode?, oldFileNode? with
         | some docs, some file => docs != file
         | _, _ => false) s!"docs={repr docsNode?}, file={repr oldFileNode?}"
    , refreshOkCase "refreshScope succeeds" refreshResult
    , checkEq "refresh report generation 1" (1 : UInt64) res.report.generation
    , checkBool "refresh report changed contains metadata path"
        (res.report.changed.contains ["docs", ".metadata.json"])
        (repr res.report.changed)
    , checkBool "refresh report changed contains backing path"
        (res.report.changed.contains ["docs", "file"]) (repr res.report.changed)
    , checkBool "refresh invalidations nonempty" (!res.invalidations.isEmpty)
        (repr res.invalidations)
    , checkBool "refresh invalidations contain entry parent docs / name file"
        (res.invalidations.contains expectedEntryInvalidation)
        (repr res.invalidations)
    , checkBool "refresh invalidations contain old file inode"
        (res.invalidations.contains expectedOldFileInode)
        (repr res.invalidations)
    , checkBool "refresh invalidations contain docs parent inode"
        (res.invalidations.contains expectedDocsInode)
        (repr res.invalidations)
    , checkBool "refresh invalidations are among the three derived values"
        (res.invalidations.all (fun inv =>
          inv == expectedEntryInvalidation || inv == expectedOldFileInode ||
          inv == expectedDocsInode))
        s!"invalidations={repr res.invalidations}, expected=[{repr expectedEntryInvalidation}, {repr expectedOldFileInode}, {repr expectedDocsInode}]"
    , checkEq "refresh invalidations count is exactly 3" (3 : Nat)
        res.invalidations.length
    , checkEq "refresh emission counts derived invalidations" res.invalidations.length
        res.emission.emitted
    , checkBool "refresh emission emitted positive" (res.emission.emitted > 0)
        (repr res.emission)
    , checkEq "refresh emission suppressed empty" ([] : List Suppression)
        res.emission.suppressed
    , checkBool "pump fuse writes all complete frames" (framesComplete frames)
        (repr (frames.map frameComplete))
    , checkEq "notification frames decode in order to derived invalidations"
        res.invalidations notifValues
    , checkEq "notification frame count equals emission emitted"
        res.emission.emitted notifFrames.length
    , checkBool "post-refresh file lookup reply decodes to newFileNode"
        (match postFileReplyNode?, newFileNode? with
         | some reply, some fresh => reply == fresh
         | _, _ => false)
        s!"reply={repr postFileReplyNode?}, fresh={repr newFileNode?}, frame={repr (frameWithUnique? frames 0x7104)}"
    , checkBool "newFileNode distinct from oldFileNode"
        (match newFileNode?, oldFileNode? with
         | some fresh, some old => fresh != old
         | _, _ => false) s!"fresh={repr newFileNode?}, old={repr oldFileNode?}"
    , checkBool "oldFileNode retired in shared state" oldFileRetired
        (repr stateStep8.retiredNodeIds)
    , checkBool "pump task completes ok"
        (match pumpResult with | .ok () => true | .error _ => false)
        (repr pumpResult)
    , checkBool "pump closes fuse and stop sources once"
        (fuseSnap.closeCalls == 1 && stopSnap.closeCalls == 1)
        s!"fuse={fuseSnap.closeCalls}, stop={stopSnap.closeCalls}" ]
  pure { name := "DP7", cases := cases }

-- DP8 --------------------------------------------------------------------------------------

private def dp8Program (r : System.FilePath)
    (ctx : LeanInFuseDevice.Pump.InterruptContext) :
    LeanIn.Task.Async (List CheckCase) := do
  let config : Config := { cacheRoot := r, blockingWorkers := 2 }
  let invalidWorkers : Config := { cacheRoot := r, blockingWorkers := 0 }
  let invalidRoot : Config := { cacheRoot := "", blockingWorkers := 2 }
  let a1 : Layout :=
    { dirs := [{ path := ["docs"], mode := 0o755, openPolicy := .allow }]
      backings :=
        [{ path := ["docs", "keep"], backingId := 7, size := 2, version := 1,
           mode := 0o444, openPolicy := .allow },
         { path := ["docs", "removed"], backingId := 8, size := 5, version := 1,
           mode := 0o444, openPolicy := .allow }]
      metadata := [{ dir := ["docs"], version := 1, fields := [("k", "A1")] }] }
  let a2 : Layout :=
    { dirs := [{ path := ["docs"], mode := 0o755, openPolicy := .allow }]
      backings :=
        [{ path := ["docs", "keep"], backingId := 7, size := 2, version := 1,
           mode := 0o444, openPolicy := .allow },
         { path := ["docs", "changed"], backingId := 11, size := 4, version := 2,
           mode := 0o444, openPolicy := .allow }]
      metadata := [{ dir := ["docs"], version := 2, fields := [("k", "A2")] }] }
  let b1 : Layout :=
    { dirs := [{ path := ["b"], mode := 0o755, openPolicy := .allow }]
      backings :=
        [{ path := ["b", "file"], backingId := 9, size := 3, version := 1,
           mode := 0o444, openPolicy := .allow }]
      metadata := [{ dir := ["b"], version := 1, fields := [("k", "B1")] }] }
  let renderedA1 := Provider.Metadata.renderJson
    ({ version := 1, entries := [("k", "A1")] } : Provider.Metadata)
  let renderedA2 := Provider.Metadata.renderJson
    ({ version := 2, entries := [("k", "A2")] } : Provider.Metadata)
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ => do
    if call.scope == scopeA && call.path == ["docs", "keep"] && call.size == 2 then
      pure (.ok (bytesOf [0x4B, 0x4B]))
    else if call.scope == scopeA && call.path == ["docs", "removed"] && call.size == 5 then
      pure (.ok (filledBytes 5 0x52))
    else if call.scope == scopeA && call.path == ["docs", "changed"] && call.size == 4 then
      pure (.ok (bytesOf [0x43, 0x43, 0x43, 0x43]))
    else if call.scope == scopeB && call.path == ["b", "file"] && call.size == 3 then
      pure (.ok (bytesOf [0x42, 0x42, 0x42]))
    else
      pure (.error .noent)
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let resources ← LeanIn.Task.Async.ofIO FakeBackingResources.new

  -- Step 1: invalid-config refusals and pre-pump server.
  let tryNew : Config → LeanIn.Task.Async String := fun cfg =>
    LeanIn.Task.Async.ofIO <| (do
      try
        let s ← Server.new cfg a1 fetcher.asFetcher metaSrc.asSource resources.asResources
        Server.close s
        pure "new succeeded"
      catch err =>
        match err with
        | .userError m => pure m
        | other => pure (toString other))
  let workerMsg ← tryNew invalidWorkers
  let rootMsg ← tryNew invalidRoot
  let fetchAfterInvalid ← LeanIn.Task.Async.ofIO fetcher.callList
  let metaAfterInvalid ← LeanIn.Task.Async.ofIO metaSrc.callList
  let acquiresAfterInvalid ← LeanIn.Task.Async.ofIO resources.acquireList
  let usersAbsent ← LeanIn.Task.Async.ofIO (pathAbsent (r / "users"))

  let server0 ← LeanIn.Task.Async.ofIO
    (Server.new config a1 fetcher.asFetcher metaSrc.asSource resources.asResources)
  let runBefore ← Server.runAsync server0
  let pumpBefore? ← LeanIn.Task.Async.ofIO (Server.pump? server0)
  let sinkReadyBefore ← LeanIn.Task.Async.ofIO (Server.sinkReady server0)
  let sinkBefore? ← LeanIn.Task.Async.ofIO (Server.sink? server0)
  let closeServer0Ok ← LeanIn.Task.Async.ofIO <| (try
      Server.close server0
      pure true
    catch _ => pure false)
  let runBeforeOk :=
    match runBefore with
    | .error (.invalidDescriptor msg) => msg == "Server.runAsync called before Server.newPump"
    | _ => false

  -- Step 2: two-scope setup.
  let server ← LeanIn.Task.Async.ofIO
    (Server.new config a1 fetcher.asFetcher metaSrc.asSource resources.asResources)
  LeanIn.Task.Async.ofIO (Projector.setLayout server.projector scopeB b1)
  let installA ← LeanIn.Task.Async.ofIO (Server.installScope server scopeA)
  let installB ← LeanIn.Task.Async.ofIO (Server.installScope server scopeB)
  let statsSetup ← LeanIn.Task.Async.ofIO (Projector.stats server.projector)
  let snapA0 ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? server.projector.cell scopeA)
  let snapB0 ← LeanIn.Task.Async.ofIO (StateCell.snapshotFor? server.projector.cell scopeB)
  let layoutA0 ← LeanIn.Task.Async.ofIO (Projector.layoutFor server.projector scopeA)
  let layoutB0 ← LeanIn.Task.Async.ofIO (Projector.layoutFor server.projector scopeB)
  let usersFilesBeforeFills ← LeanIn.Task.Async.ofIO (fileSet (r / "users"))
  let expectedMetaA1 : List Provider.MetadataRecord :=
    [{ scope := scopeA, path := ["docs"],
       metadata := { version := 1, entries := [("k", "A1")] } }]
  let expectedMetaB1 : List Provider.MetadataRecord :=
    [{ scope := scopeB, path := ["b"],
       metadata := { version := 1, entries := [("k", "B1")] } }]

  -- Step 3: lookups, static handler and projector opens.
  let memH := LeanInFuseDevice.Pump.memHandler server.projector.mutex
  let docsA ← LeanIn.Task.Async.ofIO (memH.handle (lookupReq scopeA 0x7801 1 "docs") ctx)
  let docsNode := ((entryOut? docsA).map (fun e => e.nodeid)).getD 0
  let keepA ← LeanIn.Task.Async.ofIO
    (memH.handle (lookupReq scopeA 0x7802 docsNode "keep") ctx)
  let keepNode := ((entryOut? keepA).map (fun e => e.nodeid)).getD 0
  let removedA ← LeanIn.Task.Async.ofIO
    (memH.handle (lookupReq scopeA 0x7803 docsNode "removed") ctx)
  let removedNode := ((entryOut? removedA).map (fun e => e.nodeid)).getD 0
  let bB ← LeanIn.Task.Async.ofIO (memH.handle (lookupReq scopeB 0x7804 1 "b") ctx)
  let bNode := ((entryOut? bB).map (fun e => e.nodeid)).getD 0
  let fileB ← LeanIn.Task.Async.ofIO
    (memH.handle (lookupReq scopeB 0x7805 bNode "file") ctx)
  let bFileNode := ((entryOut? fileB).map (fun e => e.nodeid)).getD 0
  let metaLookup1 ← LeanIn.Task.Async.ofIO
    (memH.handle (lookupReq scopeA 0x7806 docsNode ".metadata.json") ctx)
  let metaNode1 := ((entryOut? metaLookup1).map (fun e => e.nodeid)).getD 0
  let stateStep3 ← LeanIn.Task.Async.ofIO
    (server.projector.mutex.atomically do pure (← get))
  let docsBinding3 := Fuse.Mem.nodeId? stateStep3 ["docs"]
  let keepBinding3 := Fuse.Mem.nodeId? stateStep3 ["docs", "keep"]
  let removedBinding3 := Fuse.Mem.nodeId? stateStep3 ["docs", "removed"]
  let bBinding3 := Fuse.Mem.nodeId? stateStep3 ["b"]
  let bFileBinding3 := Fuse.Mem.nodeId? stateStep3 ["b", "file"]

  let metaOpen1 ← LeanIn.Task.Async.ofIO
    (server.handler.handle (openReq scopeA 0x7807 metaNode1 0) ctx)
  let outMeta1? := openOut? metaOpen1
  let metaFh := (outMeta1?.map (fun o => o.fh)).getD 0
  let keepOpen ← LeanIn.Task.Async.ofIO
    (server.handler.handle (openReq scopeA 0x7808 keepNode 0) ctx)
  let outKeep? := openOut? keepOpen
  let keepFh := (outKeep?.map (fun o => o.fh)).getD 0
  let removedOpen ← LeanIn.Task.Async.ofIO
    (Projector.openFile server.projector scopeA credA ["docs", "removed"])
  let removedRec := openRecordOf removedOpen
  let bOpen ← LeanIn.Task.Async.ofIO
    (Projector.openFile server.projector scopeB credB ["b", "file"])
  let bRec := openRecordOf bOpen
  let metaRecord1? ← LeanIn.Task.Async.ofIO
    (Projector.openRecord? server.projector metaFh)
  let keepRecord1? ← LeanIn.Task.Async.ofIO
    (Projector.openRecord? server.projector keepFh)
  let removedRecord1? ← LeanIn.Task.Async.ofIO
    (Projector.openRecord? server.projector removedRec.fh)
  let bRecord1? ← LeanIn.Task.Async.ofIO
    (Projector.openRecord? server.projector bRec.fh)
  let readMeta1 ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest server.projector
      (readReq scopeA 0x7809 metaNode1 metaFh 0
        (UInt32.ofNat renderedA1.size)))
  let fetchStep3 ← LeanIn.Task.Async.ofIO fetcher.callList
  let acquiresStep3 ← LeanIn.Task.Async.ofIO resources.acquireList
  let statsStep3 ← LeanIn.Task.Async.ofIO (Projector.stats server.projector)
  let keepCache3 ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["docs", "keep"] 1 (bytesOf [0x4B, 0x4B]))
  let removedCache3 ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["docs", "removed"] 1 (filledBytes 5 0x52))
  let bCache3 ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeB ["b", "file"] 1 (bytesOf [0x42, 0x42, 0x42]))
  let expectedFetch3 : List FetchCall :=
    [{ scope := scopeA, path := ["docs", "keep"], size := 2 },
     { scope := scopeA, path := ["docs", "removed"], size := 5 },
     { scope := scopeB, path := ["b", "file"], size := 3 }]
  let expectedAcquires3 : List AcquireCall :=
    [{ scope := scopeA, path := ["docs", "keep"], backingId := 7, version := 1,
       resource := 1 },
     { scope := scopeA, path := ["docs", "removed"], backingId := 8, version := 1,
       resource := 2 },
     { scope := scopeB, path := ["b", "file"], backingId := 9, version := 1,
       resource := 3 }]

  -- Step 4: refresh A from A1 to A2 while preserving B.
  let snapBBefore ← LeanIn.Task.Async.ofIO
    (StateCell.snapshotFor? server.projector.cell scopeB)
  let stateBeforeRefresh ← LeanIn.Task.Async.ofIO
    (server.projector.mutex.atomically do pure (← get))
  let bNodeBefore := Fuse.Mem.nodeId? stateBeforeRefresh ["b"]
  let bFileNodeBefore := Fuse.Mem.nodeId? stateBeforeRefresh ["b", "file"]
  let bRecordBefore ← LeanIn.Task.Async.ofIO
    (Projector.openRecord? server.projector bRec.fh)
  let bCacheBefore ← LeanIn.Task.Async.ofIO (cacheFileBytes? config scopeB ["b", "file"] 1)
  let keepCacheBefore ← LeanIn.Task.Async.ofIO
    (cacheFileBytes? config scopeA ["docs", "keep"] 1)

  LeanIn.Task.Async.ofIO (Projector.setLayout server.projector scopeA a2)
  let refreshA ← Server.refreshScope server scopeA
  let resA := (refreshResult? refreshA).getD emptyRefreshResult
  let snapAAfter ← LeanIn.Task.Async.ofIO
    (StateCell.snapshotFor? server.projector.cell scopeA)
  let snapBAfter ← LeanIn.Task.Async.ofIO
    (StateCell.snapshotFor? server.projector.cell scopeB)
  let stateAfterRefresh ← LeanIn.Task.Async.ofIO
    (server.projector.mutex.atomically do pure (← get))
  let layoutBAfter ← LeanIn.Task.Async.ofIO (Projector.layoutFor server.projector scopeB)
  let metaRecord1After ← LeanIn.Task.Async.ofIO
    (Projector.openRecord? server.projector metaFh)
  let keepRecord1After ← LeanIn.Task.Async.ofIO
    (Projector.openRecord? server.projector keepFh)
  let removedRecord1After ← LeanIn.Task.Async.ofIO
    (Projector.openRecord? server.projector removedRec.fh)
  let bRecordAfter ← LeanIn.Task.Async.ofIO
    (Projector.openRecord? server.projector bRec.fh)
  let retiresAfterRefresh ← LeanIn.Task.Async.ofIO resources.retireList
  let statsAfterRefresh ← LeanIn.Task.Async.ofIO (Projector.stats server.projector)
  let removedCacheAfterRefresh ← LeanIn.Task.Async.ofIO
    (cacheFileAbsent config scopeA ["docs", "removed"] 1)
  let keepCacheAfterRefresh ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["docs", "keep"] 1 (bytesOf [0x4B, 0x4B]))
  let bCacheAfterRefresh ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeB ["b", "file"] 1 (bytesOf [0x42, 0x42, 0x42]))
  let bCacheBytesAfterRefresh ← LeanIn.Task.Async.ofIO
    (cacheFileBytes? config scopeB ["b", "file"] 1)
  let keepCacheBytesAfterRefresh ← LeanIn.Task.Async.ofIO
    (cacheFileBytes? config scopeA ["docs", "keep"] 1)
  let expectedMetaA2 : List Provider.MetadataRecord :=
    [{ scope := scopeA, path := ["docs"],
       metadata := { version := 2, entries := [("k", "A2")] } }]
  let expectedChangedA2 : BackingSpec :=
    { path := ["docs", "changed"], backingId := 11, size := 4, version := 2,
      mode := 0o444, openPolicy := .allow }
  let expectedRemovedA1 : BackingSpec :=
    { path := ["docs", "removed"], backingId := 8, size := 5, version := 1,
      mode := 0o444, openPolicy := .allow }
  let expectedMetaSpecA2 : MetadataSpec :=
    { dir := ["docs"], version := 2, fields := [("k", "A2")] }

  let readOldMeta ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest server.projector
      (readReq scopeA 0x7810 metaNode1 metaFh 0
        (UInt32.ofNat renderedA1.size)))
  let metaLookup2 ← LeanIn.Task.Async.ofIO
    (memH.handle (lookupReq scopeA 0x7811 docsNode ".metadata.json") ctx)
  let metaNode2 := ((entryOut? metaLookup2).map (fun e => e.nodeid)).getD 0
  let changedLookup ← LeanIn.Task.Async.ofIO
    (memH.handle (lookupReq scopeA 0x7812 docsNode "changed") ctx)
  let changedNode := ((entryOut? changedLookup).map (fun e => e.nodeid)).getD 0
  let metaOpen2 ← LeanIn.Task.Async.ofIO
    (server.handler.handle (openReq scopeA 0x7813 metaNode2 0) ctx)
  let outMeta2? := openOut? metaOpen2
  let meta2Fh := (outMeta2?.map (fun o => o.fh)).getD 0
  let changedOpen ← LeanIn.Task.Async.ofIO
    (server.handler.handle (openReq scopeA 0x7814 changedNode 0) ctx)
  let outChanged? := openOut? changedOpen
  let changedFh := (outChanged?.map (fun o => o.fh)).getD 0
  let meta2Record? ← LeanIn.Task.Async.ofIO
    (Projector.openRecord? server.projector meta2Fh)
  let changedRecord? ← LeanIn.Task.Async.ofIO
    (Projector.openRecord? server.projector changedFh)
  let readNewMeta ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest server.projector
      (readReq scopeA 0x7815 metaNode2 meta2Fh 0
        (UInt32.ofNat renderedA2.size)))
  let getattrMeta2 ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest server.projector (getattrReq scopeA 0x7816 metaNode2))
  let stateAfterOpens ← LeanIn.Task.Async.ofIO
    (server.projector.mutex.atomically do pure (← get))
  let fetchStep4 ← LeanIn.Task.Async.ofIO fetcher.callList
  let acquiresStep4 ← LeanIn.Task.Async.ofIO resources.acquireList
  let statsStep4 ← LeanIn.Task.Async.ofIO (Projector.stats server.projector)
  let changedCache4 ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["docs", "changed"] 2
      (bytesOf [0x43, 0x43, 0x43, 0x43]))
  let expectedFetch4 : List FetchCall :=
    expectedFetch3 ++ [{ scope := scopeA, path := ["docs", "changed"], size := 4 }]
  let expectedAcquires4 : List AcquireCall :=
    expectedAcquires3 ++
      [{ scope := scopeA, path := ["docs", "changed"], backingId := 11, version := 2,
         resource := 4 }]
  let meta2AttrOk :=
    match attrOut? getattrMeta2 with
    | some a => a.attr.size == UInt64.ofNat renderedA2.size && a.attr.mtime == 2
    | none => false

  -- Step 5: release all handles and inspect final state.
  let releaseKeep ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest server.projector
      (releaseReq scopeA 0x7820 keepNode keepFh))
  let releaseOldMeta ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest server.projector
      (releaseReq scopeA 0x7821 metaNode1 metaFh))
  let releaseOldRemoved ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest server.projector
      (releaseReq scopeA 0x7822 removedRec.nodeId removedRec.fh))
  let releaseNewMeta ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest server.projector
      (releaseReq scopeA 0x7823 metaNode2 meta2Fh))
  let releaseChanged ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest server.projector
      (releaseReq scopeA 0x7824 changedNode changedFh))
  let releaseB ← LeanIn.Task.Async.ofIO
    (Projector.handleRequest server.projector
      (releaseReq scopeB 0x7825 bRec.nodeId bRec.fh))
  let recordsFinal ← LeanIn.Task.Async.ofIO (Projector.openRecords server.projector)
  let statsFinal ← LeanIn.Task.Async.ofIO (Projector.stats server.projector)
  let retiresFinal ← LeanIn.Task.Async.ofIO resources.retireList
  let filesBeforeClose ← LeanIn.Task.Async.ofIO (fileSet (r / "users"))
  let removedCacheFinalAbsent ← LeanIn.Task.Async.ofIO
    (cacheFileAbsent config scopeA ["docs", "removed"] 1)
  let keepCacheFinal ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["docs", "keep"] 1 (bytesOf [0x4B, 0x4B]))
  let changedCacheFinal ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeA ["docs", "changed"] 2
      (bytesOf [0x43, 0x43, 0x43, 0x43]))
  let bCacheFinal ← LeanIn.Task.Async.ofIO
    (cacheFileHasBytes config scopeB ["b", "file"] 1 (bytesOf [0x42, 0x42, 0x42]))
  let noTmpBeforeClose ← LeanIn.Task.Async.ofIO (noTmpUnder r)
  let keepCachePath := cachePathOrEmpty config scopeA ["docs", "keep"] 1
  let changedCachePath := cachePathOrEmpty config scopeA ["docs", "changed"] 2
  let bCachePath := cachePathOrEmpty config scopeB ["b", "file"] 1
  let expectedFinalFiles :=
    sortStrings [keepCachePath.toString, changedCachePath.toString, bCachePath.toString]

  -- Step 6: close and closed refusals.
  let close1Ok ← LeanIn.Task.Async.ofIO <| (try
      Server.close server
      pure true
    catch _ => pure false)
  let installClosed ← LeanIn.Task.Async.ofIO
    (captureIOErrorText (Server.installScope server scopeA))
  let openClosed ← LeanIn.Task.Async.ofIO
    (captureIOErrorText (Projector.openFile server.projector scopeA credA ["docs", "keep"]))
  let fillClosed ← LeanIn.Task.Async.ofIO
    (captureIOErrorText
      (Projector.fillCache server.projector scopeA 1 ["docs", "keep"] 1
        (bytesOf [0x4B])))
  let reloadClosed ← LeanIn.Task.Async.ofIO
    (captureIOErrorText (Projector.reloadMetadata server.projector scopeA ["docs"]))
  let refreshClosed ← Server.refreshScope server scopeA
  let close2Ok ← LeanIn.Task.Async.ofIO <| (try
      Server.close server
      pure true
    catch _ => pure false)
  let fetchAfterClose ← LeanIn.Task.Async.ofIO fetcher.callList
  let acquiresAfterClose ← LeanIn.Task.Async.ofIO resources.acquireList
  let retiresAfterClose ← LeanIn.Task.Async.ofIO resources.retireList
  let statsAfterClose ← LeanIn.Task.Async.ofIO (Projector.stats server.projector)
  let filesAfterClose ← LeanIn.Task.Async.ofIO (fileSet (r / "users"))
  let recordsAfterClose ← LeanIn.Task.Async.ofIO (Projector.openRecords server.projector)
  let noTmpAfterClose ← LeanIn.Task.Async.ofIO (noTmpUnder r)
  let refreshClosedOk :=
    match refreshClosed with
    | .error (.blockingFailed msg) => msg == "projector is closed"
    | _ => false
  let closedPrefixOk (text : String) : Bool :=
    text == "DynamicProjection: projector is closed"

  let cases1 : List CheckCase :=
    [ checkBool "invalid blockingWorkers config error text"
        (strContains workerMsg "DynamicProjection: invalid configuration:" &&
          strContains workerMsg "blockingWorkers=0") workerMsg
    , checkBool "invalid empty cacheRoot config error text"
        (strContains rootMsg "DynamicProjection: invalid configuration:" &&
          strContains rootMsg
            "cacheRoot must be non-empty and blockingWorkers positive (blockingWorkers=2)")
        rootMsg
    , checkEq "invalid config calls no fetcher" ([] : List FetchCall) fetchAfterInvalid
    , checkEq "invalid config calls no metadata source" ([] : List MetaCall)
        metaAfterInvalid
    , checkEq "invalid config acquires no resource" ([] : List AcquireCall)
        acquiresAfterInvalid
    , checkEq "invalid config creates no users directory" true usersAbsent
    , checkBool "pre-pump runAsync returns typed invalidDescriptor" runBeforeOk
        (repr runBefore)
    , checkEq "pre-pump pump? none" true pumpBefore?.isNone
    , checkEq "pre-pump sinkReady false" false sinkReadyBefore
    , checkEq "pre-pump sink? none" true sinkBefore?.isNone
    , checkBool "pre-pump server closes" closeServer0Ok "Server.close threw"
    , checkEq "install A generation 0" (0 : UInt64) installA.report.generation
    , checkEq "install B generation 0" (0 : UInt64) installB.report.generation
    , checkEq "two-scope installs refreshes 2" (2 : Nat) statsSetup.refreshes
    , checkEq "A snapshot generation 0" (some (0 : UInt64))
        (snapA0.map (fun s => s.generation))
    , checkEq "B snapshot generation 0" (some (0 : UInt64))
        (snapB0.map (fun s => s.generation))
    , checkEq "A snapshot metadata exact" (some expectedMetaA1)
        (snapA0.map (fun s => s.metadata))
    , checkEq "B snapshot metadata exact" (some expectedMetaB1)
        (snapB0.map (fun s => s.metadata))
    , checkEq "layoutFor A stays A1" a1 layoutA0
    , checkEq "layoutFor B stays B1" b1 layoutB0
    , checkEq "no cache files before fills" ([] : List String) usersFilesBeforeFills
    , checkBool "A docs lookup valid entry" (entryOut? docsA).isSome (describeResult docsA)
    , checkBool "A keep lookup valid entry" (entryOut? keepA).isSome (describeResult keepA)
    , checkBool "A removed lookup valid entry" (entryOut? removedA).isSome
        (describeResult removedA)
    , checkBool "B b lookup valid entry" (entryOut? bB).isSome (describeResult bB)
    , checkBool "B file lookup valid entry" (entryOut? fileB).isSome (describeResult fileB)
    , checkEq "A docs node matches shared binding" (some docsNode) docsBinding3
    , checkEq "A keep node matches shared binding" (some keepNode) keepBinding3
    , checkEq "A removed node matches shared binding" (some removedNode) removedBinding3
    , checkEq "B b node matches shared binding" (some bNode) bBinding3
    , checkEq "B file node matches shared binding" (some bFileNode) bFileBinding3
    , checkBool "A and B node ids distinct"
        (docsNode != bNode && docsNode != bFileNode &&
         keepNode != bNode && keepNode != bFileNode &&
         removedNode != bNode && removedNode != bFileNode)
        s!"A docs={docsNode}, keep={keepNode}, removed={removedNode}; B b={bNode}, file={bFileNode}; failing pairs: docs/b={docsNode == bNode}, docs/file={docsNode == bFileNode}, keep/b={keepNode == bNode}, keep/file={keepNode == bFileNode}, removed/b={removedNode == bNode}, removed/file={removedNode == bFileNode}"
    , checkBool "A1 metadata OPEN via Server.handler returns open backingId 0"
        (match outMeta1? with | some o => o.backingId == 0 | none => false)
        (describeResult metaOpen1)
    , checkBool "A1 metadata OpenRecord fields exact"
        (match metaRecord1? with
         | some rec =>
           rec.scope == scopeA && rec.version == 1 && rec.backingId.isNone &&
             rec.resource.isNone && rec.storagePath == ["docs", ".metadata.json"] &&
             !rec.retired
         | none => false) (repr metaRecord1?)
    , checkBool "A1 metadata READ exact rendered A1 bytes and size"
        (readDataSizeEquals readMeta1 renderedA1) (describeResult readMeta1)
    , checkBool "A keep OPEN via Server.handler returns open backingId 7"
        (match outKeep? with | some o => o.backingId == 7 | none => false)
        (describeResult keepOpen)
    , checkBool "A keep OpenRecord exact"
        (match keepRecord1? with
         | some rec =>
           rec.scope == scopeA && rec.version == 1 && rec.backingId == some 7 &&
             rec.resource == some 1 && !rec.retired
         | none => false) (repr keepRecord1?)
    , checkBool "A removed OpenRecord exact"
        (match removedRecord1? with
         | some rec =>
           rec.scope == scopeA && rec.version == 1 && rec.backingId == some 8 &&
             rec.resource == some 2 && !rec.retired
         | none => false) (repr removedRecord1?)
    , checkBool "B file OpenRecord exact"
        (match bRecord1? with
         | some rec =>
           rec.scope == scopeB && rec.version == 1 && rec.backingId == some 9 &&
             rec.resource == some 3 && !rec.retired
         | none => false) (repr bRecord1?)
    , checkBool "A keep cache file holds KK" keepCache3 (repr keepCachePath)
    , checkBool "A removed cache file holds RRRRR" removedCache3 "cache mismatch"
    , checkBool "B file cache file holds BBB" bCache3
        (repr (cachePathOrEmpty config scopeB ["b", "file"] 1))
    , checkEq "fetch calls after opens exact in order" expectedFetch3 fetchStep3
    , checkEq "acquire ledger after opens exact in order" expectedAcquires3 acquiresStep3
    , checkEq "stats fetches after opens" (3 : Nat) statsStep3.fetches
    , checkEq "stats cacheWrites after opens" (3 : Nat) statsStep3.cacheWrites
    , checkEq "stats opens after four opens" (4 : Nat) statsStep3.opens ]

  let cases2 : List CheckCase :=
    [ refreshOkCase "refreshScope A succeeds" refreshA
    , checkEq "A refresh report generation 1" (1 : UInt64) resA.report.generation
    , checkBool "A refresh report changed contains metadata path"
        (resA.report.changed.contains ["docs", ".metadata.json"])
        (repr resA.report.changed)
    , checkBool "A refresh report changed contains changed backing path"
        (resA.report.changed.contains ["docs", "changed"]) (repr resA.report.changed)
    , checkEq "A refresh report removed exact" [["docs", "removed"]] resA.report.removed
    , checkEq "A refresh metadataChanged exact" [["docs", ".metadata.json"]]
        resA.effects.metadataChanged
    , checkEq "A refresh metadataUpdated exact" [expectedMetaSpecA2]
        resA.effects.metadataUpdated
    , checkEq "A refresh metadataRemoved empty" ([] : List Provider.Path)
        resA.effects.metadataRemoved
    , checkBool "A refresh changedBackings contains A2 changed spec"
        (resA.effects.changedBackings.contains expectedChangedA2)
        (repr resA.effects.changedBackings)
    , checkBool "A refresh removedBackings contains A1 removed spec"
        (resA.effects.removedBackings.contains expectedRemovedA1)
        (repr resA.effects.removedBackings)
    , checkEq "A refresh pendingFills exact" [(["docs", "changed"], (2 : UInt64))]
        resA.effects.pendingFills
    , checkEq "A refresh pendingFillGeneration 1" (1 : UInt64)
        resA.effects.pendingFillGeneration
    , checkBool "A refresh retiredHandles contains old metadata and removed fhs and not keep"
        (resA.effects.retiredHandles.contains metaFh &&
          resA.effects.retiredHandles.contains removedRec.fh &&
          !resA.effects.retiredHandles.contains keepFh)
        s!"retired={repr resA.effects.retiredHandles}, meta={metaFh}, removed={removedRec.fh}, keep={keepFh}"
    , checkBool "A refresh retiredBackings contains resource 2"
        (resA.effects.retiredBackings.contains 2) (repr resA.effects.retiredBackings)
    , checkEq "resource retire ledger after refresh exact [2]" [2] retiresAfterRefresh
    , checkBool "old metadata record retired"
        (metaRecord1After.map (fun r => r.retired) == some true) (repr metaRecord1After)
    , checkBool "old removed record retired with resource retired"
        (match removedRecord1After with
         | some r => r.retired && r.resourceRetired
         | none => false) (repr removedRecord1After)
    , checkBool "keep record remains unretired"
        (keepRecord1After.map (fun r => r.retired) == some false) (repr keepRecord1After)
    , checkBool "old metadata node id retired"
        (Fuse.Mem.isRetiredNodeId stateAfterRefresh metaNode1)
        (repr stateAfterRefresh.retiredNodeIds)
    , checkBool "old removed node id retired"
        (Fuse.Mem.isRetiredNodeId stateAfterRefresh removedNode)
        (repr stateAfterRefresh.retiredNodeIds)
    , checkBool "keep node id not retired"
        (!Fuse.Mem.isRetiredNodeId stateAfterRefresh keepNode)
        (repr stateAfterRefresh.retiredNodeIds)
    , checkBool "old removed cache file absent after refresh" removedCacheAfterRefresh
        "removed v1 still present"
    , checkBool "keep cache file still KK after refresh" keepCacheAfterRefresh
        "keep cache changed"
    , checkBool "B cache file still BBB after refresh" bCacheAfterRefresh
        "B cache changed"
    , checkEq "A keep cache bytes unchanged by refresh" keepCacheBefore
        keepCacheBytesAfterRefresh
    , checkEq "B cache bytes unchanged by refresh" bCacheBefore
        bCacheBytesAfterRefresh
    , checkEq "A snapshot generation after refresh" (some (1 : UInt64))
        (snapAAfter.map (fun s => s.generation))
    , checkEq "A snapshot metadata after refresh" (some expectedMetaA2)
        (snapAAfter.map (fun s => s.metadata))
    , checkEq "B snapshot unchanged by A refresh" snapBBefore snapBAfter
    , checkBool "B metadata untouched by A refresh"
        (snapBAfter.map (fun s => s.metadata) == some expectedMetaB1)
        (repr (snapBAfter.map (fun s => s.metadata)))
    , checkEq "B node bindings unchanged by A refresh" (some bNodeBefore, some bFileNodeBefore)
        (Fuse.Mem.nodeId? stateAfterRefresh ["b"],
          Fuse.Mem.nodeId? stateAfterRefresh ["b", "file"])
    , checkEq "B open record unchanged by A refresh" bRecordBefore bRecordAfter
    , checkEq "layoutFor B still B1 after A refresh" b1 layoutBAfter
    , checkEq "stats refreshes after A refresh" (3 : Nat) statsAfterRefresh.refreshes
    , checkEq "stats retiredHandles after A refresh" (2 : Nat)
        statsAfterRefresh.retiredHandles
    , checkEq "stats retiredBackings after A refresh" (1 : Nat)
        statsAfterRefresh.retiredBackings
    , checkEq "stats fetches unchanged by A refresh" (3 : Nat) statsAfterRefresh.fetches
    , checkDataEq "old metadata handle still reads pinned rendered A1" renderedA1 readOldMeta
    , checkBool "refreshed metadata OPEN via Server.handler succeeds"
        (outMeta2?.isSome) (describeResult metaOpen2)
    , checkBool "refreshed metadata record fields"
        (match meta2Record? with
         | some rec =>
           rec.scope == scopeA && rec.version == 2 && rec.backingId.isNone &&
             rec.resource.isNone && rec.nodeId != metaNode1 &&
             !Fuse.Mem.isRetiredNodeId stateAfterOpens rec.nodeId
         | none => false) (repr meta2Record?)
    , checkBool "refreshed metadata READ exact rendered A2 bytes and size"
        (readDataSizeEquals readNewMeta renderedA2) (describeResult readNewMeta)
    , checkBool "refreshed metadata GETATTR size and mtime 2" meta2AttrOk
        (describeResult getattrMeta2)
    , checkBool "refreshed changed OPEN via Server.handler returns open backingId 11"
        (match outChanged? with | some o => o.backingId == 11 | none => false)
        (describeResult changedOpen)
    , checkBool "changed record fields exact"
        (match changedRecord? with
         | some rec =>
           rec.scope == scopeA && rec.version == 2 && rec.resource == some 4 &&
             rec.backingId == some 11 && !rec.retired &&
             rec.nodeId != removedNode &&
             !Fuse.Mem.isRetiredNodeId stateAfterOpens rec.nodeId
         | none => false) (repr changedRecord?)
    , checkEq "fetch calls after changed open exact" expectedFetch4 fetchStep4
    , checkEq "acquire ledger after changed open exact" expectedAcquires4 acquiresStep4
    , checkBool "changed v2 cache file holds CCCC" changedCache4 "changed cache mismatch"
    , checkEq "stats fetches after changed open" (4 : Nat) statsStep4.fetches
    , checkEq "stats cacheWrites after changed open" (4 : Nat) statsStep4.cacheWrites
    , checkEq "stats opens after both metadata opens and changed" (6 : Nat)
        statsStep4.opens
    , checkBool "changed record not retired"
        (changedRecord?.map (fun r => r.retired) == some false)
        (repr changedRecord?) ]

  let cases3 : List CheckCase :=
    [ checkResultEq "release A keep returns empty" replyOkEmpty releaseKeep
    , checkResultEq "release A old metadata returns empty" replyOkEmpty releaseOldMeta
    , checkResultEq "release A old removed returns empty" replyOkEmpty releaseOldRemoved
    , checkResultEq "release A new metadata returns empty" replyOkEmpty releaseNewMeta
    , checkResultEq "release A changed returns empty" replyOkEmpty releaseChanged
    , checkResultEq "release B file returns empty" replyOkEmpty releaseB
    , checkEq "open records empty after releases" ([] : List OpenRecord) recordsFinal
    , checkEq "stats releases after six releases" (6 : Nat) statsFinal.releases
    , checkEq "stats retiredBackings after releases" (4 : Nat) statsFinal.retiredBackings
    , checkEq "retire ledger length 4" (4 : Nat) retiresFinal.length
    , checkEq "retire resource 1 once" (1 : Nat) (countRetire retiresFinal 1)
    , checkEq "retire resource 2 once" (1 : Nat) (countRetire retiresFinal 2)
    , checkEq "retire resource 3 once" (1 : Nat) (countRetire retiresFinal 3)
    , checkEq "retire resource 4 once" (1 : Nat) (countRetire retiresFinal 4)
    , checkEq "final cache files exact set" expectedFinalFiles filesBeforeClose
    , checkBool "removed cache file absent at cleanup" removedCacheFinalAbsent
        "removed v1 present"
    , checkBool "keep cache file holds KK at cleanup" keepCacheFinal "cache mismatch"
    , checkBool "changed cache file holds CCCC at cleanup" changedCacheFinal
        "cache mismatch"
    , checkBool "B file cache file holds BBB at cleanup" bCacheFinal "cache mismatch"
    , checkBool "no temporary files remain after cleanup" noTmpBeforeClose
        "temporary file present" ]

  let cases4 : List CheckCase :=
    [ checkBool "Server.close succeeds first time" close1Ok "Server.close threw"
    , checkBool "closed installScope throws projector is closed"
        (closedPrefixOk installClosed) installClosed
    , checkBool "closed openFile throws projector is closed"
        (closedPrefixOk openClosed) openClosed
    , checkBool "closed fillCache throws projector is closed"
        (closedPrefixOk fillClosed) fillClosed
    , checkBool "closed reloadMetadata throws projector is closed"
        (closedPrefixOk reloadClosed) reloadClosed
    , checkBool "closed refreshScope returns blockingFailed projector is closed"
        refreshClosedOk (repr refreshClosed)
    , checkBool "Server.close succeeds second time idempotent" close2Ok
        "Server.close threw"
    , checkEq "close/refusals cause no new fetch calls" fetchStep4 fetchAfterClose
    , checkEq "close/refusals cause no new resource acquires" acquiresStep4 acquiresAfterClose
    , checkEq "close/refusals cause no new resource retires" retiresFinal retiresAfterClose
    , checkEq "close/refusals leave stats unchanged" statsFinal statsAfterClose
    , checkEq "close/refusals leave cache files unchanged" filesBeforeClose filesAfterClose
    , checkEq "close/refusals leave open records empty" ([] : List OpenRecord)
        recordsAfterClose
    , checkBool "close/refusals leave no temporary files" noTmpAfterClose
        "temporary file present" ]

  pure (cases1 ++ cases2 ++ cases3 ++ cases4)

private def dp8Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let r := root / "DP8"
  LeanIn.Task.Async.ofIO (ensureDir r)
  match ← captureInterruptContext with
  | none =>
    pure { name := "DP8", cases :=
      [failCase "obtain handler context" "no request reached the capturing handler"] }
  | some ctx =>
    let cases ← dp8Program r ctx
    pure { name := "DP8", cases := cases }

-- Registration and main ---------------------------------------------------------------------

private def groupBuilders :
    List (String × (System.FilePath → (LeanIn.Task.Item → BaseIO Unit) →
      LeanIn.Task.Async CheckGroup)) :=
  [ ("DP1", dp1Group), ("DP2", dp2Group), ("DP3", dp3Group),
    ("DP4", dp4Group), ("DP5", dp5Group), ("DP6", dp6Group),
    ("DP7", dp7Group), ("DP8", dp8Group) ]

def main : IO UInt32 := do
  let root? ← IO.getEnv "DYNAMIC_PROJECTION_CACHE_ROOT"
  match root? with
  | none =>
    IO.println "FAIL DP1: DYNAMIC_PROJECTION_CACHE_ROOT is required and must name an absolute existing directory"
    (← IO.getStdout).flush
    IO.Process.exit 1
  | some root =>
    if root.isEmpty || !strStartsWith root "/" || !(← isDirectory root) then
      IO.println "FAIL DP1: DYNAMIC_PROJECTION_CACHE_ROOT is required and must name an absolute existing directory"
      (← IO.getStdout).flush
      IO.Process.exit 1
    else
      let rootPath : System.FilePath := System.FilePath.mk root
      let mut total := 0
      let mut failures := 0
      for (name, build) in groupBuilders do
        let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
        let push := LeanIn.Runtime.sharedPush e
        let group ← try
            let (_, g) ← LeanIn.Runtime.runCarriersWait e 3 (build rootPath push)
            pure g
          catch err =>
            pure { name := name, cases := [failCase "group execution" (toString err)] }
        let (count, groupFailures) ← emitGroup group
        total := total + count
        failures := failures + groupFailures
      if failures == 0 then
        IO.println s!"all checks passed ({total} cases)"
      else
        IO.println s!"{failures} of {total} checks failed"
      (← IO.getStdout).flush
      IO.Process.exit (if failures == 0 then (0 : UInt8) else 1)

end DynamicProjectionCheck

def main : IO UInt32 := DynamicProjectionCheck.main
