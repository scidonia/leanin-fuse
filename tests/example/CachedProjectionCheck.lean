import Std
import LeanIn
import CachedProjection
import Fuse.Op
import Fuse.Wire
import Fuse.Session
import Fuse.Mem
import Fuse.Provider
import Fuse.Projection

/-!
# `cached-projection-check`

Deterministic in-process checks for the cached-projection example package, its public
`CachedProjection` API, the per-user cache layout under `CACHED_PROJECTION_CACHE_ROOT`, and its
composition with public `Fuse` primitives. Groups CP1 through CP15 print `ok` or `FAIL` with case
counts and the process exits nonzero on any failure.
-/

set_option maxRecDepth 4000

namespace CachedProjectionCheck

open CachedProjection
open Fuse
open Fuse.Provider
open Fuse.Projection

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

private def checkBool (label : String) (condition : Bool) (detail : String) : CheckCase :=
  if condition then okCase label else failCase label detail

private def describeBytes (b : ByteArray) : String :=
  s!"[{String.intercalate ", " (b.toList.map (fun x => toString x.toNat))}]"

private instance : Repr ByteArray where
  reprPrec b _ := Std.Format.text (describeBytes b)

private def checkBytesEq (label : String) (expected observed : ByteArray) : CheckCase :=
  if expected == observed then
    okCase label
  else
    failCase label s!"expected bytes {describeBytes expected}, observed bytes {describeBytes observed}"

private def checkOptBytesEq (label : String) (expected observed : Option ByteArray) : CheckCase :=
  match expected, observed with
  | none, none => okCase label
  | some e, some o => checkBytesEq label e o
  | none, some o => failCase label s!"expected none, observed bytes {describeBytes o}"
  | some e, none => failCase label s!"expected bytes {describeBytes e}, observed none"

private def resultEq (a b : Except Fuse.Errno Fuse.Reply) : Bool :=
  match a, b with
  | .ok x, .ok y => x == y
  | .error x, .error y => x == y
  | _, _ => false

private def describeResult : Except Fuse.Errno Fuse.Reply → String
  | .ok r => s!"ok {repr r}"
  | .error e => s!"error {repr e}"

private def checkResultEq (label : String) (expected observed : Except Fuse.Errno Fuse.Reply) : CheckCase :=
  if resultEq expected observed then
    okCase label
  else
    failCase label s!"expected {describeResult expected}, observed {describeResult observed}"

private def checkErr (label : String) (expected : Fuse.Errno)
    (observed : Except Fuse.Errno Fuse.Reply) : CheckCase :=
  match observed with
  | .error e => checkEq label expected e
  | .ok r => failCase label s!"expected error {repr expected}, observed ok {repr r}"

private def checkOkUnit (label : String) (result : Except Fuse.Errno Unit) : CheckCase :=
  match result with
  | .ok () => okCase label
  | .error e => failCase label s!"expected ok (), observed error {repr e}"

private def checkErrUnit (label : String) (expected : Fuse.Errno)
    (result : Except Fuse.Errno Unit) : CheckCase :=
  match result with
  | .error e => checkEq label expected e
  | .ok () => failCase label s!"expected error {repr expected}, observed ok ()"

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
  if groupFailures == 0 then
    IO.println s!"ok   {group.name} ({count} cases)"
  else
    IO.println s!"FAIL {group.name} ({groupFailures}/{count} cases failed)"
  pure (count, groupFailures)

-- Byte/string helpers ----------------------------------------------------------------------

private def filledBytes (n : Nat) (marker : Nat) : ByteArray :=
  ByteArray.mk (Array.replicate n (UInt8.ofNat marker))

private def utf8Bytes (s : String) : ByteArray := s.toUTF8

private def bytesList (xs : List Nat) : List UInt8 :=
  xs.map (fun n => UInt8.ofNat n)

private def bytesEqList (b : ByteArray) (xs : List Nat) : Bool :=
  b.toList == bytesList xs

private def strStartsWith (s pre : String) : Bool :=
  let sl := s.toList
  let pl := pre.toList
  sl.take pl.length == pl

private def strEndsWith (s suffix : String) : Bool :=
  let sl := s.toList
  let xl := suffix.toList
  if xl.length > sl.length then false
  else sl.drop (sl.length - xl.length) == xl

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
  let m ← pathMetadata? p
  pure m.isNone

private def isRegularFile (p : System.FilePath) : IO Bool := do
  match ← pathMetadata? p with
  | some md => pure (md.type == .file)
  | none => pure false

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

private def writeFixture (p : System.FilePath) (bytes : ByteArray) : IO Unit := do
  match p.parent with
  | some d => IO.FS.createDirAll d
  | none => pure ()
  IO.FS.writeBinFile p bytes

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

-- LeanIn/Join helpers ----------------------------------------------------------------------

private def awaitJoinAsync {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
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

private def newJoinUnit : IO (LeanIn.Task.Join Unit) :=
  (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))

private def resolveJoinIO (push : LeanIn.Task.Item → BaseIO Unit)
    (j : LeanIn.Task.Join Unit) : IO Unit :=
  LeanIn.Task.Join.resolveFirst j push ()

private def gateBefore (push : LeanIn.Task.Item → BaseIO Unit)
    (entered release : LeanIn.Task.Join Unit) : IO Unit := do
  LeanIn.Task.Join.resolveFirst entered push ()
  joinWaitIO release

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

private def record (f : FakeFetcher) (scope : Provider.UserScope) (path : Provider.Path)
    (size : UInt64) : IO (Except Fuse.Errno ByteArray) := do
  let call : FetchCall := { scope := scope, path := path, size := size }
  let index ← f.calls.atomically do
    let xs ← get
    set (xs ++ [call])
    pure (xs.length + 1)
  f.core call index

private def asFetcher (f : FakeFetcher) : Fetcher :=
  { fetch := fun scope path size => f.record scope path size }

private def callList (f : FakeFetcher) : IO (List FetchCall) :=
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

private def record (m : FakeMetadataSource) (scope : Provider.UserScope) (dir : Provider.Path) :
    IO (Except Fuse.Errno (Option Provider.Metadata)) := do
  let call : MetaCall := { scope := scope, dir := dir }
  let index ← m.calls.atomically do
    let xs ← get
    set (xs ++ [call])
    pure (xs.length + 1)
  m.core call index

private def asSource (m : FakeMetadataSource) : MetadataSource :=
  { load := fun scope dir => m.record scope dir }

private def callList (m : FakeMetadataSource) : IO (List MetaCall) :=
  m.calls.atomically do pure (← get)

end FakeMetadataSource

-- Provider/service helpers -----------------------------------------------------------------

private def scopeRoot : UserScope := { uid := 0, gid := 0 }
private def scopeA : UserScope := { uid := 1000, gid := 1000 }
private def scopeB : UserScope := { uid := 2000, gid := 1000 }
private def scopeC : UserScope := { uid := 3000, gid := 1000 }

private def mkNodeAttr (size : UInt64) (mode : UInt32) (uid gid : UInt32)
    (nlink : UInt32) (mtime : UInt64 := 0) : NodeAttr :=
  { ino := 0, size := size, mode := mode, nlink := nlink, uid := uid, gid := gid,
    mtime := mtime, mtimeNsec := 0 }

private def dirEntry (path : Provider.Path) (mode : UInt32 := 0x1ed)
    (uid : UInt32 := 0) (gid : UInt32 := 0) (openPolicy : OpenPolicy := .mode) :
    Provider.Entry :=
  { path := path, kind := .directory, attr := mkNodeAttr 0 mode uid gid 2, openPolicy := openPolicy }

private def backingEntry (path : Provider.Path) (backingId : Int32) (size : UInt64)
    (mode : UInt32 := 0x124) (uid : UInt32 := 0) (gid : UInt32 := 0)
    (openPolicy : OpenPolicy := .mode) : Provider.Entry :=
  { path := path, kind := .backing backingId, attr := mkNodeAttr size mode uid gid 1,
    openPolicy := openPolicy }

private def shadowEntry (path : Provider.Path) (backingId : Int32) (size : UInt64)
    (mode : UInt32) (uid : UInt32) (gid : UInt32) (openPolicy : OpenPolicy) :
    Provider.Entry :=
  backingEntry path backingId size mode uid gid openPolicy

private def newServiceIO (cacheRoot : System.FilePath) (fetcher : FakeFetcher)
    (metaSrc : FakeMetadataSource) (workers : Nat := 2) : IO Service :=
  Service.new { cacheRoot := cacheRoot, blockingWorkers := workers }
    fetcher.asFetcher metaSrc.asSource

private def newService (cacheRoot : System.FilePath) (fetcher : FakeFetcher)
    (metaSrc : FakeMetadataSource) (workers : Nat := 2) : LeanIn.Task.Async Service :=
  LeanIn.Task.Async.ofIO (newServiceIO cacheRoot fetcher metaSrc workers)

private def mkHeader (scope : UserScope) (nodeid unique : UInt64) : InHeader :=
  { len := 0, opcode := 0, unique := unique, nodeid := nodeid, uid := scope.uid, gid := scope.gid,
    pid := 1234, totalExtlen := 0, padding := 0 }

private def reqUnique (scope : UserScope) (nodeid unique : UInt64) (body : RequestBody) :
    Request :=
  { header := mkHeader scope nodeid unique, body := body }

private def req (scope : UserScope) (nodeid : UInt64) (body : RequestBody) : Request :=
  reqUnique scope nodeid 1 body

private def sendReq (svc : Service) (request : Request) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) :=
  Service.handleRequestAsync svc request

private def lookupReq (scope : UserScope) (parent : UInt64) (name : String) : Request :=
  req scope parent (.lookup (utf8Bytes name))

private def getattrReq (scope : UserScope) (nodeid : UInt64) : Request :=
  req scope nodeid (.getattr { getattrFlags := 0, dummy := 0, fh := 0 })

private def openReq (scope : UserScope) (nodeid : UInt64) (flags : UInt32) : Request :=
  req scope nodeid (.open { flags := flags, openFlags := 0 })

private def opendirReq (scope : UserScope) (nodeid : UInt64) (flags : UInt32) : Request :=
  req scope nodeid (.opendir { flags := flags, openFlags := 0 })

private def readReq (scope : UserScope) (nodeid fh : UInt64) (offset : UInt64) (size : UInt32) :
    Request :=
  req scope nodeid (.read { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0, flags := 0, padding := 0 })

private def releaseReq (scope : UserScope) (nodeid fh : UInt64) : Request :=
  req scope nodeid (.release { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 })

private def readdirReq (scope : UserScope) (nodeid fh : UInt64) (offset : UInt64)
    (size : UInt32) : Request :=
  req scope nodeid (.readdir { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0, flags := 0, padding := 0 })

private def releasedirReq (scope : UserScope) (nodeid fh : UInt64) : Request :=
  req scope nodeid (.releasedir { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 })

private def accessReq (scope : UserScope) (nodeid : UInt64) (mask : UInt32) : Request :=
  req scope nodeid (.access { mask := mask, padding := 0 })

private def statfsReq (scope : UserScope) (nodeid : UInt64) : Request :=
  req scope nodeid .statfs

private def nodeIdOrZero (res : Except Fuse.Errno Fuse.Reply) : UInt64 :=
  (entryNodeId? res).getD 0

private def lookupNode (svc : Service) (scope : UserScope) (parent : UInt64)
    (name : String) : LeanIn.Task.Async UInt64 := do
  let res ← sendReq svc (lookupReq scope parent name)
  pure (nodeIdOrZero res)

private def putEntry (svc : Service) (entry : Provider.Entry) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  Service.putBaseEntry svc entry

private def putShadow (svc : Service) (entry : Provider.Entry) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  Service.putShadowEntry svc entry

private def putMetadataCall (svc : Service) (scope : UserScope) (dir : Provider.Path)
    (metadata : Provider.Metadata) : LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  Service.putMetadata svc scope dir metadata

private def putPolicyCall (svc : Service) (path : Provider.Path) (policy : OpenPolicy) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  Service.putPolicy svc path policy

private def invalidateCall (svc : Service) (scope : UserScope) (path : Provider.Path) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  Service.invalidate svc scope path

private def invalidateScopeCall (svc : Service) (scope : UserScope) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  Service.invalidateScope svc scope

private def statsOf (svc : Service) : LeanIn.Task.Async Stats :=
  LeanIn.Task.Async.ofIO (Service.stats svc)

-- CP1 --------------------------------------------------------------------------------------

private def cp1Cases (root : System.FilePath) : IO (List CheckCase) := do
  let grpRoot := root / "CP1"
  ensureDir grpRoot
  let fetcher ← FakeFetcher.new fun _ _ => pure (.error .io)
  let metaSrc ← FakeMetadataSource.new fun _ _ => pure (.error .io)
  let valid : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let cfgZero : Config := { cacheRoot := grpRoot, blockingWorkers := 0 }
  let cfgEmpty : Config := { cacheRoot := "", blockingWorkers := 2 }
  let a : UserScope := { uid := 1000, gid := 1000 }
  let b : UserScope := { uid := 2000, gid := 1000 }
  let zeroError ← try
      let _ ← Service.new cfgZero fetcher.asFetcher metaSrc.asSource
      pure ""
    catch e => pure (toString e)
  let emptyError ← try
      let _ ← Service.new cfgEmpty fetcher.asFetcher metaSrc.asSource
      pure ""
    catch e => pure (toString e)
  let usersAbsent ← pathAbsent (grpRoot / "users")
  let validCreated ← try
      let svc ← Service.new valid fetcher.asFetcher metaSrc.asSource
      let st ← Service.stats svc
      Service.close svc
      Service.close svc
      let fetchCalls ← fetcher.callList
      let metaCalls ← metaSrc.callList
      pure (some (st, fetchCalls.length, metaCalls.length))
    catch _ => pure none
  let encodedSet := (encodeStoragePath? ["a/b", "x%y", "a..b", "é"]).getD []
  let noSlash := encodedSet.all (fun c => c.toList.all (fun ch => ch != '/'))
  let cacheMetaOpt := cachePath? valid a ["a", ".metadata.json"]
  let cacheMetaShape :=
    match cacheMetaOpt with
    | some p =>
      p.fileName == some ".metadata.json" &&
      (match p.parent with
        | some parent => parent == (grpRoot / "users" / "1000" / "1000" / "a")
        | none => false)
    | none => false
  let nonNormal : List (Provider.Path × Bool) :=
    [([".",], encodeStoragePath? ["."] == none && cachePath? valid a ["."] == none),
     ([".."], encodeStoragePath? [".."] == none && cachePath? valid a [".."] == none),
     (["a", "", "b"], encodeStoragePath? ["a", "", "b"] == none &&
       cachePath? valid a ["a", "", "b"] == none)]
  let allNonNormal := nonNormal.all (fun p => p.2)
  let zeroCfg := (Config.valid cfgZero == false) && (Config.valid cfgEmpty == false)
  let validCfg := Config.valid valid == true
  pure
    [ checkBool "valid config accepted" validCfg (s!"Config.valid {repr valid} = false")
    , checkBool "zero-worker and empty-root configs refused" zeroCfg
        "Config.valid accepted an invalid configuration"
    , checkEq "usersDir is root/users" (grpRoot / "users") (Config.usersDir valid)
    , checkEq "scopeDir A uses unpadded decimal uid/gid"
        (grpRoot / "users" / "1000" / "1000") (scopeDir valid a)
    , checkEq "scopeDir B uses unpadded decimal uid/gid"
        (grpRoot / "users" / "2000" / "1000") (scopeDir valid b)
    , checkEq "cachePath? joins normal components"
        (some (grpRoot / "users" / "1000" / "1000" / "a" / "b"))
        (cachePath? valid a ["a", "b"])
    , checkEq "encodeStoragePath? keeps safe components"
        (some ["a", "b"]) (encodeStoragePath? ["a", "b"])
    , checkEq "metadataStoragePath appends .metadata.json"
        ["a", ".metadata.json"] (metadataStoragePath ["a"])
    , checkBool "metadata cache path shape" cacheMetaShape s!"{repr cacheMetaOpt}"
    , checkEq "encodeStoragePath? root is none" (none : Option (List String))
        (encodeStoragePath? [])
    , checkEq "cachePath? root is none" (none : Option System.FilePath)
        (cachePath? valid a [])
    , checkBool "non-normal paths have no cache path" allNonNormal
        "non-normal path produced an encoding or cache path"
    , checkEq "percentEncodeComponent escapes slash" "a%2Fb" (percentEncodeComponent "a/b")
    , checkEq "percentEncodeComponent escapes percent" "x%25y" (percentEncodeComponent "x%y")
    , checkEq "percentEncodeComponent keeps dots and dashes" "a..b"
        (percentEncodeComponent "a..b")
    , checkEq "percentEncodeComponent keeps .metadata.json" ".metadata.json"
        (percentEncodeComponent ".metadata.json")
    , checkEq "percentEncodeComponent encodes UTF-8 uppercase" "%C3%A9"
        (percentEncodeComponent "é")
    , checkEq "encoded component set" ["a%2Fb", "x%25y", "a..b", "%C3%A9"] encodedSet
    , checkBool "encoded components are distinct and slash-free"
        (distinctStrings encodedSet && noSlash) s!"{repr encodedSet}"
    , checkBool "invalid worker config error text"
        (zeroError.contains
          "CachedProjection: invalid configuration: blockingWorkers must be positive (got 0)")
        zeroError
    , checkBool "invalid empty root config error text"
        (emptyError.contains
          "CachedProjection: invalid configuration: cacheRoot must not be empty")
        emptyError
    , checkBool "invalid config creates no users tree" usersAbsent "users directory exists"
    , checkBool "valid service starts with zero stats and no calls"
        (match validCreated with
          | some (st, f, m) =>
            st.fetches == 0 && st.cacheHits == 0 && st.fetchFailures == 0 &&
              st.metadataLoads == 0 && st.metadataPersists == 0 &&
              st.readOnlyRefusals == 0 && f == 0 && m == 0
          | none => false)
        s!"{repr validCreated}"
    ]

-- Reply/session helpers ---------------------------------------------------------------------

private def replyPayloadSize : Fuse.Reply → Nat
  | .init _ => Fuse.initOutSize
  | .entry _ => Fuse.entryOutSize
  | .attr _ => Fuse.attrOutSize
  | .open _ => Fuse.openOutSize
  | .data bytes => bytes.size
  | .directory entries =>
    entries.foldl (fun acc d => acc + Fuse.direntSize d.name.size) 0
  | .statfs _ => Fuse.statfsOutSize
  | .write _ => Fuse.writeOutSize
  | .create _ _ => Fuse.entryOutSize + Fuse.openOutSize
  | .empty => 0

private partial def decodeDirentList (bytes : ByteArray) (off : Nat) :
    Except String (List Dirent) :=
  if off >= bytes.size then
    .ok []
  else
    match Fuse.decodeDirent bytes off with
    | .ok (d, consumed) =>
      match decodeDirentList bytes (off + consumed) with
      | .ok rest => .ok (d :: rest)
      | .error e => .error e
    | .error e => .error s!"{repr e}"

private def replyFrameChecks (unique : UInt64)
    (res : Except Fuse.Errno Fuse.Reply) : List CheckCase :=
  let frame := Fuse.encodeReply unique res
  match Fuse.decodeOutHeader frame with
  | .error e =>
    [failCase s!"reply {unique} out-header decodes" s!"decode error {repr e}"]
  | .ok header =>
    let payloadSize := match res with
      | .ok r => replyPayloadSize r
      | .error _ => 0
    let expectedLen := Fuse.outHeaderSize + payloadSize
    let errorOk := match res with
      | .ok _ => header.error == 0
      | .error err => header.error == err.toInt32
    let headerOk := header.unique == unique && errorOk &&
      header.len.toNat == expectedLen && frame.size == expectedLen
    let headerCase := checkBool s!"reply {unique} out-header unique, error, and length"
      headerOk s!"header {repr header}, frame size {frame.size}, expected len {expectedLen}"
    let payloadCases : List CheckCase :=
      match res with
      | .ok (.init out) =>
        match Fuse.decodeInitOut frame Fuse.outHeaderSize with
        | .ok decoded => [checkEq s!"reply {unique} init payload" out decoded]
        | .error e => [failCase s!"reply {unique} init payload decodes" s!"{repr e}"]
      | .ok (.entry out) =>
        match Fuse.decodeEntryOut frame Fuse.outHeaderSize with
        | .ok decoded => [checkEq s!"reply {unique} entry payload" out decoded]
        | .error e => [failCase s!"reply {unique} entry payload decodes" s!"{repr e}"]
      | .ok (.attr out) =>
        match Fuse.decodeAttrOut frame Fuse.outHeaderSize with
        | .ok decoded => [checkEq s!"reply {unique} attr payload" out decoded]
        | .error e => [failCase s!"reply {unique} attr payload decodes" s!"{repr e}"]
      | .ok (.open out) =>
        match Fuse.decodeOpenOut frame Fuse.outHeaderSize with
        | .ok decoded => [checkEq s!"reply {unique} open payload" out decoded]
        | .error e => [failCase s!"reply {unique} open payload decodes" s!"{repr e}"]
      | .ok (.statfs out) =>
        match Fuse.decodeStatfsOut frame Fuse.outHeaderSize with
        | .ok decoded => [checkEq s!"reply {unique} statfs payload" out decoded]
        | .error e => [failCase s!"reply {unique} statfs payload decodes" s!"{repr e}"]
      | .ok (.write out) =>
        match Fuse.decodeWriteOut frame Fuse.outHeaderSize with
        | .ok decoded => [checkEq s!"reply {unique} write payload" out decoded]
        | .error e => [failCase s!"reply {unique} write payload decodes" s!"{repr e}"]
      | .ok (.create entry open') =>
        match Fuse.decodeEntryOut frame Fuse.outHeaderSize with
        | .error e =>
          [failCase s!"reply {unique} create entry payload decodes" s!"{repr e}"]
        | .ok decodedEntry =>
          match Fuse.decodeOpenOut frame (Fuse.outHeaderSize + Fuse.entryOutSize) with
          | .error e =>
            [failCase s!"reply {unique} create open payload decodes" s!"{repr e}"]
          | .ok decodedOpen =>
            [ checkEq s!"reply {unique} create entry payload" entry decodedEntry
            , checkEq s!"reply {unique} create open payload" open' decodedOpen ]
      | .ok (.data bytes) =>
        [checkBytesEq s!"reply {unique} data payload"
          bytes (frame.extract Fuse.outHeaderSize frame.size)]
      | .ok (.directory entries) =>
        match decodeDirentList frame Fuse.outHeaderSize with
        | .ok decoded => [checkEq s!"reply {unique} dirent payload" entries decoded]
        | .error e => [failCase s!"reply {unique} dirent payload decodes" e]
      | .ok .empty => []
      | .error _ => []
    headerCase :: payloadCases

private def sessionRequest (svc : Service) (state : Fuse.Session.State)
    (request : Fuse.Request) :
    LeanIn.Task.Async (Fuse.Session.State × Except Fuse.Errno Fuse.Reply × List CheckCase) := do
  let bytes := Fuse.encodeRequest request
  let step := Fuse.Session.onMessage state bytes
  match step.actions with
  | [Fuse.Session.Action.dispatch decoded] =>
    let pendingOk := step.state.pending.length == state.pending.length + 1 &&
      step.state.pending.contains decoded.header.unique
    let res ← Service.handleRequestAsync svc decoded
    let replied := Fuse.Session.onReply step.state decoded.header.unique res
    let replyOk := match replied.actions with
      | [Fuse.Session.Action.reply u r] =>
        u == decoded.header.unique && resultEq r res
      | _ => false
    let cleared := !replied.state.pending.contains decoded.header.unique
    let cs :=
      [ checkBool s!"unique {decoded.header.unique} dispatch marks pending" pendingOk
          s!"pending {repr step.state.pending}"
      , checkBool s!"unique {decoded.header.unique} onReply correlates" replyOk
          s!"actions {repr replied.actions}"
      , checkBool s!"unique {decoded.header.unique} onReply clears pending" cleared
          s!"pending {repr replied.state.pending}" ]
        ++ replyFrameChecks decoded.header.unique res
    pure (replied.state, res, cs)
  | _ =>
    pure (state, .error .inval,
      [failCase s!"unique {request.header.unique} dispatch"
        s!"unexpected session actions {repr step.actions}"])

private def mirrorCompare (start : Fuse.Mem.State)
    (pairs : List (Request × Except Fuse.Errno Fuse.Reply)) (label : String) :
    Fuse.Mem.State × List CheckCase :=
  match pairs with
  | [] => (start, [])
  | (request, observed) :: rest =>
    let (next, expected) := Fuse.Mem.handleRequest start request
    let (final, cs) := mirrorCompare next rest label
    (final, checkResultEq s!"{label} unique {request.header.unique}" expected observed :: cs)

private def direntName (d : Dirent) : String :=
  (String.fromUTF8? d.name).getD ""

private def findDirent (name : String) (entries : List Dirent) : Option Dirent :=
  entries.find? (fun d => direntName d == name)

private def openOutMatches (res : Except Fuse.Errno Fuse.Reply) (fh : UInt64)
    (backingId : Int32) : Bool :=
  match openOut? res with
  | some o => o.fh == fh && o.openFlags == 0 && o.backingId == backingId
  | none => false

private def listChildrenViaReaddir (svc : Service) (scope : UserScope) (nodeid : UInt64) :
    LeanIn.Task.Async (List Dirent) := do
  let od ← sendReq svc (opendirReq scope nodeid 0)
  let dfh := match openOut? od with | some o => o.fh | none => 0
  let rd ← sendReq svc (readdirReq scope nodeid dfh 0 4096)
  let _ ← sendReq svc (releasedirReq scope nodeid dfh)
  pure ((dirOut? rd).getD [])

-- CP2 --------------------------------------------------------------------------------------

private def cp2Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "CP2" / "flow"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let fetchedBytes := filledBytes 5 0xA5
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ => do
    if call.scope == scopeRoot && call.path == ["dir", "file"] && call.size == 5 then
      pure (.ok fetchedBytes)
    else
      pure (.error .noent)
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot fetcher metaSrc 2
  let dirE := dirEntry ["dir"] 0x1ed 0 0
  let fileE := backingEntry ["dir", "file"] 7 5 0x124 0 0
  let put1 ← putEntry svc dirE
  let put2 ← putEntry svc fileE
  let cases0 := [checkOkUnit "register directory" put1, checkOkUnit "register backing" put2]
  let negotiated : InitOut :=
    { major := 7, minor := 45, maxReadahead := 131072, flags := 0, maxBackground := 12,
      congestionThreshold := 9, maxWrite := 131072, timeGran := 0, maxPages := 32,
      mapAlignment := 0, flags2 := 0, maxStackDepth := 0, requestTimeout := 0 }
  let initReq := reqUnique scopeRoot 0 100
    (.init { major := 7, minor := 45, maxReadahead := 131072, flags := 0, flags2 := 0 })
  let initStep := Fuse.Session.onMessage (Fuse.Session.init {}) (Fuse.encodeRequest initReq)
  let initActionsOk :=
    initStep.actions == [Fuse.Session.Action.reply 100 (.ok (.init negotiated))]
  let initPhaseOk := Fuse.Session.phase initStep.state == .initialized
  let initRes : Except Fuse.Errno Fuse.Reply := .ok (.init negotiated)
  let initCases :=
    [ checkBool "INIT yields one negotiated reply" initActionsOk s!"{repr initStep.actions}"
    , checkBool "INIT moves phase to initialized" initPhaseOk s!"{repr initStep.state}"
    , checkBool "INIT performs no session pending dispatch" initStep.state.pending.isEmpty
        s!"{repr initStep.state.pending}" ]
      ++ replyFrameChecks 100 initRes
  let initFetchCalls ← LeanIn.Task.Async.ofIO fetcher.callList
  let initMetaCalls ← LeanIn.Task.Async.ofIO metaSrc.callList
  let cases := cases0 ++ initCases ++
    [ checkEq "INIT invokes no fetcher" (0 : Nat) initFetchCalls.length
    , checkEq "INIT invokes no metadata source" (0 : Nat) initMetaCalls.length ]
  let sess0 := initStep.state
  let compared0 : List (Request × Except Fuse.Errno Fuse.Reply) := []

  let r1 := reqUnique scopeRoot 1 101 (.lookup (utf8Bytes "dir"))
  let (sess, res, cs) ← sessionRequest svc sess0 r1
  let cases := cases ++ cs
  let compared := compared0 ++ [(r1, res)]
  let dirNode := nodeIdOrZero res

  let r2 := reqUnique scopeRoot 1 102 (.getattr { getattrFlags := 0, dummy := 0, fh := 0 })
  let (sess, res, cs) ← sessionRequest svc sess r2
  let cases := cases ++ cs
  let compared := compared ++ [(r2, res)]

  let r3 := reqUnique scopeRoot dirNode 103 (.getattr { getattrFlags := 0, dummy := 0, fh := 0 })
  let (sess, res, cs) ← sessionRequest svc sess r3
  let cases := cases ++ cs
  let compared := compared ++ [(r3, res)]

  let r4 := reqUnique scopeRoot dirNode 104 (.open { flags := 0, openFlags := 0 })
  let (sess, res, cs) ← sessionRequest svc sess r4
  let cases := cases ++ cs ++ [checkErr "OPEN directory returns isdir" .isdir res]
  let compared := compared ++ [(r4, res)]

  let r5 := reqUnique scopeRoot dirNode 105 (.opendir { flags := 0, openFlags := 0 })
  let (sess, res, cs) ← sessionRequest svc sess r5
  let cases := cases ++ cs ++
    [checkBool "OPENDIR directory grants dir handle 1" (openOutMatches res 1 0) (describeResult res)]
  let compared := compared ++ [(r5, res)]

  let r6 := reqUnique scopeRoot dirNode 106 (.readdir { fh := 1, offset := 0, size := 4096, readFlags := 0, lockOwner := 0, flags := 0, padding := 0 })
  let (sess, res, cs) ← sessionRequest svc sess r6
  let rdEntries := (dirOut? res).getD []
  let mdDirent := findDirent ".metadata.json" rdEntries
  let mdDirentOk := match mdDirent with
    | some d => d.direntType == 8
    | none => false
  let cases := cases ++ cs ++
    [checkBool "READDIR dir includes .metadata.json with type 8" mdDirentOk
      s!"entries {repr rdEntries}"]
  let compared := compared ++ [(r6, res)]

  let r7 := reqUnique scopeRoot dirNode 107
    (.releasedir { fh := 1, flags := 0, releaseFlags := 0, lockOwner := 0 })
  let (sess, res, cs) ← sessionRequest svc sess r7
  let cases := cases ++ cs ++ [checkBool "RELEASEDIR returns ok empty"
    (match res with | .ok .empty => true | _ => false) (describeResult res)]
  let compared := compared ++ [(r7, res)]

  let r8 := reqUnique scopeRoot dirNode 108 (.lookup (utf8Bytes "file"))
  let (sess, res, cs) ← sessionRequest svc sess r8
  let cases := cases ++ cs
  let compared := compared ++ [(r8, res)]
  let fileNode := nodeIdOrZero res

  let r9 := reqUnique scopeRoot fileNode 109 (.getattr { getattrFlags := 0, dummy := 0, fh := 0 })
  let (sess, res, cs) ← sessionRequest svc sess r9
  let cases := cases ++ cs
  let compared := compared ++ [(r9, res)]

  let r10 := reqUnique scopeRoot fileNode 110 (.open { flags := 0, openFlags := 0 })
  let (sess, res, cs) ← sessionRequest svc sess r10
  let cases := cases ++ cs ++
    [checkBool "OPEN backing grants fh 1 backingId 7" (openOutMatches res 1 7) (describeResult res)]

  let r11 := reqUnique scopeRoot fileNode 111 (.read { fh := 1, offset := 0, size := 5, readFlags := 0, lockOwner := 0, flags := 0, padding := 0 })
  let (sess, res, cs) ← sessionRequest svc sess r11
  let cases := cases ++ cs ++ [checkErr "READ backing handle returns nosys" .nosys res]

  let r12 := reqUnique scopeRoot fileNode 112
    (.release { fh := 1, flags := 0, releaseFlags := 0, lockOwner := 0 })
  let (sess, res, cs) ← sessionRequest svc sess r12
  let cases := cases ++ cs ++ [checkBool "RELEASE backing handle returns ok empty"
    (match res with | .ok .empty => true | _ => false) (describeResult res)]
  let compared := compared ++ [(r12, res)]

  let r13 := reqUnique scopeRoot fileNode 113 (.read { fh := 1, offset := 0, size := 5, readFlags := 0, lockOwner := 0, flags := 0, padding := 0 })
  let (sess, res, cs) ← sessionRequest svc sess r13
  let cases := cases ++ cs ++ [checkErr "READ after RELEASE returns badf" .badf res]
  let compared := compared ++ [(r13, res)]

  let r14 := reqUnique scopeRoot 1 114 .statfs
  let (sess, res, cs) ← sessionRequest svc sess r14
  let cases := cases ++ cs
  let compared := compared ++ [(r14, res)]

  let r15 := reqUnique scopeRoot dirNode 115 (.lookup (utf8Bytes "missing"))
  let (sess, res, cs) ← sessionRequest svc sess r15
  let cases := cases ++ cs ++ [checkErr "LOOKUP missing returns noent" .noent res]
  let compared := compared ++ [(r15, res)]

  let r16 := reqUnique scopeRoot fileNode 116 (.access { mask := 4, padding := 0 })
  let (sess, res, cs) ← sessionRequest svc sess r16
  let cases := cases ++ cs ++ [checkBool "ACCESS read mask returns ok empty"
    (match res with | .ok .empty => true | _ => false) (describeResult res)]
  let compared := compared ++ [(r16, res)]

  let r17 := reqUnique scopeRoot fileNode 117 (.access { mask := 2, padding := 0 })
  let (sess, res, cs) ← sessionRequest svc sess r17
  let cases := cases ++ cs ++ [checkErr "ACCESS write mask returns rofs" .rofs res]
  let compared := compared ++ [(r17, res)]

  let invalidLookups : List (String × UInt64 × Request) :=
    [ (".", 118, reqUnique scopeRoot dirNode 118 (.lookup (utf8Bytes ".")))
    , ("..", 119, reqUnique scopeRoot dirNode 119 (.lookup (utf8Bytes "..")))
    , ("a/b", 120, reqUnique scopeRoot dirNode 120 (.lookup (utf8Bytes "a/b"))) ]
  let mut invCases : List CheckCase := []
  for (name, _, request) in invalidLookups do
    let res ← sendReq svc request
    invCases := invCases ++ [checkErr s!"LOOKUP {name} returns inval" .inval res]
  let cases := cases ++ invCases

  let unknownReq := reqUnique scopeRoot 1 121 (.unknown 99)
  let initDirectReq := reqUnique scopeRoot 1 122
    (.init { major := 7, minor := 45, maxReadahead := 131072, flags := 0, flags2 := 0 })
  let forgetDirectReq := reqUnique scopeRoot 1 123 (.forget { nlookup := 1 })
  let destroyDirectReq := reqUnique scopeRoot 1 124 .destroy
  let rU ← sendReq svc unknownReq
  let rI ← sendReq svc initDirectReq
  let rF ← sendReq svc forgetDirectReq
  let rD ← sendReq svc destroyDirectReq
  let cases := cases ++
    [ checkErr "Service unknown body returns inval" .inval rU
    , checkErr "Service init body returns inval" .inval rI
    , checkErr "Service forget body returns inval" .inval rF
    , checkErr "Service destroy body returns inval" .inval rD ]

  let unknownWire := reqUnique scopeRoot 1 130 (.unknown 99)
  let unknownStep := Fuse.Session.onMessage sess (Fuse.encodeRequest unknownWire)
  let unknownActionOk :=
    unknownStep.actions == [Fuse.Session.Action.reply 130 (.error .nosys)]
  let forgetWire := reqUnique scopeRoot dirNode 131 (.forget { nlookup := 1 })
  let forgetStep := Fuse.Session.onMessage unknownStep.state (Fuse.encodeRequest forgetWire)
  let forgetActionOk := forgetStep.actions ==
    [Fuse.Session.Action.forget dirNode (1 : UInt64)]
  let destroyWire := reqUnique scopeRoot 1 132 .destroy
  let destroyStep := Fuse.Session.onMessage forgetStep.state (Fuse.encodeRequest destroyWire)
  let destroyActionOk := destroyStep.actions ==
    [Fuse.Session.Action.reply 132 (.ok .empty), Fuse.Session.Action.close]
  let destroyedOk := Fuse.Session.phase destroyStep.state == .destroyed
  let cases := cases ++
    [ checkBool "unknown opcode 99 replies nosys" unknownActionOk s!"{repr unknownStep.actions}"
    , checkBool "FORGET emits forget action" forgetActionOk s!"{repr forgetStep.actions}"
    , checkBool "DESTROY replies empty and closes" destroyActionOk s!"{repr destroyStep.actions}"
    , checkBool "DESTROY moves phase to destroyed" destroyedOk s!"{repr destroyStep.state}" ]

  let mirrorStart :=
    Fuse.Mem.putBaseEntry (Fuse.Mem.putBaseEntry Fuse.Mem.empty dirE) fileE
  let (_, mirrorChecks) := mirrorCompare mirrorStart compared "CP2 mirror"
  let cases := cases ++ mirrorChecks

  let fetchCalls ← LeanIn.Task.Async.ofIO fetcher.callList
  let metaCalls ← LeanIn.Task.Async.ofIO metaSrc.callList
  let expectedCall : FetchCall := { scope := scopeRoot, path := ["dir", "file"], size := 5 }
  let expectedFile := config.cacheRoot / "users" / "0" / "0" / "dir" / "file"
  let fileOk ← LeanIn.Task.Async.ofIO (fileHasBytes expectedFile fetchedBytes)
  let noTmp ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let files ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let cases := cases ++
    [ checkEq "fetcher called once for backing open" [expectedCall] fetchCalls
    , checkEq "metadata source not called" (0 : Nat) metaCalls.length
    , checkBool "persistent backing file has fetched bytes" fileOk s!"{expectedFile}"
    , checkBool "no temp file remains" noTmp s!"{repr files}"
    , checkEq "only backing cache file exists" [expectedFile.toString] files ]
  pure cases

private def cp2Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp2Cases root
  pure { name := "CP2", cases := cases }

-- CP3 --------------------------------------------------------------------------------------

private def cp3Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "CP3"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let fixedBytes := filledBytes 4 0x33
  let meta1 : Provider.Metadata := { version := 1, entries := [("k", "v")] }
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok fixedBytes)
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some meta1))
  let svc ← newService grpRoot fetcher metaSrc 2
  let _ ← putEntry svc (dirEntry ["dir"] 0x1ed 0 0)
  let _ ← putEntry svc (backingEntry ["dir", "file"] 11 4 0x124 0 0)
  let _ ← putMetadataCall svc scopeA ["dir"] meta1
  let dirNode ← lookupNode svc scopeA 1 "dir"
  let fileNode ← lookupNode svc scopeA dirNode "file"
  let openBacking ← sendReq svc (openReq scopeA fileNode 0)
  let mdLookup ← sendReq svc (lookupReq scopeA dirNode ".metadata.json")
  let metaNode := nodeIdOrZero mdLookup
  let openMeta ← sendReq svc (openReq scopeA metaNode 0)
  let setupCases :=
    [ checkBool "CP3 backing open granted" (openOutMatches openBacking 1 11) (describeResult openBacking)
    , checkBool "CP3 metadata open granted" (openOutMatches openMeta 2 0) (describeResult openMeta) ]
  let snapshotStats ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let snapshotFiles ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let snapshotFetchCalls ← LeanIn.Task.Async.ofIO fetcher.callList
  let snapshotMetaCalls ← LeanIn.Task.Async.ofIO metaSrc.callList
  let closeOk ← LeanIn.Task.Async.ofIO <| (try
      Service.close svc
      Service.close svc
      pure true
    catch _ => pure false)
  let closeCases :=
    [ checkBool "CP3 close twice succeeds" closeOk "close threw",
      checkEq "CP3 setup stats seeded" (1 : Nat) snapshotStats.fetches,
      checkEq "CP3 metadata load count seeded" (2 : Nat) snapshotStats.metadataLoads,
      checkEq "CP3 metadata persist count seeded" (1 : Nat) snapshotStats.metadataPersists,
      checkEq "CP3 cache tree has two files" (2 : Nat) snapshotFiles.length ]
  let r1 ← sendReq svc (openReq scopeA fileNode 0)
  let r2 ← sendReq svc (openReq scopeA fileNode 1)
  let r3 ← sendReq svc (lookupReq scopeA dirNode "file")
  let r4 ← sendReq svc (opendirReq scopeA dirNode 0)
  let r5 ← sendReq svc (openReq scopeA metaNode 0)
  let r6 ← sendReq svc (getattrReq scopeA fileNode)
  let r7 ← sendReq svc (readReq scopeA fileNode 1 0 4)
  let r8 ← putEntry svc (backingEntry ["dir", "file"] 12 4 0x124 0 0)
  let r9 ← putShadow svc (shadowEntry ["dir", "file"] 12 4 0x124 0 0 (.deny .perm))
  let r10 ← putPolicyCall svc ["dir", "file"] (.deny .perm)
  let r11 ← putMetadataCall svc scopeA ["dir"] meta1
  let r12 ← Service.putRemap svc { source := ["alias"], target := ["dir"] }
  let r13 ← invalidateCall svc scopeA ["dir", "file"]
  let r14 ← invalidateScopeCall svc scopeA
  let afterStats ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let afterFiles ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let afterFetchCalls ← LeanIn.Task.Async.ofIO fetcher.callList
  let afterMetaCalls ← LeanIn.Task.Async.ofIO metaSrc.callList
  let cases := setupCases ++ closeCases ++
    [ checkErr "CP3 backing open after close returns io" .io r1
    , checkErr "CP3 write-intent open after close returns io" .io r2
    , checkErr "CP3 lookup after close returns io" .io r3
    , checkErr "CP3 opendir after close returns io" .io r4
    , checkErr "CP3 metadata open after close returns io" .io r5
    , checkErr "CP3 getattr after close returns io" .io r6
    , checkErr "CP3 read after close returns io" .io r7
    , checkErrUnit "CP3 putBaseEntry after close returns io" .io r8
    , checkErrUnit "CP3 putShadowEntry after close returns io" .io r9
    , checkErrUnit "CP3 putPolicy after close returns io" .io r10
    , checkErrUnit "CP3 putMetadata after close returns io" .io r11
    , checkErrUnit "CP3 putRemap after close returns io" .io r12
    , checkErrUnit "CP3 invalidate after close returns io" .io r13
    , checkErrUnit "CP3 invalidateScope after close returns io" .io r14
    , checkEq "CP3 stats unchanged after close" snapshotStats afterStats
    , checkEq "CP3 fetcher calls unchanged after close" snapshotFetchCalls.length afterFetchCalls.length
    , checkEq "CP3 metadata calls unchanged after close" snapshotMetaCalls.length afterMetaCalls.length
    , checkEq "CP3 files unchanged after close" snapshotFiles afterFiles
    , checkBool "CP3 no temp file remains" (← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)) "" ]
  pure cases

private def cp3Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp3Cases root
  pure { name := "CP3", cases := cases }

-- CP4 --------------------------------------------------------------------------------------

private def cp4Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let configRoot := root / "CP4"
  LeanIn.Task.Async.ofIO (ensureDir configRoot)
  let bytesA := filledBytes 6 0xA1
  let bytesB := filledBytes 6 0xB1
  let bytesWeird := filledBytes 3 0xC1
  let metaA : Provider.Metadata := { version := 1, entries := [("who", "A")] }
  let metaB : Provider.Metadata := { version := 1, entries := [("who", "B")] }
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ => do
    if call.scope == scopeA && call.path == ["dir", "file"] && call.size == 6 then
      pure (.ok bytesA)
    else if call.scope == scopeB && call.path == ["dir", "file"] && call.size == 6 then
      pure (.ok bytesB)
    else if call.scope == scopeA && call.path == ["weird", "a/b", "x%y", "a..b"] &&
        call.size == 3 then
      pure (.ok bytesWeird)
    else
      pure (.error .noent)
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun call _ => do
    if call.scope == scopeB then pure (.ok (some metaB))
    else pure (.ok (some metaA))
  let config : Config := { cacheRoot := configRoot, blockingWorkers := 2 }
  let svc ← newService configRoot fetcher metaSrc 2
  let _ ← putEntry svc (dirEntry ["dir"] 0x1ed 0 0)
  let _ ← putEntry svc (backingEntry ["dir", "file"] 21 6 0x100 1000 1000)
  let _ ← putEntry svc (dirEntry ["weird"] 0x1ed 0 0)
  let _ ← putEntry svc (dirEntry ["weird", "a/b"] 0x1ed 0 0)
  let _ ← putEntry svc (dirEntry ["weird", "a/b", "x%y"] 0x1ed 0 0)
  let _ ← putEntry svc (backingEntry ["weird", "a/b", "x%y", "a..b"] 22 3 0x124 0 0)
  let dirNode ← lookupNode svc scopeA 1 "dir"
  let filesBeforeLookup ← LeanIn.Task.Async.ofIO (fileSet configRoot)
  let nonNormalLookup ← sendReq svc (lookupReq scopeA dirNode "..")
  let filesAfterLookup ← LeanIn.Task.Async.ofIO (fileSet configRoot)
  let fileNode ← lookupNode svc scopeA dirNode "file"
  let nonNormalPathsOk := cachePath? config scopeA [".."] == none &&
    cachePath? config scopeA ["."] == none &&
    cachePath? config scopeA ["a", "", "b"] == none &&
    cachePath? config scopeA [] == none
  let cases0 :=
    [ checkErr "CP4 lookup .. returns inval" .inval nonNormalLookup
    , checkBool "CP4 non-normal cache paths are none" nonNormalPathsOk ""
    , checkEq "CP4 lookup .. creates no files" filesBeforeLookup filesAfterLookup ]
  let openA ← sendReq svc (openReq scopeA fileNode 0)
  let pathA := (cachePath? config scopeA ["dir", "file"]).getD ""
  let pathB := (cachePath? config scopeB ["dir", "file"]).getD ""
  let stats1 ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let calls1 ← LeanIn.Task.Async.ofIO fetcher.callList
  let aBytesOk ← LeanIn.Task.Async.ofIO (fileHasBytes pathA bytesA)
  let bScopeAbsent ← LeanIn.Task.Async.ofIO (pathAbsent (scopeDir config scopeB))
  let bPathAbsent ← LeanIn.Task.Async.ofIO (pathAbsent pathB)
  let cases1 :=
    [ checkBool "CP4 A open granted" (openOutMatches openA 1 21) (describeResult openA)
    , checkEq "CP4 A fetcher call recorded"
        [{ scope := scopeA, path := ["dir", "file"], size := 6 }] calls1
    , checkEq "CP4 A fetch stats" (1 : Nat) stats1.fetches
    , checkEq "CP4 A cacheHits zero" (0 : Nat) stats1.cacheHits
    , checkBool "CP4 A file has A bytes" aBytesOk s!"{pathA}"
    , checkBool "CP4 B scope directory absent" bScopeAbsent s!"{scopeDir config scopeB}"
    , checkBool "CP4 B file absent" bPathAbsent s!"{pathB}" ]
  let openB ← sendReq svc (openReq scopeB fileNode 0)
  let stats2 ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let calls2 ← LeanIn.Task.Async.ofIO fetcher.callList
  let bCalls2 := calls2.filter (fun c => c.scope == scopeB)
  let aBytesOk2 ← LeanIn.Task.Async.ofIO (fileHasBytes pathA bytesA)
  let bScopeAbsent2 ← LeanIn.Task.Async.ofIO (pathAbsent (scopeDir config scopeB))
  let cases2 :=
    [ checkErr "CP4 B denied open returns acces" .acces openB
    , checkEq "CP4 B fetcher calls remain zero" (0 : Nat) bCalls2.length
    , checkEq "CP4 total fetches remain one" (1 : Nat) stats2.fetches
    , checkBool "CP4 A bytes unchanged after B denial" aBytesOk2 s!"{pathA}"
    , checkBool "CP4 B scope still absent" bScopeAbsent2 s!"{scopeDir config scopeB}"
    , checkEq "CP4 readOnlyRefusals unchanged" (0 : Nat) stats2.readOnlyRefusals ]
  let mdLookupA ← sendReq svc (lookupReq scopeA dirNode ".metadata.json")
  let metaNode := nodeIdOrZero mdLookupA
  let openMetaA ← sendReq svc (openReq scopeA metaNode 0)
  let readMetaA ← sendReq svc (readReq scopeA metaNode 2 0 256)
  let renderedA := Provider.Metadata.renderJson metaA
  let renderedB := Provider.Metadata.renderJson metaB
  let mdPathA := (cachePath? config scopeA ["dir", ".metadata.json"]).getD ""
  let mdPathB := (cachePath? config scopeB ["dir", ".metadata.json"]).getD ""
  let _ ← sendReq svc (lookupReq scopeB dirNode ".metadata.json")
  let openMetaB ← sendReq svc (openReq scopeB metaNode 0)
  let readMetaB ← sendReq svc (readReq scopeB metaNode 3 0 256)
  let metaCalls1 ← LeanIn.Task.Async.ofIO metaSrc.callList
  let mdAOk ← LeanIn.Task.Async.ofIO (fileHasBytes mdPathA renderedA)
  let mdBOk ← LeanIn.Task.Async.ofIO (fileHasBytes mdPathB renderedB)
  let mdADistinct ← LeanIn.Task.Async.ofIO (fileHasBytes mdPathA renderedA)
  let casesMeta :=
    [ checkBool "CP4 A metadata file has rendered A bytes" mdAOk s!"{mdPathA}"
    , checkBool "CP4 B metadata file has rendered B bytes" mdBOk s!"{mdPathB}"
    , checkBool "CP4 A metadata file remains A after B request" mdADistinct s!"{mdPathA}"
    , checkEq "CP4 metadata source calls record both scopes"
        [{ scope := scopeA, dir := ["dir"] }, { scope := scopeA, dir := ["dir"] },
         { scope := scopeB, dir := ["dir"] }, { scope := scopeB, dir := ["dir"] }]
        metaCalls1
    , checkBool "CP4 A metadata open is virtual" (openOutMatches openMetaA 2 0 || openOutMatches openMetaA 3 0) (describeResult openMetaA)
    , checkBool "CP4 B metadata open is virtual" (openOutMatches openMetaB 3 0 || openOutMatches openMetaB 4 0) (describeResult openMetaB)
    , checkEq "CP4 A metadata read matches" (some renderedA) (dataOut? readMetaA)
    , checkEq "CP4 B metadata read matches" (some renderedB) (dataOut? readMetaB) ]
  let replacement := backingEntry ["dir", "file"] 21 6 0x104 1000 0
  let replaceRes ← putEntry svc replacement
  let aFileAfterReplace ← LeanIn.Task.Async.ofIO (pathAbsent pathA)
  let bFileAfterReplace ← LeanIn.Task.Async.ofIO (pathAbsent pathB)
  let openB2 ← sendReq svc (openReq scopeB fileNode 0)
  let bBytesOk ← LeanIn.Task.Async.ofIO (fileHasBytes pathB bytesB)
  let aStillAbsent ← LeanIn.Task.Async.ofIO (pathAbsent pathA)
  let openA2 ← sendReq svc (openReq scopeA fileNode 0)
  let aBytesOk2 ← LeanIn.Task.Async.ofIO (fileHasBytes pathA bytesA)
  let bBytesOk2 ← LeanIn.Task.Async.ofIO (fileHasBytes pathB bytesB)
  let callsAfterReplace ← LeanIn.Task.Async.ofIO fetcher.callList
  let casesReplace :=
    [ checkOkUnit "CP4 replacement base entry returns ok" replaceRes
    , checkBool "CP4 A file cleared by replacement" aFileAfterReplace ""
    , checkBool "CP4 B file cleared by replacement" bFileAfterReplace ""
    , checkBool "CP4 B allowed open after replacement granted" ((openOut? openB2).isSome) (describeResult openB2)
    , checkBool "CP4 B file has B bytes" bBytesOk s!"{pathB}"
    , checkBool "CP4 A file absent until A reopens" aStillAbsent s!"{pathA}"
    , checkBool "CP4 A allowed open after replacement granted" ((openOut? openA2).isSome) (describeResult openA2)
    , checkBool "CP4 A file has A bytes" aBytesOk2 s!"{pathA}"
    , checkBool "CP4 B file still B bytes" bBytesOk2 s!"{pathB}"
    , checkEq "CP4 fetcher calls record exact scope/path/size"
        [ { scope := scopeA, path := ["dir", "file"], size := 6 },
          { scope := scopeB, path := ["dir", "file"], size := 6 },
          { scope := scopeA, path := ["dir", "file"], size := 6 } ]
        callsAfterReplace
    , checkBool "CP4 A and B bytes differ" (bytesA != bytesB && bytesA.size == 6 && bytesB.size == 6) "" ]
  let weirdNode ← lookupNode svc scopeA 1 "weird"
  let children1 ← listChildrenViaReaddir svc scopeA weirdNode
  let parent1 := (findDirent "a/b" children1).map (fun d => d.ino) |>.getD 0
  let children2 ← listChildrenViaReaddir svc scopeA parent1
  let parent2 := (findDirent "x%y" children2).map (fun d => d.ino) |>.getD 0
  let weirdFileNode ← lookupNode svc scopeA parent2 "a..b"
  let openWeird ← sendReq svc (openReq scopeA weirdFileNode 0)
  let weirdPath := (cachePath? config scopeA ["weird", "a/b", "x%y", "a..b"]).getD ""
  let expectedWeird := configRoot / "users" / "1000" / "1000" / "weird" / "a%2Fb" / "x%25y" / "a..b"
  let weirdOk ← LeanIn.Task.Async.ofIO (fileHasBytes weirdPath bytesWeird)
  let allFiles ← LeanIn.Task.Async.ofIO (fileSet configRoot)
  let scopePrefix := (configRoot / "users").toString ++ "/"
  let allUnderScopes := allFiles.all (fun f => strStartsWith f scopePrefix)
  let callsFinal ← LeanIn.Task.Async.ofIO fetcher.callList
  let metaCallsFinal ← LeanIn.Task.Async.ofIO metaSrc.callList
  let casesWeird :=
    [ checkBool "CP4 weird open granted" ((openOut? openWeird).isSome) (describeResult openWeird)
    , checkEq "CP4 weird cache path uses percent-encoded components"
        expectedWeird.toString weirdPath.toString
    , checkBool "CP4 weird file has 3 fetched bytes" weirdOk s!"{weirdPath}"
    , checkBool "CP4 files all under A scope directory" allUnderScopes s!"{repr allFiles}"
    , checkEq "CP4 final fetcher call record"
        [ { scope := scopeA, path := ["dir", "file"], size := 6 },
          { scope := scopeB, path := ["dir", "file"], size := 6 },
          { scope := scopeA, path := ["dir", "file"], size := 6 },
          { scope := scopeA, path := ["weird", "a/b", "x%y", "a..b"], size := 3 } ]
        callsFinal
    , checkEq "CP4 final metadata call record"
        [{ scope := scopeA, dir := ["dir"] }, { scope := scopeA, dir := ["dir"] },
         { scope := scopeB, dir := ["dir"] }, { scope := scopeB, dir := ["dir"] }]
        metaCallsFinal
    , checkBool "CP4 no temp file remains" (← LeanIn.Task.Async.ofIO (noTmpUnder configRoot)) "" ]
  pure (cases0 ++ cases1 ++ cases2 ++ casesMeta ++ casesReplace ++ casesWeird)

private def cp4Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp4Cases root
  pure { name := "CP4", cases := cases }

-- CP5 --------------------------------------------------------------------------------------

private def cp5Cases (root : System.FilePath) (push : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let base := root / "CP5"
  let bytes8 := filledBytes 8 0x61
  let dirE := dirEntry ["dir"] 0x1ed 0 0
  let fileE := backingEntry ["dir", "file"] 31 8 0x124 0 0
  let call8 : FetchCall := { scope := scopeA, path := ["dir", "file"], size := 8 }

  -- (a) first open and persistence
  let rootA := base / "a"
  LeanIn.Task.Async.ofIO (ensureDir rootA)
  let fetcherA ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok bytes8)
  let metaA ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configA : Config := { cacheRoot := rootA, blockingWorkers := 2 }
  let svcA ← newService rootA fetcherA metaA 2
  let _ ← putEntry svcA dirE
  let _ ← putEntry svcA fileE
  let dirNodeA ← lookupNode svcA scopeA 1 "dir"
  let fileNodeA ← lookupNode svcA scopeA dirNodeA "file"
  let open1 ← sendReq svcA (openReq scopeA fileNodeA 0)
  let statsA1 ← LeanIn.Task.Async.ofIO (Service.stats svcA)
  let callsA1 ← LeanIn.Task.Async.ofIO fetcherA.callList
  let pathA := (cachePath? configA scopeA ["dir", "file"]).getD ""
  let aFileOk1 ← LeanIn.Task.Async.ofIO (fileHasBytes pathA bytes8)
  let aNoTmp1 ← LeanIn.Task.Async.ofIO (noTmpUnder rootA)
  let open2 ← sendReq svcA (openReq scopeA fileNodeA 0)
  let statsA2 ← LeanIn.Task.Async.ofIO (Service.stats svcA)
  let aBytesOk2 ← LeanIn.Task.Async.ofIO (fileHasBytes pathA bytes8)
  let casesA :=
    [ checkBool "CP5(a) first open fh 1 backingId 31" (openOutMatches open1 1 31) (describeResult open1)
    , checkEq "CP5(a) first open fetches" (1 : Nat) statsA1.fetches
    , checkEq "CP5(a) first open fetchFailures zero" (0 : Nat) statsA1.fetchFailures
    , checkEq "CP5(a) first open cacheHits zero" (0 : Nat) statsA1.cacheHits
    , checkEq "CP5(a) fetch call exact" [call8] callsA1
    , checkBool "CP5(a) cache file has exact bytes" aFileOk1 s!"{pathA}"
    , checkBool "CP5(a) no temp file after open" aNoTmp1 ""
    , checkBool "CP5(a) second open fh 2 backingId 31" (openOutMatches open2 2 31) (describeResult open2)
    , checkEq "CP5(a) second open no fetch" (1 : Nat) statsA2.fetches
    , checkEq "CP5(a) second open cacheHits one" (1 : Nat) statsA2.cacheHits
    , checkBool "CP5(a) bytes unchanged after second open" aBytesOk2 s!"{pathA}" ]

  -- (b) fresh Service over same root
  let fetcherB ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok bytes8)
  let metaB ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let svcB ← newService rootA fetcherB metaB 2
  let _ ← putEntry svcB dirE
  let _ ← putEntry svcB fileE
  let firstPolicyB ← putPolicyCall svcB ["dir", "file"] (.allow)
  let dirNodeB ← lookupNode svcB scopeA 1 "dir"
  let fileNodeB ← lookupNode svcB scopeA dirNodeB "file"
  let openB ← sendReq svcB (openReq scopeA fileNodeB 0)
  let statsB ← LeanIn.Task.Async.ofIO (Service.stats svcB)
  let callsB ← LeanIn.Task.Async.ofIO fetcherB.callList
  let bFileOk ← LeanIn.Task.Async.ofIO (fileHasBytes pathA bytes8)
  let casesB :=
    [ checkOkUnit "CP5(b) first policy registration returns ok" firstPolicyB
    , checkBool "CP5(b) fresh open fh 1 backingId 31" (openOutMatches openB 1 31) (describeResult openB)
    , checkEq "CP5(b) fresh stats zero fetches" (0 : Nat) statsB.fetches
    , checkEq "CP5(b) fresh stats one cache hit" (1 : Nat) statsB.cacheHits
    , checkEq "CP5(b) fresh fetcher not called" (0 : Nat) callsB.length
    , checkBool "CP5(b) file preserved across fresh registration" bFileOk s!"{pathA}" ]

  -- (c) size validation
  let rootC1 := base / "c_exact"
  LeanIn.Task.Async.ofIO (ensureDir rootC1)
  let configC1 : Config := { cacheRoot := rootC1, blockingWorkers := 2 }
  let exactBytes := filledBytes 8 0x99
  let pathC1 := (cachePath? configC1 scopeA ["dir", "file"]).getD ""
  LeanIn.Task.Async.ofIO (writeFixture pathC1 exactBytes)
  let fetcherC1 ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok bytes8)
  let metaC1 ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let svcC1 ← newService rootC1 fetcherC1 metaC1 2
  let _ ← putEntry svcC1 dirE
  let _ ← putEntry svcC1 fileE
  let dirC1 ← lookupNode svcC1 scopeA 1 "dir"
  let fileC1 ← lookupNode svcC1 scopeA dirC1 "file"
  let openC1 ← sendReq svcC1 (openReq scopeA fileC1 0)
  let statsC1 ← LeanIn.Task.Async.ofIO (Service.stats svcC1)
  let c1Ok ← LeanIn.Task.Async.ofIO (fileHasBytes pathC1 exactBytes)
  let rootC2 := base / "c_wrong"
  LeanIn.Task.Async.ofIO (ensureDir rootC2)
  let configC2 : Config := { cacheRoot := rootC2, blockingWorkers := 2 }
  let wrongBytes := filledBytes 7 0x98
  let pathC2 := (cachePath? configC2 scopeA ["dir", "file"]).getD ""
  LeanIn.Task.Async.ofIO (writeFixture pathC2 wrongBytes)
  let fetcherC2 ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok bytes8)
  let metaC2 ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let svcC2 ← newService rootC2 fetcherC2 metaC2 2
  let _ ← putEntry svcC2 dirE
  let _ ← putEntry svcC2 fileE
  let dirC2 ← lookupNode svcC2 scopeA 1 "dir"
  let fileC2 ← lookupNode svcC2 scopeA dirC2 "file"
  let openC2 ← sendReq svcC2 (openReq scopeA fileC2 0)
  let statsC2 ← LeanIn.Task.Async.ofIO (Service.stats svcC2)
  let c2Ok ← LeanIn.Task.Async.ofIO (fileHasBytes pathC2 bytes8)
  let c2NoTmp ← LeanIn.Task.Async.ofIO (noTmpUnder rootC2)
  let casesC :=
    [ checkBool "CP5(c) exact-size pre-created file hit" (openOutMatches openC1 1 31) (describeResult openC1)
    , checkEq "CP5(c) exact-size hit no fetch" (0 : Nat) statsC1.fetches
    , checkEq "CP5(c) exact-size hit cacheHits one" (1 : Nat) statsC1.cacheHits
    , checkBool "CP5(c) exact-size pre-created bytes kept" c1Ok s!"{pathC1}"
    , checkBool "CP5(c) wrong-size file open succeeds" (openOutMatches openC2 1 31) (describeResult openC2)
    , checkEq "CP5(c) wrong-size file causes one fetch" (1 : Nat) statsC2.fetches
    , checkEq "CP5(c) wrong-size file no failure" (0 : Nat) statsC2.fetchFailures
    , checkEq "CP5(c) wrong-size file no cacheHit" (0 : Nat) statsC2.cacheHits
    , checkBool "CP5(c) wrong-size file replaced with fetched bytes" c2Ok s!"{pathC2}"
    , checkBool "CP5(c) wrong-size no temp file" c2NoTmp "" ]

  -- (d) same-key coalescing
  let rootD := base / "d_coalesce"
  LeanIn.Task.Async.ofIO (ensureDir rootD)
  let enteredD ← LeanIn.Task.Async.ofIO newJoinUnit
  let releaseD ← LeanIn.Task.Async.ofIO newJoinUnit
  let fetcherD ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ idx => do
    if idx == 1 then
      gateBefore push enteredD releaseD
    pure (.ok bytes8)
  let metaD ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configD : Config := { cacheRoot := rootD, blockingWorkers := 2 }
  let svcD ← newService rootD fetcherD metaD 2
  let _ ← putEntry svcD dirE
  let _ ← putEntry svcD fileE
  let dirD ← lookupNode svcD scopeA 1 "dir"
  let fileD ← lookupNode svcD scopeA dirD "file"
  let taskD1 ← LeanIn.Task.Async.spawn (sendReq svcD (openReq scopeA fileD 0))
  let taskD2 ← LeanIn.Task.Async.spawn (sendReq svcD (openReq scopeA fileD 0))
  let _ ← awaitJoinAsync enteredD
  let _ ← LeanIn.Task.Async.ofIO (resolveJoinIO push releaseD)
  let resD1 ← LeanIn.Task.Async.await taskD1
  let resD2 ← LeanIn.Task.Async.await taskD2
  let statsD ← LeanIn.Task.Async.ofIO (Service.stats svcD)
  let callsD ← LeanIn.Task.Async.ofIO fetcherD.callList
  let pathD := (cachePath? configD scopeA ["dir", "file"]).getD ""
  let dOk ← LeanIn.Task.Async.ofIO (fileHasBytes pathD bytes8)
  let dNoTmp ← LeanIn.Task.Async.ofIO (noTmpUnder rootD)
  let fh1D := (openOut? resD1).map (fun o => o.fh) |>.getD 0
  let fh2D := (openOut? resD2).map (fun o => o.fh) |>.getD 0
  let fhsD := (fh1D == 1 && fh2D == 2) || (fh1D == 2 && fh2D == 1)
  let bothOpenD := (match openOut? resD1 with | some o => o.backingId == 31 && o.openFlags == 0 | none => false) &&
    (match openOut? resD2 with | some o => o.backingId == 31 && o.openFlags == 0 | none => false)
  let casesD :=
    [ checkBool "CP5(d) same-key both opens succeed with backingId 31" bothOpenD
        s!"{describeResult resD1} / {describeResult resD2}"
    , checkBool "CP5(d) granted fhs are {1,2}" fhsD s!"{fh1D}, {fh2D}"
    , checkEq "CP5(d) exactly one fetch" (1 : Nat) statsD.fetches
    , checkEq "CP5(d) one cache hit" (1 : Nat) statsD.cacheHits
    , checkEq "CP5(d) no fetch failure" (0 : Nat) statsD.fetchFailures
    , checkEq "CP5(d) fetcher called once" [call8] callsD
    , checkBool "CP5(d) final bytes exact" dOk s!"{pathD}"
    , checkBool "CP5(d) no temp file" dNoTmp "" ]

  -- (e) distinct-key concurrency
  let rootE := base / "e_distinct"
  LeanIn.Task.Async.ofIO (ensureDir rootE)
  let enteredEA ← LeanIn.Task.Async.ofIO newJoinUnit
  let releaseEA ← LeanIn.Task.Async.ofIO newJoinUnit
  let enteredEB ← LeanIn.Task.Async.ofIO newJoinUnit
  let releaseEB ← LeanIn.Task.Async.ofIO newJoinUnit
  let bytesEA := filledBytes 8 0x71
  let bytesEB := filledBytes 8 0x72
  let fetcherE ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ => do
    if call.path == ["dir", "a"] then
      gateBefore push enteredEA releaseEA
      pure (.ok bytesEA)
    else if call.path == ["dir", "b"] then
      gateBefore push enteredEB releaseEB
      pure (.ok bytesEB)
    else
      pure (.error .noent)
  let metaE ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configE : Config := { cacheRoot := rootE, blockingWorkers := 2 }
  let svcE ← newService rootE fetcherE metaE 2
  let _ ← putEntry svcE dirE
  let _ ← putEntry svcE (backingEntry ["dir", "a"] 32 8 0x124 0 0)
  let _ ← putEntry svcE (backingEntry ["dir", "b"] 33 8 0x124 0 0)
  let dirEa ← lookupNode svcE scopeA 1 "dir"
  let nodeEA ← lookupNode svcE scopeA dirEa "a"
  let nodeEB ← lookupNode svcE scopeA dirEa "b"
  let taskE1 ← LeanIn.Task.Async.spawn (sendReq svcE (openReq scopeA nodeEA 0))
  let taskE2 ← LeanIn.Task.Async.spawn (sendReq svcE (openReq scopeA nodeEB 0))
  let _ ← awaitJoinAsync enteredEA
  let _ ← awaitJoinAsync enteredEB
  let callsEBefore ← LeanIn.Task.Async.ofIO fetcherE.callList
  let settledE1Before ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.value? taskE1.cell)
  let settledE2Before ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.value? taskE2.cell)
  let _ ← LeanIn.Task.Async.ofIO (resolveJoinIO push releaseEA)
  let _ ← LeanIn.Task.Async.ofIO (resolveJoinIO push releaseEB)
  let resE1 ← LeanIn.Task.Async.await taskE1
  let resE2 ← LeanIn.Task.Async.await taskE2
  let statsE ← LeanIn.Task.Async.ofIO (Service.stats svcE)
  let pathEA := (cachePath? configE scopeA ["dir", "a"]).getD ""
  let pathEB := (cachePath? configE scopeA ["dir", "b"]).getD ""
  let eAOk ← LeanIn.Task.Async.ofIO (fileHasBytes pathEA bytesEA)
  let eBOk ← LeanIn.Task.Async.ofIO (fileHasBytes pathEB bytesEB)
  let casesE :=
    [ checkEq "CP5(e) both distinct fetches entered before release" (2 : Nat) callsEBefore.length
    , checkBool "CP5(e) first task unsettled before release" settledE1Before.isNone s!"{repr settledE1Before}"
    , checkBool "CP5(e) second task unsettled before release" settledE2Before.isNone s!"{repr settledE2Before}"
    , checkBool "CP5(e) first open granted backingId 32" (openOutMatches resE1
        ((openOut? resE1).map (fun o => o.fh) |>.getD 0) 32) (describeResult resE1)
    , checkBool "CP5(e) second open granted backingId 33" (openOutMatches resE2
        ((openOut? resE2).map (fun o => o.fh) |>.getD 0) 33) (describeResult resE2)
    , checkEq "CP5(e) two fetches recorded" (2 : Nat) statsE.fetches
    , checkBool "CP5(e) first file has exact bytes" eAOk s!"{pathEA}"
    , checkBool "CP5(e) second file has exact bytes" eBOk s!"{pathEB}" ]

  -- (f) failure rollback
  let rollbackCase (sub : String) (expectedErr : Fuse.Errno)
      (core : FetchCall → Nat → IO (Except Fuse.Errno ByteArray)) :
      LeanIn.Task.Async (List CheckCase) := do
    let r := base / sub
    LeanIn.Task.Async.ofIO (ensureDir r)
    let f ← LeanIn.Task.Async.ofIO (FakeFetcher.new core)
    let m ← LeanIn.Task.Async.ofIO (FakeMetadataSource.new fun _ _ => pure (.ok none))
    let cfg : Config := { cacheRoot := r, blockingWorkers := 2 }
    let s ← newService r f m 2
    let _ ← putEntry s dirE
    let _ ← putEntry s fileE
    let dN ← lookupNode s scopeA 1 "dir"
    let fN ← lookupNode s scopeA dN "file"
    let first ← sendReq s (openReq scopeA fN 0)
    let st1 ← LeanIn.Task.Async.ofIO (Service.stats s)
    let p := (cachePath? cfg scopeA ["dir", "file"]).getD ""
    let absentAfterFail ← LeanIn.Task.Async.ofIO (pathAbsent p)
    let noTmpAfterFail ← LeanIn.Task.Async.ofIO (noTmpUnder r)
    let retry ← sendReq s (openReq scopeA fN 0)
    let st2 ← LeanIn.Task.Async.ofIO (Service.stats s)
    let fhRetry := (openOut? retry).map (fun o => o.fh) |>.getD 0
    let fileAfterRetry ← LeanIn.Task.Async.ofIO (fileHasBytes p bytes8)
    pure
      [ checkErr s!"CP5(f) {sub} first open maps error" expectedErr first
      , checkBool s!"CP5(f) {sub} failure no file" absentAfterFail s!"{p}"
      , checkBool s!"CP5(f) {sub} failure no temp" noTmpAfterFail ""
      , checkEq s!"CP5(f) {sub} first failure fetches" (1 : Nat) st1.fetches
      , checkEq s!"CP5(f) {sub} first failure count" (1 : Nat) st1.fetchFailures
      , checkBool s!"CP5(f) {sub} retry succeeds with fh 2" (openOutMatches retry 2 31) (describeResult retry)
      , checkEq s!"CP5(f) {sub} retry fetches twice" (2 : Nat) st2.fetches
      , checkEq s!"CP5(f) {sub} retry failures still one" (1 : Nat) st2.fetchFailures
      , checkEq s!"CP5(f) {sub} retry no cacheHit" (0 : Nat) st2.cacheHits
      , checkBool s!"CP5(f) {sub} retry fh not reused" (fhRetry == 2) s!"{fhRetry}"
      , checkBool s!"CP5(f) {sub} retry file exact" fileAfterRetry s!"{p}" ]
  let casesFAcces ← rollbackCase "f_acces" .acces fun _ idx => do
    if idx == 1 then pure (.error .acces) else pure (.ok bytes8)
  let casesFIo ← rollbackCase "f_io" .io fun _ idx => do
    if idx == 1 then throw (IO.userError "fetch boom") else pure (.ok bytes8)
  let casesFWrong ← rollbackCase "f_wrong" .io fun _ idx => do
    if idx == 1 then pure (.ok (filledBytes 7 0x77)) else pure (.ok bytes8)
  let casesF := casesFAcces ++ casesFIo ++ casesFWrong
  pure (casesA ++ casesB ++ casesC ++ casesD ++ casesE ++ casesF)

private def cp5Group (root : System.FilePath)
    (push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp5Cases root push
  pure { name := "CP5", cases := cases }

-- CP6 --------------------------------------------------------------------------------------

private def cp6Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let configRoot := root / "CP6"
  LeanIn.Task.Async.ofIO (ensureDir configRoot)
  let metaV1 : Provider.Metadata :=
    { version := 1, entries := [("z", "last"), ("a", "quote\"slash\\")] }
  let metaV2 : Provider.Metadata := { version := 2, entries := [("b", "two")] }
  let expectedJson :=
    "{\"version\":1,\"entries\":[[\"a\",\"quote\\\"slash\\\\\"],[\"z\",\"last\"]]}"
  let renderedV1 := Provider.Metadata.renderJson metaV1
  let renderedV2 := Provider.Metadata.renderJson metaV2
  let metaCell ← LeanIn.Task.Async.ofIO (Std.Mutex.new (metaV1 : Provider.Metadata))
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ =>
    pure (.ok (filledBytes 4 0x44))
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => do
    let m ← metaCell.atomically do pure (← get)
    pure (.ok (some m))
  let config : Config := { cacheRoot := configRoot, blockingWorkers := 2 }
  let svc ← newService configRoot fetcher metaSrc 2
  let _ ← putEntry svc (dirEntry ["docs"] 0x1ed 0 0)
  let docsNode ← lookupNode svc scopeA 1 "docs"
  let lookupMeta ← sendReq svc (lookupReq scopeA docsNode ".metadata.json")
  let metaNode := nodeIdOrZero lookupMeta
  let renderedExact := utf8Bytes expectedJson
  let mdPath := (cachePath? config scopeA ["docs", ".metadata.json"]).getD ""
  let renderedLiteralOk := renderedExact == renderedV1
  let lookupAttr := (entryOut? lookupMeta).map (fun e => e.attr)
  let attrOk := match lookupAttr with
    | some a => a.ino == metaNode && a.size == UInt64.ofNat renderedV1.size &&
        a.mode == 0x8124 && a.mtime == 1 && a.uid == 1000 && a.gid == 1000 && a.nlink == 1
    | none => false
  let stAfterLookup ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let mdFileOk ← LeanIn.Task.Async.ofIO (fileHasBytes mdPath renderedV1)
  let cases0 :=
    [ checkBool "CP6 rendered JSON matches exact sorted escaped bytes"
        renderedLiteralOk (describeBytes renderedV1)
    , checkBool "CP6 lookup entry attr matches metadata node" attrOk s!"{repr lookupAttr}"
    , checkEq "CP6 lookup metadataLoads one" (1 : Nat) stAfterLookup.metadataLoads
    , checkEq "CP6 lookup metadataPersists one" (1 : Nat) stAfterLookup.metadataPersists
    , checkEq "CP6 lookup no fetch" (0 : Nat) stAfterLookup.fetches
    , checkBool "CP6 metadata cache file exact bytes" mdFileOk s!"{mdPath}" ]
  let getattrMeta ← sendReq svc (getattrReq scopeA metaNode)
  let openMeta1 ← sendReq svc (openReq scopeA metaNode 0)
  let openMeta2 ← sendReq svc (openReq scopeA metaNode 0)
  let stAfterOpens ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let cases1 :=
    [ checkBool "CP6 getattr metadata node returns attr"
        (match attrOut? getattrMeta with | some a => a.attr.ino == metaNode | none => false)
        (describeResult getattrMeta)
    , checkBool "CP6 metadata open 1 fh 1 backingId 0" (openOutMatches openMeta1 1 0) (describeResult openMeta1)
    , checkBool "CP6 metadata open 2 fh 2 backingId 0" (openOutMatches openMeta2 2 0) (describeResult openMeta2)
    , checkEq "CP6 four metadata loads after lookup/getattr/two opens" (4 : Nat) stAfterOpens.metadataLoads
    , checkEq "CP6 metadataPersists stays one" (1 : Nat) stAfterOpens.metadataPersists
    , checkEq "CP6 cacheHits stays zero" (0 : Nat) stAfterOpens.cacheHits
    , checkEq "CP6 fetches stays zero" (0 : Nat) stAfterOpens.fetches ]
  let readMeta1Full ← sendReq svc (readReq scopeA metaNode 1 0 4096)
  let readMeta1Slice ← sendReq svc (readReq scopeA metaNode 1 5 3)
  let readMeta1End ← sendReq svc (readReq scopeA metaNode 1 (UInt64.ofNat renderedV1.size) 10)
  let readMeta1Past ← sendReq svc (readReq scopeA metaNode 1 (UInt64.ofNat (renderedV1.size + 5)) 10)
  let readMeta1Zero ← sendReq svc (readReq scopeA metaNode 1 0 0)
  let readMeta1Big ← sendReq svc (readReq scopeA metaNode 1 0 10000)
  let readMeta2Full ← sendReq svc (readReq scopeA metaNode 2 0 4096)
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let cases2 :=
    [ checkEq "CP6 READ handle 1 full" (some renderedV1) (dataOut? readMeta1Full)
    , checkEq "CP6 READ handle 1 slice" (some (renderedV1.extract 5 8)) (dataOut? readMeta1Slice)
    , checkEq "CP6 READ at end returns empty" (some emptyBytes) (dataOut? readMeta1End)
    , checkEq "CP6 READ past end returns empty" (some emptyBytes) (dataOut? readMeta1Past)
    , checkEq "CP6 zero-length READ returns empty" (some emptyBytes) (dataOut? readMeta1Zero)
    , checkEq "CP6 oversized READ bounded" (some renderedV1) (dataOut? readMeta1Big)
    , checkEq "CP6 READ handle 2 full" (some renderedV1) (dataOut? readMeta2Full) ]
  let opendirDocs ← sendReq svc (opendirReq scopeA docsNode 0)
  let dirFh := (openOut? opendirDocs).map (fun o => o.fh) |>.getD 0
  let readdirDocs ← sendReq svc (readdirReq scopeA docsNode dirFh 0 4096)
  let releasedirDocs ← sendReq svc (releasedirReq scopeA docsNode dirFh)
  let stAfterReaddir ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let entriesDocs := (dirOut? readdirDocs).getD []
  let mdDirent := findDirent ".metadata.json" entriesDocs
  let cases3 :=
    [ checkBool "CP6 opendir docs granted" ((openOut? opendirDocs).isSome) (describeResult opendirDocs)
    , checkBool "CP6 READDIR includes .metadata.json type 8"
        (match mdDirent with | some d => d.direntType == 8 | none => false)
        s!"{repr entriesDocs}"
    , checkBool "CP6 RELEASEDIR returns ok" (match releasedirDocs with | .ok .empty => true | _ => false)
        (describeResult releasedirDocs)
    , checkEq "CP6 READDIR does not load metadata" (4 : Nat) stAfterReaddir.metadataLoads
    , checkEq "CP6 READDIR does not persist metadata" (1 : Nat) stAfterReaddir.metadataPersists ]
  LeanIn.Task.Async.ofIO (metaCell.atomically do set metaV2)
  let lookupV2 ← sendReq svc (lookupReq scopeA docsNode ".metadata.json")
  let getattrV2 ← sendReq svc (getattrReq scopeA metaNode)
  let openV2 ← sendReq svc (openReq scopeA metaNode 0)
  let stAfterV2 ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let mdFileV2Ok ← LeanIn.Task.Async.ofIO (fileHasBytes mdPath renderedV2)
  let attrV2Ok := match entryOut? lookupV2 with
    | some e => e.attr.size == UInt64.ofNat renderedV2.size && e.attr.mtime == 2 &&
        e.attr.ino == metaNode
    | none => false
  let cases4 :=
    [ checkBool "CP6 LOOKUP reflects metadataV2" attrV2Ok (describeResult lookupV2)
    , checkBool "CP6 GETATTR reflects metadataV2"
        (match attrOut? getattrV2 with | some a => a.attr.size == UInt64.ofNat renderedV2.size && a.attr.mtime == 2 | none => false)
        (describeResult getattrV2)
    , checkEq "CP6 metadataPersists two after rewrite" (2 : Nat) stAfterV2.metadataPersists
    , checkBool "CP6 metadata file replaced with renderedV2" mdFileV2Ok s!"{mdPath}"
    , checkBool "CP6 new metadata open fh 3 backingId 0" (openOutMatches openV2 3 0) (describeResult openV2) ]
  let readOld1 ← sendReq svc (readReq scopeA metaNode 1 0 4096)
  let readOld2 ← sendReq svc (readReq scopeA metaNode 2 0 4096)
  let readOldSlice ← sendReq svc (readReq scopeA metaNode 1 5 3)
  let readNew ← sendReq svc (readReq scopeA metaNode 3 0 4096)
  let releaseOld1 ← sendReq svc (releaseReq scopeA metaNode 1)
  let releaseOld2 ← sendReq svc (releaseReq scopeA metaNode 2)
  let noTmpCP6 ← LeanIn.Task.Async.ofIO (noTmpUnder configRoot)
  let cases5 :=
    [ checkEq "CP6 old handle 1 pinned renderedV1" (some renderedV1) (dataOut? readOld1)
    , checkEq "CP6 old handle 2 pinned renderedV1" (some renderedV1) (dataOut? readOld2)
    , checkEq "CP6 old handle slice pinned" (some (renderedV1.extract 5 8)) (dataOut? readOldSlice)
    , checkEq "CP6 new handle reads renderedV2" (some renderedV2) (dataOut? readNew)
    , checkBool "CP6 release old handle 1 ok"
        (match releaseOld1 with | .ok .empty => true | _ => false) (describeResult releaseOld1)
    , checkBool "CP6 release old handle 2 ok"
        (match releaseOld2 with | .ok .empty => true | _ => false) (describeResult releaseOld2)
    , checkBool "CP6 no temp file remains" noTmpCP6 "" ]
  let fetcherFresh ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ =>
    pure (.ok (filledBytes 4 0x45))
  let metaFresh ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some metaV2))
  let svcFresh ← newService configRoot fetcherFresh metaFresh 2
  let _ ← putEntry svcFresh (dirEntry ["docs"] 0x1ed 0 0)
  let _ ← putMetadataCall svcFresh scopeA ["docs"] metaV2
  let filePreserved ← LeanIn.Task.Async.ofIO (fileHasBytes mdPath renderedV2)
  let docsNodeFresh ← lookupNode svcFresh scopeA 1 "docs"
  let lookupFresh ← sendReq svcFresh (lookupReq scopeA docsNodeFresh ".metadata.json")
  let stFreshLookup ← LeanIn.Task.Async.ofIO (Service.stats svcFresh)
  let metaNodeFresh := nodeIdOrZero lookupFresh
  let openFresh ← sendReq svcFresh (openReq scopeA metaNodeFresh 0)
  let readFresh ← sendReq svcFresh (readReq scopeA metaNodeFresh 1 0 4096)
  let freshCalls ← LeanIn.Task.Async.ofIO fetcherFresh.callList
  let fileAfterFresh ← LeanIn.Task.Async.ofIO (fileHasBytes mdPath renderedV2)
  let freshAttrOk := match entryOut? lookupFresh with
    | some e => e.attr.size == UInt64.ofNat renderedV2.size && e.attr.mtime == 2
    | none => false
  let cases6 :=
    [ checkBool "CP6 fresh registration preserves renderedV2 file" filePreserved s!"{mdPath}"
    , checkBool "CP6 fresh lookup reflects renderedV2" freshAttrOk (describeResult lookupFresh)
    , checkEq "CP6 fresh lookup metadataLoads one" (1 : Nat) stFreshLookup.metadataLoads
    , checkEq "CP6 fresh lookup metadataPersists zero" (0 : Nat) stFreshLookup.metadataPersists
    , checkEq "CP6 fresh lookup cacheHits one" (1 : Nat) stFreshLookup.cacheHits
    , checkEq "CP6 fresh no fetch" (0 : Nat) stFreshLookup.fetches
    , checkBool "CP6 fresh open fh 1 backingId 0" (openOutMatches openFresh 1 0) (describeResult openFresh)
    , checkEq "CP6 fresh read renderedV2" (some renderedV2) (dataOut? readFresh)
    , checkEq "CP6 fresh fetcher calls zero" (0 : Nat) freshCalls.length
    , checkBool "CP6 fresh file bytes unchanged" fileAfterFresh s!"{mdPath}" ]
  let allFiles ← LeanIn.Task.Async.ofIO (fileSet configRoot)
  let scopePrefix := (scopeDir config scopeA).toString ++ "/"
  let cases7 :=
    [ checkBool "CP6 cache files confined to scope A directory"
        (allFiles.all (fun f => strStartsWith f scopePrefix)) s!"{repr allFiles}" ]
  pure (cases0 ++ cases1 ++ cases2 ++ cases3 ++ cases4 ++ cases5 ++ cases6 ++ cases7)

private def cp6Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp6Cases root
  pure { name := "CP6", cases := cases }

-- CP7 --------------------------------------------------------------------------------------

private def cp7Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let base := root / "CP7"
  let metaA : Provider.Metadata := { version := 1, entries := [("who", "A")] }
  let metaB : Provider.Metadata := { version := 1, entries := [("who", "B")] }
  let metaEmptyA : Provider.Metadata := { version := 1, entries := [("e", "A")] }
  let metaHealthy : Provider.Metadata := { version := 1, entries := [("k", "val")] }
  let renderedA := Provider.Metadata.renderJson metaA
  let renderedB := Provider.Metadata.renderJson metaB
  let renderedEmptyA := Provider.Metadata.renderJson metaEmptyA
  let renderedHealthy := Provider.Metadata.renderJson metaHealthy

  -- (a) metadata source none
  let rootA := base / "a"
  LeanIn.Task.Async.ofIO (ensureDir rootA)
  let fetcherA ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok (filledBytes 4 0x11))
  let metaSrcA ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configA : Config := { cacheRoot := rootA, blockingWorkers := 2 }
  let svcA ← newService rootA fetcherA metaSrcA 2
  let _ ← putEntry svcA (dirEntry ["docs"] 0x1ed 0 0)
  let docsA ← lookupNode svcA scopeA 1 "docs"
  let aLookup1 ← sendReq svcA (lookupReq scopeA docsA ".metadata.json")
  let aStats1 ← LeanIn.Task.Async.ofIO (Service.stats svcA)
  let aLookup2 ← sendReq svcA (lookupReq scopeA docsA ".metadata.json")
  let aStats2 ← LeanIn.Task.Async.ofIO (Service.stats svcA)
  let aPath := (cachePath? configA scopeA ["docs", ".metadata.json"]).getD ""
  let aNoFile ← LeanIn.Task.Async.ofIO (pathAbsent aPath)
  let aMetaCalls ← LeanIn.Task.Async.ofIO metaSrcA.callList
  let aFetchCalls ← LeanIn.Task.Async.ofIO fetcherA.callList
  let casesA :=
    [ checkErr "CP7(a) source none lookup returns noent" .noent aLookup1
    , checkEq "CP7(a) first none metadataLoads one" (1 : Nat) aStats1.metadataLoads
    , checkEq "CP7(a) none metadataPersists zero" (0 : Nat) aStats1.metadataPersists
    , checkErr "CP7(a) repeated none lookup returns noent" .noent aLookup2
    , checkEq "CP7(a) repeated load count two" (2 : Nat) aStats2.metadataLoads
    , checkEq "CP7(a) still no persist" (0 : Nat) aStats2.metadataPersists
    , checkEq "CP7(a) no fetch" (0 : Nat) aStats2.fetches
    , checkBool "CP7(a) no metadata file" aNoFile s!"{aPath}"
    , checkEq "CP7(a) metadata source calls"
        [{ scope := scopeA, dir := ["docs"] }, { scope := scopeA, dir := ["docs"] }]
        aMetaCalls
    , checkEq "CP7(a) fetcher not called" (0 : Nat) aFetchCalls.length ]

  -- (b) metadata source errors then success then later error
  let rootB := base / "b"
  LeanIn.Task.Async.ofIO (ensureDir rootB)
  let fetcherB ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok (filledBytes 4 0x12))
  let metaSrcB ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ idx => do
    match idx with
    | 1 => pure (.error .acces)
    | 2 => throw (IO.userError "metadata boom")
    | 3 => pure (.ok (some metaHealthy))
    | _ => pure (.error .acces)
  let configB : Config := { cacheRoot := rootB, blockingWorkers := 2 }
  let svcB ← newService rootB fetcherB metaSrcB 2
  let _ ← putEntry svcB (dirEntry ["err"] 0x1ed 0 0)
  let errNode ← lookupNode svcB scopeA 1 "err"
  let bPath := (cachePath? configB scopeA ["err", ".metadata.json"]).getD ""
  let b1 ← sendReq svcB (lookupReq scopeA errNode ".metadata.json")
  let bStats1 ← LeanIn.Task.Async.ofIO (Service.stats svcB)
  let bAbsent1 ← LeanIn.Task.Async.ofIO (pathAbsent bPath)
  let bNoTmp1 ← LeanIn.Task.Async.ofIO (noTmpUnder rootB)
  let b2 ← sendReq svcB (lookupReq scopeA errNode ".metadata.json")
  let bStats2 ← LeanIn.Task.Async.ofIO (Service.stats svcB)
  let bAbsent2 ← LeanIn.Task.Async.ofIO (pathAbsent bPath)
  let b3 ← sendReq svcB (lookupReq scopeA errNode ".metadata.json")
  let bStats3 ← LeanIn.Task.Async.ofIO (Service.stats svcB)
  let bFileOk ← LeanIn.Task.Async.ofIO (fileHasBytes bPath renderedHealthy)
  let b4 ← sendReq svcB (lookupReq scopeA errNode ".metadata.json")
  let bStats4 ← LeanIn.Task.Async.ofIO (Service.stats svcB)
  let bFileAfterErr ← LeanIn.Task.Async.ofIO (fileHasBytes bPath renderedHealthy)
  let bCalls ← LeanIn.Task.Async.ofIO metaSrcB.callList
  let bNoTmp4 ← LeanIn.Task.Async.ofIO (noTmpUnder rootB)
  let casesB :=
    [ checkErr "CP7(b) source acces maps acces" .acces b1
    , checkEq "CP7(b) acces increments load one" (1 : Nat) bStats1.metadataLoads
    , checkEq "CP7(b) acces no persist" (0 : Nat) bStats1.metadataPersists
    , checkBool "CP7(b) acces no file" bAbsent1 s!"{bPath}"
    , checkBool "CP7(b) acces no temp" bNoTmp1 ""
    , checkErr "CP7(b) source IO exception maps io" .io b2
    , checkEq "CP7(b) IO increments load two" (2 : Nat) bStats2.metadataLoads
    , checkBool "CP7(b) IO no file" bAbsent2 s!"{bPath}"
    , checkBool "CP7(b) healthy lookup exposes node" ((entryNodeId? b3).isSome) (describeResult b3)
    , checkEq "CP7(b) healthy persist one" (1 : Nat) bStats3.metadataPersists
    , checkEq "CP7(b) healthy loads three" (3 : Nat) bStats3.metadataLoads
    , checkBool "CP7(b) healthy file rendered" bFileOk s!"{bPath}"
    , checkErr "CP7(b) later source error returns acces" .acces b4
    , checkEq "CP7(b) later error increments load" (4 : Nat) bStats4.metadataLoads
    , checkEq "CP7(b) later error keeps persist count" (1 : Nat) bStats4.metadataPersists
    , checkBool "CP7(b) later error preserves file bytes" bFileAfterErr s!"{bPath}"
    , checkEq "CP7(b) metadata calls all A err"
        [{ scope := scopeA, dir := ["err"] }, { scope := scopeA, dir := ["err"] },
         { scope := scopeA, dir := ["err"] }, { scope := scopeA, dir := ["err"] }]
        bCalls
    , checkBool "CP7(b) no temp remains" bNoTmp4 "" ]

  -- (c) per-scope metadata and scope isolation
  let rootC := base / "c"
  LeanIn.Task.Async.ofIO (ensureDir rootC)
  let fetcherC ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok (filledBytes 4 0x13))
  let metaSrcC ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun call _ => do
    if call.dir == ["docs"] then
      if call.scope == scopeA then pure (.ok (some metaA))
      else if call.scope == scopeB then pure (.ok (some metaB))
      else pure (.ok none)
    else if call.dir == ["empty"] then
      if call.scope == scopeA then pure (.ok (some metaEmptyA))
      else pure (.ok none)
    else
      pure (.ok none)
  let configC : Config := { cacheRoot := rootC, blockingWorkers := 2 }
  let svcC ← newService rootC fetcherC metaSrcC 2
  let _ ← putEntry svcC (dirEntry ["docs"] 0x1ed 0 0)
  let _ ← putEntry svcC (dirEntry ["empty"] 0x1ed 0 0)
  let docsC ← lookupNode svcC scopeA 1 "docs"
  let emptyC ← lookupNode svcC scopeA 1 "empty"
  let cLookupA ← sendReq svcC (lookupReq scopeA docsC ".metadata.json")
  let cMetaNode := nodeIdOrZero cLookupA
  let cAttrA := (entryOut? cLookupA).map (fun e => e.attr)
  let cOpenA ← sendReq svcC (openReq scopeA cMetaNode 0)
  let cFhA := (openOut? cOpenA).map (fun o => o.fh) |>.getD 0
  let cReadA ← sendReq svcC (readReq scopeA cMetaNode cFhA 0 256)
  let cPathA := (cachePath? configC scopeA ["docs", ".metadata.json"]).getD ""
  let cPathB := (cachePath? configC scopeB ["docs", ".metadata.json"]).getD ""
  let cLookupB ← sendReq svcC (lookupReq scopeB docsC ".metadata.json")
  let cAttrB := (entryOut? cLookupB).map (fun e => e.attr)
  let cOpenB ← sendReq svcC (openReq scopeB cMetaNode 0)
  let cFhB := (openOut? cOpenB).map (fun o => o.fh) |>.getD 0
  let cReadB ← sendReq svcC (readReq scopeB cMetaNode cFhB 0 256)
  let cFileAOk ← LeanIn.Task.Async.ofIO (fileHasBytes cPathA renderedA)
  let cFileBOk ← LeanIn.Task.Async.ofIO (fileHasBytes cPathB renderedB)
  let cFileAAfterB ← LeanIn.Task.Async.ofIO (fileHasBytes cPathA renderedA)
  let emptyLookupA ← sendReq svcC (lookupReq scopeA emptyC ".metadata.json")
  let emptyLookupB ← sendReq svcC (lookupReq scopeB emptyC ".metadata.json")
  let emptyPathA := (cachePath? configC scopeA ["empty", ".metadata.json"]).getD ""
  let emptyPathB := (cachePath? configC scopeB ["empty", ".metadata.json"]).getD ""
  let emptyBOk ← LeanIn.Task.Async.ofIO (pathAbsent emptyPathB)
  let emptyAOk ← LeanIn.Task.Async.ofIO (fileHasBytes emptyPathA renderedEmptyA)
  let emptyLookupA2 ← sendReq svcC (lookupReq scopeA emptyC ".metadata.json")
  let cMetaCalls ← LeanIn.Task.Async.ofIO metaSrcC.callList
  let cCases :=
    [ checkBool "CP7(c) A lookup attrs bind A scope uid/gid"
        (match cAttrA with | some a => a.uid == 1000 && a.gid == 1000 | none => false)
        s!"{describeResult cLookupA}"
    , checkBool "CP7(c) B lookup attrs bind B scope uid/gid"
        (match cAttrB with | some a => a.uid == 2000 && a.gid == 1000 | none => false)
        s!"{describeResult cLookupB}"
    , checkEq "CP7(c) A metadata read renderedA" (some renderedA) (dataOut? cReadA)
    , checkEq "CP7(c) B metadata read renderedB" (some renderedB) (dataOut? cReadB)
    , checkBool "CP7(c) A metadata file renderedA" cFileAOk s!"{cPathA}"
    , checkBool "CP7(c) B metadata file renderedB" cFileBOk s!"{cPathB}"
    , checkBool "CP7(c) A file unchanged by B request" cFileAAfterB s!"{cPathA}"
    , checkBool "CP7(c) A empty metadata lookup succeeds" ((entryNodeId? emptyLookupA).isSome) (describeResult emptyLookupA)
    , checkErr "CP7(c) B empty metadata lookup noent" .noent emptyLookupB
    , checkBool "CP7(c) B empty metadata file absent" emptyBOk s!"{emptyPathB}"
    , checkBool "CP7(c) A empty metadata file rendered" emptyAOk s!"{emptyPathA}"
    , checkBool "CP7(c) A empty metadata remains readable" ((entryNodeId? emptyLookupA2).isSome) (describeResult emptyLookupA2)
    , checkBool "CP7(c) metadata paths distinct" (cPathA != cPathB) s!"{cPathA} / {cPathB}"
    , checkEq "CP7(c) metadata calls exact"
        [{ scope := scopeA, dir := ["docs"] }, { scope := scopeA, dir := ["docs"] },
         { scope := scopeB, dir := ["docs"] }, { scope := scopeB, dir := ["docs"] },
         { scope := scopeA, dir := ["empty"] }, { scope := scopeB, dir := ["empty"] },
         { scope := scopeA, dir := ["empty"] }]
        cMetaCalls ]

  -- (d1) denied metadata policy precheck
  let rootD1 := base / "d_precheck"
  LeanIn.Task.Async.ofIO (ensureDir rootD1)
  let fetcherD1 ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok (filledBytes 4 0x14))
  let metaSrcD1 ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some metaA))
  let configD1 : Config := { cacheRoot := rootD1, blockingWorkers := 2 }
  let svcD1 ← newService rootD1 fetcherD1 metaSrcD1 2
  let _ ← putEntry svcD1 (dirEntry ["docs"] 0x1ed 0 0)
  let policyD1 ← putPolicyCall svcD1 ["docs", ".metadata.json"] (.deny .perm)
  let docsD1 ← lookupNode svcD1 scopeA 1 "docs"
  let denyLookup ← sendReq svcD1 (lookupReq scopeA docsD1 ".metadata.json")
  let statsD1 ← LeanIn.Task.Async.ofIO (Service.stats svcD1)
  let metaCallsD1 ← LeanIn.Task.Async.ofIO metaSrcD1.callList
  let fetchCallsD1 ← LeanIn.Task.Async.ofIO fetcherD1.callList
  let pathD1 := (cachePath? configD1 scopeA ["docs", ".metadata.json"]).getD ""
  let d1Absent ← LeanIn.Task.Async.ofIO (pathAbsent pathD1)
  let casesD1 :=
    [ checkOkUnit "CP7(d) metadata deny policy registered" policyD1
    , checkErr "CP7(d) denied metadata lookup returns perm" .perm denyLookup
    , checkEq "CP7(d) denied metadata loads zero" (0 : Nat) statsD1.metadataLoads
    , checkEq "CP7(d) denied metadata persists zero" (0 : Nat) statsD1.metadataPersists
    , checkEq "CP7(d) denied metadata source not called" (0 : Nat) metaCallsD1.length
    , checkEq "CP7(d) denied metadata no fetch" (0 : Nat) fetchCallsD1.length
    , checkBool "CP7(d) denied metadata no file" d1Absent s!"{pathD1}" ]

  -- (d2) deny after persist clears and blocks without load
  let rootD2 := base / "d_after"
  LeanIn.Task.Async.ofIO (ensureDir rootD2)
  let fetcherD2 ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok (filledBytes 4 0x15))
  let metaSrcD2 ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some metaA))
  let configD2 : Config := { cacheRoot := rootD2, blockingWorkers := 2 }
  let svcD2 ← newService rootD2 fetcherD2 metaSrcD2 2
  let _ ← putEntry svcD2 (dirEntry ["docs"] 0x1ed 0 0)
  let docsD2 ← lookupNode svcD2 scopeA 1 "docs"
  let lookupD2 ← sendReq svcD2 (lookupReq scopeA docsD2 ".metadata.json")
  let metaNodeD2 := nodeIdOrZero lookupD2
  let pathD2 := (cachePath? configD2 scopeA ["docs", ".metadata.json"]).getD ""
  let fileBeforeDeny ← LeanIn.Task.Async.ofIO (fileHasBytes pathD2 renderedA)
  let denyPolicy2 ← putPolicyCall svcD2 ["docs", ".metadata.json"] (.deny .acces)
  let fileAfterDeny ← LeanIn.Task.Async.ofIO (pathAbsent pathD2)
  let statsBeforeOpen ← LeanIn.Task.Async.ofIO (Service.stats svcD2)
  let openDenied ← sendReq svcD2 (openReq scopeA metaNodeD2 0)
  let statsAfterOpen ← LeanIn.Task.Async.ofIO (Service.stats svcD2)
  let fileAfterOpen ← LeanIn.Task.Async.ofIO (pathAbsent pathD2)
  let accessDenied ← sendReq svcD2 (accessReq scopeA metaNodeD2 4)
  let statsAfterAccess ← LeanIn.Task.Async.ofIO (Service.stats svcD2)
  let casesD2 :=
    [ checkBool "CP7(d2) persisted metadata before deny" fileBeforeDeny s!"{pathD2}"
    , checkOkUnit "CP7(d2) deny acces registered" denyPolicy2
    , checkBool "CP7(d2) deny acces clears metadata file" fileAfterDeny s!"{pathD2}"
    , checkErr "CP7(d2) denied metadata open returns acces" .acces openDenied
    , checkEq "CP7(d2) open does not load metadata"
        statsBeforeOpen.metadataLoads statsAfterOpen.metadataLoads
    , checkBool "CP7(d2) denied open does not recreate file" fileAfterOpen s!"{pathD2}"
    , checkErr "CP7(d2) denied metadata ACCESS read returns acces" .acces accessDenied
    , checkEq "CP7(d2) ACCESS does not load metadata"
        statsAfterOpen.metadataLoads statsAfterAccess.metadataLoads ]
  pure (casesA ++ casesB ++ cCases ++ casesD1 ++ casesD2)

private def cp7Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp7Cases root
  pure { name := "CP7", cases := cases }

-- CP8 --------------------------------------------------------------------------------------

private def cp8Bytes (scope : UserScope) (size : UInt64) : ByteArray :=
  filledBytes size.toNat (if scope == scopeA then 0xA1 else 0xB1)

private def cp8Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let configRoot := root / "CP8"
  LeanIn.Task.Async.ofIO (ensureDir configRoot)
  let metaV1 : Provider.Metadata := { version := 1, entries := [("k", "v1")] }
  let metaV2 : Provider.Metadata := { version := 2, entries := [("k", "v2")] }
  let renderedV1 := Provider.Metadata.renderJson metaV1
  let renderedV2 := Provider.Metadata.renderJson metaV2
  let metaCell ← LeanIn.Task.Async.ofIO (Std.Mutex.new (metaV1 : Provider.Metadata))
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp8Bytes call.scope call.size))
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => do
    let m ← metaCell.atomically do pure (← get)
    pure (.ok (some m))
  let config : Config := { cacheRoot := configRoot, blockingWorkers := 2 }
  let svc ← newService configRoot fetcher metaSrc 2
  let _ ← putEntry svc (dirEntry ["docs"] 0x1ed 0 0)
  let _ ← putEntry svc (backingEntry ["docs", "file"] 9 4 0x100 1000 1000)
  let _ ← putEntry svc (backingEntry ["docs", "mode"] 10 4 0x100 1000 1000)
  let docsNode ← lookupNode svc scopeA 1 "docs"
  let fileNode ← lookupNode svc scopeA docsNode "file"
  let modeNode ← lookupNode svc scopeA docsNode "mode"
  let bytesA4 := cp8Bytes scopeA 4
  let bytesB4 := cp8Bytes scopeB 4
  let bytesA5 := cp8Bytes scopeA 5
  let pathFileA := (cachePath? config scopeA ["docs", "file"]).getD ""
  let pathFileB := (cachePath? config scopeB ["docs", "file"]).getD ""
  let pathModeA := (cachePath? config scopeA ["docs", "mode"]).getD ""
  let pathModeB := (cachePath? config scopeB ["docs", "mode"]).getD ""
  let metaPath := (cachePath? config scopeA ["docs", ".metadata.json"]).getD ""

  -- Step 1
  let open1 ← sendReq svc (openReq scopeA fileNode 0)
  let st1 ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let fileA1 ← LeanIn.Task.Async.ofIO (fileHasBytes pathFileA bytesA4)
  let bScope1 ← LeanIn.Task.Async.ofIO (pathAbsent (scopeDir config scopeB))
  let cases1 :=
    [ checkBool "CP8 step1 A open fh 1 backingId 9" (openOutMatches open1 1 9) (describeResult open1)
    , checkEq "CP8 step1 fetches one" (1 : Nat) st1.fetches
    , checkBool "CP8 step1 file exact A bytes" fileA1 s!"{pathFileA}"
    , checkBool "CP8 step1 B scope absent" bScope1 s!"{scopeDir config scopeB}" ]

  -- Step 2
  let pDenyPerm ← putPolicyCall svc ["docs", "file"] (.deny .perm)
  let fileCleared1 ← LeanIn.Task.Async.ofIO (pathAbsent pathFileA)
  let openDenyA ← sendReq svc (openReq scopeA fileNode 0)
  let openDenyB ← sendReq svc (openReq scopeB fileNode 0)
  let stDeny ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let callsDeny ← LeanIn.Task.Async.ofIO fetcher.callList
  let fileStillAbsent ← LeanIn.Task.Async.ofIO (pathAbsent pathFileA)
  let pDenyAcces ← putPolicyCall svc ["docs", "file"] (.deny .acces)
  let openAccesA ← sendReq svc (openReq scopeA fileNode 0)
  let pAllow ← putPolicyCall svc ["docs", "file"] (.allow)
  let openAllow1 ← sendReq svc (openReq scopeA fileNode 0)
  let stAllow1 ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let fileAllow ← LeanIn.Task.Async.ofIO (fileHasBytes pathFileA bytesA4)
  let openAllow2 ← sendReq svc (openReq scopeA fileNode 0)
  let stAllow2 ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let fileAllow2 ← LeanIn.Task.Async.ofIO (fileHasBytes pathFileA bytesA4)
  let cases2 :=
    [ checkOkUnit "CP8 step2 deny perm policy ok" pDenyPerm
    , checkBool "CP8 step2 deny perm clears file" fileCleared1 s!"{pathFileA}"
    , checkErr "CP8 step2 A denied perm" .perm openDenyA
    , checkErr "CP8 step2 B denied perm" .perm openDenyB
    , checkEq "CP8 step2 fetches remain one" (1 : Nat) stDeny.fetches
    , checkEq "CP8 step2 cacheHits unchanged" (0 : Nat) stDeny.cacheHits
    , checkEq "CP8 step2 fetcher calls remain one" (1 : Nat) callsDeny.length
    , checkBool "CP8 step2 no file recreated" fileStillAbsent s!"{pathFileA}"
    , checkOkUnit "CP8 step2 deny acces policy ok" pDenyAcces
    , checkErr "CP8 step2 A denied acces" .acces openAccesA
    , checkOkUnit "CP8 step2 allow policy ok" pAllow
    , checkBool "CP8 step2 allow open fh 2 backingId 9" (openOutMatches openAllow1 2 9) (describeResult openAllow1)
    , checkEq "CP8 step2 allow refetch fetches two" (2 : Nat) stAllow1.fetches
    , checkBool "CP8 step2 allow file exact bytes" fileAllow s!"{pathFileA}"
    , checkBool "CP8 step2 second allow open fh 3" (openOutMatches openAllow2 3 9) (describeResult openAllow2)
    , checkEq "CP8 step2 second allow open cacheHits one" (1 : Nat) stAllow2.cacheHits
    , checkEq "CP8 step2 second allow open no fetch" (2 : Nat) stAllow2.fetches
    , checkBool "CP8 step2 bytes unchanged after cache hit" fileAllow2 s!"{pathFileA}" ]

  -- Step 3
  let openModeA1 ← sendReq svc (openReq scopeA modeNode 0)
  let stMode1 ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let modeA1Ok ← LeanIn.Task.Async.ofIO (fileHasBytes pathModeA bytesA4)
  let openModeB1 ← sendReq svc (openReq scopeB modeNode 0)
  let modeBAbsent1 ← LeanIn.Task.Async.ofIO (pathAbsent pathModeB)
  let callsMode1 ← LeanIn.Task.Async.ofIO fetcher.callList
  let replaceMode ← putEntry svc (backingEntry ["docs", "mode"] 10 4 0x104 1000 0)
  let modeACleared ← LeanIn.Task.Async.ofIO (pathAbsent pathModeA)
  let modeBCleared ← LeanIn.Task.Async.ofIO (pathAbsent pathModeB)
  let openModeB2 ← sendReq svc (openReq scopeB modeNode 0)
  let stModeB2 ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let callsModeB2 ← LeanIn.Task.Async.ofIO fetcher.callList
  let modeB2Ok ← LeanIn.Task.Async.ofIO (fileHasBytes pathModeB bytesB4)
  let modeAAfterB ← LeanIn.Task.Async.ofIO (pathAbsent pathModeA)
  let shadowDeny ← putShadow svc (shadowEntry ["docs", "mode"] 10 4 0x104 1000 0 (.deny .perm))
  let shadowDenyClears ← LeanIn.Task.Async.ofIO (pathAbsent pathModeB)
  let openModeDeny ← sendReq svc (openReq scopeA modeNode 0)
  let callsDenyShadow ← LeanIn.Task.Async.ofIO fetcher.callList
  let shadowAllow ← putShadow svc (shadowEntry ["docs", "mode"] 10 4 0x104 1000 0 (.allow))
  let openModeAllow ← sendReq svc (openReq scopeA modeNode 0)
  let stModeAllow ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let modeAllowOk ← LeanIn.Task.Async.ofIO (fileHasBytes pathModeA bytesA4)
  let shadowChanged ← putShadow svc (shadowEntry ["docs", "mode"] 12 5 0x104 1000 0 (.allow))
  let openModeChanged ← sendReq svc (openReq scopeA modeNode 0)
  let stModeChanged ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let callsModeChanged ← LeanIn.Task.Async.ofIO fetcher.callList
  let modeChangedOk ← LeanIn.Task.Async.ofIO (fileHasBytes pathModeA bytesA5)
  let filePathAfterMode ← LeanIn.Task.Async.ofIO (fileHasBytes pathFileA bytesA4)
  let cases3 :=
    [ checkBool "CP8 step3 A mode open fh 4 backingId 10" (openOutMatches openModeA1 4 10) (describeResult openModeA1)
    , checkEq "CP8 step3 mode A fetch count three" (3 : Nat) stMode1.fetches
    , checkBool "CP8 step3 mode A file bytes" modeA1Ok s!"{pathModeA}"
    , checkErr "CP8 step3 B mode denied acces" .acces openModeB1
    , checkBool "CP8 step3 B mode file absent" modeBAbsent1 s!"{pathModeB}"
    , checkEq "CP8 step3 denied B no fetch" (3 : Nat) callsMode1.length
    , checkOkUnit "CP8 step3 base replacement ok" replaceMode
    , checkBool "CP8 step3 replacement clears A mode file" modeACleared s!"{pathModeA}"
    , checkBool "CP8 step3 replacement clears B mode file" modeBCleared s!"{pathModeB}"
    , checkBool "CP8 step3 B mode allowed after replacement"
        (match openOut? openModeB2 with | some o => o.backingId == 10 && o.openFlags == 0 | none => false)
        (describeResult openModeB2)
    , checkEq "CP8 step3 B allowed fetch increments to four" (4 : Nat) stModeB2.fetches
    , checkEq "CP8 step3 last fetch call is B mode size 4"
        (some { scope := scopeB, path := ["docs", "mode"], size := 4 })
        (callsModeB2.getLast?)
    , checkBool "CP8 step3 B mode file bytes" modeB2Ok s!"{pathModeB}"
    , checkBool "CP8 step3 A mode file absent until reopen" modeAAfterB s!"{pathModeA}"
    , checkOkUnit "CP8 step3 shadow deny ok" shadowDeny
    , checkBool "CP8 step3 shadow deny clears files" shadowDenyClears s!"{pathModeB}"
    , checkErr "CP8 step3 shadow deny A returns perm" .perm openModeDeny
    , checkEq "CP8 step3 shadow deny no fetch" (4 : Nat) callsDenyShadow.length
    , checkOkUnit "CP8 step3 shadow allow ok" shadowAllow
    , checkBool "CP8 step3 shadow allow A open backingId 10"
        (match openOut? openModeAllow with | some o => o.backingId == 10 && o.openFlags == 0 | none => false)
        (describeResult openModeAllow)
    , checkEq "CP8 step3 shadow allow fetch count five" (5 : Nat) stModeAllow.fetches
    , checkBool "CP8 step3 shadow allow file bytes" modeAllowOk s!"{pathModeA}"
    , checkOkUnit "CP8 step3 changed shadow entry ok" shadowChanged
    , checkBool "CP8 step3 changed shadow open backingId 12 size 5"
        (match openOut? openModeChanged with | some o => o.backingId == 12 && o.openFlags == 0 | none => false)
        (describeResult openModeChanged)
    , checkEq "CP8 step3 changed fetch count six" (6 : Nat) stModeChanged.fetches
    , checkEq "CP8 step3 changed fetch declared size 5"
        (some { scope := scopeA, path := ["docs", "mode"], size := 5 })
        (callsModeChanged.getLast?)
    , checkBool "CP8 step3 changed size file bytes" modeChangedOk s!"{pathModeA}"
    , checkBool "CP8 step3 other path file untouched" filePathAfterMode s!"{pathFileA}" ]

  -- Step 4 metadata handle pinning across policy change
  let lookupMeta ← sendReq svc (lookupReq scopeA docsNode ".metadata.json")
  let metaNode := nodeIdOrZero lookupMeta
  let metaFile1 ← LeanIn.Task.Async.ofIO (fileHasBytes metaPath renderedV1)
  let openMeta ← sendReq svc (openReq scopeA metaNode 0)
  let fhM := (openOut? openMeta).map (fun o => o.fh) |>.getD 0
  let readM ← sendReq svc (readReq scopeA metaNode fhM 0 4096)
  let metaDeny ← putPolicyCall svc ["docs", ".metadata.json"] (.deny .perm)
  let metaCleared ← LeanIn.Task.Async.ofIO (pathAbsent metaPath)
  let stBeforeDenyOpen ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let openMetaDenied ← sendReq svc (openReq scopeA metaNode 0)
  let stAfterDenyOpen ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let metaStillAbsent ← LeanIn.Task.Async.ofIO (pathAbsent metaPath)
  let readMPinned ← sendReq svc (readReq scopeA metaNode fhM 0 4096)
  let readMSlice ← sendReq svc (readReq scopeA metaNode fhM 1 4)
  let readMEmpty ← sendReq svc (readReq scopeA metaNode fhM (UInt64.ofNat renderedV1.size) 5)
  let emptyBytes : ByteArray := ByteArray.mk #[]
  LeanIn.Task.Async.ofIO (metaCell.atomically do set metaV2)
  let metaAllow ← putPolicyCall svc ["docs", ".metadata.json"] (.allow)
  let openMetaV2 ← sendReq svc (openReq scopeA metaNode 0)
  let fhNew := (openOut? openMetaV2).map (fun o => o.fh) |>.getD 0
  let stAfterMetaV2 ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let metaFile2 ← LeanIn.Task.Async.ofIO (fileHasBytes metaPath renderedV2)
  let readNew ← sendReq svc (readReq scopeA metaNode fhNew 0 4096)
  let readMOldAfterV2 ← sendReq svc (readReq scopeA metaNode fhM 0 4096)
  let cases4 :=
    [ checkBool "CP8 step4 metadata lookup persists V1" metaFile1 s!"{metaPath}"
    , checkBool "CP8 step4 metadata open backingId 0"
        (match openOut? openMeta with | some o => o.openFlags == 0 && o.backingId == 0 | none => false)
        (describeResult openMeta)
    , checkEq "CP8 step4 metadata handle reads V1" (some renderedV1) (dataOut? readM)
    , checkOkUnit "CP8 step4 metadata deny policy ok" metaDeny
    , checkBool "CP8 step4 metadata deny clears file" metaCleared s!"{metaPath}"
    , checkErr "CP8 step4 denied metadata open returns perm" .perm openMetaDenied
    , checkEq "CP8 step4 denied metadata open does not load"
        stBeforeDenyOpen.metadataLoads stAfterDenyOpen.metadataLoads
    , checkBool "CP8 step4 denied open no file recreated" metaStillAbsent s!"{metaPath}"
    , checkEq "CP8 step4 pinned handle still reads V1" (some renderedV1) (dataOut? readMPinned)
    , checkEq "CP8 step4 pinned handle slice" (some (renderedV1.extract 1 5)) (dataOut? readMSlice)
    , checkEq "CP8 step4 pinned handle past end empty" (some emptyBytes) (dataOut? readMEmpty)
    , checkOkUnit "CP8 step4 metadata allow policy ok" metaAllow
    , checkBool "CP8 step4 metadata open after V2 backingId 0"
        (match openOut? openMetaV2 with | some o => o.openFlags == 0 && o.backingId == 0 | none => false)
        (describeResult openMetaV2)
    , checkEq "CP8 step4 metadataPersists two" (2 : Nat) stAfterMetaV2.metadataPersists
    , checkBool "CP8 step4 metadata file now V2" metaFile2 s!"{metaPath}"
    , checkEq "CP8 step4 new handle reads V2" (some renderedV2) (dataOut? readNew)
    , checkEq "CP8 step4 old handle stays V1" (some renderedV1) (dataOut? readMOldAfterV2) ]

  -- Step 5 backing handle validity across policy change
  let openBacking5 ← sendReq svc (openReq scopeA fileNode 0)
  let fhBacking := (openOut? openBacking5).map (fun o => o.fh) |>.getD 0
  let denyBacking ← putPolicyCall svc ["docs", "file"] (.deny .perm)
  let readBacking ← sendReq svc (readReq scopeA fileNode fhBacking 0 4)
  let releaseBacking ← sendReq svc (releaseReq scopeA fileNode fhBacking)
  let readAfterRelease ← sendReq svc (readReq scopeA fileNode fhBacking 0 4)
  let allowBacking ← putPolicyCall svc ["docs", "file"] (.allow)
  let reopenBacking ← sendReq svc (openReq scopeA fileNode 0)
  let backingFileFinal ← LeanIn.Task.Async.ofIO (fileHasBytes pathFileA bytesA4)
  let cases5 :=
    [ checkBool "CP8 step5 backing open fh recorded" ((openOut? openBacking5).isSome) (describeResult openBacking5)
    , checkOkUnit "CP8 step5 deny backing policy ok" denyBacking
    , checkErr "CP8 step5 backing handle READ returns nosys" .nosys readBacking
    , checkBool "CP8 step5 RELEASE returns ok empty"
        (match releaseBacking with | .ok .empty => true | _ => false) (describeResult releaseBacking)
    , checkErr "CP8 step5 READ after release returns badf" .badf readAfterRelease
    , checkOkUnit "CP8 step5 allow backing policy ok" allowBacking
    , checkBool "CP8 step5 reopening backing allowed" ((openOut? reopenBacking).isSome) (describeResult reopenBacking)
    , checkBool "CP8 step5 backing file bytes exact" backingFileFinal s!"{pathFileA}" ]

  let callsFinal ← LeanIn.Task.Async.ofIO fetcher.callList
  let bCalls := callsFinal.filter (fun c => c.scope == scopeB)
  let bFileAbsent ← LeanIn.Task.Async.ofIO (pathAbsent pathFileB)
  let noTmp ← LeanIn.Task.Async.ofIO (noTmpUnder configRoot)
  let casesCross :=
    [ checkEq "CP8 B fetches only its own mode path" (1 : Nat) bCalls.length
    , checkEq "CP8 B fetch call binds B mode path size 4"
        (some { scope := scopeB, path := ["docs", "mode"], size := 4 })
        (bCalls.head?)
    , checkBool "CP8 B never gets A file" bFileAbsent s!"{pathFileB}"
    , checkBool "CP8 no temp file remains" noTmp "" ]
  pure (cases1 ++ cases2 ++ cases3 ++ cases4 ++ cases5 ++ casesCross)

private def cp8Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp8Cases root
  pure { name := "CP8", cases := cases }

-- CP9 --------------------------------------------------------------------------------------

private def cp9Bytes (scope : UserScope) (path : Provider.Path) (size : UInt64) : ByteArray :=
  let scopeMark :=
    if scope == scopeA then 1
    else if scope == scopeB then 2
    else if scope == scopeC then 3
    else 4
  let pathMark := if path == ["dir", "file"] then 0 else if path == ["dir", "other"] then 1 else 2
  filledBytes size.toNat (0x80 + scopeMark * 16 + pathMark)

private def cp9Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let base := root / "CP9"
  let dirE := dirEntry ["dir"] 0x1ed 0 0
  let fileE := backingEntry ["dir", "file"] 41 4 0x124 0 0
  let otherE := backingEntry ["dir", "other"] 42 4 0x124 0 0
  let docsE := dirEntry ["docs"] 0x1ed 0 0
  let metaV1 : Provider.Metadata := { version := 1, entries := [("m", "v1")] }
  let metaV2 : Provider.Metadata := { version := 2, entries := [("m", "v2")] }
  let metaB : Provider.Metadata := { version := 1, entries := [("m", "B")] }
  let renderedV1 := Provider.Metadata.renderJson metaV1
  let renderedV2 := Provider.Metadata.renderJson metaV2
  let renderedB := Provider.Metadata.renderJson metaB

  -- (a) invalidate one (scope, path)
  let rootA := base / "a"
  LeanIn.Task.Async.ofIO (ensureDir rootA)
  let fetcherA ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaA0 ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configA : Config := { cacheRoot := rootA, blockingWorkers := 2 }
  let svcA ← newService rootA fetcherA metaA0 2
  let _ ← putEntry svcA dirE
  let _ ← putEntry svcA fileE
  let _ ← putEntry svcA otherE
  let dirA ← lookupNode svcA scopeA 1 "dir"
  let fileA ← lookupNode svcA scopeA dirA "file"
  let otherA ← lookupNode svcA scopeA dirA "other"
  let _ ← sendReq svcA (openReq scopeA fileA 0)
  let _ ← sendReq svcA (openReq scopeA otherA 0)
  let _ ← sendReq svcA (openReq scopeB fileA 0)
  let _ ← sendReq svcA (openReq scopeB otherA 0)
  let _ ← sendReq svcA (openReq scopeC fileA 0)
  let _ ← sendReq svcA (openReq scopeC otherA 0)
  let pathAFile := (cachePath? configA scopeA ["dir", "file"]).getD ""
  let pathAOther := (cachePath? configA scopeA ["dir", "other"]).getD ""
  let pathBFile := (cachePath? configA scopeB ["dir", "file"]).getD ""
  let pathCFile := (cachePath? configA scopeC ["dir", "file"]).getD ""
  let bytesAFile := cp9Bytes scopeA ["dir", "file"] 4
  let bytesBFile := cp9Bytes scopeB ["dir", "file"] 4
  let bytesCFile := cp9Bytes scopeC ["dir", "file"] 4
  let invalA ← invalidateCall svcA scopeA ["dir", "file"]
  let aFileGone ← LeanIn.Task.Async.ofIO (pathAbsent pathAFile)
  let aOtherKept ← LeanIn.Task.Async.ofIO (fileHasBytes pathAOther (cp9Bytes scopeA ["dir", "other"] 4))
  let bFileKept ← LeanIn.Task.Async.ofIO (fileHasBytes pathBFile bytesBFile)
  let cFileKept ← LeanIn.Task.Async.ofIO (fileHasBytes pathCFile bytesCFile)
  let stBeforeReopen ← LeanIn.Task.Async.ofIO (Service.stats svcA)
  let _ ← sendReq svcA (openReq scopeA fileA 0)
  let stAfterReopenA ← LeanIn.Task.Async.ofIO (Service.stats svcA)
  let aFileRewritten ← LeanIn.Task.Async.ofIO (fileHasBytes pathAFile bytesAFile)
  let _ ← sendReq svcA (openReq scopeB fileA 0)
  let _ ← sendReq svcA (openReq scopeC fileA 0)
  let stAfterBC ← LeanIn.Task.Async.ofIO (Service.stats svcA)
  let filesBeforeAbsent ← LeanIn.Task.Async.ofIO (fileSet rootA)
  let invalAbsent ← invalidateCall svcA scopeC ["dir", "absent"]
  let filesAfterAbsent ← LeanIn.Task.Async.ofIO (fileSet rootA)
  let casesA :=
    [ checkOkUnit "CP9(a) invalidate A file returns ok" invalA
    , checkBool "CP9(a) invalidate removes only A target file" aFileGone s!"{pathAFile}"
    , checkBool "CP9(a) A other path file kept" aOtherKept s!"{pathAOther}"
    , checkBool "CP9(a) B file kept byte-identical" bFileKept s!"{pathBFile}"
    , checkBool "CP9(a) C file kept byte-identical" cFileKept s!"{pathCFile}"
    , checkEq "CP9(a) reopen A fetches once" (stBeforeReopen.fetches + 1) stAfterReopenA.fetches
    , checkBool "CP9(a) reopen A rewrites exact bytes" aFileRewritten s!"{pathAFile}"
    , checkEq "CP9(a) B and C reopen are cache hits" (stAfterBC.fetches) (stAfterReopenA.fetches)
    , checkEq "CP9(a) cacheHits increments twice for B and C"
        (stBeforeReopen.cacheHits + 2) stAfterBC.cacheHits
    , checkOkUnit "CP9(a) invalidate absent path ok" invalAbsent
    , checkEq "CP9(a) invalidate absent changes no files" filesBeforeAbsent filesAfterAbsent ]

  -- (b) invalidateScope
  let rootB := base / "b"
  LeanIn.Task.Async.ofIO (ensureDir rootB)
  let metaCellB ← LeanIn.Task.Async.ofIO (Std.Mutex.new (metaV1 : Provider.Metadata))
  let fetcherB ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaSrcB ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun call _ => do
    if call.dir == ["docs"] then
      if call.scope == scopeA then
        let m ← metaCellB.atomically do pure (← get)
        pure (.ok (some m))
      else if call.scope == scopeB then pure (.ok (some metaB))
      else pure (.ok none)
    else pure (.ok none)
  let configB : Config := { cacheRoot := rootB, blockingWorkers := 2 }
  let svcB ← newService rootB fetcherB metaSrcB 2
  let _ ← putEntry svcB dirE
  let _ ← putEntry svcB fileE
  let _ ← putEntry svcB docsE
  let dirB ← lookupNode svcB scopeA 1 "dir"
  let fileB ← lookupNode svcB scopeA dirB "file"
  let docsB ← lookupNode svcB scopeA 1 "docs"
  let _ ← sendReq svcB (openReq scopeA fileB 0)
  let _ ← sendReq svcB (openReq scopeB fileB 0)
  let _ ← sendReq svcB (lookupReq scopeA docsB ".metadata.json")
  let _ ← sendReq svcB (lookupReq scopeB docsB ".metadata.json")
  let filePathB := (cachePath? configB scopeA ["dir", "file"]).getD ""
  let filePathBScopeB := (cachePath? configB scopeB ["dir", "file"]).getD ""
  let mdPathB := (cachePath? configB scopeA ["docs", ".metadata.json"]).getD ""
  let mdPathBScopeB := (cachePath? configB scopeB ["docs", ".metadata.json"]).getD ""
  let invalScope ← invalidateScopeCall svcB scopeA
  let scopeAGone ← LeanIn.Task.Async.ofIO (pathAbsent (scopeDir configB scopeA))
  let bBackingKept ← LeanIn.Task.Async.ofIO (fileHasBytes filePathBScopeB (cp9Bytes scopeB ["dir", "file"] 4))
  let bMetaKept ← LeanIn.Task.Async.ofIO (fileHasBytes mdPathBScopeB renderedB)
  let stBeforeBReopen ← LeanIn.Task.Async.ofIO (Service.stats svcB)
  let _ ← sendReq svcB (openReq scopeA fileB 0)
  let aBackingRewritten ← LeanIn.Task.Async.ofIO (fileHasBytes filePathB (cp9Bytes scopeA ["dir", "file"] 4))
  let stAfterAReopen ← LeanIn.Task.Async.ofIO (Service.stats svcB)
  let _ ← sendReq svcB (openReq scopeB fileB 0)
  let stAfterBReopen ← LeanIn.Task.Async.ofIO (Service.stats svcB)
  LeanIn.Task.Async.ofIO (metaCellB.atomically do set metaV2)
  let _ ← sendReq svcB (lookupReq scopeA docsB ".metadata.json")
  let _ ← sendReq svcB (lookupReq scopeB docsB ".metadata.json")
  let stAfterMetaB ← LeanIn.Task.Async.ofIO (Service.stats svcB)
  let aMetaRewritten ← LeanIn.Task.Async.ofIO (fileHasBytes mdPathB renderedV2)
  let bMetaStill ← LeanIn.Task.Async.ofIO (fileHasBytes mdPathBScopeB renderedB)
  let casesB :=
    [ checkOkUnit "CP9(b) invalidateScope A returns ok" invalScope
    , checkBool "CP9(b) A scope tree removed" scopeAGone s!"{scopeDir configB scopeA}"
    , checkBool "CP9(b) B backing file kept" bBackingKept s!"{filePathBScopeB}"
    , checkBool "CP9(b) B metadata file kept" bMetaKept s!"{mdPathBScopeB}"
    , checkEq "CP9(b) A backing reopen refetches"
        (stBeforeBReopen.fetches + 1) stAfterAReopen.fetches
    , checkBool "CP9(b) A backing file rewritten" aBackingRewritten s!"{filePathB}"
    , checkEq "CP9(b) B backing reopen no fetch" stAfterAReopen.fetches stAfterBReopen.fetches
    , checkEq "CP9(b) B backing reopen cacheHit" (stAfterAReopen.cacheHits + 1) stAfterBReopen.cacheHits
    , checkBool "CP9(b) A metadata file rewritten V2" aMetaRewritten s!"{mdPathB}"
    , checkBool "CP9(b) B metadata file unchanged" bMetaStill s!"{mdPathBScopeB}"
    , checkEq "CP9(b) metadataPersists increments for A reopen"
        (3 : Nat) stAfterMetaB.metadataPersists ]

  -- (c) putBaseEntry replacement clears exact path across scopes
  let rootC := base / "c"
  LeanIn.Task.Async.ofIO (ensureDir rootC)
  let fetcherC ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaC ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configC : Config := { cacheRoot := rootC, blockingWorkers := 2 }
  let svcC ← newService rootC fetcherC metaC 2
  let _ ← putEntry svcC dirE
  let _ ← putEntry svcC fileE
  let _ ← putEntry svcC otherE
  let dirC ← lookupNode svcC scopeA 1 "dir"
  let fileC ← lookupNode svcC scopeA dirC "file"
  let otherC ← lookupNode svcC scopeC dirC "other"
  let _ ← sendReq svcC (openReq scopeA fileC 0)
  let _ ← sendReq svcC (openReq scopeA otherC 0)
  let _ ← sendReq svcC (openReq scopeB fileC 0)
  let _ ← sendReq svcC (openReq scopeB otherC 0)
  let cFileA := (cachePath? configC scopeA ["dir", "file"]).getD ""
  let cFileB := (cachePath? configC scopeB ["dir", "file"]).getD ""
  let cOtherA := (cachePath? configC scopeA ["dir", "other"]).getD ""
  let cOtherB := (cachePath? configC scopeB ["dir", "other"]).getD ""
  let replaceC ← putEntry svcC (backingEntry ["dir", "file"] 43 5 0x124 0 0)
  let cFileAGone ← LeanIn.Task.Async.ofIO (pathAbsent cFileA)
  let cFileBGone ← LeanIn.Task.Async.ofIO (pathAbsent cFileB)
  let cOtherAKept ← LeanIn.Task.Async.ofIO (fileHasBytes cOtherA (cp9Bytes scopeA ["dir", "other"] 4))
  let cOtherBKept ← LeanIn.Task.Async.ofIO (fileHasBytes cOtherB (cp9Bytes scopeB ["dir", "other"] 4))
  let openCFileA ← sendReq svcC (openReq scopeA fileC 0)
  let openCFileB ← sendReq svcC (openReq scopeB fileC 0)
  let cFileANew ← LeanIn.Task.Async.ofIO (fileHasBytes cFileA (cp9Bytes scopeA ["dir", "file"] 5))
  let cFileBNew ← LeanIn.Task.Async.ofIO (fileHasBytes cFileB (cp9Bytes scopeB ["dir", "file"] 5))
  let stCBeforeOther ← LeanIn.Task.Async.ofIO (Service.stats svcC)
  let _ ← sendReq svcC (openReq scopeA otherC 0)
  let stCAfterOther ← LeanIn.Task.Async.ofIO (Service.stats svcC)
  let casesC :=
    [ checkOkUnit "CP9(c) replacement entry ok" replaceC
    , checkBool "CP9(c) A file cleared across scopes" cFileAGone s!"{cFileA}"
    , checkBool "CP9(c) B file cleared across scopes" cFileBGone s!"{cFileB}"
    , checkBool "CP9(c) other path A file untouched" cOtherAKept s!"{cOtherA}"
    , checkBool "CP9(c) other path B file untouched" cOtherBKept s!"{cOtherB}"
    , checkBool "CP9(c) A reopen carries backingId 43"
        (match openOut? openCFileA with | some o => o.backingId == 43 && o.openFlags == 0 | none => false)
        (describeResult openCFileA)
    , checkBool "CP9(c) B reopen carries backingId 43"
        (match openOut? openCFileB with | some o => o.backingId == 43 && o.openFlags == 0 | none => false)
        (describeResult openCFileB)
    , checkBool "CP9(c) A file has 5 fetched bytes" cFileANew s!"{cFileA}"
    , checkBool "CP9(c) B file has 5 fetched bytes" cFileBNew s!"{cFileB}"
    , checkEq "CP9(c) other path remains cache hit" stCBeforeOther.fetches stCAfterOther.fetches
    , checkEq "CP9(c) other path increments cacheHits"
        (stCBeforeOther.cacheHits + 1) stCAfterOther.cacheHits ]

  -- (d) putBaseEntry identical with model cache clears file
  let rootD := base / "d"
  LeanIn.Task.Async.ofIO (ensureDir rootD)
  let fetcherD ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaD ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configD : Config := { cacheRoot := rootD, blockingWorkers := 2 }
  let svcD ← newService rootD fetcherD metaD 2
  let _ ← putEntry svcD dirE
  let _ ← putEntry svcD fileE
  let dirD ← lookupNode svcD scopeA 1 "dir"
  let fileD ← lookupNode svcD scopeA dirD "file"
  let _ ← sendReq svcD (openReq scopeA fileD 0)
  let dPath := (cachePath? configD scopeA ["dir", "file"]).getD ""
  let dExistsBefore ← LeanIn.Task.Async.ofIO (fileHasBytes dPath (cp9Bytes scopeA ["dir", "file"] 4))
  let identicalReg ← putEntry svcD fileE
  let dGone ← LeanIn.Task.Async.ofIO (pathAbsent dPath)
  let openDAgain ← sendReq svcD (openReq scopeA fileD 0)
  let dRecreated ← LeanIn.Task.Async.ofIO (fileHasBytes dPath (cp9Bytes scopeA ["dir", "file"] 4))
  let dStats ← LeanIn.Task.Async.ofIO (Service.stats svcD)
  let casesD :=
    [ checkBool "CP9(d) file cached before identical entry" dExistsBefore s!"{dPath}"
    , checkOkUnit "CP9(d) identical base entry returns ok" identicalReg
    , checkBool "CP9(d) identical base entry with model cache clears file" dGone s!"{dPath}"
    , checkBool "CP9(d) reopen succeeds" ((openOut? openDAgain).isSome) (describeResult openDAgain)
    , checkBool "CP9(d) reopen rewrites file" dRecreated s!"{dPath}"
    , checkEq "CP9(d) reopen fetches twice" (2 : Nat) dStats.fetches ]

  -- (e) putShadowEntry clearing and preservation
  let rootE := base / "e"
  LeanIn.Task.Async.ofIO (ensureDir rootE)
  let fetcherE ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaE ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configE : Config := { cacheRoot := rootE, blockingWorkers := 2 }
  let svcE ← newService rootE fetcherE metaE 2
  let _ ← putEntry svcE dirE
  let _ ← putEntry svcE fileE
  let _ ← putEntry svcE otherE
  let dirEa ← lookupNode svcE scopeA 1 "dir"
  let fileEa ← lookupNode svcE scopeA dirEa "file"
  let otherEa ← lookupNode svcE scopeA dirEa "other"
  let _ ← sendReq svcE (openReq scopeA otherEa 0)
  let _ ← sendReq svcE (openReq scopeB otherEa 0)
  let _ ← sendReq svcE (openReq scopeA fileEa 0)
  let ePathOtherA := (cachePath? configE scopeA ["dir", "other"]).getD ""
  let ePathOtherB := (cachePath? configE scopeB ["dir", "other"]).getD ""
  let ePathFileA := (cachePath? configE scopeA ["dir", "file"]).getD ""
  let shadow1 := shadowEntry ["dir", "other"] 44 4 0x124 0 0 (.mode)
  let putShadow1 ← putShadow svcE shadow1
  let eOtherAGone ← LeanIn.Task.Async.ofIO (pathAbsent ePathOtherA)
  let eOtherBGone ← LeanIn.Task.Async.ofIO (pathAbsent ePathOtherB)
  let eFileKept ← LeanIn.Task.Async.ofIO (fileHasBytes ePathFileA (cp9Bytes scopeA ["dir", "file"] 4))
  let openShadowA ← sendReq svcE (openReq scopeA otherEa 0)
  let eShadowFileOk ← LeanIn.Task.Async.ofIO (fileHasBytes ePathOtherA (cp9Bytes scopeA ["dir", "other"] 4))
  let putShadow2 ← putShadow svcE shadow1
  let eShadowCleared ← LeanIn.Task.Async.ofIO (pathAbsent ePathOtherA)
  let openShadowA2 ← sendReq svcE (openReq scopeA otherEa 0)
  let eShadowRecreated ← LeanIn.Task.Async.ofIO (fileHasBytes ePathOtherA (cp9Bytes scopeA ["dir", "other"] 4))
  let fetcherE2 ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaE2 ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let svcE2 ← newService rootE fetcherE2 metaE2 2
  let _ ← putEntry svcE2 dirE
  let _ ← putEntry svcE2 fileE
  let shadowFresh := shadowEntry ["dir", "other"] 45 4 0x124 0 0 (.mode)
  let putShadowFresh ← putShadow svcE2 shadowFresh
  let ePreserved ← LeanIn.Task.Async.ofIO (fileHasBytes ePathOtherA (cp9Bytes scopeA ["dir", "other"] 4))
  let dirE2 ← lookupNode svcE2 scopeA 1 "dir"
  let otherE2 ← lookupNode svcE2 scopeA dirE2 "other"
  let openFreshShadow ← sendReq svcE2 (openReq scopeA otherE2 0)
  let stE2 ← LeanIn.Task.Async.ofIO (Service.stats svcE2)
  let eFileKept2 ← LeanIn.Task.Async.ofIO (fileHasBytes ePathFileA (cp9Bytes scopeA ["dir", "file"] 4))
  let casesE :=
    [ checkOkUnit "CP9(e) differing shadow entry ok" putShadow1
    , checkBool "CP9(e) differing shadow clears A other file" eOtherAGone s!"{ePathOtherA}"
    , checkBool "CP9(e) differing shadow clears B other file" eOtherBGone s!"{ePathOtherB}"
    , checkBool "CP9(e) shadow change leaves file path untouched" eFileKept s!"{ePathFileA}"
    , checkBool "CP9(e) shadow open uses shadow backingId 44"
        (match openOut? openShadowA with | some o => o.backingId == 44 && o.openFlags == 0 | none => false)
        (describeResult openShadowA)
    , checkBool "CP9(e) shadow open writes bytes" eShadowFileOk s!"{ePathOtherA}"
    , checkOkUnit "CP9(e) identical shadow entry with cache ok" putShadow2
    , checkBool "CP9(e) identical shadow with cache clears file" eShadowCleared s!"{ePathOtherA}"
    , checkBool "CP9(e) reopen after identical shadow fetches" ((openOut? openShadowA2).isSome) (describeResult openShadowA2)
    , checkBool "CP9(e) reopen file recreated" eShadowRecreated s!"{ePathOtherA}"
    , checkOkUnit "CP9(e) fresh-model differing shadow ok" putShadowFresh
    , checkBool "CP9(e) fresh-model shadow preserves existing file" ePreserved s!"{ePathOtherA}"
    , checkBool "CP9(e) fresh-service shadow open allowed" ((openOut? openFreshShadow).isSome) (describeResult openFreshShadow)
    , checkEq "CP9(e) fresh-service open is cache hit" (1 : Nat) stE2.cacheHits
    , checkEq "CP9(e) fresh-service open no fetch" (0 : Nat) stE2.fetches
    , checkBool "CP9(e) other path file untouched" eFileKept2 s!"{ePathFileA}" ]

  -- (f) putPolicy / putMetadata conditional clearing
  let rootF1 := base / "f1"
  LeanIn.Task.Async.ofIO (ensureDir rootF1)
  let fetcherF1a ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaF1a ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configF1 : Config := { cacheRoot := rootF1, blockingWorkers := 2 }
  let svcF1a ← newService rootF1 fetcherF1a metaF1a 2
  let _ ← putEntry svcF1a dirE
  let _ ← putEntry svcF1a fileE
  let dirF1a ← lookupNode svcF1a scopeA 1 "dir"
  let fileF1a ← lookupNode svcF1a scopeA dirF1a "file"
  let _ ← sendReq svcF1a (openReq scopeA fileF1a 0)
  let f1Path := (cachePath? configF1 scopeA ["dir", "file"]).getD ""
  let fetcherF1b ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaF1b ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let svcF1b ← newService rootF1 fetcherF1b metaF1b 2
  let _ ← putEntry svcF1b dirE
  let _ ← putEntry svcF1b fileE
  let firstPolicyF1 ← putPolicyCall svcF1b ["dir", "file"] (.allow)
  let f1FileKept ← LeanIn.Task.Async.ofIO (fileHasBytes f1Path (cp9Bytes scopeA ["dir", "file"] 4))
  let dirF1b ← lookupNode svcF1b scopeA 1 "dir"
  let fileF1b ← lookupNode svcF1b scopeA dirF1b "file"
  let openF1b ← sendReq svcF1b (openReq scopeA fileF1b 0)
  let stF1b ← LeanIn.Task.Async.ofIO (Service.stats svcF1b)
  let f1FileKept2 ← LeanIn.Task.Async.ofIO (fileHasBytes f1Path (cp9Bytes scopeA ["dir", "file"] 4))
  let rootF2 := base / "f2"
  LeanIn.Task.Async.ofIO (ensureDir rootF2)
  let metaCellF2 ← LeanIn.Task.Async.ofIO (Std.Mutex.new (metaV1 : Provider.Metadata))
  let fetcherF2 ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaF2 ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun call _ => do
    if call.dir == ["docs"] then
      if call.scope == scopeA then
        let m ← metaCellF2.atomically do pure (← get)
        pure (.ok (some m))
      else if call.scope == scopeB then pure (.ok (some metaB))
      else pure (.ok none)
    else pure (.ok none)
  let configF2 : Config := { cacheRoot := rootF2, blockingWorkers := 2 }
  let svcF2 ← newService rootF2 fetcherF2 metaF2 2
  let _ ← putEntry svcF2 docsE
  let docsF2 ← lookupNode svcF2 scopeA 1 "docs"
  let _ ← sendReq svcF2 (lookupReq scopeA docsF2 ".metadata.json")
  let _ ← sendReq svcF2 (lookupReq scopeB docsF2 ".metadata.json")
  let f2MetaA := (cachePath? configF2 scopeA ["docs", ".metadata.json"]).getD ""
  let f2MetaB := (cachePath? configF2 scopeB ["docs", ".metadata.json"]).getD ""
  let putMetaDiff ← putMetadataCall svcF2 scopeA ["docs"] metaV2
  let f2MetaAGone ← LeanIn.Task.Async.ofIO (pathAbsent f2MetaA)
  let f2MetaBKept ← LeanIn.Task.Async.ofIO (fileHasBytes f2MetaB renderedB)
  LeanIn.Task.Async.ofIO (metaCellF2.atomically do set metaV2)
  let _ ← sendReq svcF2 (lookupReq scopeA docsF2 ".metadata.json")
  let stF2AfterA ← LeanIn.Task.Async.ofIO (Service.stats svcF2)
  let f2MetaARewritten ← LeanIn.Task.Async.ofIO (fileHasBytes f2MetaA renderedV2)
  let f2MetaBStill ← LeanIn.Task.Async.ofIO (fileHasBytes f2MetaB renderedB)
  let fetcherF2Fresh ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaF2Fresh ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun call _ => do
    if call.dir == ["docs"] then
      if call.scope == scopeA then pure (.ok (some metaV2))
      else if call.scope == scopeB then pure (.ok (some metaB))
      else pure (.ok none)
    else pure (.ok none)
  let svcF2Fresh ← newService rootF2 fetcherF2Fresh metaF2Fresh 2
  let _ ← putEntry svcF2Fresh docsE
  let putMetaFresh ← putMetadataCall svcF2Fresh scopeA ["docs"] metaV2
  let f2FreshPreserved ← LeanIn.Task.Async.ofIO (fileHasBytes f2MetaA renderedV2)
  let docsF2Fresh ← lookupNode svcF2Fresh scopeA 1 "docs"
  let _ ← sendReq svcF2Fresh (lookupReq scopeA docsF2Fresh ".metadata.json")
  let stF2Fresh ← LeanIn.Task.Async.ofIO (Service.stats svcF2Fresh)
  let f2FreshFileOk ← LeanIn.Task.Async.ofIO (fileHasBytes f2MetaA renderedV2)
  let putMetaIdent ← putMetadataCall svcF2Fresh scopeA ["docs"] metaV2
  let f2IdentGone ← LeanIn.Task.Async.ofIO (pathAbsent f2MetaA)
  let f2BAfterFresh ← LeanIn.Task.Async.ofIO (fileHasBytes f2MetaB renderedB)
  let casesF :=
    [ checkOkUnit "CP9(f) first policy on fresh model ok" firstPolicyF1
    , checkBool "CP9(f) first policy preserves backing file" f1FileKept s!"{f1Path}"
    , checkBool "CP9(f) open after first policy allowed" ((openOut? openF1b).isSome) (describeResult openF1b)
    , checkEq "CP9(f) open after first policy cache hit" (1 : Nat) stF1b.cacheHits
    , checkEq "CP9(f) open after first policy no fetch" (0 : Nat) stF1b.fetches
    , checkBool "CP9(f) file still preserved after open" f1FileKept2 s!"{f1Path}"
    , checkOkUnit "CP9(f) differing metadata update ok" putMetaDiff
    , checkBool "CP9(f) differing metadata clears A file" f2MetaAGone s!"{f2MetaA}"
    , checkBool "CP9(f) differing metadata leaves B file" f2MetaBKept s!"{f2MetaB}"
    , checkBool "CP9(f) A next metadata request rewrites file" f2MetaARewritten s!"{f2MetaA}"
    , checkEq "CP9(f) metadataPersists increments for rewrite"
        (3 : Nat) stF2AfterA.metadataPersists
    , checkBool "CP9(f) B metadata file unchanged" f2MetaBStill s!"{f2MetaB}"
    , checkOkUnit "CP9(f) fresh identical metadata registration ok" putMetaFresh
    , checkBool "CP9(f) fresh registration preserves file" f2FreshPreserved s!"{f2MetaA}"
    , checkEq "CP9(f) fresh metadata lookup cacheHits one" (1 : Nat) stF2Fresh.cacheHits
    , checkEq "CP9(f) fresh metadata lookup metadataPersists zero"
        (0 : Nat) stF2Fresh.metadataPersists
    , checkBool "CP9(f) fresh file bytes unchanged" f2FreshFileOk s!"{f2MetaA}"
    , checkOkUnit "CP9(f) identical metadata with cache ok" putMetaIdent
    , checkBool "CP9(f) identical metadata with model cache clears file" f2IdentGone s!"{f2MetaA}"
    , checkBool "CP9(f) B metadata file remains after A clear" f2BAfterFresh s!"{f2MetaB}" ]

  -- (g) putRemap positive and negative
  let rootG1 := base / "g1"
  LeanIn.Task.Async.ofIO (ensureDir rootG1)
  let fetcherG1 ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaG1 ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun call _ => do
    if call.dir == ["docs"] then
      if call.scope == scopeA then pure (.ok (some metaV1))
      else if call.scope == scopeB then pure (.ok (some metaB))
      else pure (.ok none)
    else pure (.ok none)
  let configG1 : Config := { cacheRoot := rootG1, blockingWorkers := 2 }
  let svcG1 ← newService rootG1 fetcherG1 metaG1 2
  let _ ← putEntry svcG1 dirE
  let _ ← putEntry svcG1 fileE
  let _ ← putEntry svcG1 docsE
  let dirG1 ← lookupNode svcG1 scopeA 1 "dir"
  let fileG1 ← lookupNode svcG1 scopeA dirG1 "file"
  let docsG1 ← lookupNode svcG1 scopeA 1 "docs"
  let _ ← sendReq svcG1 (openReq scopeA fileG1 0)
  let _ ← sendReq svcG1 (openReq scopeB fileG1 0)
  let _ ← sendReq svcG1 (lookupReq scopeA docsG1 ".metadata.json")
  let _ ← sendReq svcG1 (lookupReq scopeB docsG1 ".metadata.json")
  let stBeforeRemap ← LeanIn.Task.Async.ofIO (Service.stats svcG1)
  let remapPos ← Service.putRemap svcG1 { source := ["alias"], target := ["dir"] }
  let g1ScopeAGone ← LeanIn.Task.Async.ofIO (pathAbsent (scopeDir configG1 scopeA))
  let g1ScopeBGone ← LeanIn.Task.Async.ofIO (pathAbsent (scopeDir configG1 scopeB))
  let g1FilesGone ← LeanIn.Task.Async.ofIO (fileSet rootG1)
  let aliasNode ← lookupNode svcG1 scopeA 1 "alias"
  let aliasFileNode ← lookupNode svcG1 scopeA aliasNode "file"
  let openAlias ← sendReq svcG1 (openReq scopeA aliasFileNode 0)
  let stAfterAlias ← LeanIn.Task.Async.ofIO (Service.stats svcG1)
  let g1FilePath := (cachePath? configG1 scopeA ["dir", "file"]).getD ""
  let g1FileOk ← LeanIn.Task.Async.ofIO (fileHasBytes g1FilePath (cp9Bytes scopeA ["dir", "file"] 4))
  let rootG2 := base / "g2"
  LeanIn.Task.Async.ofIO (ensureDir rootG2)
  let fetcherG2a ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaG2a ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun call _ => do
    if call.dir == ["docs"] then
      if call.scope == scopeA then pure (.ok (some metaV1))
      else pure (.ok (some metaB))
    else pure (.ok none)
  let configG2 : Config := { cacheRoot := rootG2, blockingWorkers := 2 }
  let svcG2a ← newService rootG2 fetcherG2a metaG2a 2
  let _ ← putEntry svcG2a dirE
  let _ ← putEntry svcG2a fileE
  let _ ← putEntry svcG2a docsE
  let dirG2a ← lookupNode svcG2a scopeA 1 "dir"
  let fileG2a ← lookupNode svcG2a scopeA dirG2a "file"
  let _ ← sendReq svcG2a (openReq scopeA fileG2a 0)
  let _ ← sendReq svcG2a (openReq scopeB fileG2a 0)
  let g2FilesBefore ← LeanIn.Task.Async.ofIO (fileSet rootG2)
  let fetcherG2b ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaG2b ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let svcG2b ← newService rootG2 fetcherG2b metaG2b 2
  let _ ← putEntry svcG2b dirE
  let _ ← putEntry svcG2b fileE
  let _ ← putEntry svcG2b docsE
  let remapNeg ← Service.putRemap svcG2b { source := ["alias"], target := ["dir"] }
  let g2FilesAfter ← LeanIn.Task.Async.ofIO (fileSet rootG2)
  let aliasG2 ← lookupNode svcG2b scopeA 1 "alias"
  let aliasFileG2 ← lookupNode svcG2b scopeA aliasG2 "file"
  let openAliasG2 ← sendReq svcG2b (openReq scopeA aliasFileG2 0)
  let stG2 ← LeanIn.Task.Async.ofIO (Service.stats svcG2b)
  let g2FilePath := (cachePath? configG2 scopeA ["dir", "file"]).getD ""
  let g2FileOk ← LeanIn.Task.Async.ofIO (fileHasBytes g2FilePath (cp9Bytes scopeA ["dir", "file"] 4))
  let casesG :=
    [ checkOkUnit "CP9(g) positive remap ok" remapPos
    , checkBool "CP9(g) positive remap removes A tree" g1ScopeAGone s!"{scopeDir configG1 scopeA}"
    , checkBool "CP9(g) positive remap removes B tree" g1ScopeBGone s!"{scopeDir configG1 scopeB}"
    , checkEq "CP9(g) positive remap leaves no files" ([] : List String) g1FilesGone
    , checkBool "CP9(g) alias open granted" ((openOut? openAlias).isSome) (describeResult openAlias)
    , checkEq "CP9(g) alias open refetches once"
        (stBeforeRemap.fetches + 1) stAfterAlias.fetches
    , checkBool "CP9(g) alias file written under storage path" g1FileOk s!"{g1FilePath}"
    , checkOkUnit "CP9(g) negative remap ok" remapNeg
    , checkEq "CP9(g) negative remap preserves files" g2FilesBefore g2FilesAfter
    , checkBool "CP9(g) fresh alias open granted" ((openOut? openAliasG2).isSome) (describeResult openAliasG2)
    , checkEq "CP9(g) fresh alias open no fetch" (0 : Nat) stG2.fetches
    , checkEq "CP9(g) fresh alias open cacheHit" (1 : Nat) stG2.cacheHits
    , checkBool "CP9(g) fresh alias file bytes unchanged" g2FileOk s!"{g2FilePath}" ]

  -- (h) fresh Service identical registration preserves files
  let rootH := base / "h"
  LeanIn.Task.Async.ofIO (ensureDir rootH)
  let fetcherH ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaH ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun call _ => do
    if call.dir == ["docs"] then
      if call.scope == scopeA then pure (.ok (some metaV1))
      else if call.scope == scopeB then pure (.ok (some metaB))
      else pure (.ok none)
    else pure (.ok none)
  let configH : Config := { cacheRoot := rootH, blockingWorkers := 2 }
  let svcH ← newService rootH fetcherH metaH 2
  let _ ← putEntry svcH dirE
  let _ ← putEntry svcH fileE
  let _ ← putEntry svcH docsE
  let dirH ← lookupNode svcH scopeA 1 "dir"
  let fileH ← lookupNode svcH scopeA dirH "file"
  let docsH ← lookupNode svcH scopeA 1 "docs"
  let _ ← sendReq svcH (openReq scopeA fileH 0)
  let _ ← sendReq svcH (openReq scopeB fileH 0)
  let _ ← sendReq svcH (lookupReq scopeA docsH ".metadata.json")
  let _ ← sendReq svcH (lookupReq scopeB docsH ".metadata.json")
  let hFilesSnapshot ← LeanIn.Task.Async.ofIO (fileSet rootH)
  let hPathFileA := (cachePath? configH scopeA ["dir", "file"]).getD ""
  let hPathFileB := (cachePath? configH scopeB ["dir", "file"]).getD ""
  let hPathMetaA := (cachePath? configH scopeA ["docs", ".metadata.json"]).getD ""
  let hPathMetaB := (cachePath? configH scopeB ["docs", ".metadata.json"]).getD ""
  let fetcherH2 ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (cp9Bytes call.scope call.path call.size))
  let metaH2 ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun call _ => do
    if call.dir == ["docs"] then
      if call.scope == scopeA then pure (.ok (some metaV1))
      else if call.scope == scopeB then pure (.ok (some metaB))
      else pure (.ok none)
    else pure (.ok none)
  let svcH2 ← newService rootH fetcherH2 metaH2 2
  let _ ← putEntry svcH2 dirE
  let _ ← putEntry svcH2 fileE
  let _ ← putEntry svcH2 docsE
  let policyH ← putPolicyCall svcH2 ["dir", "file"] (.allow)
  let metaH1Reg ← putMetadataCall svcH2 scopeA ["docs"] metaV1
  let metaH2Reg ← putMetadataCall svcH2 scopeB ["docs"] metaB
  let remapH ← Service.putRemap svcH2 { source := ["alias"], target := ["dir"] }
  let hFilesAfterReg ← LeanIn.Task.Async.ofIO (fileSet rootH)
  let dirH2 ← lookupNode svcH2 scopeA 1 "dir"
  let fileH2 ← lookupNode svcH2 scopeA dirH2 "file"
  let openH2A ← sendReq svcH2 (openReq scopeA fileH2 0)
  let openH2B ← sendReq svcH2 (openReq scopeB fileH2 0)
  let docsH2 ← lookupNode svcH2 scopeA 1 "docs"
  let _ ← sendReq svcH2 (lookupReq scopeA docsH2 ".metadata.json")
  let _ ← sendReq svcH2 (lookupReq scopeB docsH2 ".metadata.json")
  let stH2 ← LeanIn.Task.Async.ofIO (Service.stats svcH2)
  let hFileAOk ← LeanIn.Task.Async.ofIO (fileHasBytes hPathFileA (cp9Bytes scopeA ["dir", "file"] 4))
  let hFileBOk ← LeanIn.Task.Async.ofIO (fileHasBytes hPathFileB (cp9Bytes scopeB ["dir", "file"] 4))
  let hMetaAOk ← LeanIn.Task.Async.ofIO (fileHasBytes hPathMetaA renderedV1)
  let hMetaBOk ← LeanIn.Task.Async.ofIO (fileHasBytes hPathMetaB renderedB)
  let hNoTmp ← LeanIn.Task.Async.ofIO (noTmpUnder rootH)
  let casesH :=
    [ checkOkUnit "CP9(h) first policy ok" policyH
    , checkOkUnit "CP9(h) identical metadata A ok" metaH1Reg
    , checkOkUnit "CP9(h) identical metadata B ok" metaH2Reg
    , checkOkUnit "CP9(h) fresh remap registration ok" remapH
    , checkEq "CP9(h) fresh registration preserves all files" hFilesSnapshot hFilesAfterReg
    , checkBool "CP9(h) fresh open A allowed" ((openOut? openH2A).isSome) (describeResult openH2A)
    , checkBool "CP9(h) fresh open B allowed" ((openOut? openH2B).isSome) (describeResult openH2B)
    , checkEq "CP9(h) fresh opens no fetch" (0 : Nat) stH2.fetches
    , checkEq "CP9(h) fresh opens and metadata hits four" (4 : Nat) stH2.cacheHits
    , checkEq "CP9(h) fresh metadata no persist" (0 : Nat) stH2.metadataPersists
    , checkBool "CP9(h) backing A bytes preserved" hFileAOk s!"{hPathFileA}"
    , checkBool "CP9(h) backing B bytes preserved" hFileBOk s!"{hPathFileB}"
    , checkBool "CP9(h) metadata A bytes preserved" hMetaAOk s!"{hPathMetaA}"
    , checkBool "CP9(h) metadata B bytes preserved" hMetaBOk s!"{hPathMetaB}"
    , checkBool "CP9(h) no temp file remains" hNoTmp "" ]
  pure (casesA ++ casesB ++ casesC ++ casesD ++ casesE ++ casesF ++ casesG ++ casesH)

private def cp9Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp9Cases root
  pure { name := "CP9", cases := cases }

-- CP10 -------------------------------------------------------------------------------------

private def cp10Cases (root : System.FilePath) (push : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let base := root / "CP10"
  let metaV1 : Provider.Metadata := { version := 1, entries := [("k", "v1")] }
  let metaV2 : Provider.Metadata := { version := 2, entries := [("k", "v2")] }
  let renderedV2 := Provider.Metadata.renderJson metaV2

  -- (a) backing fetch vs invalidate
  let rootA := base / "a"
  LeanIn.Task.Async.ofIO (ensureDir rootA)
  let enteredA ← LeanIn.Task.Async.ofIO newJoinUnit
  let releaseA ← LeanIn.Task.Async.ofIO newJoinUnit
  let staleBytes := filledBytes 4 0x51
  let freshBytes := filledBytes 4 0x46
  let fetcherA ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ idx => do
    if idx == 1 then
      gateBefore push enteredA releaseA
      pure (.ok staleBytes)
    else
      pure (.ok freshBytes)
  let metaA ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configA : Config := { cacheRoot := rootA, blockingWorkers := 2 }
  let svcA ← newService rootA fetcherA metaA 2
  let _ ← putEntry svcA (dirEntry ["dir"] 0x1ed 0 0)
  let _ ← putEntry svcA (backingEntry ["dir", "file"] 51 4 0x124 0 0)
  let dirNodeA ← lookupNode svcA scopeA 1 "dir"
  let fileNodeA ← lookupNode svcA scopeA dirNodeA "file"
  let openTaskA ← LeanIn.Task.Async.spawn (sendReq svcA (openReq scopeA fileNodeA 0))
  let _ ← awaitJoinAsync enteredA
  let invalA ← invalidateCall svcA scopeA ["dir", "file"]
  let _ ← LeanIn.Task.Async.ofIO (resolveJoinIO push releaseA)
  let openResA ← LeanIn.Task.Async.await openTaskA
  let stA1 ← LeanIn.Task.Async.ofIO (Service.stats svcA)
  let pathA := (cachePath? configA scopeA ["dir", "file"]).getD ""
  let fileAOk ← LeanIn.Task.Async.ofIO (fileHasBytes pathA freshBytes)
  let noTmpA ← LeanIn.Task.Async.ofIO (noTmpUnder rootA)
  let callsA ← LeanIn.Task.Async.ofIO fetcherA.callList
  let openAgainA ← sendReq svcA (openReq scopeA fileNodeA 0)
  let stA2 ← LeanIn.Task.Async.ofIO (Service.stats svcA)
  let casesA :=
    [ checkOkUnit "CP10(a) invalidate completes while fetch blocked" invalA
    , checkBool "CP10(a) open succeeds with backingId 51"
        (match openOut? openResA with | some o => o.backingId == 51 && o.openFlags == 0 | none => false)
        (describeResult openResA)
    , checkEq "CP10(a) fetches twice after retry" (2 : Nat) stA1.fetches
    , checkEq "CP10(a) fetchFailures zero" (0 : Nat) stA1.fetchFailures
    , checkBool "CP10(a) final file has FRESH bytes not stale" fileAOk s!"{pathA}"
    , checkBool "CP10(a) no temp file remains" noTmpA ""
    , checkEq "CP10(a) fetcher called twice"
        [{ scope := scopeA, path := ["dir", "file"], size := 4 },
         { scope := scopeA, path := ["dir", "file"], size := 4 }]
        callsA
    , checkEq "CP10(a) next open is cache hit" (1 : Nat) stA2.cacheHits
    , checkEq "CP10(a) next open no third fetch" (2 : Nat) stA2.fetches
    , checkBool "CP10(a) next open succeeds"
        (match openOut? openAgainA with | some o => o.backingId == 51 | none => false)
        (describeResult openAgainA) ]

  -- (b) metadata load vs invalidate
  let rootB := base / "b"
  LeanIn.Task.Async.ofIO (ensureDir rootB)
  let enteredB ← LeanIn.Task.Async.ofIO newJoinUnit
  let releaseB ← LeanIn.Task.Async.ofIO newJoinUnit
  let metaSrcB ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ idx => do
    if idx == 1 then
      gateBefore push enteredB releaseB
      pure (.ok (some metaV1))
    else
      pure (.ok (some metaV2))
  let fetcherB ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.error .noent)
  let configB : Config := { cacheRoot := rootB, blockingWorkers := 2 }
  let svcB ← newService rootB fetcherB metaSrcB 2
  let _ ← putEntry svcB (dirEntry ["docs"] 0x1ed 0 0)
  let docsNodeB ← lookupNode svcB scopeA 1 "docs"
  let lookupTaskB ← LeanIn.Task.Async.spawn
    (sendReq svcB (lookupReq scopeA docsNodeB ".metadata.json"))
  let _ ← awaitJoinAsync enteredB
  let invalB ← invalidateCall svcB scopeA ["docs", ".metadata.json"]
  let _ ← LeanIn.Task.Async.ofIO (resolveJoinIO push releaseB)
  let lookupResB ← LeanIn.Task.Async.await lookupTaskB
  let stB ← LeanIn.Task.Async.ofIO (Service.stats svcB)
  let metaCallsB ← LeanIn.Task.Async.ofIO metaSrcB.callList
  let metaPathB := (cachePath? configB scopeA ["docs", ".metadata.json"]).getD ""
  let metaFileB ← LeanIn.Task.Async.ofIO (fileHasBytes metaPathB renderedV2)
  let noTmpB ← LeanIn.Task.Async.ofIO (noTmpUnder rootB)
  let attrB := (entryOut? lookupResB).map (fun e => e.attr)
  let attrBOk := match attrB with
    | some a => a.size == UInt64.ofNat renderedV2.size && a.mtime == 2
    | none => false
  let casesB :=
    [ checkOkUnit "CP10(b) invalidate completes while metadata load blocked" invalB
    , checkBool "CP10(b) lookup reflects metadataV2" attrBOk (describeResult lookupResB)
    , checkEq "CP10(b) metadata source called twice" (2 : Nat) metaCallsB.length
    , checkEq "CP10(b) metadataLoads two" (2 : Nat) stB.metadataLoads
    , checkEq "CP10(b) metadataPersists one" (1 : Nat) stB.metadataPersists
    , checkBool "CP10(b) metadata file exact renderedV2" metaFileB s!"{metaPathB}"
    , checkBool "CP10(b) no temp file remains" noTmpB "" ]

  -- (c) deletion failure mapping and state coherence
  let rootC := base / "c"
  LeanIn.Task.Async.ofIO (ensureDir rootC)
  let fetcherC ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call _ =>
    pure (.ok (filledBytes call.size.toNat 0x62))
  let metaC ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configC : Config := { cacheRoot := rootC, blockingWorkers := 2 }
  let svcC ← newService rootC fetcherC metaC 2
  let _ ← putEntry svcC (dirEntry ["dir"] 0x1ed 0 0)
  let _ ← putEntry svcC (backingEntry ["dir", "file"] 51 4 0x124 0 0)
  LeanIn.Task.Async.ofIO (writeFixture (rootC / "users") (ByteArray.mk #[]))
  let putFailC ← putEntry svcC (backingEntry ["dir", "file"] 52 5 0x124 0 0)
  LeanIn.Task.Async.ofIO (IO.FS.removeFile (rootC / "users"))
  let dirC ← lookupNode svcC scopeA 1 "dir"
  let fileC ← lookupNode svcC scopeA dirC "file"
  let openC ← sendReq svcC (openReq scopeA fileC 0)
  let stC ← LeanIn.Task.Async.ofIO (Service.stats svcC)
  let pathC := (cachePath? configC scopeA ["dir", "file"]).getD ""
  let expectedC := filledBytes 5 0x62
  let fileCOk ← LeanIn.Task.Async.ofIO (fileHasBytes pathC expectedC)
  let callsC ← LeanIn.Task.Async.ofIO fetcherC.callList
  let noTmpC ← LeanIn.Task.Async.ofIO (noTmpUnder rootC)
  let casesC :=
    [ checkErrUnit "CP10(c) deletion failure maps io" .io putFailC
    , checkBool "CP10(c) open after coherence succeeds with new backingId 52"
        (match openOut? openC with | some o => o.backingId == 52 && o.openFlags == 0 | none => false)
        (describeResult openC)
    , checkEq "CP10(c) new entry size fetched" (1 : Nat) stC.fetches
    , checkEq "CP10(c) fetch call uses new declared size 5"
        [{ scope := scopeA, path := ["dir", "file"], size := 5 }] callsC
    , checkBool "CP10(c) fresh file under scope path has new bytes" fileCOk s!"{pathC}"
    , checkBool "CP10(c) no temp file remains" noTmpC "" ]
  pure (casesA ++ casesB ++ casesC)

private def cp10Group (root : System.FilePath)
    (push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp10Cases root push
  pure { name := "CP10", cases := cases }

-- CP11 -------------------------------------------------------------------------------------

private def writeIntentFlags : List UInt32 :=
  [1, 2, 3, 0x200, 0x400, 0x201, 0x402, 0x603]

private def isErrResult (res : Except Fuse.Errno Fuse.Reply) (errno : Fuse.Errno) : Bool :=
  match res with
  | .error e => e == errno
  | _ => false

private def isOkEmpty (res : Except Fuse.Errno Fuse.Reply) : Bool :=
  match res with
  | .ok .empty => true
  | _ => false

private def cp11Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let base := root / "CP11"
  let metaV1 : Provider.Metadata := { version := 1, entries := [("k", "val")] }
  let renderedV1 := Provider.Metadata.renderJson metaV1
  let eightBytes := filledBytes 8 0x71
  let dirE := dirEntry ["docs"] 0x1ed 0 0
  let fileE := backingEntry ["docs", "file"] 61 8 0x124 0 0

  -- (a1) write-intent flags on a fresh non-metadata service
  let rootA1 := base / "a1"
  LeanIn.Task.Async.ofIO (ensureDir rootA1)
  let fetcherA1 ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok eightBytes)
  let metaA1 ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some metaV1))
  let svcA1 ← newService rootA1 fetcherA1 metaA1 2
  let _ ← putEntry svcA1 dirE
  let _ ← putEntry svcA1 fileE
  let docsA1 ← lookupNode svcA1 scopeA 1 "docs"
  let fileA1 ← lookupNode svcA1 scopeA docsA1 "file"
  let filesBeforeA1 ← LeanIn.Task.Async.ofIO (fileSet rootA1)
  let mut allRofsA1 := true
  for flag in writeIntentFlags do
    for node in [docsA1, fileA1, (999 : UInt64), (1 : UInt64)] do
      let o1 ← sendReq svcA1 (openReq scopeA node flag)
      let o2 ← sendReq svcA1 (opendirReq scopeA node flag)
      if !(isErrResult o1 .rofs) || !(isErrResult o2 .rofs) then
        allRofsA1 := false
  let stA1 ← LeanIn.Task.Async.ofIO (Service.stats svcA1)
  let callsA1F ← LeanIn.Task.Async.ofIO fetcherA1.callList
  let callsA1M ← LeanIn.Task.Async.ofIO metaA1.callList
  let filesAfterA1 ← LeanIn.Task.Async.ofIO (fileSet rootA1)
  let openAllowedA1 ← sendReq svcA1 (openReq scopeA fileA1 0)
  let stA1Allowed ← LeanIn.Task.Async.ofIO (Service.stats svcA1)
  let casesA1 :=
    [ checkBool "CP11(a) all write-intent opens/opendirs return rofs" allRofsA1 ""
    , checkEq "CP11(a) readOnlyRefusals equals 64" (64 : Nat) stA1.readOnlyRefusals
    , checkEq "CP11(a) write-intent fetches zero" (0 : Nat) stA1.fetches
    , checkEq "CP11(a) write-intent metadataLoads zero" (0 : Nat) stA1.metadataLoads
    , checkEq "CP11(a) write-intent fetchFailures zero" (0 : Nat) stA1.fetchFailures
    , checkEq "CP11(a) write-intent metadataPersists zero" (0 : Nat) stA1.metadataPersists
    , checkEq "CP11(a) write-intent cacheHits zero" (0 : Nat) stA1.cacheHits
    , checkEq "CP11(a) write-intent fetcher calls zero" (0 : Nat) callsA1F.length
    , checkEq "CP11(a) write-intent metadata calls zero" (0 : Nat) callsA1M.length
    , checkEq "CP11(a) write-intent creates no cache file" filesBeforeA1 filesAfterA1
    , checkBool "CP11(a) subsequent allowed open gets fh 1"
        (openOutMatches openAllowedA1 1 61) (describeResult openAllowedA1)
    , checkEq "CP11(a) allowed open fetches once" (1 : Nat) stA1Allowed.fetches ]

  -- (a2) write-intent flags on a metadata node
  let rootA2 := base / "a2"
  LeanIn.Task.Async.ofIO (ensureDir rootA2)
  let fetcherA2 ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok eightBytes)
  let metaA2 ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some metaV1))
  let configA2 : Config := { cacheRoot := rootA2, blockingWorkers := 2 }
  let svcA2 ← newService rootA2 fetcherA2 metaA2 2
  let _ ← putEntry svcA2 dirE
  let _ ← putEntry svcA2 fileE
  let docsA2 ← lookupNode svcA2 scopeA 1 "docs"
  let lookupMetaA2 ← sendReq svcA2 (lookupReq scopeA docsA2 ".metadata.json")
  let metaNodeA2 := nodeIdOrZero lookupMetaA2
  let stA2Before ← LeanIn.Task.Async.ofIO (Service.stats svcA2)
  let filesA2Before ← LeanIn.Task.Async.ofIO (fileSet rootA2)
  let metaPathA2 := (cachePath? configA2 scopeA ["docs", ".metadata.json"]).getD ""
  let metaBytesA2Before ← LeanIn.Task.Async.ofIO (readFileBytes? metaPathA2)
  let mut allRofsA2 := true
  for flag in writeIntentFlags do
    let o1 ← sendReq svcA2 (openReq scopeA metaNodeA2 flag)
    let o2 ← sendReq svcA2 (opendirReq scopeA metaNodeA2 flag)
    if !(isErrResult o1 .rofs) || !(isErrResult o2 .rofs) then
      allRofsA2 := false
  let stA2After ← LeanIn.Task.Async.ofIO (Service.stats svcA2)
  let filesA2After ← LeanIn.Task.Async.ofIO (fileSet rootA2)
  let metaBytesA2After ← LeanIn.Task.Async.ofIO (readFileBytes? metaPathA2)
  let casesA2 :=
    [ checkBool "CP11(a2) metadata write-intent all rofs" allRofsA2 ""
    , checkEq "CP11(a2) metadata readOnlyRefusals increments 16"
        (stA2Before.readOnlyRefusals + 16) stA2After.readOnlyRefusals
    , checkEq "CP11(a2) metadata fetches unchanged" stA2Before.fetches stA2After.fetches
    , checkEq "CP11(a2) metadata loads unchanged" stA2Before.metadataLoads stA2After.metadataLoads
    , checkEq "CP11(a2) metadata failures unchanged" stA2Before.fetchFailures stA2After.fetchFailures
    , checkEq "CP11(a2) metadata persists unchanged"
        stA2Before.metadataPersists stA2After.metadataPersists
    , checkEq "CP11(a2) metadata cacheHits unchanged" stA2Before.cacheHits stA2After.cacheHits
    , checkEq "CP11(a2) metadata files unchanged" filesA2Before filesA2After
    , checkEq "CP11(a2) metadata bytes unchanged" metaBytesA2Before metaBytesA2After ]

  -- (b) read flags and allowed opens
  let rootB := base / "b"
  LeanIn.Task.Async.ofIO (ensureDir rootB)
  let fetcherB ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok eightBytes)
  let metaB ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some metaV1))
  let svcB ← newService rootB fetcherB metaB 2
  let _ ← putEntry svcB dirE
  let _ ← putEntry svcB fileE
  let docsB ← lookupNode svcB scopeA 1 "docs"
  let lookupMetaB ← sendReq svcB (lookupReq scopeA docsB ".metadata.json")
  let metaNodeB := nodeIdOrZero lookupMetaB
  let fileNodeB ← lookupNode svcB scopeA docsB "file"
  let openBackingB ← sendReq svcB (openReq scopeA fileNodeB 0)
  let openMetaB ← sendReq svcB (openReq scopeA metaNodeB 0)
  let stB ← LeanIn.Task.Async.ofIO (Service.stats svcB)
  let readMetaB ← sendReq svcB (readReq scopeA metaNodeB 2 0 256)
  let fileBPath := (cachePath? { cacheRoot := rootB, blockingWorkers := 2 } scopeA
    ["docs", "file"]).getD ""
  let fileBOk ← LeanIn.Task.Async.ofIO (fileHasBytes fileBPath eightBytes)
  let casesB :=
    [ checkBool "CP11(b) backing open fh 1 backingId 61" (openOutMatches openBackingB 1 61) (describeResult openBackingB)
    , checkBool "CP11(b) metadata open fh 2 backingId 0" (openOutMatches openMetaB 2 0) (describeResult openMetaB)
    , checkEq "CP11(b) metadataPersists one" (1 : Nat) stB.metadataPersists
    , checkEq "CP11(b) metadataLoads two" (2 : Nat) stB.metadataLoads
    , checkEq "CP11(b) fetches one" (1 : Nat) stB.fetches
    , checkBool "CP11(b) backing file written" fileBOk s!"{fileBPath}"
    , checkEq "CP11(b) metadata read renderedV1" (some renderedV1) (dataOut? readMetaB) ]

  -- (c) ACCESS behavior
  let rootC := base / "c"
  LeanIn.Task.Async.ofIO (ensureDir rootC)
  let fetcherC ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok eightBytes)
  let metaC ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some metaV1))
  let svcC ← newService rootC fetcherC metaC 2
  let _ ← putEntry svcC dirE
  let _ ← putEntry svcC fileE
  let docsC ← lookupNode svcC scopeA 1 "docs"
  let lookupMetaC ← sendReq svcC (lookupReq scopeA docsC ".metadata.json")
  let metaNodeC := nodeIdOrZero lookupMetaC
  let fileNodeC ← lookupNode svcC scopeA docsC "file"
  let stCBefore ← LeanIn.Task.Async.ofIO (Service.stats svcC)
  let metaCallsCBefore ← LeanIn.Task.Async.ofIO metaC.callList
  let mut writeAccessOk := true
  for mask in ([2, 3, 6, 7] : List UInt32) do
    for node in [fileNodeC, docsC, metaNodeC] do
      let r ← sendReq svcC (accessReq scopeA node mask)
      if !(isErrResult r .rofs) then writeAccessOk := false
  let stCAfterWrite ← LeanIn.Task.Async.ofIO (Service.stats svcC)
  let metaCallsCAfter ← LeanIn.Task.Async.ofIO metaC.callList
  let readBacking ← sendReq svcC (accessReq scopeA fileNodeC 4)
  let readDir ← sendReq svcC (accessReq scopeA docsC 4)
  let readMeta ← sendReq svcC (accessReq scopeA metaNodeC 4)
  let execDir ← sendReq svcC (accessReq scopeA docsC 1)
  let execBacking ← sendReq svcC (accessReq scopeA fileNodeC 1)
  let accessUnknown ← sendReq svcC (accessReq scopeA 999 4)
  let casesC :=
    [ checkBool "CP11(c) write-bit ACCESS returns rofs on all nodes" writeAccessOk ""
    , checkEq "CP11(c) ACCESS does not increment readOnlyRefusals"
        stCBefore.readOnlyRefusals stCAfterWrite.readOnlyRefusals
    , checkEq "CP11(c) write-bit ACCESS loads no metadata"
        stCBefore.metadataLoads stCAfterWrite.metadataLoads
    , checkEq "CP11(c) write-bit ACCESS calls no metadata source"
        metaCallsCBefore.length metaCallsCAfter.length
    , checkBool "CP11(c) read ACCESS backing ok" (isOkEmpty readBacking) (describeResult readBacking)
    , checkBool "CP11(c) read ACCESS directory ok" (isOkEmpty readDir) (describeResult readDir)
    , checkBool "CP11(c) read ACCESS metadata ok" (isOkEmpty readMeta) (describeResult readMeta)
    , checkBool "CP11(c) exec ACCESS directory ok" (isOkEmpty execDir) (describeResult execDir)
    , checkErr "CP11(c) exec ACCESS backing acces" .acces execBacking
    , checkErr "CP11(c) ACCESS unknown nodeid noent" .noent accessUnknown ]

  -- (d) lookup/getattr/open/read errors
  let rootD := base / "d"
  LeanIn.Task.Async.ofIO (ensureDir rootD)
  let fetcherD ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok eightBytes)
  let metaD ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some metaV1))
  let svcD ← newService rootD fetcherD metaD 2
  let _ ← putEntry svcD dirE
  let _ ← putEntry svcD fileE
  let docsD ← lookupNode svcD scopeA 1 "docs"
  let fileNodeD ← lookupNode svcD scopeA docsD "file"
  let lookupMissingD ← sendReq svcD (lookupReq scopeA docsD "missing")
  let lookupDotD ← sendReq svcD (lookupReq scopeA docsD ".")
  let lookupDotDotD ← sendReq svcD (lookupReq scopeA docsD "..")
  let lookupSlashD ← sendReq svcD (lookupReq scopeA docsD "a/b")
  let lookupEmptyD ← sendReq svcD (req scopeA docsD (.lookup (ByteArray.mk #[])))
  let lookupUnderBackingD ← sendReq svcD (lookupReq scopeA fileNodeD "child")
  let getattrUnknownD ← sendReq svcD (getattrReq scopeA 999)
  let openDirD ← sendReq svcD (openReq scopeA docsD 0)
  let opendirBackingD ← sendReq svcD (opendirReq scopeA fileNodeD 0)
  let readUnknownD ← sendReq svcD (readReq scopeA fileNodeD 999 0 8)
  let openForReleaseD ← sendReq svcD (openReq scopeA fileNodeD 0)
  let fhOpenD := (openOut? openForReleaseD).map (fun o => o.fh) |>.getD 0
  let releaseOpenD ← sendReq svcD (releaseReq scopeA fileNodeD fhOpenD)
  let readReleasedD ← sendReq svcD (readReq scopeA fileNodeD fhOpenD 0 8)
  let releaseUnknownD ← sendReq svcD (releaseReq scopeA fileNodeD 999)
  let readdirUnknownD ← sendReq svcD (readdirReq scopeA docsD 999 0 4096)
  let releasedirUnknownD ← sendReq svcD (releasedirReq scopeA docsD 999)
  let casesD :=
    [ checkErr "CP11(d) lookup missing noent" .noent lookupMissingD
    , checkErr "CP11(d) lookup dot inval" .inval lookupDotD
    , checkErr "CP11(d) lookup dotdot inval" .inval lookupDotDotD
    , checkErr "CP11(d) lookup slash inval" .inval lookupSlashD
    , checkErr "CP11(d) lookup empty inval" .inval lookupEmptyD
    , checkErr "CP11(d) lookup under backing notdir" .notdir lookupUnderBackingD
    , checkErr "CP11(d) getattr unknown noent" .noent getattrUnknownD
    , checkErr "CP11(d) open directory isdir" .isdir openDirD
    , checkErr "CP11(d) opendir backing notdir" .notdir opendirBackingD
    , checkErr "CP11(d) read unknown fh badf" .badf readUnknownD
    , checkBool "CP11(d) open for release succeeds" ((openOut? openForReleaseD).isSome) (describeResult openForReleaseD)
    , checkBool "CP11(d) release open handle ok" (isOkEmpty releaseOpenD) (describeResult releaseOpenD)
    , checkErr "CP11(d) read released fh badf" .badf readReleasedD
    , checkBool "CP11(d) release unknown fh ok empty" (isOkEmpty releaseUnknownD) (describeResult releaseUnknownD)
    , checkErr "CP11(d) readdir unknown fh badf" .badf readdirUnknownD
    , checkBool "CP11(d) releasedir unknown fh ok empty" (isOkEmpty releasedirUnknownD) (describeResult releasedirUnknownD) ]

  -- (e) virtual read bounds
  let rootE := base / "e"
  LeanIn.Task.Async.ofIO (ensureDir rootE)
  let fetcherE ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok eightBytes)
  let metaE ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some metaV1))
  let svcE ← newService rootE fetcherE metaE 2
  let _ ← putEntry svcE dirE
  let _ ← putEntry svcE fileE
  let docsE ← lookupNode svcE scopeA 1 "docs"
  let lookupMetaE ← sendReq svcE (lookupReq scopeA docsE ".metadata.json")
  let metaNodeE := nodeIdOrZero lookupMetaE
  let fileNodeE ← lookupNode svcE scopeA docsE "file"
  let openMetaE ← sendReq svcE (openReq scopeA metaNodeE 0)
  let fhMetaE := (openOut? openMetaE).map (fun o => o.fh) |>.getD 0
  let eFull ← sendReq svcE (readReq scopeA metaNodeE fhMetaE 0 4096)
  let eSlice ← sendReq svcE (readReq scopeA metaNodeE fhMetaE 3 4)
  let ePast ← sendReq svcE (readReq scopeA metaNodeE fhMetaE
    (UInt64.ofNat (renderedV1.size + 5)) 10)
  let eZero ← sendReq svcE (readReq scopeA metaNodeE fhMetaE 0 0)
  let eBig ← sendReq svcE (readReq scopeA metaNodeE fhMetaE 0 10000)
  let releaseMetaE ← sendReq svcE (releaseReq scopeA metaNodeE fhMetaE)
  let readReleasedMetaE ← sendReq svcE (readReq scopeA metaNodeE fhMetaE 0 8)
  let openBackingE ← sendReq svcE (openReq scopeA fileNodeE 0)
  let fhBackingE := (openOut? openBackingE).map (fun o => o.fh) |>.getD 0
  let readBackingE ← sendReq svcE (readReq scopeA fileNodeE fhBackingE 0 8)
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let casesE :=
    [ checkBool "CP11(e) metadata open allowed" ((openOut? openMetaE).isSome) (describeResult openMetaE)
    , checkEq "CP11(e) full virtual read" (some renderedV1) (dataOut? eFull)
    , checkEq "CP11(e) interior virtual read" (some (renderedV1.extract 3 7)) (dataOut? eSlice)
    , checkEq "CP11(e) past-end virtual read empty" (some emptyBytes) (dataOut? ePast)
    , checkEq "CP11(e) zero-length virtual read empty" (some emptyBytes) (dataOut? eZero)
    , checkEq "CP11(e) oversized virtual read bounded" (some renderedV1) (dataOut? eBig)
    , checkBool "CP11(e) release metadata handle ok" (isOkEmpty releaseMetaE) (describeResult releaseMetaE)
    , checkErr "CP11(e) read released metadata handle badf" .badf readReleasedMetaE
    , checkBool "CP11(e) backing open allowed" ((openOut? openBackingE).isSome) (describeResult openBackingE)
    , checkErr "CP11(e) backing read returns nosys" .nosys readBackingE ]

  -- (f) typed error mapping and retries
  let rootFA := base / "f_acces"
  LeanIn.Task.Async.ofIO (ensureDir rootFA)
  let fetcherFA ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call idx => do
    if idx == 1 then pure (.error .acces)
    else pure (.ok (filledBytes call.size.toNat 0x71))
  let metaFA ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configFA : Config := { cacheRoot := rootFA, blockingWorkers := 2 }
  let svcFA ← newService rootFA fetcherFA metaFA 2
  let _ ← putEntry svcFA dirE
  let _ ← putEntry svcFA fileE
  let docsFA ← lookupNode svcFA scopeA 1 "docs"
  let fileFA ← lookupNode svcFA scopeA docsFA "file"
  let rFA1 ← sendReq svcFA (openReq scopeA fileFA 0)
  let stFA1 ← LeanIn.Task.Async.ofIO (Service.stats svcFA)
  let pathFA := (cachePath? configFA scopeA ["docs", "file"]).getD ""
  let faAbsent ← LeanIn.Task.Async.ofIO (pathAbsent pathFA)
  let faNoTmp ← LeanIn.Task.Async.ofIO (noTmpUnder rootFA)
  let rFA2 ← sendReq svcFA (openReq scopeA fileFA 0)
  let stFA2 ← LeanIn.Task.Async.ofIO (Service.stats svcFA)
  let faFileOk ← LeanIn.Task.Async.ofIO (fileHasBytes pathFA eightBytes)
  let casesFA :=
    [ checkErr "CP11(f) fetcher acces maps acces" .acces rFA1
    , checkEq "CP11(f) fetcher acces fetchFailures one" (1 : Nat) stFA1.fetchFailures
    , checkEq "CP11(f) fetcher acces fetches one" (1 : Nat) stFA1.fetches
    , checkBool "CP11(f) fetcher acces no file" faAbsent s!"{pathFA}"
    , checkBool "CP11(f) fetcher acces no temp" faNoTmp ""
    , checkBool "CP11(f) retry succeeds with fh 2" (openOutMatches rFA2 2 61) (describeResult rFA2)
    , checkEq "CP11(f) retry fetches twice" (2 : Nat) stFA2.fetches
    , checkEq "CP11(f) retry fetchFailures still one" (1 : Nat) stFA2.fetchFailures
    , checkBool "CP11(f) retry file exact" faFileOk s!"{pathFA}" ]
  let rootFIo := base / "f_io"
  LeanIn.Task.Async.ofIO (ensureDir rootFIo)
  let fetcherFIo ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call idx => do
    if idx == 1 then throw (IO.userError "fetch boom")
    else pure (.ok (filledBytes call.size.toNat 0x72))
  let metaFIo ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configFIo : Config := { cacheRoot := rootFIo, blockingWorkers := 2 }
  let svcFIo ← newService rootFIo fetcherFIo metaFIo 2
  let _ ← putEntry svcFIo dirE
  let _ ← putEntry svcFIo fileE
  let docsFIo ← lookupNode svcFIo scopeA 1 "docs"
  let fileFIo ← lookupNode svcFIo scopeA docsFIo "file"
  let rFIo1 ← sendReq svcFIo (openReq scopeA fileFIo 0)
  let stFIo1 ← LeanIn.Task.Async.ofIO (Service.stats svcFIo)
  let pathFIo := (cachePath? configFIo scopeA ["docs", "file"]).getD ""
  let fioAbsent ← LeanIn.Task.Async.ofIO (pathAbsent pathFIo)
  let fioNoTmp ← LeanIn.Task.Async.ofIO (noTmpUnder rootFIo)
  let rFIo2 ← sendReq svcFIo (openReq scopeA fileFIo 0)
  let stFIo2 ← LeanIn.Task.Async.ofIO (Service.stats svcFIo)
  let casesFIo :=
    [ checkErr "CP11(f) fetcher IO exception maps io" .io rFIo1
    , checkEq "CP11(f) fetcher IO fetchFailures one" (1 : Nat) stFIo1.fetchFailures
    , checkBool "CP11(f) fetcher IO no file" fioAbsent s!"{pathFIo}"
    , checkBool "CP11(f) fetcher IO no temp" fioNoTmp ""
    , checkBool "CP11(f) fetcher IO retry succeeds" ((openOut? rFIo2).isSome) (describeResult rFIo2)
    , checkEq "CP11(f) fetcher IO retry fetches twice" (2 : Nat) stFIo2.fetches
    , checkEq "CP11(f) fetcher IO retry failures still one" (1 : Nat) stFIo2.fetchFailures ]
  let rootFWrong := base / "f_wrong"
  LeanIn.Task.Async.ofIO (ensureDir rootFWrong)
  let fetcherFWrong ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun call idx => do
    if idx == 1 then pure (.ok (filledBytes 7 0x73))
    else pure (.ok (filledBytes call.size.toNat 0x74))
  let metaFWrong ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let configFWrong : Config := { cacheRoot := rootFWrong, blockingWorkers := 2 }
  let svcFWrong ← newService rootFWrong fetcherFWrong metaFWrong 2
  let _ ← putEntry svcFWrong dirE
  let _ ← putEntry svcFWrong fileE
  let docsFWrong ← lookupNode svcFWrong scopeA 1 "docs"
  let fileFWrong ← lookupNode svcFWrong scopeA docsFWrong "file"
  let rFWrong1 ← sendReq svcFWrong (openReq scopeA fileFWrong 0)
  let stFWrong1 ← LeanIn.Task.Async.ofIO (Service.stats svcFWrong)
  let pathFWrong := (cachePath? configFWrong scopeA ["docs", "file"]).getD ""
  let fwAbsent ← LeanIn.Task.Async.ofIO (pathAbsent pathFWrong)
  let fwNoTmp ← LeanIn.Task.Async.ofIO (noTmpUnder rootFWrong)
  let rFWrong2 ← sendReq svcFWrong (openReq scopeA fileFWrong 0)
  let stFWrong2 ← LeanIn.Task.Async.ofIO (Service.stats svcFWrong)
  let casesFWrong :=
    [ checkErr "CP11(f) wrong-size fetch maps io" .io rFWrong1
    , checkEq "CP11(f) wrong-size fetchFailures one" (1 : Nat) stFWrong1.fetchFailures
    , checkBool "CP11(f) wrong-size no file" fwAbsent s!"{pathFWrong}"
    , checkBool "CP11(f) wrong-size no temp" fwNoTmp ""
    , checkBool "CP11(f) wrong-size retry succeeds" ((openOut? rFWrong2).isSome) (describeResult rFWrong2)
    , checkEq "CP11(f) wrong-size retry fetches twice" (2 : Nat) stFWrong2.fetches
    , checkEq "CP11(f) wrong-size retry failures still one" (1 : Nat) stFWrong2.fetchFailures ]
  let rootFMA := base / "f_meta_acces"
  LeanIn.Task.Async.ofIO (ensureDir rootFMA)
  let fetcherFMA ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok eightBytes)
  let metaFMA ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ idx => do
    if idx == 1 then pure (.error .acces)
    else pure (.ok (some metaV1))
  let configFMA : Config := { cacheRoot := rootFMA, blockingWorkers := 2 }
  let svcFMA ← newService rootFMA fetcherFMA metaFMA 2
  let _ ← putEntry svcFMA dirE
  let _ ← putEntry svcFMA fileE
  let docsFMA ← lookupNode svcFMA scopeA 1 "docs"
  let rFMA1 ← sendReq svcFMA (lookupReq scopeA docsFMA ".metadata.json")
  let stFMA1 ← LeanIn.Task.Async.ofIO (Service.stats svcFMA)
  let pathFMA := (cachePath? configFMA scopeA ["docs", ".metadata.json"]).getD ""
  let fmaAbsent ← LeanIn.Task.Async.ofIO (pathAbsent pathFMA)
  let rFMA2 ← sendReq svcFMA (lookupReq scopeA docsFMA ".metadata.json")
  let stFMA2 ← LeanIn.Task.Async.ofIO (Service.stats svcFMA)
  let fmaFileOk ← LeanIn.Task.Async.ofIO (fileHasBytes pathFMA renderedV1)
  let casesFMA :=
    [ checkErr "CP11(f) metadata acces maps acces" .acces rFMA1
    , checkEq "CP11(f) metadata acces load one" (1 : Nat) stFMA1.metadataLoads
    , checkEq "CP11(f) metadata acces persist zero" (0 : Nat) stFMA1.metadataPersists
    , checkBool "CP11(f) metadata acces no file" fmaAbsent s!"{pathFMA}"
    , checkBool "CP11(f) metadata retry succeeds" ((entryNodeId? rFMA2).isSome) (describeResult rFMA2)
    , checkEq "CP11(f) metadata retry load two" (2 : Nat) stFMA2.metadataLoads
    , checkEq "CP11(f) metadata retry persist one" (1 : Nat) stFMA2.metadataPersists
    , checkBool "CP11(f) metadata retry file rendered" fmaFileOk s!"{pathFMA}" ]
  let rootFMI := base / "f_meta_io"
  LeanIn.Task.Async.ofIO (ensureDir rootFMI)
  let fetcherFMI ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok eightBytes)
  let metaFMI ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ idx => do
    if idx == 1 then throw (IO.userError "meta boom")
    else pure (.ok (some metaV1))
  let configFMI : Config := { cacheRoot := rootFMI, blockingWorkers := 2 }
  let svcFMI ← newService rootFMI fetcherFMI metaFMI 2
  let _ ← putEntry svcFMI dirE
  let _ ← putEntry svcFMI fileE
  let docsFMI ← lookupNode svcFMI scopeA 1 "docs"
  let rFMI1 ← sendReq svcFMI (lookupReq scopeA docsFMI ".metadata.json")
  let stFMI1 ← LeanIn.Task.Async.ofIO (Service.stats svcFMI)
  let pathFMI := (cachePath? configFMI scopeA ["docs", ".metadata.json"]).getD ""
  let fmiAbsent ← LeanIn.Task.Async.ofIO (pathAbsent pathFMI)
  let rFMI2 ← sendReq svcFMI (lookupReq scopeA docsFMI ".metadata.json")
  let stFMI2 ← LeanIn.Task.Async.ofIO (Service.stats svcFMI)
  let casesFMI :=
    [ checkErr "CP11(f) metadata IO exception maps io" .io rFMI1
    , checkEq "CP11(f) metadata IO load one" (1 : Nat) stFMI1.metadataLoads
    , checkBool "CP11(f) metadata IO no file" fmiAbsent s!"{pathFMI}"
    , checkBool "CP11(f) metadata IO retry succeeds" ((entryNodeId? rFMI2).isSome) (describeResult rFMI2)
    , checkEq "CP11(f) metadata IO retry persist one" (1 : Nat) stFMI2.metadataPersists ]
  let rootFP := base / "f_policy"
  LeanIn.Task.Async.ofIO (ensureDir rootFP)
  let fetcherFP ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok eightBytes)
  let metaFP ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let svcFP ← newService rootFP fetcherFP metaFP 2
  let _ ← putEntry svcFP dirE
  let _ ← putEntry svcFP fileE
  let docsFP ← lookupNode svcFP scopeA 1 "docs"
  let fileFP ← lookupNode svcFP scopeA docsFP "file"
  let polNoent ← putPolicyCall svcFP ["docs", "file"] (.deny .noent)
  let rFP1 ← sendReq svcFP (openReq scopeA fileFP 0)
  let polPerm ← putPolicyCall svcFP ["docs", "file"] (.deny .perm)
  let rFP2 ← sendReq svcFP (openReq scopeA fileFP 0)
  let callsFP1 ← LeanIn.Task.Async.ofIO fetcherFP.callList
  let polAllow ← putPolicyCall svcFP ["docs", "file"] (.allow)
  let rFP3 ← sendReq svcFP (openReq scopeA fileFP 0)
  let stFP ← LeanIn.Task.Async.ofIO (Service.stats svcFP)
  let casesFP :=
    [ checkOkUnit "CP11(f) deny noent policy ok" polNoent
    , checkErr "CP11(f) policy deny noent returns noent" .noent rFP1
    , checkOkUnit "CP11(f) deny perm policy ok" polPerm
    , checkErr "CP11(f) policy deny perm returns perm" .perm rFP2
    , checkEq "CP11(f) denied opens trigger no fetch" (0 : Nat) callsFP1.length
    , checkOkUnit "CP11(f) allow policy ok" polAllow
    , checkBool "CP11(f) allow open gets fh 1" (openOutMatches rFP3 1 61) (describeResult rFP3)
    , checkEq "CP11(f) allow retry fetches once" (1 : Nat) stFP.fetches ]

  -- (g) unknown/unsupported bodies
  let rootG := base / "g"
  LeanIn.Task.Async.ofIO (ensureDir rootG)
  let fetcherG ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok eightBytes)
  let metaG ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some metaV1))
  let svcG ← newService rootG fetcherG metaG 2
  let _ ← putEntry svcG dirE
  let gUnknown ← sendReq svcG (req scopeA 1 (.unknown 99))
  let gInit ← sendReq svcG (req scopeA 1
    (.init { major := 7, minor := 45, maxReadahead := 131072, flags := 0, flags2 := 0 }))
  let gForget ← sendReq svcG (req scopeA 1 (.forget { nlookup := 1 }))
  let gBatch ← sendReq svcG (req scopeA 1
    (.batchForget { count := 0, dummy := 0 } []))
  let gInterrupt ← sendReq svcG (req scopeA 1 (.interrupt { unique := 1 }))
  let gDestroy ← sendReq svcG (req scopeA 1 .destroy)
  let stG ← LeanIn.Task.Async.ofIO (Service.stats svcG)
  let callsGF ← LeanIn.Task.Async.ofIO fetcherG.callList
  let callsGM ← LeanIn.Task.Async.ofIO metaG.callList
  let filesG ← LeanIn.Task.Async.ofIO (fileSet rootG)
  let casesG :=
    [ checkErr "CP11(g) unknown body inval" .inval gUnknown
    , checkErr "CP11(g) init body inval" .inval gInit
    , checkErr "CP11(g) forget body inval" .inval gForget
    , checkErr "CP11(g) batchForget body inval" .inval gBatch
    , checkErr "CP11(g) interrupt body inval" .inval gInterrupt
    , checkErr "CP11(g) destroy body inval" .inval gDestroy
    , checkEq "CP11(g) no fetcher work" (0 : Nat) callsGF.length
    , checkEq "CP11(g) no metadata work" (0 : Nat) callsGM.length
    , checkEq "CP11(g) no file work" ([] : List String) filesG
    , checkEq "CP11(g) zero fetches" (0 : Nat) stG.fetches
    , checkEq "CP11(g) zero metadata loads" (0 : Nat) stG.metadataLoads ]
  pure (casesA1 ++ casesA2 ++ casesB ++ casesC ++ casesD ++ casesE ++
    casesFA ++ casesFIo ++ casesFWrong ++ casesFMA ++ casesFMI ++ casesFP ++ casesG)

private def cp11Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp11Cases root
  pure { name := "CP11", cases := cases }

-- CP12 -------------------------------------------------------------------------------------

private def cp12Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let envRoot? ← LeanIn.Task.Async.ofIO (IO.getEnv "CACHED_PROJECTION_CACHE_ROOT")
  let rootString := root.toString
  let envMatches := match envRoot? with
    | some s => s == rootString
    | none => false
  let absoluteExisting :=
    !rootString.isEmpty && strStartsWith rootString "/" && (← LeanIn.Task.Async.ofIO (isDirectory root))
  let sub := root / "CP12"
  LeanIn.Task.Async.ofIO (ensureDir sub)
  let config : Config := { cacheRoot := sub, blockingWorkers := 1 }
  let cfgPaths :=
    Config.valid config &&
      strStartsWith (Config.usersDir config).toString (rootString ++ "/") &&
      strStartsWith (scopeDir config scopeA).toString (rootString ++ "/") &&
      (match cachePath? config scopeA ["a", "b"] with
        | some p => strStartsWith p.toString (rootString ++ "/")
        | none => false)
  let noTmpAll ← LeanIn.Task.Async.ofIO (noTmpUnder root)
  let subDirExists ← LeanIn.Task.Async.ofIO (isDirectory sub)
  let cases :=
    [ checkBool "CP12 cache root env is absolute existing directory"
        (envMatches && absoluteExisting) s!"env={envRoot?}, root={rootString}"
    , checkBool "CP12 scenario subdirectory created under root" subDirExists s!"{sub}"
    , checkBool "CP12 cache path layout remains under cache root" cfgPaths ""
    , checkBool "CP12 no temp files remain under cache root" noTmpAll "" ]
  pure cases

private def cp12Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp12Cases root
  pure { name := "CP12", cases := cases }
private def cp1Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← LeanIn.Task.Async.ofIO (cp1Cases root)
  pure { name := "CP1", cases := cases }

-- CP13 -------------------------------------------------------------------------------------

private def mountedHandlerShape (bridge : Bridge) :
    Fuse.Request → IO (Except Fuse.Errno Fuse.Reply) :=
  Bridge.handle bridge

private structure Cp13Side where
  steps : List (String × Except Fuse.Errno Fuse.Reply)
  dirNode : UInt64
  fileNode : UInt64
  metaNode : UInt64
  backingFh : UInt64
  metaFh : UInt64
  dirFh : UInt64
  stats : Stats
  fetchCalls : List FetchCall
  metaCalls : List MetaCall
  filesBeforePolicy : List String
  filesAfterPolicy : List String
  backingBytesOk : Bool
  metaBytesOk : Bool
  noTmp : Bool

private def cp13RunSide (rootDir : System.FilePath) (config : Config)
    (svc : Service) (fetcher : FakeFetcher) (metaSrc : FakeMetadataSource)
    (send : Fuse.Request → LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply))
    (metaBytes : ByteArray) : LeanIn.Task.Async Cp13Side := do
  let backingPath := (cachePath? config scopeA ["dir", "file"]).getD ""
  let metaPath := (cachePath? config scopeA ["dir", ".metadata.json"]).getD ""
  let rDir ← send (lookupReq scopeA 1 "dir")
  let dirNode := nodeIdOrZero rDir
  let rFile ← send (lookupReq scopeA dirNode "file")
  let fileNode := nodeIdOrZero rFile
  let rOpenDir ← send (openReq scopeA dirNode 0)
  let rOpenFile ← send (openReq scopeA fileNode 0)
  let backingFh := (openOut? rOpenFile).map (fun o => o.fh) |>.getD 0
  let rGetattrFile ← send (getattrReq scopeA fileNode)
  let rReadBacking ← send (readReq scopeA fileNode backingFh 0 5)
  let rReleaseBacking ← send (releaseReq scopeA fileNode backingFh)
  let rMetaLookup ← send (lookupReq scopeA dirNode ".metadata.json")
  let metaNode := nodeIdOrZero rMetaLookup
  let rMetaGetattr ← send (getattrReq scopeA metaNode)
  let rMetaOpen ← send (openReq scopeA metaNode 0)
  let metaFh := (openOut? rMetaOpen).map (fun o => o.fh) |>.getD 0
  let rMetaRead ← send (readReq scopeA metaNode metaFh 0 4096)
  let rMetaRelease ← send (releaseReq scopeA metaNode metaFh)
  let rWriteFile ← send (openReq scopeA fileNode 1)
  let rWriteMeta ← send (openReq scopeA metaNode 0x201)
  let rDot ← send (lookupReq scopeA dirNode ".")
  let rDotDot ← send (lookupReq scopeA dirNode "..")
  let rSlash ← send (lookupReq scopeA dirNode "a/b")
  let rMissing ← send (lookupReq scopeA dirNode "missing")
  let rAccessRead ← send (accessReq scopeA fileNode 4)
  let rAccessWrite ← send (accessReq scopeA fileNode 2)
  let rStatfs ← send (statfsReq scopeA 1)
  let rOpendir ← send (opendirReq scopeA dirNode 0)
  let dirFh := (openOut? rOpendir).map (fun o => o.fh) |>.getD 0
  let rReaddir ← send (readdirReq scopeA dirNode dirFh 0 4096)
  let rReleasedir ← send (releasedirReq scopeA dirNode dirFh)
  let rReleaseUnknown ← send (releaseReq scopeA fileNode 999)
  let rGetattrUnknown ← send (getattrReq scopeA 99999)
  let filesBefore ← LeanIn.Task.Async.ofIO (fileSet rootDir)
  let backingBytesOk ← LeanIn.Task.Async.ofIO (fileHasBytes backingPath (filledBytes 5 0x61))
  let metaBytesOk ← LeanIn.Task.Async.ofIO (fileHasBytes metaPath metaBytes)
  let _ ← putPolicyCall svc ["dir", "file"] (.deny .perm)
  let rDenied ← send (openReq scopeA fileNode 0)
  let stats ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let fetchCalls ← LeanIn.Task.Async.ofIO fetcher.callList
  let metaCalls ← LeanIn.Task.Async.ofIO metaSrc.callList
  let filesAfter ← LeanIn.Task.Async.ofIO (fileSet rootDir)
  let noTmp ← LeanIn.Task.Async.ofIO (noTmpUnder rootDir)
  pure
    { steps :=
        [ ("lookup dir", rDir), ("lookup file", rFile), ("open dir", rOpenDir)
        , ("open file", rOpenFile), ("getattr file", rGetattrFile)
        , ("read backing", rReadBacking), ("release backing", rReleaseBacking)
        , ("lookup metadata", rMetaLookup), ("getattr metadata", rMetaGetattr)
        , ("open metadata", rMetaOpen), ("read metadata", rMetaRead)
        , ("release metadata", rMetaRelease), ("write-intent file open", rWriteFile)
        , ("write-intent metadata open", rWriteMeta), ("lookup dot", rDot)
        , ("lookup dotdot", rDotDot), ("lookup slash", rSlash)
        , ("lookup missing", rMissing), ("access read", rAccessRead)
        , ("access write", rAccessWrite), ("statfs", rStatfs), ("opendir", rOpendir)
        , ("readdir", rReaddir), ("releasedir", rReleasedir)
        , ("release unknown", rReleaseUnknown), ("getattr unknown", rGetattrUnknown)
        , ("denied open", rDenied) ]
      dirNode := dirNode, fileNode := fileNode, metaNode := metaNode
      backingFh := backingFh, metaFh := metaFh, dirFh := dirFh
      stats := stats, fetchCalls := fetchCalls, metaCalls := metaCalls
      filesBeforePolicy := filesBefore, filesAfterPolicy := filesAfter
      backingBytesOk := backingBytesOk, metaBytesOk := metaBytesOk, noTmp := noTmp }

private def cp13Step? (side : Cp13Side) (label : String) :
    Option (Except Fuse.Errno Fuse.Reply) :=
  (side.steps.find? (fun p => p.1 == label)).map (fun p => p.2)

private def cp13CheckBoth (checkLabel stepLabel : String) (a b : Cp13Side)
    (pred : Except Fuse.Errno Fuse.Reply → Bool) : CheckCase :=
  match cp13Step? a stepLabel, cp13Step? b stepLabel with
  | some ra, some rb =>
    checkBool checkLabel (pred ra && pred rb)
      s!"bridge={describeResult ra}, direct={describeResult rb}"
  | _, _ => failCase checkLabel s!"step missing: {stepLabel}"

private def cp13ParityCases (a b : List (String × Except Fuse.Errno Fuse.Reply)) :
    List CheckCase :=
  let countCase := checkEq "CP13 parity step count" a.length b.length
  let pairCases := (a.zip b).map (fun pair =>
    checkBool s!"CP13 parity {pair.1.1}"
      (pair.1.1 == pair.2.1 && resultEq pair.1.2 pair.2.2)
      s!"bridge {pair.1.1}={describeResult pair.1.2}, direct {pair.2.1}={describeResult pair.2.2}")
  countCase :: pairCases

private def cp13Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let base := root / "CP13"
  let rootBridge := base / "bridge"
  let rootDirect := base / "direct"
  LeanIn.Task.Async.ofIO (ensureDir rootBridge)
  LeanIn.Task.Async.ofIO (ensureDir rootDirect)
  let bytes5 := filledBytes 5 0x61
  let meta1 : Provider.Metadata := { version := 1, entries := [("k", "v")] }
  let rendered := Provider.Metadata.renderJson meta1
  let configBridge : Config := { cacheRoot := rootBridge, blockingWorkers := 2 }
  let configDirect : Config := { cacheRoot := rootDirect, blockingWorkers := 2 }
  let fetcherBridge ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok bytes5)
  let metaBridge ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some meta1))
  let fetcherDirect ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok bytes5)
  let metaDirect ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some meta1))
  let svcBridge ← newService rootBridge fetcherBridge metaBridge 2
  let _ ← putEntry svcBridge (dirEntry ["dir"] 0x1ed 0 0)
  let _ ← putEntry svcBridge (backingEntry ["dir", "file"] 7 5 0x124 1000 1000)
  let svcDirect ← newService rootDirect fetcherDirect metaDirect 2
  let _ ← putEntry svcDirect (dirEntry ["dir"] 0x1ed 0 0)
  let _ ← putEntry svcDirect (backingEntry ["dir", "file"] 7 5 0x124 1000 1000)
  let bridgeB ← LeanIn.Task.Async.ofIO (Bridge.new svcBridge 2)
  let bridgeD ← LeanIn.Task.Async.ofIO (Bridge.new svcDirect 2)
  let sendBridge : Fuse.Request → LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) :=
    fun request => LeanIn.Task.Async.ofIO (mountedHandlerShape bridgeB request)
  let sendDirect : Fuse.Request → LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) :=
    fun request => Service.handleRequestAsync svcDirect request
  let bridgeSide ← cp13RunSide rootBridge configBridge svcBridge fetcherBridge metaBridge
    sendBridge rendered
  let directSide ← cp13RunSide rootDirect configDirect svcDirect fetcherDirect metaDirect
    sendDirect rendered
  let shapeEquiv ← LeanIn.Task.Async.ofIO do
    let r1 ← Bridge.handle bridgeB (lookupReq scopeA 1 "dir")
    let r2 ← mountedHandlerShape bridgeB (lookupReq scopeA 1 "dir")
    pure (resultEq r1 r2)
  let closeOk ← LeanIn.Task.Async.ofIO <| (try
      Bridge.close bridgeB
      Bridge.close bridgeB
      Bridge.close bridgeD
      Bridge.close bridgeD
      Service.close svcBridge
      Service.close svcBridge
      Service.close svcDirect
      Service.close svcDirect
      pure true
    catch _ => pure false)
  let call5 : FetchCall := { scope := scopeA, path := ["dir", "file"], size := 5 }
  let metaCall : MetaCall := { scope := scopeA, dir := ["dir"] }
  let metaCallsExpected := [metaCall, metaCall, metaCall]
  let expectedStats : Stats :=
    { fetches := 1, cacheHits := 0, fetchFailures := 0
      metadataLoads := 3, metadataPersists := 1, readOnlyRefusals := 2 }
  let backingPathB := (cachePath? configBridge scopeA ["dir", "file"]).getD ""
  let metaPathB := (cachePath? configBridge scopeA ["dir", ".metadata.json"]).getD ""
  let backingPathD := (cachePath? configDirect scopeA ["dir", "file"]).getD ""
  let metaPathD := (cachePath? configDirect scopeA ["dir", ".metadata.json"]).getD ""
  let expectedBeforeB := sortStrings [backingPathB.toString, metaPathB.toString]
  let expectedBeforeD := sortStrings [backingPathD.toString, metaPathD.toString]
  let expectedAfterB := [metaPathB.toString]
  let expectedAfterD := [metaPathD.toString]
  let cases :=
    [ checkBool "CP13 mountedHandlerShape equals Bridge.handle" shapeEquiv
        "shape and direct handle replies differ"
    , checkBool "CP13 lookup dir/file/metadata node ids identical"
        (bridgeSide.dirNode != 0 && bridgeSide.dirNode == directSide.dirNode &&
          bridgeSide.fileNode != 0 && bridgeSide.fileNode == directSide.fileNode &&
          bridgeSide.metaNode != 0 && bridgeSide.metaNode == directSide.metaNode)
        s!"bridge=({bridgeSide.dirNode},{bridgeSide.fileNode},{bridgeSide.metaNode}) direct=({directSide.dirNode},{directSide.fileNode},{directSide.metaNode})"
    , cp13CheckBoth "CP13 open dir returns isdir" "open dir" bridgeSide directSide
        (fun r => isErrResult r .isdir)
    , cp13CheckBoth "CP13 allowed open backing fh 1 backingId 7" "open file"
        bridgeSide directSide (fun r => openOutMatches r 1 7)
    , cp13CheckBoth "CP13 backing read returns nosys" "read backing"
        bridgeSide directSide (fun r => isErrResult r .nosys)
    , cp13CheckBoth "CP13 backing release ok empty" "release backing"
        bridgeSide directSide isOkEmpty
    , cp13CheckBoth "CP13 metadata lookup returns entry" "lookup metadata"
        bridgeSide directSide (fun r => (entryOut? r).isSome)
    , cp13CheckBoth "CP13 metadata getattr returns attr" "getattr metadata"
        bridgeSide directSide (fun r => (attrOut? r).isSome)
    , cp13CheckBoth "CP13 metadata open backingId 0" "open metadata"
        bridgeSide directSide (fun r => match openOut? r with
          | some o => o.openFlags == 0 && o.backingId == 0
          | none => false)
    , checkEq "CP13 bridge metadata read bytes" (some rendered)
        ((cp13Step? bridgeSide "read metadata").bind dataOut?)
    , checkEq "CP13 direct metadata read bytes" (some rendered)
        ((cp13Step? directSide "read metadata").bind dataOut?)
    , cp13CheckBoth "CP13 metadata release ok empty" "release metadata"
        bridgeSide directSide isOkEmpty
    , cp13CheckBoth "CP13 write-intent file open returns rofs" "write-intent file open"
        bridgeSide directSide (fun r => isErrResult r .rofs)
    , cp13CheckBoth "CP13 write-intent metadata open returns rofs"
        "write-intent metadata open" bridgeSide directSide
        (fun r => isErrResult r .rofs)
    , cp13CheckBoth "CP13 lookup dot returns inval" "lookup dot"
        bridgeSide directSide (fun r => isErrResult r .inval)
    , cp13CheckBoth "CP13 lookup dotdot returns inval" "lookup dotdot"
        bridgeSide directSide (fun r => isErrResult r .inval)
    , cp13CheckBoth "CP13 lookup slash returns inval" "lookup slash"
        bridgeSide directSide (fun r => isErrResult r .inval)
    , cp13CheckBoth "CP13 lookup missing returns noent" "lookup missing"
        bridgeSide directSide (fun r => isErrResult r .noent)
    , cp13CheckBoth "CP13 access read ok empty" "access read"
        bridgeSide directSide isOkEmpty
    , cp13CheckBoth "CP13 access write returns rofs" "access write"
        bridgeSide directSide (fun r => isErrResult r .rofs)
    , cp13CheckBoth "CP13 statfs returns statfs" "statfs"
        bridgeSide directSide (fun r => match r with
          | .ok (.statfs _) => true
          | _ => false)
    , cp13CheckBoth "CP13 opendir returns open" "opendir"
        bridgeSide directSide (fun r => (openOut? r).isSome)
    , cp13CheckBoth "CP13 readdir includes metadata dirent type 8" "readdir"
        bridgeSide directSide (fun r => match dirOut? r with
          | some entries =>
            match findDirent ".metadata.json" entries with
            | some d => d.direntType == 8
            | none => false
          | none => false)
    , cp13CheckBoth "CP13 releasedir ok empty" "releasedir"
        bridgeSide directSide isOkEmpty
    , cp13CheckBoth "CP13 release unknown handle ok empty" "release unknown"
        bridgeSide directSide isOkEmpty
    , cp13CheckBoth "CP13 getattr unknown nodeid returns noent" "getattr unknown"
        bridgeSide directSide (fun r => isErrResult r .noent)
    , cp13CheckBoth "CP13 denied open returns perm" "denied open"
        bridgeSide directSide (fun r => isErrResult r .perm)
    , checkEq "CP13 bridge final stats" expectedStats bridgeSide.stats
    , checkEq "CP13 direct final stats" expectedStats directSide.stats
    , checkEq "CP13 final stats parity" bridgeSide.stats directSide.stats
    , checkEq "CP13 bridge fetcher ledger" [call5] bridgeSide.fetchCalls
    , checkEq "CP13 direct fetcher ledger" [call5] directSide.fetchCalls
    , checkEq "CP13 bridge metadata ledger" metaCallsExpected bridgeSide.metaCalls
    , checkEq "CP13 direct metadata ledger" metaCallsExpected directSide.metaCalls
    , checkBool "CP13 bridge backing bytes exact" bridgeSide.backingBytesOk s!"{backingPathB}"
    , checkBool "CP13 direct backing bytes exact" directSide.backingBytesOk s!"{backingPathD}"
    , checkBool "CP13 bridge metadata bytes exact" bridgeSide.metaBytesOk s!"{metaPathB}"
    , checkBool "CP13 direct metadata bytes exact" directSide.metaBytesOk s!"{metaPathD}"
    , checkEq "CP13 bridge files before policy" expectedBeforeB bridgeSide.filesBeforePolicy
    , checkEq "CP13 direct files before policy" expectedBeforeD directSide.filesBeforePolicy
    , checkEq "CP13 bridge files after policy" expectedAfterB bridgeSide.filesAfterPolicy
    , checkEq "CP13 direct files after policy" expectedAfterD directSide.filesAfterPolicy
    , checkBool "CP13 bridge no temp files" bridgeSide.noTmp ""
    , checkBool "CP13 direct no temp files" directSide.noTmp ""
    , checkBool "CP13 close calls succeed" closeOk "Bridge.close or Service.close threw" ]
  pure (cp13ParityCases bridgeSide.steps directSide.steps ++ cases)

private def cp13Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp13Cases root
  pure { name := "CP13", cases := cases }

-- CP14 -------------------------------------------------------------------------------------

private def zeroStats : Stats :=
  { fetches := 0, cacheHits := 0, fetchFailures := 0
    metadataLoads := 0, metadataPersists := 0, readOnlyRefusals := 0 }

private structure Cp14Env where
  config : Config
  fetcher : FakeFetcher
  metaSrc : FakeMetadataSource
  svc : Service

private def cp14Setup (subroot : System.FilePath) : LeanIn.Task.Async Cp14Env := do
  LeanIn.Task.Async.ofIO (ensureDir subroot)
  let bytes4 := filledBytes 4 0x62
  let meta1 : Provider.Metadata := { version := 1, entries := [("k", "v")] }
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok bytes4)
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some meta1))
  let svc ← newService subroot fetcher metaSrc 2
  let _ ← putEntry svc (dirEntry ["dir"] 0x1ed 0 0)
  let _ ← putEntry svc (backingEntry ["dir", "file"] 8 4 0x124 0 0)
  pure
    { config := { cacheRoot := subroot, blockingWorkers := 2 }
      fetcher := fetcher, metaSrc := metaSrc, svc := svc }

private def cp14CrossCases (sub : System.FilePath) :
    LeanIn.Task.Async (List CheckCase) := do
  LeanIn.Task.Async.ofIO (ensureDir sub)
  let bytes4 := filledBytes 4 0x62
  let meta1 : Provider.Metadata := { version := 1, entries := [("k", "v")] }
  let rendered := Provider.Metadata.renderJson meta1
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok bytes4)
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ =>
    pure (.ok (some meta1))
  let e2 ← LeanIn.Task.Async.ofIO (LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2)
  let setupAction : LeanIn.Task.Async Service := do
    let s ← newService sub fetcher metaSrc 2
    let _ ← putEntry s (dirEntry ["dir"] 0x1ed 0 0)
    let _ ← putEntry s (backingEntry ["dir", "file"] 8 4 0x124 0 0)
    pure s
  let svc? ← LeanIn.Task.Async.ofIO <| (try
      let (_, s) ← LeanIn.Runtime.runCarriersWait e2 2 setupAction
      pure (some s)
    catch _ => pure (none : Option Service))
  match svc? with
  | none => pure [failCase "CP14(e) cross-executor setup" "runCarriersWait threw"]
  | some svc => do
    let bridge ← LeanIn.Task.Async.ofIO (Bridge.new svc 2)
    let rDir ← LeanIn.Task.Async.ofIO (Bridge.handle bridge (lookupReq scopeA 1 "dir"))
    let dirNode := nodeIdOrZero rDir
    let rFile ← LeanIn.Task.Async.ofIO (Bridge.handle bridge (lookupReq scopeA dirNode "file"))
    let fileNode := nodeIdOrZero rFile
    let rOpenFile ← LeanIn.Task.Async.ofIO (Bridge.handle bridge (openReq scopeA fileNode 0))
    let backingFh := (openOut? rOpenFile).map (fun o => o.fh) |>.getD 0
    let rMetaLookup ← LeanIn.Task.Async.ofIO
      (Bridge.handle bridge (lookupReq scopeA dirNode ".metadata.json"))
    let metaNode := nodeIdOrZero rMetaLookup
    let rMetaGetattr ← LeanIn.Task.Async.ofIO
      (Bridge.handle bridge (getattrReq scopeA metaNode))
    let rMetaOpen ← LeanIn.Task.Async.ofIO
      (Bridge.handle bridge (openReq scopeA metaNode 0))
    let metaFh := (openOut? rMetaOpen).map (fun o => o.fh) |>.getD 0
    let rMetaRead ← LeanIn.Task.Async.ofIO
      (Bridge.handle bridge (readReq scopeA metaNode metaFh 0 4096))
    let rReleaseMeta ← LeanIn.Task.Async.ofIO
      (Bridge.handle bridge (releaseReq scopeA metaNode metaFh))
    let rReleaseBacking ← LeanIn.Task.Async.ofIO
      (Bridge.handle bridge (releaseReq scopeA fileNode backingFh))
    let closeBridgeOk ← LeanIn.Task.Async.ofIO <| (try
        Bridge.close bridge
        Bridge.close bridge
        pure true
      catch _ => pure false)
    let statsBeforeDirect ← LeanIn.Task.Async.ofIO (Service.stats svc)
    let directOpen ← sendReq svc (openReq scopeA fileNode 0)
    let statsAfterDirect ← LeanIn.Task.Async.ofIO (Service.stats svc)
    let fetchCalls ← LeanIn.Task.Async.ofIO fetcher.callList
    let metaCalls ← LeanIn.Task.Async.ofIO metaSrc.callList
    let config : Config := { cacheRoot := sub, blockingWorkers := 2 }
    let backingPath := (cachePath? config scopeA ["dir", "file"]).getD ""
    let metaPath := (cachePath? config scopeA ["dir", ".metadata.json"]).getD ""
    let backingBytesOk ← LeanIn.Task.Async.ofIO (fileHasBytes backingPath bytes4)
    let metaBytesOk ← LeanIn.Task.Async.ofIO (fileHasBytes metaPath rendered)
    let files ← LeanIn.Task.Async.ofIO (fileSet sub)
    let noTmp ← LeanIn.Task.Async.ofIO (noTmpUnder sub)
    let closeServiceOk ← LeanIn.Task.Async.ofIO <| (try
        Service.close svc
        Service.close svc
        pure true
      catch _ => pure false)
    let expectedBeforeDirect : Stats :=
      { fetches := 1, cacheHits := 0, fetchFailures := 0
        metadataLoads := 3, metadataPersists := 1, readOnlyRefusals := 0 }
    let expectedAfterDirect : Stats :=
      { fetches := 1, cacheHits := 1, fetchFailures := 0
        metadataLoads := 3, metadataPersists := 1, readOnlyRefusals := 0 }
    let callE : FetchCall := { scope := scopeA, path := ["dir", "file"], size := 4 }
    let metaCall : MetaCall := { scope := scopeA, dir := ["dir"] }
    let expectedFiles := sortStrings [backingPath.toString, metaPath.toString]
    pure
      [ checkBool "CP14(e) lookup dir/file entries"
          ((entryOut? rDir).isSome && (entryOut? rFile).isSome)
          s!"dir={describeResult rDir}, file={describeResult rFile}"
      , checkBool "CP14(e) bridge open backing fh 1 backingId 8"
          (openOutMatches rOpenFile 1 8) (describeResult rOpenFile)
      , checkEq "CP14(e) stats before direct open" expectedBeforeDirect statsBeforeDirect
      , checkBool "CP14(e) metadata lookup returns entry"
          ((entryOut? rMetaLookup).isSome) (describeResult rMetaLookup)
      , checkBool "CP14(e) metadata getattr returns attr"
          ((attrOut? rMetaGetattr).isSome) (describeResult rMetaGetattr)
      , checkBool "CP14(e) metadata open fh 2 backingId 0"
          (match openOut? rMetaOpen with
            | some o => o.fh == 2 && o.openFlags == 0 && o.backingId == 0
            | none => false)
          (describeResult rMetaOpen)
      , checkEq "CP14(e) metadata read exact rendered bytes" (some rendered)
          (dataOut? rMetaRead)
      , checkBool "CP14(e) metadata release ok empty" (isOkEmpty rReleaseMeta)
          (describeResult rReleaseMeta)
      , checkBool "CP14(e) backing release ok empty" (isOkEmpty rReleaseBacking)
          (describeResult rReleaseBacking)
      , checkBool "CP14(e) bridge close twice succeeds" closeBridgeOk "Bridge.close threw"
      , checkBool "CP14(e) direct open fh 3 backingId 8"
          (openOutMatches directOpen 3 8) (describeResult directOpen)
      , checkEq "CP14(e) stats after direct open" expectedAfterDirect statsAfterDirect
      , checkEq "CP14(e) fetcher ledger exact" [callE] fetchCalls
      , checkEq "CP14(e) metadata ledger exact" [metaCall, metaCall, metaCall] metaCalls
      , checkBool "CP14(e) backing file exact bytes" backingBytesOk s!"{backingPath}"
      , checkBool "CP14(e) metadata file exact bytes" metaBytesOk s!"{metaPath}"
      , checkEq "CP14(e) file set under subroot" expectedFiles files
      , checkBool "CP14(e) no temp file" noTmp ""
      , checkBool "CP14(e) service close twice succeeds" closeServiceOk "Service.close threw" ]

private def cp14Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let base := root / "CP14"

  -- (a) zero-worker validation
  let envA ← cp14Setup (base / "validate")
  let expectedMsg :=
    "CachedProjection: invalid configuration: bridge workers must be positive (got 0)"
  let validationProblem? ← LeanIn.Task.Async.ofIO <| (try
      let _ ← Bridge.new envA.svc 0
      pure (some "Bridge.new service 0 unexpectedly succeeded")
    catch e =>
      match e with
      | .userError m =>
        pure (if m == expectedMsg then none else some s!"wrong userError: {m}")
      | _ => pure (some s!"wrong error kind: {toString e}"))
  let statsA ← LeanIn.Task.Async.ofIO (Service.stats envA.svc)
  let fetchCallsA ← LeanIn.Task.Async.ofIO envA.fetcher.callList
  let metaCallsA ← LeanIn.Task.Async.ofIO envA.metaSrc.callList
  let filesA ← LeanIn.Task.Async.ofIO (fileSet (base / "validate"))
  let bridgeA ← LeanIn.Task.Async.ofIO (Bridge.new envA.svc 2)
  let lookupA ← LeanIn.Task.Async.ofIO (Bridge.handle bridgeA (lookupReq scopeA 1 "dir"))
  let closeA ← LeanIn.Task.Async.ofIO <| (try
      Bridge.close bridgeA
      Bridge.close bridgeA
      Service.close envA.svc
      Service.close envA.svc
      pure true
    catch _ => pure false)
  let casesA :=
    [ checkBool "CP14(a) zero workers rejected with exact userError"
        validationProblem?.isNone (validationProblem?.getD "")
    , checkEq "CP14(a) stats zero after rejected Bridge.new" zeroStats statsA
    , checkEq "CP14(a) no fetcher calls" (0 : Nat) fetchCallsA.length
    , checkEq "CP14(a) no metadata calls" (0 : Nat) metaCallsA.length
    , checkEq "CP14(a) no files created" ([] : List String) filesA
    , checkBool "CP14(a) service usable after validation"
        ((entryOut? lookupA).isSome) (describeResult lookupA)
    , checkBool "CP14(a) bridge and service close twice succeed" closeA
        "close threw" ]

  -- (b) idempotent close and post-close gate
  let subB := base / "close"
  let envB ← cp14Setup subB
  let bridgeB ← LeanIn.Task.Async.ofIO (Bridge.new envB.svc 2)
  let rDirB ← LeanIn.Task.Async.ofIO (Bridge.handle bridgeB (lookupReq scopeA 1 "dir"))
  let dirNodeB := nodeIdOrZero rDirB
  let rFileB ← LeanIn.Task.Async.ofIO
    (Bridge.handle bridgeB (lookupReq scopeA dirNodeB "file"))
  let fileNodeB := nodeIdOrZero rFileB
  let openB ← LeanIn.Task.Async.ofIO (Bridge.handle bridgeB (openReq scopeA fileNodeB 0))
  let statsBeforeB ← LeanIn.Task.Async.ofIO (Service.stats envB.svc)
  let fetchBeforeB ← LeanIn.Task.Async.ofIO envB.fetcher.callList
  let metaBeforeB ← LeanIn.Task.Async.ofIO envB.metaSrc.callList
  let filesBeforeB ← LeanIn.Task.Async.ofIO (fileSet subB)
  let backingPathB := (cachePath? envB.config scopeA ["dir", "file"]).getD ""
  let bytesOkB ← LeanIn.Task.Async.ofIO (fileHasBytes backingPathB (filledBytes 4 0x62))
  let noTmpB1 ← LeanIn.Task.Async.ofIO (noTmpUnder subB)
  let bridgeCloseB ← LeanIn.Task.Async.ofIO <| (try
      Bridge.close bridgeB
      Bridge.close bridgeB
      pure true
    catch _ => pure false)
  let postOpenB ← LeanIn.Task.Async.ofIO
    (Bridge.handle bridgeB (openReq scopeA fileNodeB 0))
  let postLookupB ← LeanIn.Task.Async.ofIO
    (Bridge.handle bridgeB (lookupReq scopeA dirNodeB ".metadata.json"))
  let postWriteB ← LeanIn.Task.Async.ofIO
    (Bridge.handle bridgeB (openReq scopeA fileNodeB 1))
  let statsAfterB ← LeanIn.Task.Async.ofIO (Service.stats envB.svc)
  let fetchAfterB ← LeanIn.Task.Async.ofIO envB.fetcher.callList
  let metaAfterB ← LeanIn.Task.Async.ofIO envB.metaSrc.callList
  let filesAfterB ← LeanIn.Task.Async.ofIO (fileSet subB)
  let noTmpB2 ← LeanIn.Task.Async.ofIO (noTmpUnder subB)
  let serviceCloseB ← LeanIn.Task.Async.ofIO <| (try
      Service.close envB.svc
      Service.close envB.svc
      pure true
    catch _ => pure false)
  let expectedStatsB : Stats :=
    { fetches := 1, cacheHits := 0, fetchFailures := 0
      metadataLoads := 0, metadataPersists := 0, readOnlyRefusals := 0 }
  let casesB :=
    [ checkBool "CP14(b) first open fh 1 backingId 8"
        (openOutMatches openB 1 8) (describeResult openB)
    , checkEq "CP14(b) stats after first open" expectedStatsB statsBeforeB
    , checkEq "CP14(b) fetcher calls after first open" (1 : Nat) fetchBeforeB.length
    , checkEq "CP14(b) metadata calls after first open" (0 : Nat) metaBeforeB.length
    , checkEq "CP14(b) files after first open" [backingPathB.toString] filesBeforeB
    , checkBool "CP14(b) cache file exact bytes" bytesOkB s!"{backingPathB}"
    , checkBool "CP14(b) no temp file after first open" noTmpB1 ""
    , checkBool "CP14(b) bridge close twice succeeds" bridgeCloseB "Bridge.close threw"
    , checkErr "CP14(b) post-close open returns io" .io postOpenB
    , checkErr "CP14(b) post-close metadata lookup returns io" .io postLookupB
    , checkErr "CP14(b) post-close write-intent open returns io" .io postWriteB
    , checkEq "CP14(b) stats unchanged after post-close requests"
        statsBeforeB statsAfterB
    , checkEq "CP14(b) fetcher call count remains one" (1 : Nat) fetchAfterB.length
    , checkEq "CP14(b) metadata call count remains zero" (0 : Nat) metaAfterB.length
    , checkEq "CP14(b) files unchanged after post-close" filesBeforeB filesAfterB
    , checkBool "CP14(b) no temp file after post-close" noTmpB2 ""
    , checkBool "CP14(b) service close twice succeeds" serviceCloseB
        "Service.close threw" ]

  -- (c) service independence, two live bridges, and direct service use
  let subC := base / "reuse"
  let envC ← cp14Setup subC
  let bridgeC1 ← LeanIn.Task.Async.ofIO (Bridge.new envC.svc 2)
  let bridgeC2 ← LeanIn.Task.Async.ofIO (Bridge.new envC.svc 2)
  let rDirC ← LeanIn.Task.Async.ofIO (Bridge.handle bridgeC1 (lookupReq scopeA 1 "dir"))
  let dirNodeC := nodeIdOrZero rDirC
  let rFileC ← LeanIn.Task.Async.ofIO
    (Bridge.handle bridgeC1 (lookupReq scopeA dirNodeC "file"))
  let fileNodeC := nodeIdOrZero rFileC
  let openC1 ← LeanIn.Task.Async.ofIO (Bridge.handle bridgeC1 (openReq scopeA fileNodeC 0))
  let openC2 ← LeanIn.Task.Async.ofIO (Bridge.handle bridgeC2 (openReq scopeA fileNodeC 0))
  let missingC ← LeanIn.Task.Async.ofIO
    (Bridge.handle bridgeC2 (lookupReq scopeA dirNodeC "missing"))
  let statsEarlyC ← LeanIn.Task.Async.ofIO (Service.stats envC.svc)
  let closeC1 ← LeanIn.Task.Async.ofIO <| (try
      Bridge.close bridgeC1
      Bridge.close bridgeC1
      pure true
    catch _ => pure false)
  let afterCloseC1 ← LeanIn.Task.Async.ofIO
    (Bridge.handle bridgeC1 (openReq scopeA fileNodeC 0))
  let openC3 ← LeanIn.Task.Async.ofIO (Bridge.handle bridgeC2 (openReq scopeA fileNodeC 0))
  let closeC2 ← LeanIn.Task.Async.ofIO <| (try
      Bridge.close bridgeC2
      Bridge.close bridgeC2
      pure true
    catch _ => pure false)
  let directOpenC ← sendReq envC.svc (openReq scopeA fileNodeC 0)
  let statsC ← LeanIn.Task.Async.ofIO (Service.stats envC.svc)
  let fetchCallsC ← LeanIn.Task.Async.ofIO envC.fetcher.callList
  let metaCallsC ← LeanIn.Task.Async.ofIO envC.metaSrc.callList
  let backingPathC := (cachePath? envC.config scopeA ["dir", "file"]).getD ""
  let bytesOkC ← LeanIn.Task.Async.ofIO (fileHasBytes backingPathC (filledBytes 4 0x62))
  let noTmpC ← LeanIn.Task.Async.ofIO (noTmpUnder subC)
  let closeSvcC ← LeanIn.Task.Async.ofIO <| (try
      Service.close envC.svc
      Service.close envC.svc
      pure true
    catch _ => pure false)
  let expectedEarlyC : Stats :=
    { fetches := 1, cacheHits := 1, fetchFailures := 0
      metadataLoads := 0, metadataPersists := 0, readOnlyRefusals := 0 }
  let expectedC : Stats :=
    { fetches := 1, cacheHits := 3, fetchFailures := 0
      metadataLoads := 0, metadataPersists := 0, readOnlyRefusals := 0 }
  let callC : FetchCall := { scope := scopeA, path := ["dir", "file"], size := 4 }
  let casesC :=
    [ checkBool "CP14(c) bridge1 open fh 1 backingId 8"
        (openOutMatches openC1 1 8) (describeResult openC1)
    , checkBool "CP14(c) bridge2 open fh 2 backingId 8"
        (openOutMatches openC2 2 8) (describeResult openC2)
    , checkErr "CP14(c) missing lookup returns noent" .noent missingC
    , checkEq "CP14(c) stats after two opens" expectedEarlyC statsEarlyC
    , checkBool "CP14(c) bridge1 close twice succeeds" closeC1 "Bridge.close threw"
    , checkErr "CP14(c) closed bridge1 handle returns io" .io afterCloseC1
    , checkBool "CP14(c) bridge2 open fh 3 backingId 8"
        (openOutMatches openC3 3 8) (describeResult openC3)
    , checkBool "CP14(c) bridge2 close twice succeeds" closeC2 "Bridge.close threw"
    , checkBool "CP14(c) direct open fh 4 backingId 8"
        (openOutMatches directOpenC 4 8) (describeResult directOpenC)
    , checkEq "CP14(c) final stats" expectedC statsC
    , checkEq "CP14(c) fetcher ledger exact" [callC] fetchCallsC
    , checkEq "CP14(c) no metadata calls" (0 : Nat) metaCallsC.length
    , checkBool "CP14(c) cache file exact bytes" bytesOkC s!"{backingPathC}"
    , checkBool "CP14(c) no temp file" noTmpC ""
    , checkBool "CP14(c) service close twice succeeds" closeSvcC "Service.close threw" ]

  -- (d) closed Service through a bridge
  let subD1 := base / "closedservice"
  let envD1 ← cp14Setup subD1
  let rDirD1 ← sendReq envD1.svc (lookupReq scopeA 1 "dir")
  let dirNodeD1 := nodeIdOrZero rDirD1
  let rFileD1 ← sendReq envD1.svc (lookupReq scopeA dirNodeD1 "file")
  let fileNodeD1 := nodeIdOrZero rFileD1
  let closeD1Svc ← LeanIn.Task.Async.ofIO <| (try
      Service.close envD1.svc
      Service.close envD1.svc
      pure true
    catch _ => pure false)
  let bridgeD1? ← LeanIn.Task.Async.ofIO <| (try
      let b ← Bridge.new envD1.svc 2
      pure (some b)
    catch _ => pure (none : Option Bridge))
  let (openD1, lookupD1, closeD1Bridge) ← match bridgeD1? with
    | some b => do
      let o ← LeanIn.Task.Async.ofIO (Bridge.handle b (openReq scopeA fileNodeD1 0))
      let l ← LeanIn.Task.Async.ofIO (Bridge.handle b (lookupReq scopeA 1 "dir"))
      let c ← LeanIn.Task.Async.ofIO <| (try
          Bridge.close b
          Bridge.close b
          pure true
        catch _ => pure false)
      pure (o, l, c)
    | none =>
      pure ((.error .io : Except Fuse.Errno Fuse.Reply),
        (.error .io : Except Fuse.Errno Fuse.Reply), false)
  let statsD1 ← LeanIn.Task.Async.ofIO (Service.stats envD1.svc)
  let fetchD1 ← LeanIn.Task.Async.ofIO envD1.fetcher.callList
  let metaD1 ← LeanIn.Task.Async.ofIO envD1.metaSrc.callList
  let filesD1 ← LeanIn.Task.Async.ofIO (fileSet subD1)
  let noTmpD1 ← LeanIn.Task.Async.ofIO (noTmpUnder subD1)
  let casesD1 :=
    [ checkBool "CP14(d) closedservice service close twice succeeds" closeD1Svc
        "Service.close threw"
    , checkBool "CP14(d) closedservice bridge new succeeds" bridgeD1?.isSome
        "Bridge.new threw"
    , checkErr "CP14(d) closedservice open returns io" .io openD1
    , checkErr "CP14(d) closedservice lookup returns io" .io lookupD1
    , checkBool "CP14(d) closedservice bridge close twice succeeds" closeD1Bridge
        "Bridge.close threw"
    , checkEq "CP14(d) closedservice stats zero" zeroStats statsD1
    , checkEq "CP14(d) closedservice no fetcher calls" (0 : Nat) fetchD1.length
    , checkEq "CP14(d) closedservice no metadata calls" (0 : Nat) metaD1.length
    , checkEq "CP14(d) closedservice no files" ([] : List String) filesD1
    , checkBool "CP14(d) closedservice no temp files" noTmpD1 "" ]

  let subD2 := base / "closedservice2"
  let envD2 ← cp14Setup subD2
  let rDirD2 ← sendReq envD2.svc (lookupReq scopeA 1 "dir")
  let dirNodeD2 := nodeIdOrZero rDirD2
  let rFileD2 ← sendReq envD2.svc (lookupReq scopeA dirNodeD2 "file")
  let fileNodeD2 := nodeIdOrZero rFileD2
  let bridgeD2? ← LeanIn.Task.Async.ofIO <| (try
      let b ← Bridge.new envD2.svc 2
      pure (some b)
    catch _ => pure (none : Option Bridge))
  let closeD2Svc ← LeanIn.Task.Async.ofIO <| (try
      Service.close envD2.svc
      Service.close envD2.svc
      pure true
    catch _ => pure false)
  let (openD2, closeD2Bridge) ← match bridgeD2? with
    | some b => do
      let o ← LeanIn.Task.Async.ofIO (Bridge.handle b (openReq scopeA fileNodeD2 0))
      let c ← LeanIn.Task.Async.ofIO <| (try
          Bridge.close b
          Bridge.close b
          pure true
        catch _ => pure false)
      pure (o, c)
    | none => pure ((.error .io : Except Fuse.Errno Fuse.Reply), false)
  let statsD2 ← LeanIn.Task.Async.ofIO (Service.stats envD2.svc)
  let fetchD2 ← LeanIn.Task.Async.ofIO envD2.fetcher.callList
  let metaD2 ← LeanIn.Task.Async.ofIO envD2.metaSrc.callList
  let filesD2 ← LeanIn.Task.Async.ofIO (fileSet subD2)
  let noTmpD2 ← LeanIn.Task.Async.ofIO (noTmpUnder subD2)
  let casesD2 :=
    [ checkBool "CP14(d) closedservice2 bridge new succeeds" bridgeD2?.isSome
        "Bridge.new threw"
    , checkBool "CP14(d) closedservice2 service close twice succeeds" closeD2Svc
        "Service.close threw"
    , checkErr "CP14(d) closedservice2 open returns io" .io openD2
    , checkBool "CP14(d) closedservice2 bridge close twice succeeds" closeD2Bridge
        "Bridge.close threw"
    , checkEq "CP14(d) closedservice2 stats zero" zeroStats statsD2
    , checkEq "CP14(d) closedservice2 no fetcher calls" (0 : Nat) fetchD2.length
    , checkEq "CP14(d) closedservice2 no metadata calls" (0 : Nat) metaD2.length
    , checkEq "CP14(d) closedservice2 no files" ([] : List String) filesD2
    , checkBool "CP14(d) closedservice2 no temp files" noTmpD2 "" ]

  -- (e) cross-executor Service construction/setup and handling
  let casesE ← cp14CrossCases (base / "crossexec")
  pure (casesA ++ casesB ++ casesC ++ casesD1 ++ casesD2 ++ casesE)

private def cp14Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp14Cases root
  pure { name := "CP14", cases := cases }

-- CP15 -------------------------------------------------------------------------------------

private structure Cp15Cycle where
  rDir : Except Fuse.Errno Fuse.Reply
  rFile : Except Fuse.Errno Fuse.Reply
  rOpen : Except Fuse.Errno Fuse.Reply
  rRead : Except Fuse.Errno Fuse.Reply
  rRelease : Except Fuse.Errno Fuse.Reply
  rStatfs : Except Fuse.Errno Fuse.Reply
  rMissing : Except Fuse.Errno Fuse.Reply
  fileNode : UInt64
  closeOk : Bool
  postOpen : Except Fuse.Errno Fuse.Reply
  postLookup : Except Fuse.Errno Fuse.Reply
  statsBeforeClose : Stats
  statsAfterPost : Stats
  filesBeforeClose : List String
  filesAfterPost : List String

private def cp15RunCycle (sub : System.FilePath) (svc : Service) (workers : Nat) :
    LeanIn.Task.Async Cp15Cycle := do
  let bridge ← LeanIn.Task.Async.ofIO (Bridge.new svc workers)
  let rDir ← LeanIn.Task.Async.ofIO (Bridge.handle bridge (lookupReq scopeA 1 "dir"))
  let dirNode := nodeIdOrZero rDir
  let rFile ← LeanIn.Task.Async.ofIO (Bridge.handle bridge (lookupReq scopeA dirNode "file"))
  let fileNode := nodeIdOrZero rFile
  let rOpen ← LeanIn.Task.Async.ofIO (Bridge.handle bridge (openReq scopeA fileNode 0))
  let fh := (openOut? rOpen).map (fun o => o.fh) |>.getD 0
  let rRead ← LeanIn.Task.Async.ofIO
    (Bridge.handle bridge (readReq scopeA fileNode fh 0 4))
  let rRelease ← LeanIn.Task.Async.ofIO
    (Bridge.handle bridge (releaseReq scopeA fileNode fh))
  let rStatfs ← LeanIn.Task.Async.ofIO (Bridge.handle bridge (statfsReq scopeA 1))
  let rMissing ← LeanIn.Task.Async.ofIO
    (Bridge.handle bridge (lookupReq scopeA dirNode "missing"))
  let statsBefore ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let filesBefore ← LeanIn.Task.Async.ofIO (fileSet sub)
  let closeOk ← LeanIn.Task.Async.ofIO <| (try
      Bridge.close bridge
      Bridge.close bridge
      pure true
    catch _ => pure false)
  let postOpen ← LeanIn.Task.Async.ofIO
    (Bridge.handle bridge (openReq scopeA fileNode 0))
  let postLookup ← LeanIn.Task.Async.ofIO
    (Bridge.handle bridge (lookupReq scopeA 1 "dir"))
  let statsAfter ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let filesAfter ← LeanIn.Task.Async.ofIO (fileSet sub)
  pure
    { rDir := rDir, rFile := rFile, rOpen := rOpen, rRead := rRead
      rRelease := rRelease, rStatfs := rStatfs, rMissing := rMissing
      fileNode := fileNode, closeOk := closeOk, postOpen := postOpen
      postLookup := postLookup, statsBeforeClose := statsBefore
      statsAfterPost := statsAfter, filesBeforeClose := filesBefore
      filesAfterPost := filesAfter }

private def cp15CycleCases (label : String) (cycle : Cp15Cycle) (expectedFh : UInt64)
    (expectedStats : Stats) (expectedFiles : List String) : List CheckCase :=
  [ checkBool s!"{label} lookup dir returns entry"
      ((entryOut? cycle.rDir).isSome) (describeResult cycle.rDir)
  , checkBool s!"{label} lookup file returns entry"
      ((entryOut? cycle.rFile).isSome) (describeResult cycle.rFile)
  , checkBool s!"{label} open fh {expectedFh} backingId 8"
      (openOutMatches cycle.rOpen expectedFh 8) (describeResult cycle.rOpen)
  , checkErr s!"{label} backing read returns nosys" .nosys cycle.rRead
  , checkBool s!"{label} release returns ok empty"
      (isOkEmpty cycle.rRelease) (describeResult cycle.rRelease)
  , checkBool s!"{label} statfs returns statfs"
      (match cycle.rStatfs with
        | .ok (.statfs _) => true
        | _ => false)
      (describeResult cycle.rStatfs)
  , checkErr s!"{label} lookup missing returns noent" .noent cycle.rMissing
  , checkEq s!"{label} stats after cycle" expectedStats cycle.statsBeforeClose
  , checkEq s!"{label} files after cycle" expectedFiles cycle.filesBeforeClose
  , checkBool s!"{label} close twice succeeds" cycle.closeOk "Bridge.close threw"
  , checkErr s!"{label} post-close open returns io" .io cycle.postOpen
  , checkErr s!"{label} post-close lookup returns io" .io cycle.postLookup
  , checkEq s!"{label} post-close stats unchanged"
      cycle.statsBeforeClose cycle.statsAfterPost
  , checkEq s!"{label} post-close files unchanged"
      cycle.filesBeforeClose cycle.filesAfterPost ]

private def cp15Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let sub := root / "CP15"
  LeanIn.Task.Async.ofIO (ensureDir sub)
  let bytes4 := filledBytes 4 0x63
  let fetcher ← LeanIn.Task.Async.ofIO <| FakeFetcher.new fun _ _ => pure (.ok bytes4)
  let metaSrc ← LeanIn.Task.Async.ofIO <| FakeMetadataSource.new fun _ _ => pure (.ok none)
  let config : Config := { cacheRoot := sub, blockingWorkers := 2 }
  let svc ← newService sub fetcher metaSrc 2
  let _ ← putEntry svc (dirEntry ["dir"] 0x1ed 0 0)
  let _ ← putEntry svc (backingEntry ["dir", "file"] 8 4 0x124 0 0)
  let backingPath := (cachePath? config scopeA ["dir", "file"]).getD ""
  let expectedFiles := [backingPath.toString]
  let statsCycle1 : Stats :=
    { fetches := 1, cacheHits := 0, fetchFailures := 0
      metadataLoads := 0, metadataPersists := 0, readOnlyRefusals := 0 }
  let statsCycle2 : Stats :=
    { fetches := 1, cacheHits := 1, fetchFailures := 0
      metadataLoads := 0, metadataPersists := 0, readOnlyRefusals := 0 }
  let statsCycle3 : Stats :=
    { fetches := 1, cacheHits := 2, fetchFailures := 0
      metadataLoads := 0, metadataPersists := 0, readOnlyRefusals := 0 }
  let statsCycle4 : Stats :=
    { fetches := 1, cacheHits := 3, fetchFailures := 0
      metadataLoads := 0, metadataPersists := 0, readOnlyRefusals := 0 }
  let c1 ← cp15RunCycle sub svc 2
  let c2 ← cp15RunCycle sub svc 1
  let c3 ← cp15RunCycle sub svc 3
  let c4 ← cp15RunCycle sub svc 2
  let statsFinal ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let fetchCalls ← LeanIn.Task.Async.ofIO fetcher.callList
  let metaCalls ← LeanIn.Task.Async.ofIO metaSrc.callList
  let bytesOk ← LeanIn.Task.Async.ofIO (fileHasBytes backingPath bytes4)
  let filesFinal ← LeanIn.Task.Async.ofIO (fileSet sub)
  let noTmpFinal ← LeanIn.Task.Async.ofIO (noTmpUnder sub)
  let closeSvcOk ← LeanIn.Task.Async.ofIO <| (try
      Service.close svc
      Service.close svc
      pure true
    catch _ => pure false)
  let directAfterClose ← sendReq svc (openReq scopeA c4.fileNode 0)
  let bridgeAfter? ← LeanIn.Task.Async.ofIO <| (try
      let b ← Bridge.new svc 2
      pure (some b)
    catch _ => pure (none : Option Bridge))
  let (bridgeAfterOpen, bridgeAfterCloseOk) ← match bridgeAfter? with
    | some b => do
      let o ← LeanIn.Task.Async.ofIO (Bridge.handle b (openReq scopeA c4.fileNode 0))
      let c ← LeanIn.Task.Async.ofIO <| (try
          Bridge.close b
          Bridge.close b
          pure true
        catch _ => pure false)
      pure (o, c)
    | none => pure ((.error .io : Except Fuse.Errno Fuse.Reply), false)
  let statsPost ← LeanIn.Task.Async.ofIO (Service.stats svc)
  let fetchCallsPost ← LeanIn.Task.Async.ofIO fetcher.callList
  let metaCallsPost ← LeanIn.Task.Async.ofIO metaSrc.callList
  let filesPost ← LeanIn.Task.Async.ofIO (fileSet sub)
  let noTmpPost ← LeanIn.Task.Async.ofIO (noTmpUnder sub)
  let call4 : FetchCall := { scope := scopeA, path := ["dir", "file"], size := 4 }
  let cases :=
    cp15CycleCases "CP15 cycle 1" c1 1 statsCycle1 expectedFiles ++
    cp15CycleCases "CP15 cycle 2" c2 2 statsCycle2 expectedFiles ++
    cp15CycleCases "CP15 cycle 3" c3 3 statsCycle3 expectedFiles ++
    cp15CycleCases "CP15 cycle 4" c4 4 statsCycle4 expectedFiles ++
    [ checkEq "CP15 final stats" statsCycle4 statsFinal
    , checkEq "CP15 fetcher ledger exact" [call4] fetchCalls
    , checkEq "CP15 no metadata calls" (0 : Nat) metaCalls.length
    , checkBool "CP15 backing file exact bytes" bytesOk s!"{backingPath}"
    , checkEq "CP15 file set under subdirectory" expectedFiles filesFinal
    , checkBool "CP15 no temp file" noTmpFinal ""
    , checkBool "CP15 service close twice succeeds" closeSvcOk "Service.close threw"
    , checkErr "CP15 direct request after service close returns io" .io directAfterClose
    , checkBool "CP15 bridge after service close created" bridgeAfter?.isSome
        "Bridge.new threw"
    , checkErr "CP15 bridge request after service close returns io" .io bridgeAfterOpen
    , checkBool "CP15 final bridge close twice succeeds" bridgeAfterCloseOk
        "Bridge.close threw"
    , checkEq "CP15 stats unchanged after closed requests" statsFinal statsPost
    , checkEq "CP15 fetcher calls unchanged after closed requests"
        fetchCalls.length fetchCallsPost.length
    , checkEq "CP15 metadata calls unchanged after closed requests"
        metaCalls.length metaCallsPost.length
    , checkEq "CP15 files unchanged after closed requests" filesFinal filesPost
    , checkBool "CP15 no temp file after closed requests" noTmpPost "" ]
  pure cases

private def cp15Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← cp15Cases root
  pure { name := "CP15", cases := cases }

private def groupBuilders :
    List (String × (System.FilePath → (LeanIn.Task.Item → BaseIO Unit) →
      LeanIn.Task.Async CheckGroup)) :=
  [ ("CP1", cp1Group), ("CP2", cp2Group), ("CP3", cp3Group), ("CP4", cp4Group),
    ("CP5", cp5Group), ("CP6", cp6Group), ("CP7", cp7Group), ("CP8", cp8Group),
    ("CP9", cp9Group), ("CP10", cp10Group), ("CP11", cp11Group), ("CP12", cp12Group),
    ("CP13", cp13Group), ("CP14", cp14Group), ("CP15", cp15Group) ]

def main : IO UInt32 := do
  let root? ← IO.getEnv "CACHED_PROJECTION_CACHE_ROOT"
  match root? with
  | none =>
    IO.println "FAIL CP12: CACHED_PROJECTION_CACHE_ROOT is required and must name an absolute existing directory"
    pure 1
  | some root =>
    if root.isEmpty || !strStartsWith root "/" || !(← isDirectory root) then
      IO.println s!"FAIL CP12: CACHED_PROJECTION_CACHE_ROOT must name an absolute existing directory (got {root})"
      pure 1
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

end CachedProjectionCheck

def main : IO UInt32 := CachedProjectionCheck.main
