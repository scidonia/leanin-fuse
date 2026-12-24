import Std
import LeanIn
import WritableProjection
import Fuse.Op
import Fuse.Wire
import Fuse.Session
import Fuse.Mem
import Fuse.Provider
import Fuse.Projection

/-!
# `writable-projection-check`

Deterministic in-process checks for the writable-projection example package, its public
`WritableProjection` API, the per-user cache layout under `WRITABLE_PROJECTION_CACHE_ROOT`, and
its composition with public `Fuse` primitives. Check groups print `ok` or `FAIL` with case
counts and the process exits nonzero on any failure.
-/

set_option maxRecDepth 4000

namespace WritableProjectionCheck

open WritableProjection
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

private def describeResult : Except Fuse.Errno Fuse.Reply → String
  | .ok r => s!"ok {repr r}"
  | .error e => s!"error {repr e}"

private def checkErr (label : String) (expected : Fuse.Errno)
    (observed : Except Fuse.Errno Fuse.Reply) : CheckCase :=
  match observed with
  | .error e => checkEq label expected e
  | .ok r => failCase label s!"expected error {repr expected}, observed ok {repr r}"

private def checkOkEmpty (label : String) (observed : Except Fuse.Errno Fuse.Reply) : CheckCase :=
  match observed with
  | .ok .empty => okCase label
  | other => failCase label s!"expected ok empty, observed {describeResult other}"

private def checkOkUnit (label : String) (result : Except Fuse.Errno Unit) : CheckCase :=
  match result with
  | .ok () => okCase label
  | .error e => failCase label s!"expected ok (), observed error {repr e}"

private def checkErrUnit (label : String) (expected : Fuse.Errno)
    (result : Except Fuse.Errno Unit) : CheckCase :=
  match result with
  | .error e => checkEq label expected e
  | .ok () => failCase label s!"expected error {repr expected}, observed ok ()"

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

private def writeOut? : Except Fuse.Errno Fuse.Reply → Option WriteOut
  | .ok (.write w) => some w
  | _ => none

private def createOut? : Except Fuse.Errno Fuse.Reply → Option (EntryOut × OpenOut)
  | .ok (.create e o) => some (e, o)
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

private def bytesEqList (b : ByteArray) (xs : List Nat) : Bool :=
  b.toList == xs.map (fun n => UInt8.ofNat n)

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

private def containsSubstr (text token : String) : Bool :=
  (text.splitOn token).length > 1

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

private def readFileText? (p : System.FilePath) : IO (Option String) := do
  try
    pure (some (← IO.FS.readFile p))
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

-- Fakes ------------------------------------------------------------------------------------

structure FetchCall where
  scope : UserScope
  path : Provider.Path
  size : UInt64
  deriving Repr, BEq

structure PutCall where
  scope : UserScope
  path : Provider.Path
  data : ByteArray
  deriving Repr, BEq

structure DeleteCall where
  scope : UserScope
  path : Provider.Path
  deriving Repr, BEq

structure MoveCall where
  scope : UserScope
  fromPath : Provider.Path
  toPath : Provider.Path
  deriving Repr, BEq

structure RemoteRecord where
  scope : UserScope
  path : Provider.Path
  data : ByteArray
  deriving Repr, BEq

structure RemoteState where
  records : List RemoteRecord := []
  fetchCalls : List FetchCall := []
  putCalls : List PutCall := []
  deleteCalls : List DeleteCall := []
  moveCalls : List MoveCall := []
  fetchFault : Option Fuse.Errno := none
  putFault : Option Fuse.Errno := none
  deleteFault : Option Fuse.Errno := none
  moveFault : Option Fuse.Errno := none

structure FakeRemote where
  state : Std.Mutex RemoteState

private def newFakeRemote : IO FakeRemote := do
  let state ← Std.Mutex.new ({} : RemoteState)
  pure { state := state }

private def FakeRemote.seed (remote : FakeRemote) (scope : UserScope)
    (path : Provider.Path) (data : ByteArray) : IO Unit :=
  remote.state.atomically do
    let st ← get
    let records :=
      st.records.filter (fun r => !(r.scope == scope && r.path == path)) ++
        [{ scope := scope, path := path, data := data }]
    set { st with records := records }

private def FakeRemote.setFetchFault (remote : FakeRemote) (fault : Option Fuse.Errno) :
    IO Unit :=
  remote.state.atomically do
    let st ← get
    set { st with fetchFault := fault }

private def FakeRemote.setPutFault (remote : FakeRemote) (fault : Option Fuse.Errno) :
    IO Unit :=
  remote.state.atomically do
    let st ← get
    set { st with putFault := fault }

private def FakeRemote.setDeleteFault (remote : FakeRemote) (fault : Option Fuse.Errno) :
    IO Unit :=
  remote.state.atomically do
    let st ← get
    set { st with deleteFault := fault }

private def FakeRemote.setMoveFault (remote : FakeRemote) (fault : Option Fuse.Errno) :
    IO Unit :=
  remote.state.atomically do
    let st ← get
    set { st with moveFault := fault }

private def FakeRemote.record? (remote : FakeRemote) (scope : UserScope)
    (path : Provider.Path) : IO (Option ByteArray) :=
  remote.state.atomically do
    let st ← get
    match st.records.find? (fun r => r.scope == scope && r.path == path) with
    | some r => pure (some r.data)
    | none => pure none

private def FakeRemote.fetchCalls (remote : FakeRemote) : IO (List FetchCall) :=
  remote.state.atomically do pure (← get).fetchCalls

private def FakeRemote.putCalls (remote : FakeRemote) : IO (List PutCall) :=
  remote.state.atomically do pure (← get).putCalls

private def FakeRemote.deleteCalls (remote : FakeRemote) : IO (List DeleteCall) :=
  remote.state.atomically do pure (← get).deleteCalls

private def FakeRemote.moveCalls (remote : FakeRemote) : IO (List MoveCall) :=
  remote.state.atomically do pure (← get).moveCalls

private def FakeRemote.asStorage (remote : FakeRemote) : RemoteStorage :=
  { fetch := fun scope path size => remote.state.atomically do
      let st ← get
      set { st with fetchCalls := st.fetchCalls ++
        ([{ scope := scope, path := path, size := size }] : List FetchCall) }
      match st.fetchFault with
      | some errno => pure (.error errno)
      | none =>
        match st.records.find? (fun r => r.scope == scope && r.path == path) with
        | some r => pure (.ok r.data)
        | none => pure (.error .noent)
    put := fun scope path data => remote.state.atomically do
      let st ← get
      let st1 := { st with putCalls := st.putCalls ++
        ([{ scope := scope, path := path, data := data }] : List PutCall) }
      match st.putFault with
      | some errno =>
        set st1
        pure (.error errno)
      | none =>
        let records :=
          st1.records.filter (fun r => !(r.scope == scope && r.path == path)) ++
            ([{ scope := scope, path := path, data := data }] : List RemoteRecord)
        set { st1 with records := records }
        pure (.ok ())
    delete := fun scope path => remote.state.atomically do
      let st ← get
      let st1 := { st with deleteCalls := st.deleteCalls ++
        ([{ scope := scope, path := path }] : List DeleteCall) }
      match st.deleteFault with
      | some errno =>
        set st1
        pure (.error errno)
      | none =>
        let records := st1.records.filter (fun r => !(r.scope == scope && r.path == path))
        set { st1 with records := records }
        pure (.ok ())
    move := fun scope oldPath newPath => remote.state.atomically do
      let st ← get
      let st1 := { st with moveCalls := st.moveCalls ++
        ([{ scope := scope, fromPath := oldPath, toPath := newPath }] : List MoveCall) }
      match st.moveFault with
      | some errno =>
        set st1
        pure (.error errno)
      | none =>
        let old? := st1.records.find? (fun r => r.scope == scope && r.path == oldPath)
        let base := st1.records.filter (fun r =>
          !(r.scope == scope && (r.path == oldPath || r.path == newPath)))
        let records :=
          match old? with
          | some r => base ++ ([{ scope := scope, path := newPath, data := r.data }] : List RemoteRecord)
          | none => base
        set { st1 with records := records }
        pure (.ok ())
  }

structure MetaCall where
  scope : UserScope
  dir : Provider.Path
  deriving Repr, BEq

structure MetaEntry where
  scope : UserScope
  dir : Provider.Path
  metadata : Provider.Metadata
  deriving Repr, BEq

structure MetadataState where
  responses : List MetaEntry := []
  calls : List MetaCall := []
  fault : Option Fuse.Errno := none

structure FakeMetadataSource where
  state : Std.Mutex MetadataState

private def newFakeMetadata : IO FakeMetadataSource := do
  let state ← Std.Mutex.new ({} : MetadataState)
  pure { state := state }

private def FakeMetadataSource.putResponse (source : FakeMetadataSource) (scope : UserScope)
    (dir : Provider.Path) (metadata : Provider.Metadata) : IO Unit :=
  source.state.atomically do
    let st : MetadataState ← get
    set { st with responses :=
      st.responses.filter (fun (r : MetaEntry) => !(r.scope == scope && r.dir == dir)) ++
        ([{ scope := scope, dir := dir, metadata := metadata }] : List MetaEntry) }

private def FakeMetadataSource.setFault (source : FakeMetadataSource)
    (fault : Option Fuse.Errno) : IO Unit :=
  source.state.atomically do
    let st : MetadataState ← get
    set { st with fault := fault }

private def FakeMetadataSource.calls (source : FakeMetadataSource) : IO (List MetaCall) :=
  source.state.atomically do
    let st : MetadataState ← get
    pure st.calls

private def FakeMetadataSource.asSource (source : FakeMetadataSource) : MetadataSource :=
  { load := fun scope dir => source.state.atomically do
      let st : MetadataState ← get
      set { st with calls := st.calls ++
        ([{ scope := scope, dir := dir }] : List MetaCall) }
      match st.fault with
      | some errno => pure (.error errno)
      | none =>
        match st.responses.find? (fun r => r.scope == scope && r.dir == dir) with
        | some r => pure (.ok (some r.metadata))
        | none => pure (.ok none) }

-- Provider/service helpers -----------------------------------------------------------------

private def scopeRoot : UserScope := { uid := 0, gid := 0 }
private def scopeA : UserScope := { uid := 1000, gid := 1000 }
private def scopeB : UserScope := { uid := 2000, gid := 1000 }
private def scopeOther : UserScope := { uid := 2000, gid := 3000 }
private def scopeGroup : UserScope := { uid := 2000, gid := 1000 }

private def mkNodeAttr (size : UInt64) (mode : UInt32) (uid gid : UInt32)
    (nlink : UInt32) (mtime : UInt64 := 0) : NodeAttr :=
  { ino := 0, size := size, mode := mode, nlink := nlink, uid := uid, gid := gid,
    mtime := mtime, mtimeNsec := 0 }

private def dirEntry (path : Provider.Path) (mode : UInt32 := 0x1ed)
    (uid : UInt32 := 0) (gid : UInt32 := 0) (writable : Bool := false)
    (openPolicy : OpenPolicy := .mode) : Provider.Entry :=
  { path := path, kind := .directory, attr := mkNodeAttr 0 mode uid gid 2,
    openPolicy := openPolicy, writable := writable }

private def backingEntry (path : Provider.Path) (backingId : Int32) (size : UInt64)
    (mode : UInt32 := 0x124) (uid : UInt32 := 0) (gid : UInt32 := 0)
    (openPolicy : OpenPolicy := .mode) : Provider.Entry :=
  { path := path, kind := .backing backingId, attr := mkNodeAttr size mode uid gid 1,
    openPolicy := openPolicy, writable := false }

private def virtualEntry (path : Provider.Path) (data : ByteArray) (mode : UInt32)
    (uid gid : UInt32) (writable : Bool := true) (version : UInt64 := 1)
    (openPolicy : OpenPolicy := .allow) : Provider.Entry :=
  { path := path
    kind := .virtual { version := version, data := data }
    attr := mkNodeAttr (UInt64.ofNat data.size) mode uid gid 1
    openPolicy := openPolicy
    writable := writable }

private def newServiceIO (cacheRoot : System.FilePath) (remote : FakeRemote)
    (metaSrc : FakeMetadataSource) (workers : Nat := 2) : IO Service :=
  Service.new { cacheRoot := cacheRoot, blockingWorkers := workers }
    remote.asStorage metaSrc.asSource

private def newService (cacheRoot : System.FilePath) (remote : FakeRemote)
    (metaSrc : FakeMetadataSource) (workers : Nat := 2) : LeanIn.Task.Async Service :=
  LeanIn.Task.Async.ofIO (newServiceIO cacheRoot remote metaSrc workers)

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
  req scope nodeid
    (.read { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0,
             flags := 0, padding := 0 })

private def releaseReq (scope : UserScope) (nodeid fh : UInt64) : Request :=
  req scope nodeid (.release { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 })

private def readdirReq (scope : UserScope) (nodeid fh : UInt64) (offset : UInt64)
    (size : UInt32) : Request :=
  req scope nodeid
    (.readdir { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0,
                flags := 0, padding := 0 })

private def releasedirReq (scope : UserScope) (nodeid fh : UInt64) : Request :=
  req scope nodeid (.releasedir { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 })

private def accessReq (scope : UserScope) (nodeid : UInt64) (mask : UInt32) : Request :=
  req scope nodeid (.access { mask := mask, padding := 0 })

private def writeReq (scope : UserScope) (nodeid fh : UInt64) (offset : UInt64)
    (data : ByteArray) : Request :=
  req scope nodeid
    (.write { fh := fh, offset := offset, size := UInt32.ofNat data.size, writeFlags := 0,
              lockOwner := 0, flags := 0, padding := 0 } data)

private def createReq (scope : UserScope) (parent : UInt64) (name : String) (flags : UInt32)
    (mode : UInt32 := 0x1b6) (umask : UInt32 := 0) : Request :=
  req scope parent
    (.create { flags := flags, mode := mode, umask := umask, openFlags := 0 } (utf8Bytes name))

private def mkdirReq (scope : UserScope) (parent : UInt64) (name : String)
    (mode : UInt32 := 0x1ed) (umask : UInt32 := 0) : Request :=
  req scope parent (.mkdir { mode := mode, umask := umask } (utf8Bytes name))

private def unlinkReq (scope : UserScope) (parent : UInt64) (name : String) : Request :=
  req scope parent (.unlink (utf8Bytes name))

private def rmdirReq (scope : UserScope) (parent : UInt64) (name : String) : Request :=
  req scope parent (.rmdir (utf8Bytes name))

private def renameReq (scope : UserScope) (parent newdir : UInt64) (oldName newName : String) :
    Request :=
  req scope parent
    (.rename { newdir := newdir } (utf8Bytes oldName) (utf8Bytes newName))

private def rename2Req (scope : UserScope) (parent newdir : UInt64) (flags : UInt32)
    (oldName newName : String) : Request :=
  req scope parent
    (.rename2 { newdir := newdir, flags := flags, padding := 0 }
      (utf8Bytes oldName) (utf8Bytes newName))

private def setattrSizeIn (valid : UInt32) (size : UInt64) (fh : UInt64) : SetattrIn :=
  { valid := valid, padding := 0, fh := fh, size := size, lockOwner := 0,
    atime := 0, mtime := 0, ctime := 0, atimensec := 0, mtimensec := 0, ctimensec := 0,
    mode := 0, unused4 := 0, uid := 0, gid := 0, unused5 := 0 }

private def setattrReq (scope : UserScope) (nodeid : UInt64) (sa : SetattrIn) : Request :=
  req scope nodeid (.setattr sa)

private def flushReq (scope : UserScope) (nodeid fh : UInt64) : Request :=
  req scope nodeid (.flush { fh := fh, unused := 0, padding := 0, lockOwner := 0 })

private def fsyncReq (scope : UserScope) (nodeid fh : UInt64) (flags : UInt32) : Request :=
  req scope nodeid (.fsync { fh := fh, fsyncFlags := flags, padding := 0 })

private def nodeIdOrZero (res : Except Fuse.Errno Fuse.Reply) : UInt64 :=
  match entryOut? res with
  | some e => e.nodeid
  | none => 0

private def entryAttr? (res : Except Fuse.Errno Fuse.Reply) : Option Attr :=
  match entryOut? res with
  | some e => some e.attr
  | none => none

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

private def findDirent (name : String) (entries : List Dirent) : Option Dirent :=
  entries.find? (fun d => (String.fromUTF8? d.name).getD "" == name)

private def openOutMatches (res : Except Fuse.Errno Fuse.Reply) (fh : UInt64)
    (backingId : Int32) : Bool :=
  match openOut? res with
  | some o => o.fh == fh && o.openFlags == 0 && o.backingId == backingId
  | none => false

-- WP1 --------------------------------------------------------------------------------------

private def wp1Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP1"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let valid : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let cfgZero : Config := { cacheRoot := grpRoot, blockingWorkers := 0 }
  let cfgEmpty : Config := { cacheRoot := "", blockingWorkers := 2 }
  let a : UserScope := { uid := 1000, gid := 1000 }
  let b : UserScope := { uid := 2000, gid := 1000 }
  let zeroError ← LeanIn.Task.Async.ofIO <| try
      let _ ← Service.new cfgZero remote.asStorage metaSrc.asSource
      pure ""
    catch e => pure (toString e)
  let emptyError ← LeanIn.Task.Async.ofIO <| try
      let _ ← Service.new cfgEmpty remote.asStorage metaSrc.asSource
      pure ""
    catch e => pure (toString e)
  let usersAbsent ← LeanIn.Task.Async.ofIO (pathAbsent (grpRoot / "users"))
  let svc ← newService grpRoot remote metaSrc 2
  let st0 ← statsOf svc
  let _ ← LeanIn.Task.Async.ofIO (do
    Service.close svc
    Service.close svc)
  let reqRes ← sendReq svc (lookupReq a 1 "x")
  let st1 ← statsOf svc
  let rFetch ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let rPut ← LeanIn.Task.Async.ofIO remote.putCalls
  let rDel ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let rMove ← LeanIn.Task.Async.ofIO remote.moveCalls
  let mCalls ← LeanIn.Task.Async.ofIO metaSrc.calls
  let validOutcome :=
    (some (st0, st1, reqRes, rFetch.length, rPut.length, rDel.length,
      rMove.length, mCalls.length))
  let usersAfter ← LeanIn.Task.Async.ofIO (pathAbsent (grpRoot / "users"))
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
    , checkEq "encodeStoragePath? rejects ." (none : Option (List String))
        (encodeStoragePath? ["."])
    , checkEq "encodeStoragePath? rejects .." (none : Option (List String))
        (encodeStoragePath? [".."])
    , checkEq "encodeStoragePath? rejects empty component" (none : Option (List String))
        (encodeStoragePath? ["a", "", "b"])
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
          "WritableProjection: invalid configuration: blockingWorkers must be positive (got 0)")
        zeroError
    , checkBool "invalid empty root config error text"
        (emptyError.contains
          "WritableProjection: invalid configuration: cacheRoot must not be empty")
        emptyError
    , checkBool "invalid config creates no users tree" usersAbsent "users directory exists"
    , checkBool "valid service starts with zero stats and no calls"
        (match validOutcome with
          | some (st0, st1, res, f, p, d, m, mc) =>
            st0 == ({} : Stats) && st1 == ({} : Stats) &&
              f == 0 && p == 0 && d == 0 && m == 0 && mc == 0 &&
              (match res with | .error .io => true | _ => false)
          | none => false)
        s!"{repr validOutcome}"
    , checkBool "closed request performs no cache tree creation" usersAfter
        "users directory exists after closed request"
    ]

private def wp1Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp1Cases root
  pure { name := "WP1", cases := cases }

-- WP2 --------------------------------------------------------------------------------------

private def wp2Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP2"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let flowRoot := grpRoot / "flow"
  LeanIn.Task.Async.ofIO (ensureDir flowRoot)
  let bytesA := ByteArray.mk #[0xA1, 0xA2, 0xA3, 0xA4, 0xA5]
  let bytesB := ByteArray.mk #[0xB1, 0xB2, 0xB3, 0xB4, 0xB5]
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  LeanIn.Task.Async.ofIO do
    remote.seed scopeA ["dir", "file"] bytesA
    remote.seed scopeB ["dir", "file"] bytesB
  let config : Config := { cacheRoot := flowRoot, blockingWorkers := 2 }
  let svc ← newService flowRoot remote metaSrc 2
  let dirE := dirEntry ["dir"] 0x1ed 0 0
  let fileE := backingEntry ["dir", "file"] 7 5 0x124 0 0
  let _ ← putEntry svc dirE
  let _ ← putEntry svc fileE
  let dirNode ← lookupNode svc scopeA 1 "dir"
  let fileNode ← lookupNode svc scopeA dirNode "file"
  let cases0 : List CheckCase := []

  -- scope A first open: fetch once and persist only scope A
  let r1 ← sendReq svc (openReq scopeA fileNode 0)
  let cases := cases0 ++
    [ checkBool "scope A open grants backing fh1 and backingId 7"
        (openOutMatches r1 1 7) (describeResult r1) ]
  let fetch1 ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let cacheA := (cachePath? config scopeA ["dir", "file"]).getD ""
  let cacheB := (cachePath? config scopeB ["dir", "file"]).getD ""
  let fileA1 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheA bytesA)
  let fileBAbsent1 ← LeanIn.Task.Async.ofIO (pathAbsent cacheB)
  let st1 ← statsOf svc
  let files1 ← LeanIn.Task.Async.ofIO (fileSet flowRoot)
  let cases := cases ++
    [ checkEq "scope A open fetches once with exact key"
        ([{ scope := scopeA, path := ["dir", "file"], size := 5 }] : List FetchCall) fetch1
    , checkEq "scope A stats after first fetch"
        ({ fetches := 1, cacheHits := 0, fetchFailures := 0 } : Stats) st1
    , checkBool "scope A cache file has fetched bytes" fileA1 s!"{cacheA}"
    , checkBool "scope B cache file absent after scope A open" fileBAbsent1 s!"{cacheB}"
    , checkEq "only scope A cache file exists" [cacheA.toString] files1 ]

  -- same service second open uses model cache marker
  let r2 ← sendReq svc (openReq scopeA fileNode 0)
  let fetch2 ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let st2 ← statsOf svc
  let cases := cases ++
    [ checkBool "same-service second open grants fh2 without fetch"
        (openOutMatches r2 2 7) (describeResult r2)
    , checkEq "same-service second open does not fetch again" (1 : Nat) fetch2.length
    , checkEq "same-service second open increments cacheHits"
        ({ fetches := 1, cacheHits := 1, fetchFailures := 0 } : Stats) st2 ]

  -- scope B open fetches into its own cache file
  let r3 ← sendReq svc (openReq scopeB fileNode 0)
  let fetch3 ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let fileA2 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheA bytesA)
  let fileB2 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheB bytesB)
  let st3 ← statsOf svc
  let files3 ← LeanIn.Task.Async.ofIO (fileSet flowRoot)
  let cases := cases ++
    [ checkBool "scope B open grants fh3 backingId 7"
        (openOutMatches r3 3 7) (describeResult r3)
    , checkEq "scope B fetch uses scope B key"
        ([{ scope := scopeA, path := ["dir", "file"], size := 5 },
          { scope := scopeB, path := ["dir", "file"], size := 5 }] : List FetchCall) fetch3
    , checkBool "scope A cache file unchanged by scope B" fileA2 s!"{cacheA}"
    , checkBool "scope B cache file has its own bytes" fileB2 s!"{cacheB}"
    , checkEq "both scope cache files exist" (sortStrings [cacheA.toString, cacheB.toString]) files3
    , checkEq "scope B stats after fetch"
        ({ fetches := 2, cacheHits := 1, fetchFailures := 0 } : Stats) st3 ]

  -- fresh service reuses valid persistent cache files
  let remoteFresh ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaFresh ← LeanIn.Task.Async.ofIO newFakeMetadata
  let svcFresh ← newService flowRoot remoteFresh metaFresh 2
  let _ ← putEntry svcFresh dirE
  let _ ← putEntry svcFresh fileE
  let dirNodeFresh ← lookupNode svcFresh scopeA 1 "dir"
  let fileNodeFresh ← lookupNode svcFresh scopeA dirNodeFresh "file"
  let r4 ← sendReq svcFresh (openReq scopeA fileNodeFresh 0)
  let fetch4 ← LeanIn.Task.Async.ofIO remoteFresh.fetchCalls
  let st4 ← statsOf svcFresh
  let cases := cases ++
    [ checkBool "fresh service open grants fh1 backingId 7 from persistent cache"
        (openOutMatches r4 1 7) (describeResult r4)
    , checkEq "fresh service performs no fetch on valid cache file" (0 : Nat) fetch4.length
    , checkEq "fresh service counts size hit as cacheHits"
        ({ fetches := 0, cacheHits := 1, fetchFailures := 0 } : Stats) st4 ]

  -- declared-size mismatch
  let mismatchRoot := grpRoot / "mismatch"
  LeanIn.Task.Async.ofIO (ensureDir mismatchRoot)
  let remoteM ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaM ← LeanIn.Task.Async.ofIO newFakeMetadata
  LeanIn.Task.Async.ofIO (remoteM.seed scopeA ["dir", "file"] (filledBytes 3 0x77))
  let svcM ← newService mismatchRoot remoteM metaM 2
  let _ ← putEntry svcM dirE
  let _ ← putEntry svcM fileE
  let dirNodeM ← lookupNode svcM scopeA 1 "dir"
  let fileNodeM ← lookupNode svcM scopeA dirNodeM "file"
  let rM ← sendReq svcM (openReq scopeA fileNodeM 0)
  let stM ← statsOf svcM
  let fetchM ← LeanIn.Task.Async.ofIO remoteM.fetchCalls
  let cacheM := (cachePath? { cacheRoot := mismatchRoot, blockingWorkers := 2 } scopeA
    ["dir", "file"]).getD ""
  let cacheMAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cacheM)
  let noTmpM ← LeanIn.Task.Async.ofIO (noTmpUnder mismatchRoot)
  let cases := cases ++
    [ checkErr "declared-size mismatch returns io" .io rM
    , checkEq "declared-size mismatch counts fetch and failure"
        ({ fetches := 1, cacheHits := 0, fetchFailures := 1 } : Stats) stM
    , checkEq "declared-size mismatch performs one fetch" (1 : Nat) fetchM.length
    , checkBool "declared-size mismatch leaves no cache file" cacheMAbsent s!"{cacheM}"
    , checkBool "declared-size mismatch leaves no temp file" noTmpM "temp file present" ]

  -- fetch error leaves no cache file or remote write
  let failRoot := grpRoot / "fetchfail"
  LeanIn.Task.Async.ofIO (ensureDir failRoot)
  let remoteF ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaF ← LeanIn.Task.Async.ofIO newFakeMetadata
  let svcF ← newService failRoot remoteF metaF 2
  let _ ← putEntry svcF dirE
  let _ ← putEntry svcF fileE
  let dirNodeF ← lookupNode svcF scopeA 1 "dir"
  let fileNodeF ← lookupNode svcF scopeA dirNodeF "file"
  let rF ← sendReq svcF (openReq scopeA fileNodeF 0)
  let stF ← statsOf svcF
  let cacheF := (cachePath? { cacheRoot := failRoot, blockingWorkers := 2 } scopeA
    ["dir", "file"]).getD ""
  let cacheFAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cacheF)
  let putF ← LeanIn.Task.Async.ofIO remoteF.putCalls
  let delF ← LeanIn.Task.Async.ofIO remoteF.deleteCalls
  let moveF ← LeanIn.Task.Async.ofIO remoteF.moveCalls
  let cases := cases ++
    [ checkErr "missing remote record surfaces noent" .noent rF
    , checkEq "fetch error counts fetch and failure"
        ({ fetches := 1, cacheHits := 0, fetchFailures := 1 } : Stats) stF
    , checkBool "fetch error leaves no cache file" cacheFAbsent s!"{cacheF}"
    , checkBool "fetch error performs no remote write, delete, or move"
        (putF.isEmpty && delF.isEmpty && moveF.isEmpty) "remote mutation recorded" ]

  -- wrong-size persistent cache file is repaired by a fetch
  let repairRoot := grpRoot / "repair"
  LeanIn.Task.Async.ofIO (ensureDir repairRoot)
  let remoteR ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaR ← LeanIn.Task.Async.ofIO newFakeMetadata
  LeanIn.Task.Async.ofIO (remoteR.seed scopeA ["dir", "file"] bytesA)
  let cacheR := (cachePath? { cacheRoot := repairRoot, blockingWorkers := 2 } scopeA
    ["dir", "file"]).getD ""
  LeanIn.Task.Async.ofIO (writeFixture cacheR (filledBytes 2 0x11))
  let svcR ← newService repairRoot remoteR metaR 2
  let _ ← putEntry svcR dirE
  let _ ← putEntry svcR fileE
  let dirNodeR ← lookupNode svcR scopeA 1 "dir"
  let fileNodeR ← lookupNode svcR scopeA dirNodeR "file"
  let rR ← sendReq svcR (openReq scopeA fileNodeR 0)
  let fetchR ← LeanIn.Task.Async.ofIO remoteR.fetchCalls
  let fileR ← LeanIn.Task.Async.ofIO (fileHasBytes cacheR bytesA)
  let stR ← statsOf svcR
  let noTmpR ← LeanIn.Task.Async.ofIO (noTmpUnder repairRoot)
  let cases := cases ++
    [ checkBool "wrong-size cache file causes fetch and open success"
        (openOutMatches rR 1 7) (describeResult rR)
    , checkEq "wrong-size cache file performs one fetch" (1 : Nat) fetchR.length
    , checkBool "wrong-size cache file rewritten with fetched bytes" fileR s!"{cacheR}"
    , checkEq "wrong-size cache file stats"
        ({ fetches := 1, cacheHits := 0, fetchFailures := 0 } : Stats) stR
    , checkBool "wrong-size repair leaves no temp file" noTmpR "temp file present" ]
  pure cases

private def wp2Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp2Cases root
  pure { name := "WP2", cases := cases }

-- WP3 --------------------------------------------------------------------------------------

private def wp3Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP3"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let original := ByteArray.mk #[10, 20, 30, 40, 50]
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  LeanIn.Task.Async.ofIO (remote.seed scopeA ["data", "blob"] original)
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let _ ← putEntry svc (dirEntry ["data"] 0x1ed 0 0)
  let _ ← putEntry svc (backingEntry ["data", "blob"] 42 5 0x1b6 1000 1000)
  let dataNode ← lookupNode svc scopeA 1 "data"
  let blobNode ← lookupNode svc scopeA dataNode "blob"
  let cacheFile := (cachePath? config scopeA ["data", "blob"]).getD ""
  let cases0 : List CheckCase := []

  -- 1: write-intent open promotes backing to writable virtual after download
  let r1 ← sendReq svc (openReq scopeA blobNode 0x1)
  let fetch1 ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let st1 ← statsOf svc
  let file1 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheFile original)
  let put1 ← LeanIn.Task.Async.ofIO remote.putCalls
  let cases := cases0 ++
    [ checkBool "write-intent open promotes backing to virtual open fh1"
        (openOutMatches r1 1 0) (describeResult r1)
    , checkEq "promotion downloads once" (1 : Nat) fetch1.length
    , checkEq "promotion performs no write-through"
        ({ fetches := 1, writeThroughs := 0, writeThroughFailures := 0 } : Stats) st1
    , checkBool "promotion persists original bytes" file1 s!"{cacheFile}"
    , checkEq "promotion performs no remote put" (0 : Nat) put1.length ]

  -- 2: read open after promotion pins the snapshot
  let r2 ← sendReq svc (openReq scopeA blobNode 0)
  let rd2 ← sendReq svc (readReq scopeA blobNode 2 0 16)
  let cases := cases ++
    [ checkBool "read open after promotion grants virtual fh2"
        (openOutMatches r2 2 0) (describeResult r2)
    , checkEq "read open after promotion returns pinned original bytes"
        (some original) (dataOut? rd2) ]

  -- 3: overwrite write through
  let w3Data := ByteArray.mk #[99, 100]
  let w3 ← sendReq svc (writeReq scopeA blobNode 1 1 w3Data)
  let expected3 := ByteArray.mk #[10, 99, 100, 40, 50]
  let put3 ← LeanIn.Task.Async.ofIO remote.putCalls
  let rec3 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["data", "blob"])
  let file3 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheFile expected3)
  let st3 ← statsOf svc
  let rdPinned3 ← sendReq svc (readReq scopeA blobNode 2 0 16)
  let rdLive3 ← sendReq svc (readReq scopeA blobNode 1 0 16)
  let cases := cases ++
    [ checkEq "WRITE overwrite reply size 2" (some (2 : UInt32))
        ((writeOut? w3).map (fun w => w.size))
    , checkEq "WRITE overwrite remote put exact bytes"
        ([{ scope := scopeA, path := ["data", "blob"], data := expected3 }] : List PutCall) put3
    , checkOptBytesEq "WRITE overwrite remote record bytes" (some expected3) rec3
    , checkBool "WRITE overwrite cache file bytes" file3 s!"{cacheFile}"
    , checkEq "WRITE overwrite increments writeThroughs"
        ({ fetches := 1, writeThroughs := 1, writeThroughFailures := 0 } : Stats) st3
    , checkEq "pinned read handle unchanged after write" (some original) (dataOut? rdPinned3)
    , checkEq "writable handle reads live content" (some expected3) (dataOut? rdLive3) ]

  -- 4: gap zero-fill write through
  let w4Data := ByteArray.mk #[55, 66]
  let w4 ← sendReq svc (writeReq scopeA blobNode 1 7 w4Data)
  let expected4 := ByteArray.mk #[10, 99, 100, 40, 50, 0, 0, 55, 66]
  let put4 ← LeanIn.Task.Async.ofIO remote.putCalls
  let rec4 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["data", "blob"])
  let file4 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheFile expected4)
  let st4 ← statsOf svc
  let cases := cases ++
    [ checkEq "WRITE gap reply size 2" (some (2 : UInt32))
        ((writeOut? w4).map (fun w => w.size))
    , checkEq "WRITE gap remote put exact bytes"
        (List.drop 1 (List.take 2 put4))
        ([{ scope := scopeA, path := ["data", "blob"], data := expected4 }] : List PutCall)
    , checkOptBytesEq "WRITE gap remote record bytes" (some expected4) rec4
    , checkBool "WRITE gap cache file bytes" file4 s!"{cacheFile}"
    , checkEq "WRITE gap increments writeThroughs"
        ({ fetches := 1, writeThroughs := 2, writeThroughFailures := 0 } : Stats) st4 ]

  -- 5: append open does not mutate or write through
  let r5 ← sendReq svc (openReq scopeA blobNode 0x401)
  let put5 ← LeanIn.Task.Async.ofIO remote.putCalls
  let st5 ← statsOf svc
  let cases := cases ++
    [ checkBool "append open grants writable fh3"
        (openOutMatches r5 3 0) (describeResult r5)
    , checkEq "append open performs no put" (2 : Nat) put5.length
    , checkEq "append open performs no write-through"
        ({ fetches := 1, writeThroughs := 2, writeThroughFailures := 0 } : Stats) st5 ]

  -- 6: append write ignores offset and writes through at EOF
  let w6Data := ByteArray.mk #[77, 88]
  let w6 ← sendReq svc (writeReq scopeA blobNode 3 0 w6Data)
  let expected6 := ByteArray.mk #[10, 99, 100, 40, 50, 0, 0, 55, 66, 77, 88]
  let put6 ← LeanIn.Task.Async.ofIO remote.putCalls
  let rec6 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["data", "blob"])
  let file6 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheFile expected6)
  let st6 ← statsOf svc
  let cases := cases ++
    [ checkEq "WRITE append reply size 2" (some (2 : UInt32))
        ((writeOut? w6).map (fun w => w.size))
    , checkEq "WRITE append remote put exact bytes"
        (List.drop 2 (List.take 3 put6))
        ([{ scope := scopeA, path := ["data", "blob"], data := expected6 }] : List PutCall)
    , checkOptBytesEq "WRITE append remote record bytes" (some expected6) rec6
    , checkBool "WRITE append cache file bytes" file6 s!"{cacheFile}"
    , checkEq "WRITE append increments writeThroughs"
        ({ fetches := 1, writeThroughs := 3, writeThroughFailures := 0 } : Stats) st6 ]

  -- 7: empty write is a no-op
  let w7 ← sendReq svc (writeReq scopeA blobNode 1 0 (ByteArray.mk #[]))
  let put7 ← LeanIn.Task.Async.ofIO remote.putCalls
  let st7 ← statsOf svc
  let cases := cases ++
    [ checkEq "empty WRITE reply size 0" (some (0 : UInt32))
        ((writeOut? w7).map (fun w => w.size))
    , checkEq "empty WRITE performs no put" (3 : Nat) put7.length
    , checkEq "empty WRITE performs no write-through"
        ({ fetches := 1, writeThroughs := 3, writeThroughFailures := 0 } : Stats) st7 ]

  -- 8: O_TRUNC open truncates and writes through empty bytes
  let r8 ← sendReq svc (openReq scopeA blobNode 0x201)
  let expected8 := ByteArray.mk #[]
  let put8 ← LeanIn.Task.Async.ofIO remote.putCalls
  let rec8 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["data", "blob"])
  let file8 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheFile expected8)
  let st8 ← statsOf svc
  let rdPinned8 ← sendReq svc (readReq scopeA blobNode 2 0 16)
  let rdTrunc8 ← sendReq svc (readReq scopeA blobNode 4 0 16)
  let cases := cases ++
    [ checkBool "O_TRUNC open grants writable fh4"
        (openOutMatches r8 4 0) (describeResult r8)
    , checkEq "O_TRUNC open writes through empty bytes"
        (List.drop 3 (List.take 4 put8))
        ([{ scope := scopeA, path := ["data", "blob"], data := expected8 }] : List PutCall)
    , checkOptBytesEq "O_TRUNC remote record empty" (some expected8) rec8
    , checkBool "O_TRUNC cache file empty" file8 s!"{cacheFile}"
    , checkEq "O_TRUNC open increments writeThroughs"
        ({ fetches := 1, writeThroughs := 4, writeThroughFailures := 0 } : Stats) st8
    , checkEq "pinned read handle still original after truncate"
        (some original) (dataOut? rdPinned8)
    , checkEq "truncate write handle reads empty" (some expected8) (dataOut? rdTrunc8) ]

  -- 9: write after truncate
  let w9Data := ByteArray.mk #[1, 2, 3]
  let w9 ← sendReq svc (writeReq scopeA blobNode 4 0 w9Data)
  let put9 ← LeanIn.Task.Async.ofIO remote.putCalls
  let rec9 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["data", "blob"])
  let file9 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheFile w9Data)
  let st9 ← statsOf svc
  let cases := cases ++
    [ checkEq "WRITE after truncate reply size 3" (some (3 : UInt32))
        ((writeOut? w9).map (fun w => w.size))
    , checkEq "WRITE after truncate remote put bytes"
        (List.drop 4 (List.take 5 put9))
        ([{ scope := scopeA, path := ["data", "blob"], data := w9Data }] : List PutCall)
    , checkOptBytesEq "WRITE after truncate remote record" (some w9Data) rec9
    , checkBool "WRITE after truncate cache file" file9 s!"{cacheFile}"
    , checkEq "WRITE after truncate writeThroughs"
        ({ fetches := 1, writeThroughs := 5, writeThroughFailures := 0 } : Stats) st9 ]

  -- 10: SETATTR truncate writes through
  let sa := setattrSizeIn fattrSize 1 0
  let r10 ← sendReq svc (setattrReq scopeA blobNode sa)
  let expected10 := ByteArray.mk #[1]
  let put10 ← LeanIn.Task.Async.ofIO remote.putCalls
  let rec10 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["data", "blob"])
  let file10 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheFile expected10)
  let st10 ← statsOf svc
  let rd10 ← sendReq svc (readReq scopeA blobNode 4 0 16)
  let open11 ← sendReq svc (openReq scopeA blobNode 0)
  let rd11 ← sendReq svc (readReq scopeA blobNode 5 0 16)
  let noTmp ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let cases := cases ++
    [ checkBool "SETATTR truncate replies attr with size 1"
        ((attrOut? r10).map (fun a => a.attr.size) == some 1) (describeResult r10)
    , checkEq "SETATTR truncate remote put bytes"
        (List.drop 5 (List.take 6 put10))
        ([{ scope := scopeA, path := ["data", "blob"], data := expected10 }] : List PutCall)
    , checkOptBytesEq "SETATTR truncate remote record" (some expected10) rec10
    , checkBool "SETATTR truncate cache file bytes" file10 s!"{cacheFile}"
    , checkEq "SETATTR truncate writeThroughs"
        ({ fetches := 1, writeThroughs := 6, writeThroughFailures := 0 } : Stats) st10
    , checkEq "writable handle reads truncated content" (some expected10) (dataOut? rd10)
    , checkBool "new read open after truncate grants fh5"
        (openOutMatches open11 5 0) (describeResult open11)
    , checkEq "new read open snapshot is truncated content" (some expected10)
        (dataOut? rd11)
    , checkEq "final remote put call count" (6 : Nat) put10.length
    , checkBool "no temp file remains" noTmp "temp file present" ]
  pure cases

private def wp3Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp3Cases root
  pure { name := "WP3", cases := cases }

-- WP4 --------------------------------------------------------------------------------------

private def wp4Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP4"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let rootEntry := dirEntry [] 0x1ed 1000 1000 true
  let _ ← putEntry svc rootEntry
  let cases0 : List CheckCase := []

  -- CREATE file and write through initial empty bytes
  let r1 ← sendReq svc (createReq scopeA 1 "file.txt" 0x1 0x1b6)
  let cases := cases0 ++
    [ checkBool "CREATE returns entry and writable open fh1"
        (match createOut? r1 with
          | some (e, o) => e.nodeid != 0 && o.fh == 1 && o.backingId == 0
          | none => false) (describeResult r1) ]
  let fileN := (match createOut? r1 with | some (e, _) => e.nodeid | none => 0)
  let fileFh := (match createOut? r1 with | some (_, o) => o.fh | none => 0)
  let rec1 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["file.txt"])
  let cacheFileTxt := (cachePath? config scopeA ["file.txt"]).getD ""
  let file1 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheFileTxt (ByteArray.mk #[]))
  let put1 ← LeanIn.Task.Async.ofIO remote.putCalls
  let st1 ← statsOf svc
  let cases := cases ++
    [ checkEq "CREATE writes through empty remote record" (some (ByteArray.mk #[])) rec1
    , checkBool "CREATE writes empty cache file" file1 s!"{cacheFileTxt}"
    , checkEq "CREATE performs one remote put"
        ([{ scope := scopeA, path := ["file.txt"], data := ByteArray.mk #[] }] : List PutCall)
        put1
    , checkEq "CREATE increments writeThroughs" (1 : Nat) st1.writeThroughs ]

  -- WRITE creates content
  let hello := utf8Bytes "hello"
  let w2 ← sendReq svc (writeReq scopeA fileN fileFh 0 hello)
  let rec2 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["file.txt"])
  let file2 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheFileTxt hello)
  let put2 ← LeanIn.Task.Async.ofIO remote.putCalls
  let st2 ← statsOf svc
  let cases := cases ++
    [ checkEq "WRITE to created handle reply size 5"
        ((writeOut? w2).map (fun w => w.size)) (some (5 : UInt32))
    , checkOptBytesEq "WRITE updates remote record" (some hello) rec2
    , checkBool "WRITE updates cache file" file2 s!"{cacheFileTxt}"
    , checkEq "WRITE second remote put" (2 : Nat) put2.length
    , checkEq "WRITE writeThroughs" (2 : Nat) st2.writeThroughs ]

  -- FLUSH and FSYNC delegate without mutation
  let f3 ← sendReq svc (flushReq scopeA fileN fileFh)
  let fs3a ← sendReq svc (fsyncReq scopeA fileN fileFh 0)
  let fs3b ← sendReq svc (fsyncReq scopeA fileN fileFh 1)
  let fs3c ← sendReq svc (fsyncReq scopeA fileN fileFh 2)
  let put3 ← LeanIn.Task.Async.ofIO remote.putCalls
  let st3 ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "FLUSH open handle ok empty" f3
    , checkOkEmpty "FSYNC flags 0 ok empty" fs3a
    , checkOkEmpty "FSYNC data-sync flag ok empty" fs3b
    , checkErr "FSYNC invalid flag returns inval" .inval fs3c
    , checkEq "FLUSH/FSYNC perform no remote put" (2 : Nat) put3.length
    , checkEq "FLUSH/FSYNC do not change writeThroughs" (2 : Nat) st3.writeThroughs ]

  -- MKDIR creates directory without remote put
  let r4 ← sendReq svc (mkdirReq scopeA 1 "dir")
  let dirN := (match entryOut? r4 with | some e => e.nodeid | none => 0)
  let put4 ← LeanIn.Task.Async.ofIO remote.putCalls
  let st4 ← statsOf svc
  let cases := cases ++
    [ checkBool "MKDIR returns directory entry"
        (match entryOut? r4 with
          | some e => e.nodeid != 0 && (e.attr.mode &&& 0x4000) != 0
          | none => false) (describeResult r4)
    , checkEq "MKDIR performs no remote put" (2 : Nat) put4.length
    , checkEq "MKDIR does not change writeThroughs" (2 : Nat) st4.writeThroughs ]

  -- CREATE inside directory
  let r5 ← sendReq svc (createReq scopeA dirN "nested.txt" 0x1 0x1b6)
  let nestedN := (match entryOut? r5 with | some e => e.nodeid | none => 0)
  let nestedFh := (match createOut? r5 with | some (_, o) => o.fh | none => 0)
  let rec5 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["dir", "nested.txt"])
  let cacheNested := (cachePath? config scopeA ["dir", "nested.txt"]).getD ""
  let file5 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheNested (ByteArray.mk #[]))
  let put5 ← LeanIn.Task.Async.ofIO remote.putCalls
  let st5 ← statsOf svc
  let cases := cases ++
    [ checkBool "CREATE nested file returns entry and fh2"
        (match createOut? r5 with
          | some (e, o) => e.nodeid != 0 && o.fh == 2
          | none => false) (describeResult r5)
    , checkOptBytesEq "CREATE nested puts empty remote record"
        (some (ByteArray.mk #[])) rec5
    , checkBool "CREATE nested writes empty cache file" file5 s!"{cacheNested}"
    , checkEq "CREATE nested third remote put" (3 : Nat) put5.length
    , checkEq "CREATE nested writeThroughs" (3 : Nat) st5.writeThroughs ]

  -- WRITE nested file
  let abc := utf8Bytes "abc"
  let w6 ← sendReq svc (writeReq scopeA nestedN nestedFh 0 abc)
  let rec6 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["dir", "nested.txt"])
  let file6 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheNested abc)
  let put6 ← LeanIn.Task.Async.ofIO remote.putCalls
  let st6 ← statsOf svc
  let cases := cases ++
    [ checkEq "WRITE nested reply size 3"
        ((writeOut? w6).map (fun w => w.size)) (some (3 : UInt32))
    , checkOptBytesEq "WRITE nested updates remote" (some abc) rec6
    , checkBool "WRITE nested updates cache" file6 s!"{cacheNested}"
    , checkEq "WRITE nested fourth remote put" (4 : Nat) put6.length
    , checkEq "WRITE nested writeThroughs" (4 : Nat) st6.writeThroughs ]

  -- RMDIR nonempty refused
  let r7 ← sendReq svc (rmdirReq scopeA 1 "dir")
  let del7 ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let st7 ← statsOf svc
  let cases := cases ++
    [ checkErr "RMDIR nonempty returns notempty" .notempty r7
    , checkEq "RMDIR nonempty performs no remote delete" (0 : Nat) del7.length
    , checkEq "RMDIR nonempty does not change writeThroughs" (4 : Nat) st7.writeThroughs ]

  -- UNLINK nested file deletes remote and cache file
  let r8 ← sendReq svc (unlinkReq scopeA dirN "nested.txt")
  let rec8 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["dir", "nested.txt"])
  let cacheNestedAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cacheNested)
  let del8 ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let st8 ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "UNLINK nested ok empty" r8
    , checkEq "UNLINK nested deletes remote record" (none : Option ByteArray) rec8
    , checkBool "UNLINK nested removes cache file" cacheNestedAbsent s!"{cacheNested}"
    , checkEq "UNLINK nested delete call"
        ([{ scope := scopeA, path := ["dir", "nested.txt"] }] : List DeleteCall) del8
    , checkEq "UNLINK nested writeThroughs" (5 : Nat) st8.writeThroughs ]

  -- RMDIR empty directory removes cache tree
  let r9 ← sendReq svc (rmdirReq scopeA 1 "dir")
  let cacheDir := (cachePath? config scopeA ["dir"]).getD ""
  let cacheDirAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cacheDir)
  let del9 ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let st9 ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "RMDIR empty ok empty" r9
    , checkBool "RMDIR removes directory cache tree" cacheDirAbsent s!"{cacheDir}"
    , checkEq "RMDIR empty performs no extra remote delete" (1 : Nat) del9.length
    , checkEq "RMDIR empty does not change writeThroughs" (5 : Nat) st9.writeThroughs ]

  -- RENAME write-through move and cache move
  let r10 ← sendReq svc (renameReq scopeA 1 1 "file.txt" "renamed.txt")
  let recOld10 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["file.txt"])
  let recNew10 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["renamed.txt"])
  let cacheRenamed := (cachePath? config scopeA ["renamed.txt"]).getD ""
  let oldAbsent10 ← LeanIn.Task.Async.ofIO (pathAbsent cacheFileTxt)
  let newBytes10 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheRenamed hello)
  let move10 ← LeanIn.Task.Async.ofIO remote.moveCalls
  let st10 ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "RENAME ok empty" r10
    , checkEq "RENAME removes old remote record" (none : Option ByteArray) recOld10
    , checkOptBytesEq "RENAME moves remote record bytes" (some hello) recNew10
    , checkBool "RENAME removes old cache file" oldAbsent10 s!"{cacheFileTxt}"
    , checkBool "RENAME moves cache file bytes" newBytes10 s!"{cacheRenamed}"
    , checkEq "RENAME remote move call"
        ([{ scope := scopeA, fromPath := ["file.txt"], toPath := ["renamed.txt"] }] :
          List MoveCall) move10
    , checkEq "RENAME writeThroughs" (6 : Nat) st10.writeThroughs ]

  -- CREATE target for RENAME2 overwrite check
  let r11 ← sendReq svc (createReq scopeA 1 "other.txt" 0x1 0x1b6)
  let otherN := (match entryOut? r11 with | some e => e.nodeid | none => 0)
  let _ := otherN
  let put11 ← LeanIn.Task.Async.ofIO remote.putCalls
  let st11 ← statsOf svc
  let cases := cases ++
    [ checkBool "CREATE other file returns node"
        (match createOut? r11 with | some (e, _) => e.nodeid != 0 | none => false)
        (describeResult r11)
    , checkEq "CREATE other fifth remote put" (5 : Nat) put11.length
    , checkEq "CREATE other writeThroughs" (7 : Nat) st11.writeThroughs ]

  -- RENAME2 noreplace refused
  let r12 ← sendReq svc (rename2Req scopeA 1 1 1 "renamed.txt" "other.txt")
  let move12 ← LeanIn.Task.Async.ofIO remote.moveCalls
  let recOther12 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["other.txt"])
  let st12 ← statsOf svc
  let cases := cases ++
    [ checkErr "RENAME2 noreplace existing target returns exist" .exist r12
    , checkEq "RENAME2 noreplace performs no move" (1 : Nat) move12.length
    , checkOptBytesEq "RENAME2 noreplace leaves target remote unchanged"
        (some (ByteArray.mk #[])) recOther12
    , checkEq "RENAME2 noreplace does not change writeThroughs" (7 : Nat) st12.writeThroughs ]

  -- RENAME2 overwrite target
  let r13 ← sendReq svc (rename2Req scopeA 1 1 0 "renamed.txt" "other.txt")
  let recRenamed13 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["renamed.txt"])
  let recOther13 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["other.txt"])
  let cacheOther := (cachePath? config scopeA ["other.txt"]).getD ""
  let cacheRenamedAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cacheRenamed)
  let otherBytes ← LeanIn.Task.Async.ofIO (fileHasBytes cacheOther hello)
  let move13 ← LeanIn.Task.Async.ofIO remote.moveCalls
  let st13 ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "RENAME2 overwrite ok empty" r13
    , checkEq "RENAME2 overwrite removes old remote" (none : Option ByteArray) recRenamed13
    , checkOptBytesEq "RENAME2 overwrite moves bytes" (some hello) recOther13
    , checkBool "RENAME2 overwrite removes old cache" cacheRenamedAbsent s!"{cacheRenamed}"
    , checkBool "RENAME2 overwrite moves cache bytes" otherBytes s!"{cacheOther}"
    , checkEq "RENAME2 overwrite second move call"
        ([{ scope := scopeA, fromPath := ["file.txt"], toPath := ["renamed.txt"] },
          { scope := scopeA, fromPath := ["renamed.txt"], toPath := ["other.txt"] }] :
          List MoveCall) move13
    , checkEq "RENAME2 overwrite writeThroughs" (8 : Nat) st13.writeThroughs ]

  -- directory rename propagates child file move
  let r14 ← sendReq svc (mkdirReq scopeA 1 "mvd")
  let mvdN := (match entryOut? r14 with | some e => e.nodeid | none => 0)
  let r15 ← sendReq svc (createReq scopeA mvdN "a.txt" 0x1 0x1b6)
  let aN := (match entryOut? r15 with | some e => e.nodeid | none => 0)
  let aFh := (match createOut? r15 with | some (_, o) => o.fh | none => 0)
  let xyz := utf8Bytes "xyz"
  let _ ← sendReq svc (writeReq scopeA aN aFh 0 xyz)
  let st15 ← statsOf svc
  let r16 ← sendReq svc (renameReq scopeA 1 1 "mvd" "newdir")
  let recOld16 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["mvd", "a.txt"])
  let recNew16 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["newdir", "a.txt"])
  let cacheOldDir := (cachePath? config scopeA ["mvd"]).getD ""
  let cacheNewFile := (cachePath? config scopeA ["newdir", "a.txt"]).getD ""
  let oldDirAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cacheOldDir)
  let newFileBytes ← LeanIn.Task.Async.ofIO (fileHasBytes cacheNewFile xyz)
  let move16 ← LeanIn.Task.Async.ofIO remote.moveCalls
  let lookup16 ← sendReq svc (lookupReq scopeA 1 "newdir")
  let st16 ← statsOf svc
  let cases := cases ++
    [ checkEq "directory create/writeThroughs before rename" (10 : Nat) st15.writeThroughs
    , checkOkEmpty "directory RENAME ok empty" r16
    , checkEq "directory RENAME removes old child remote" (none : Option ByteArray) recOld16
    , checkOptBytesEq "directory RENAME moves child remote bytes" (some xyz) recNew16
    , checkBool "directory RENAME removes old cache tree" oldDirAbsent s!"{cacheOldDir}"
    , checkBool "directory RENAME moves child cache bytes" newFileBytes s!"{cacheNewFile}"
    , checkEq "directory RENAME third move call"
        ([{ scope := scopeA, fromPath := ["mvd", "a.txt"], toPath := ["newdir", "a.txt"] }] :
          List MoveCall)
        (List.drop 2 (List.take 3 move16))
    , checkBool "directory RENAME lookup of new directory succeeds"
        ((entryOut? lookup16).isSome) (describeResult lookup16)
    , checkEq "directory RENAME writeThroughs" (11 : Nat) st16.writeThroughs ]

  -- refused mutations leave remote, cache, and counters unchanged
  let r17 ← sendReq svc (unlinkReq scopeA 1 "missing")
  let r18 ← sendReq svc (rmdirReq scopeA 1 "other.txt")
  let r19 ← sendReq svc (createReq scopeA 1 "other.txt" 0x1 0x1b6)
  let put17 ← LeanIn.Task.Async.ofIO remote.putCalls
  let del17 ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let move17 ← LeanIn.Task.Async.ofIO remote.moveCalls
  let st17 ← statsOf svc
  let cases := cases ++
    [ checkErr "UNLINK missing returns noent" .noent r17
    , checkErr "RMDIR file returns notdir" .notdir r18
    , checkErr "CREATE existing returns exist" .exist r19
    , checkEq "refused mutations perform no remote put" (7 : Nat) put17.length
    , checkEq "refused mutations perform no remote delete" (1 : Nat) del17.length
    , checkEq "refused mutations perform no remote move" (3 : Nat) move17.length
    , checkEq "refused mutations do not change writeThroughs" (11 : Nat) st17.writeThroughs
    , checkEq "refused mutations do not change writeThroughFailures"
        (0 : Nat) st17.writeThroughFailures ]
  pure cases

private def wp4Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp4Cases root
  pure { name := "WP4", cases := cases }

-- WP5 --------------------------------------------------------------------------------------

private def wp5Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP5"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let metadata1 : Provider.Metadata :=
    { version := 1, entries := [("b", "2"), ("a", "1")] }
  let metadata2 : Provider.Metadata :=
    { version := 2, entries := [("c", "3")] }
  let rendered1 := Provider.Metadata.renderJson metadata1
  let rendered2 := Provider.Metadata.renderJson metadata2
  LeanIn.Task.Async.ofIO (metaSrc.putResponse scopeA ["meta"] metadata1)
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let _ ← putEntry svc (dirEntry ["meta"] 0x1ed 1000 1000 true .mode)
  let metadataPath := metadataStoragePath ["meta"]
  let metadataCache := (cachePath? config scopeA metadataPath).getD ""
  let metaNode ← lookupNode svc scopeA 1 "meta"
  let cases0 : List CheckCase := []

  -- policy denial on metadata path grants no metadata load, persist, or file
  let _ ← putPolicyCall svc metadataPath (.deny .perm)
  let rDeny ← sendReq svc (lookupReq scopeA metaNode ".metadata.json")
  let stDeny ← statsOf svc
  let metaCallsDeny ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cacheAbsentDeny ← LeanIn.Task.Async.ofIO (pathAbsent metadataCache)
  let cases := cases0 ++
    [ checkErr "metadata policy deny returns perm" .perm rDeny
    , checkEq "metadata deny loads nothing" (0 : Nat) metaCallsDeny.length
    , checkEq "metadata deny persists nothing"
        ({ metadataLoads := 0, metadataPersists := 0, permissionRefusals := 1 } : Stats) stDeny
    , checkBool "metadata deny leaves no cache file" cacheAbsentDeny s!"{metadataCache}" ]

  -- restore policy; lookup metadata renders and persists
  let _ ← putPolicyCall svc metadataPath .mode
  let rLookup ← sendReq svc (lookupReq scopeA metaNode ".metadata.json")
  let mdNode := nodeIdOrZero rLookup
  let st1 ← statsOf svc
  let metaCalls1 ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cache1 ← LeanIn.Task.Async.ofIO (fileHasBytes metadataCache rendered1)
  let cases := cases ++
    [ checkBool "LOOKUP metadata returns entry node"
        (mdNode != 0) (describeResult rLookup)
    , checkEq "metadata lookup loads once"
        ([{ scope := scopeA, dir := ["meta"] }] : List MetaCall) metaCalls1
    , checkBool "metadata lookup persists once"
        (st1.metadataLoads == 1 && st1.metadataPersists == 1)
        s!"loads {st1.metadataLoads} persists {st1.metadataPersists}"
    , checkBool "metadata cache file rendered bytes" cache1 s!"{metadataCache}" ]

  -- read open pins snapshot and READ returns rendered bytes
  let rOpen1 ← sendReq svc (openReq scopeA mdNode 0)
  let rd1 ← sendReq svc (readReq scopeA mdNode 1 0 4096)
  let st2 ← statsOf svc
  let cases := cases ++
    [ checkBool "metadata read open grants fh1 backingId0"
        (openOutMatches rOpen1 1 0) (describeResult rOpen1)
    , checkEq "metadata READ returns rendered1" (some rendered1) (dataOut? rd1)
    , checkBool "metadata open reloads source but persists once"
        (st2.metadataLoads == 2 && st2.metadataPersists == 1)
        s!"loads {st2.metadataLoads} persists {st2.metadataPersists}" ]

  -- READDIR lists .metadata.json as virtual file
  let dOpen ← sendReq svc (opendirReq scopeA metaNode 0)
  let dFh := match openOut? dOpen with | some o => o.fh | none => 0
  let dRead ← sendReq svc (readdirReq scopeA metaNode dFh 0 4096)
  let _ ← sendReq svc (releasedirReq scopeA metaNode dFh)
  let entries := (dirOut? dRead).getD []
  let mdDirent := findDirent ".metadata.json" entries
  let st3 ← statsOf svc
  let cases := cases ++
    [ checkBool "READDIR includes .metadata.json dirent type 8"
        (match mdDirent with | some d => d.direntType == 8 | none => false)
        s!"entries {repr entries}"
    , checkEq "READDIR does not load metadata" (2 : Nat) st3.metadataLoads ]

  -- metadata update via MetadataSource and putMetadata; old snapshot stays pinned
  LeanIn.Task.Async.ofIO (metaSrc.putResponse scopeA ["meta"] metadata2)
  let _ ← putMetadataCall svc scopeA ["meta"] metadata2
  let cacheGone ← LeanIn.Task.Async.ofIO (pathAbsent metadataCache)
  let rGet ← sendReq svc (getattrReq scopeA mdNode)
  let cache2 ← LeanIn.Task.Async.ofIO (fileHasBytes metadataCache rendered2)
  let st4 ← statsOf svc
  let rdOld ← sendReq svc (readReq scopeA mdNode 1 0 4096)
  let rOpen2 ← sendReq svc (openReq scopeA mdNode 0)
  let rd2 ← sendReq svc (readReq scopeA mdNode 2 0 4096)
  let st5 ← statsOf svc
  let cases := cases ++
    [ checkBool "putMetadata removes stale cache file" cacheGone s!"{metadataCache}"
    , checkBool "GETATTR metadata resolves updated entry"
        ((attrOut? rGet).isSome) (describeResult rGet)
    , checkBool "metadata cache updated to rendered2" cache2 s!"{metadataCache}"
    , checkBool "metadata update persisted second time"
        (st4.metadataLoads == 3 && st4.metadataPersists == 2)
        s!"loads {st4.metadataLoads} persists {st4.metadataPersists}"
    , checkEq "old metadata read handle keeps pinned snapshot"
        (some rendered1) (dataOut? rdOld)
    , checkBool "new metadata read open grants fh2"
        (openOutMatches rOpen2 2 0) (describeResult rOpen2)
    , checkEq "new metadata read handle reads rendered2"
        (some rendered2) (dataOut? rd2)
    , checkBool "second metadata open does not rewrite file"
        (st5.metadataLoads == 4 && st5.metadataPersists == 2)
        s!"loads {st5.metadataLoads} persists {st5.metadataPersists}" ]

  -- write-intent open of metadata refused before metadata work
  let stBefore ← statsOf svc
  let rW1 ← sendReq svc (openReq scopeA mdNode 0x1)
  let stAfter ← statsOf svc
  let cacheStill ← LeanIn.Task.Async.ofIO (fileHasBytes metadataCache rendered2)
  let fetchCallsW ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putCallsW ← LeanIn.Task.Async.ofIO remote.putCalls
  let rW2 ← sendReq svc (openReq scopeA mdNode 0x201)
  let stAfter2 ← statsOf svc
  let cases := cases ++
    [ checkErr "write-intent metadata open returns rofs" .rofs rW1
    , checkEq "write-intent metadata open increments metadataRefusals"
        (stBefore.metadataRefusals + 1) stAfter.metadataRefusals
    , checkEq "write-intent metadata open performs no metadata load"
        stBefore.metadataLoads stAfter.metadataLoads
    , checkEq "write-intent metadata open performs no metadata persist"
        stBefore.metadataPersists stAfter.metadataPersists
    , checkEq "write-intent metadata open does not increment permissionRefusals"
        stBefore.permissionRefusals stAfter.permissionRefusals
    , checkBool "write-intent metadata open leaves cache file unchanged"
        cacheStill s!"{metadataCache}"
    , checkBool "write-intent metadata open performs no remote work"
        (fetchCallsW.isEmpty && putCallsW.isEmpty) "remote calls recorded"
    , checkErr "O_TRUNC metadata open returns rofs" .rofs rW2
    , checkEq "O_TRUNC metadata open increments metadataRefusals"
        (stBefore.metadataRefusals + 2) stAfter2.metadataRefusals
    , checkEq "O_TRUNC metadata open performs no metadata load"
        stBefore.metadataLoads stAfter2.metadataLoads ]

  -- unlink metadata refused and cache unchanged
  let rUnlink ← sendReq svc (unlinkReq scopeA metaNode ".metadata.json")
  let cacheAfterUnlink ← LeanIn.Task.Async.ofIO (fileHasBytes metadataCache rendered2)
  let cases := cases ++
    [ checkErr "UNLINK metadata returns rofs" .rofs rUnlink
    , checkBool "UNLINK metadata leaves cache file unchanged"
        cacheAfterUnlink s!"{metadataCache}" ]
  pure cases

private def wp5Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp5Cases root
  pure { name := "WP5", cases := cases }

-- WP6 --------------------------------------------------------------------------------------

private def wp6Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP6"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let backingBytes := ByteArray.mk #[1, 2, 3, 4]
  LeanIn.Task.Async.ofIO (remote.seed scopeA ["perm", "bfile"] backingBytes)
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let _ ← putEntry svc (dirEntry ["perm"] 0x1ed 1000 1000 true .mode)
  let _ ← putEntry svc (backingEntry ["perm", "bfile"] 5 4 0x180 1000 1000 .mode)
  let _ ← putShadow svc (virtualEntry ["perm", "vfile"] (ByteArray.mk #[1, 2, 3])
    0x180 1000 1000 true 1 .allow)
  let _ ← putEntry svc (virtualEntry ["perm", "rovirt"] (ByteArray.mk #[1])
    0x1b6 1000 1000 false 1 .allow)
  let dirNode ← lookupNode svc scopeA 1 "perm"
  let bNode ← lookupNode svc scopeA dirNode "bfile"
  let vNode ← lookupNode svc scopeA dirNode "vfile"
  let roNode ← lookupNode svc scopeA dirNode "rovirt"
  let cacheB := (cachePath? config scopeA ["perm", "bfile"]).getD ""
  let cacheV := (cachePath? config scopeA ["perm", "vfile"]).getD ""
  let cases0 : List CheckCase := []

  -- backing write denied by policy before fetch
  let _ ← putPolicyCall svc ["perm", "bfile"] (.deny .rofs)
  let stB0 ← statsOf svc
  let rDenyB ← sendReq svc (openReq scopeA bNode 0x1)
  let stB1 ← statsOf svc
  let fetchBDeny ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let cacheBDenyAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cacheB)
  let cases := cases0 ++
    [ checkErr "denied backing write-intent open returns rofs" .rofs rDenyB
    , checkEq "denied backing open increments permissionRefusals"
        (stB0.permissionRefusals + 1) stB1.permissionRefusals
    , checkEq "denied backing open performs no fetch" (0 : Nat) fetchBDeny.length
    , checkBool "denied backing open leaves no cache file" cacheBDenyAbsent s!"{cacheB}" ]

  -- allow policy then owner write-intent open fetches and promotes
  let _ ← putPolicyCall svc ["perm", "bfile"] (.allow)
  let rAllowB ← sendReq svc (openReq scopeA bNode 0x1)
  let fetchB1 ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let cacheB1 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheB backingBytes)
  let stB2 ← statsOf svc
  let cases := cases ++
    [ checkBool "allow-policy backing write open grants fh1"
        (openOutMatches rAllowB 1 0) (describeResult rAllowB)
    , checkEq "allow-policy backing write open fetches once" (1 : Nat) fetchB1.length
    , checkBool "allow-policy backing open persists cache bytes" cacheB1 s!"{cacheB}"
    , checkEq "allow-policy backing open performs no write-through"
        (0 : Nat) stB2.writeThroughs ]

  -- policy change to deny after open makes write denied with no mutation
  let _ ← putPolicyCall svc ["perm", "bfile"] (.deny .acces)
  let stW0 ← statsOf svc
  let rWriteDenyB ← sendReq svc (writeReq scopeA bNode 1 0 (ByteArray.mk #[9]))
  let stW1 ← statsOf svc
  let putW0 ← LeanIn.Task.Async.ofIO remote.putCalls
  let cases := cases ++
    [ checkErr "policy deny after open refuses WRITE with acces" .acces rWriteDenyB
    , checkEq "denied WRITE increments permissionRefusals"
        (stW0.permissionRefusals + 1) stW1.permissionRefusals
    , checkEq "denied WRITE performs no write-through"
        stW0.writeThroughs stW1.writeThroughs
    , checkEq "denied WRITE performs no remote put" (0 : Nat) putW0.length ]

  -- read open on backing denied by mode for other credential before fetch
  let _ ← putPolicyCall svc ["perm", "bfile"] .mode
  let fetchBeforeReadDeny ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let stRD0 ← statsOf svc
  let rReadDeny ← sendReq svc (openReq scopeOther bNode 0)
  let stRD1 ← statsOf svc
  let fetchAfterReadDeny ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let cases := cases ++
    [ checkErr "other read open on backing denied by mode" .acces rReadDeny
    , checkEq "denied read open increments permissionRefusals"
        (stRD0.permissionRefusals + 1) stRD1.permissionRefusals
    , checkEq "denied read open performs no fetch"
        fetchBeforeReadDeny.length fetchAfterReadDeny.length ]

  -- vfile policy changes: deny open, allow open, deny write after open, allow write
  let _ ← putPolicyCall svc ["perm", "vfile"] (.deny .perm)
  let stV0 ← statsOf svc
  let rDenyV ← sendReq svc (openReq scopeA vNode 0x1)
  let stV1 ← statsOf svc
  let cases := cases ++
    [ checkErr "policy-denied vfile write open returns perm" .perm rDenyV
    , checkEq "denied vfile open increments permissionRefusals"
        (stV0.permissionRefusals + 1) stV1.permissionRefusals
    , checkEq "denied vfile open performs no write-through"
        stV0.writeThroughs stV1.writeThroughs ]

  let _ ← putPolicyCall svc ["perm", "vfile"] (.allow)
  let rOpenV ← sendReq svc (openReq scopeA vNode 0x1)
  let cacheVAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cacheV)
  let cases := cases ++
    [ checkBool "allow-policy vfile write open grants fh2"
        (openOutMatches rOpenV 2 0) (describeResult rOpenV)
    , checkBool "vfile open without write performs no cache file" cacheVAbsent s!"{cacheV}" ]

  let _ ← putPolicyCall svc ["perm", "vfile"] (.deny .acces)
  let stV2 ← statsOf svc
  let rWriteDenyV ← sendReq svc (writeReq scopeA vNode 2 0 (ByteArray.mk #[9]))
  let stV3 ← statsOf svc
  let putVDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let rdVDeny ← sendReq svc (readReq scopeA vNode 2 0 16)
  let cases := cases ++
    [ checkErr "policy deny after open refuses vfile WRITE" .acces rWriteDenyV
    , checkEq "denied vfile WRITE increments permissionRefusals"
        (stV2.permissionRefusals + 1) stV3.permissionRefusals
    , checkEq "denied vfile WRITE performs no write-through"
        stV2.writeThroughs stV3.writeThroughs
    , checkEq "denied vfile WRITE performs no remote put" (0 : Nat) putVDeny.length
    , checkEq "denied vfile WRITE leaves content unchanged"
        (some (ByteArray.mk #[1, 2, 3])) (dataOut? rdVDeny) ]

  -- allow policy then successful write-through
  let _ ← putPolicyCall svc ["perm", "vfile"] (.allow)
  let rWriteV ← sendReq svc (writeReq scopeA vNode 2 0 (ByteArray.mk #[9]))
  let expectedV := ByteArray.mk #[9, 2, 3]
  let putV1 ← LeanIn.Task.Async.ofIO remote.putCalls
  let recV1 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["perm", "vfile"])
  let cacheV1 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheV expectedV)
  let stV4 ← statsOf svc
  let cases := cases ++
    [ checkEq "allowed vfile WRITE reply size 1"
        ((writeOut? rWriteV).map (fun w => w.size)) (some (1 : UInt32))
    , checkEq "allowed vfile WRITE remote put exact bytes"
        ([{ scope := scopeA, path := ["perm", "vfile"], data := expectedV }] :
          List PutCall) putV1
    , checkOptBytesEq "allowed vfile remote record" (some expectedV) recV1
    , checkBool "allowed vfile cache file" cacheV1 s!"{cacheV}"
    , checkEq "allowed vfile writeThroughs" (1 : Nat) stV4.writeThroughs ]

  -- read handle pinned; policy change after open affects next open
  let rReadV ← sendReq svc (openReq scopeA vNode 0)
  let _ ← putPolicyCall svc ["perm", "vfile"] (.deny .acces)
  let stV5 ← statsOf svc
  let rReadDenyV ← sendReq svc (openReq scopeA vNode 0)
  let stV6 ← statsOf svc
  let rdPinnedV ← sendReq svc (readReq scopeA vNode 3 0 16)
  let cases := cases ++
    [ checkBool "read open vfile grants pinned fh3"
        (openOutMatches rReadV 3 0) (describeResult rReadV)
    , checkErr "new read open denied after policy change" .acces rReadDenyV
    , checkEq "denied read open increments permissionRefusals"
        (stV5.permissionRefusals + 1) stV6.permissionRefusals
    , checkEq "pinned vfile read handle unchanged after policy deny"
        (some expectedV) (dataOut? rdPinnedV) ]

  -- mode denial for group credential on vfile
  let _ ← putPolicyCall svc ["perm", "vfile"] .mode
  let stM0 ← statsOf svc
  let rGroupDeny ← sendReq svc (openReq scopeGroup vNode 0x1)
  let stM1 ← statsOf svc
  let cases := cases ++
    [ checkErr "group write open on owner-only vfile denied" .acces rGroupDeny
    , checkEq "group denial increments permissionRefusals"
        (stM0.permissionRefusals + 1) stM1.permissionRefusals ]

  -- non-writable virtual refusal follows Fuse.Mem rofs
  let stRO0 ← statsOf svc
  let rRovirt ← sendReq svc (openReq scopeA roNode 0x1)
  let stRO1 ← statsOf svc
  let cases := cases ++
    [ checkErr "non-writable virtual write open returns rofs" .rofs rRovirt
    , checkEq "non-writable virtual denial increments permissionRefusals"
        (stRO0.permissionRefusals + 1) stRO1.permissionRefusals ]
  pure cases

private def wp6Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp6Cases root
  pure { name := "WP6", cases := cases }

-- WP7 --------------------------------------------------------------------------------------

private def wp7Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP7"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let cases0 : List CheckCase := []

  -- Part A: two user scopes writing the same storage path
  let isoRoot := grpRoot / "iso"
  LeanIn.Task.Async.ofIO (ensureDir isoRoot)
  let remoteIso ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaIso ← LeanIn.Task.Async.ofIO newFakeMetadata
  let configIso : Config := { cacheRoot := isoRoot, blockingWorkers := 2 }
  let svcIso ← newService isoRoot remoteIso metaIso 2
  let _ ← putEntry svcIso (dirEntry ["iso"] 0x1ed 0 0)
  let _ ← putShadow svcIso (virtualEntry ["iso", "file"] (ByteArray.mk #[0])
    0x1b6 1000 1000 true 1 .allow)
  let isoDir ← lookupNode svcIso scopeA 1 "iso"
  let isoFile ← lookupNode svcIso scopeA isoDir "file"
  let oA ← sendReq svcIso (openReq scopeA isoFile 0x1)
  let fhA := match openOut? oA with | some o => o.fh | none => 0
  let wA ← sendReq svcIso (writeReq scopeA isoFile fhA 0 (ByteArray.mk #[1]))
  let oB ← sendReq svcIso (openReq scopeB isoFile 0x1)
  let fhB := match openOut? oB with | some o => o.fh | none => 0
  let wB ← sendReq svcIso (writeReq scopeB isoFile fhB 0 (ByteArray.mk #[2]))
  let recA ← LeanIn.Task.Async.ofIO (remoteIso.record? scopeA ["iso", "file"])
  let recB ← LeanIn.Task.Async.ofIO (remoteIso.record? scopeB ["iso", "file"])
  let cacheA := (cachePath? configIso scopeA ["iso", "file"]).getD ""
  let cacheB := (cachePath? configIso scopeB ["iso", "file"]).getD ""
  let fileA ← LeanIn.Task.Async.ofIO (fileHasBytes cacheA (ByteArray.mk #[1]))
  let fileB ← LeanIn.Task.Async.ofIO (fileHasBytes cacheB (ByteArray.mk #[2]))
  let putIso ← LeanIn.Task.Async.ofIO remoteIso.putCalls
  let stIso ← statsOf svcIso
  let cases := cases0 ++
    [ checkEq "scope A write reply size 1"
        ((writeOut? wA).map (fun w => w.size)) (some (1 : UInt32))
    , checkEq "scope B write reply size 1"
        ((writeOut? wB).map (fun w => w.size)) (some (1 : UInt32))
    , checkOptBytesEq "scope A remote record keeps its own bytes"
        (some (ByteArray.mk #[1])) recA
    , checkOptBytesEq "scope B remote record has its own bytes"
        (some (ByteArray.mk #[2])) recB
    , checkBool "scope A cache file keeps its own bytes" fileA s!"{cacheA}"
    , checkBool "scope B cache file has its own bytes" fileB s!"{cacheB}"
    , checkEq "two scopes write-through with separate keys"
        ([{ scope := scopeA, path := ["iso", "file"], data := ByteArray.mk #[1] },
          { scope := scopeB, path := ["iso", "file"], data := ByteArray.mk #[2] }] :
          List PutCall) putIso
    , checkEq "two scope writes count two writeThroughs" (2 : Nat) stIso.writeThroughs ]

  -- Part B: explicit and model-driven invalidation
  let invRoot := grpRoot / "inv"
  LeanIn.Task.Async.ofIO (ensureDir invRoot)
  let remoteInv ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaInv ← LeanIn.Task.Async.ofIO newFakeMetadata
  let invBytes := ByteArray.mk #[1, 2, 3, 4]
  LeanIn.Task.Async.ofIO do
    remoteInv.seed scopeA ["inv", "blob"] invBytes
    remoteInv.seed scopeB ["inv", "blob"] invBytes
  let configInv : Config := { cacheRoot := invRoot, blockingWorkers := 2 }
  let svcInv ← newService invRoot remoteInv metaInv 2
  let _ ← putEntry svcInv (dirEntry ["inv"] 0x1ed 0 0)
  let _ ← putEntry svcInv (backingEntry ["inv", "blob"] 9 4 0x1b6 1000 1000 .mode)
  let invDir ← lookupNode svcInv scopeA 1 "inv"
  let invBlob ← lookupNode svcInv scopeA invDir "blob"
  let rInvA1 ← sendReq svcInv (openReq scopeA invBlob 0)
  let rInvB1 ← sendReq svcInv (openReq scopeB invBlob 0)
  let cacheIA := (cachePath? configInv scopeA ["inv", "blob"]).getD ""
  let cacheIB := (cachePath? configInv scopeB ["inv", "blob"]).getD ""
  let invFileA1 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheIA invBytes)
  let invFileB1 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheIB invBytes)
  let fetchInv1 ← LeanIn.Task.Async.ofIO remoteInv.fetchCalls
  let stInv1 ← statsOf svcInv
  let cases := cases ++
    [ checkBool "invalidation setup scope A open ok"
        (openOutMatches rInvA1 1 9) (describeResult rInvA1)
    , checkBool "invalidation setup scope B open ok"
        (openOutMatches rInvB1 2 9) (describeResult rInvB1)
    , checkBool "invalidation setup cache A bytes" invFileA1 s!"{cacheIA}"
    , checkBool "invalidation setup cache B bytes" invFileB1 s!"{cacheIB}"
    , checkEq "invalidation setup fetches twice" (2 : Nat) fetchInv1.length
    , checkEq "invalidation setup writeThroughs zero" (0 : Nat) stInv1.writeThroughs ]

  let invRes1 ← invalidateCall svcInv scopeA ["inv", "blob"]
  let cacheIAAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cacheIA)
  let cacheIBStill ← LeanIn.Task.Async.ofIO (fileHasBytes cacheIB invBytes)
  let stInv2 ← statsOf svcInv
  let rInvA2 ← sendReq svcInv (openReq scopeA invBlob 0)
  let fetchInv2 ← LeanIn.Task.Async.ofIO remoteInv.fetchCalls
  let cacheIARefetched ← LeanIn.Task.Async.ofIO (fileHasBytes cacheIA invBytes)
  let cases := cases ++
    [ checkOkUnit "invalidate scope A path ok" invRes1
    , checkBool "invalidate removes scope A cache file" cacheIAAbsent s!"{cacheIA}"
    , checkBool "invalidate leaves scope B cache file"
        (cacheIBStill) s!"{cacheIB}"
    , checkEq "invalidate increments invalidations" (stInv1.invalidations + 1)
        stInv2.invalidations
    , checkBool "open after invalidate refetches scope A"
        (openOutMatches rInvA2 3 9) (describeResult rInvA2)
    , checkEq "invalidate causes third fetch" (3 : Nat) fetchInv2.length
    , checkBool "open after invalidate rewrites scope A cache file"
        cacheIARefetched s!"{cacheIA}" ]

  let invRes2 ← invalidateScopeCall svcInv scopeA
  let cacheIATreeAbsent ← LeanIn.Task.Async.ofIO (pathAbsent (scopeDir configInv scopeA))
  let cacheIBStill2 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheIB invBytes)
  let stInv3 ← statsOf svcInv
  let rInvA3 ← sendReq svcInv (openReq scopeA invBlob 0)
  let fetchInv3 ← LeanIn.Task.Async.ofIO remoteInv.fetchCalls
  let rInvB2 ← sendReq svcInv (openReq scopeB invBlob 0)
  let fetchInv4 ← LeanIn.Task.Async.ofIO remoteInv.fetchCalls
  let stInv4 ← statsOf svcInv
  let cases := cases ++
    [ checkOkUnit "invalidateScope scope A ok" invRes2
    , checkBool "invalidateScope removes scope A tree" cacheIATreeAbsent
        s!"{scopeDir configInv scopeA}"
    , checkBool "invalidateScope leaves scope B cache file" cacheIBStill2 s!"{cacheIB}"
    , checkEq "invalidateScope increments invalidations" (stInv2.invalidations + 1)
        stInv3.invalidations
    , checkBool "open after invalidateScope refetches scope A"
        (openOutMatches rInvA3 4 9) (describeResult rInvA3)
    , checkEq "invalidateScope causes fourth fetch" (4 : Nat) fetchInv3.length
    , checkBool "scope B open after scope A invalidation grants fh5"
        (openOutMatches rInvB2 5 9) (describeResult rInvB2)
    , checkEq "scope B open after scope A invalidation does not fetch"
        (4 : Nat) fetchInv4.length
    , checkEq "scope B open after invalidation counts cacheHit"
        (stInv3.cacheHits + 1) stInv4.cacheHits ]

  let newBacking := backingEntry ["inv", "blob"] 9 4 0x1b7 1000 1000 .mode
  let _ ← putEntry svcInv newBacking
  let cacheIAAllGone ← LeanIn.Task.Async.ofIO (pathAbsent cacheIA)
  let cacheIBAllGone ← LeanIn.Task.Async.ofIO (pathAbsent cacheIB)
  let stInv5 ← statsOf svcInv
  let rInvA4 ← sendReq svcInv (openReq scopeA invBlob 0)
  let fetchInv5 ← LeanIn.Task.Async.ofIO remoteInv.fetchCalls
  let cases := cases ++
    [ checkBool "model-driven putBaseEntry removes scope A cache file" cacheIAAllGone
        s!"{cacheIA}"
    , checkBool "model-driven putBaseEntry removes scope B cache file" cacheIBAllGone
        s!"{cacheIB}"
    , checkEq "model-driven replacement increments invalidations"
        (stInv4.invalidations + 1) stInv5.invalidations
    , checkBool "open after model-driven invalidation refetches"
        (openOutMatches rInvA4 6 9) (describeResult rInvA4)
    , checkEq "model-driven invalidation causes fifth fetch" (5 : Nat) fetchInv5.length ]

  -- Part C: remote put failure then recovery
  let putFailRoot := grpRoot / "putfail"
  LeanIn.Task.Async.ofIO (ensureDir putFailRoot)
  let remotePF ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaPF ← LeanIn.Task.Async.ofIO newFakeMetadata
  let configPF : Config := { cacheRoot := putFailRoot, blockingWorkers := 2 }
  let svcPF ← newService putFailRoot remotePF metaPF 2
  let _ ← putEntry svcPF (dirEntry ["err"] 0x1ed 0 0)
  let _ ← putShadow svcPF (virtualEntry ["err", "f"] (ByteArray.mk #[7])
    0x1b6 1000 1000 true 1 .allow)
  let errDir ← lookupNode svcPF scopeA 1 "err"
  let errFile ← lookupNode svcPF scopeA errDir "f"
  let oPF ← sendReq svcPF (openReq scopeA errFile 0x1)
  let fhPF := match openOut? oPF with | some o => o.fh | none => 0
  let cachePF := (cachePath? configPF scopeA ["err", "f"]).getD ""
  LeanIn.Task.Async.ofIO (remotePF.setPutFault (some .nospc))
  let stPF0 ← statsOf svcPF
  let wPF1 ← sendReq svcPF (writeReq scopeA errFile fhPF 0 (ByteArray.mk #[8, 9]))
  let stPF1 ← statsOf svcPF
  let recPF1 ← LeanIn.Task.Async.ofIO (remotePF.record? scopeA ["err", "f"])
  let cachePFAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cachePF)
  let rdPF1 ← sendReq svcPF (readReq scopeA errFile fhPF 0 16)
  LeanIn.Task.Async.ofIO (remotePF.setPutFault none)
  let wPF2 ← sendReq svcPF (writeReq scopeA errFile fhPF 0 (ByteArray.mk #[4]))
  let stPF2 ← statsOf svcPF
  let putPF2 ← LeanIn.Task.Async.ofIO remotePF.putCalls
  let recPF2 ← LeanIn.Task.Async.ofIO (remotePF.record? scopeA ["err", "f"])
  let cachePF2 ← LeanIn.Task.Async.ofIO (fileHasBytes cachePF (ByteArray.mk #[4, 9]))
  let cases := cases ++
    [ checkErr "remote put failure returns its errno" .nospc wPF1
    , checkEq "remote put failure increments writeThroughFailures"
        (stPF0.writeThroughFailures + 1) stPF1.writeThroughFailures
    , checkEq "remote put failure does not increment writeThroughs"
        stPF0.writeThroughs stPF1.writeThroughs
    , checkEq "remote put failure leaves remote record absent" (none : Option ByteArray)
        recPF1
    , checkBool "remote put failure leaves cache file absent" cachePFAbsent s!"{cachePF}"
    , checkEq "remote put failure leaves model updated" (some (ByteArray.mk #[8, 9]))
        (dataOut? rdPF1)
    , checkEq "recovered write succeeds"
        ((writeOut? wPF2).map (fun w => w.size)) (some (1 : UInt32))
    , checkOptBytesEq "recovered write updates remote record"
        (some (ByteArray.mk #[4, 9])) recPF2
    , checkBool "recovered write updates cache file" cachePF2 s!"{cachePF}"
    , checkEq "recovered write increments writeThroughs"
        (stPF1.writeThroughs + 1) stPF2.writeThroughs
    , checkEq "remote put failure count stays one"
        (stPF0.writeThroughFailures + 1) stPF2.writeThroughFailures
    , checkEq "remote put calls recorded twice" (2 : Nat) putPF2.length ]

  -- Part D: cache write failure then recovery
  let cacheFailRoot := grpRoot / "cachefail"
  LeanIn.Task.Async.ofIO (ensureDir cacheFailRoot)
  let remoteCF ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaCF ← LeanIn.Task.Async.ofIO newFakeMetadata
  let configCF : Config := { cacheRoot := cacheFailRoot, blockingWorkers := 2 }
  let svcCF ← newService cacheFailRoot remoteCF metaCF 2
  let _ ← putEntry svcCF (dirEntry ["err"] 0x1ed 0 0)
  let _ ← putShadow svcCF (virtualEntry ["err", "f"] (ByteArray.mk #[1])
    0x1b6 1000 1000 true 1 .allow)
  let cfDir ← lookupNode svcCF scopeA 1 "err"
  let cfFile ← lookupNode svcCF scopeA cfDir "f"
  let oCF ← sendReq svcCF (openReq scopeA cfFile 0x1)
  let fhCF := match openOut? oCF with | some o => o.fh | none => 0
  let cacheCF := (cachePath? configCF scopeA ["err", "f"]).getD ""
  LeanIn.Task.Async.ofIO (ensureDir cacheCF)
  let stCF0 ← statsOf svcCF
  let wCF1 ← sendReq svcCF (writeReq scopeA cfFile fhCF 0 (ByteArray.mk #[3]))
  let stCF1 ← statsOf svcCF
  let recCF1 ← LeanIn.Task.Async.ofIO (remoteCF.record? scopeA ["err", "f"])
  let cacheCFIsDir ← LeanIn.Task.Async.ofIO (isDirectory cacheCF)
  let noTmpCF1 ← LeanIn.Task.Async.ofIO (noTmpUnder cacheFailRoot)
  let rdCF1 ← sendReq svcCF (readReq scopeA cfFile fhCF 0 16)
  let _ ← LeanIn.Task.Async.ofIO (IO.FS.removeDir cacheCF)
  let wCF2 ← sendReq svcCF (writeReq scopeA cfFile fhCF 0 (ByteArray.mk #[4]))
  let stCF2 ← statsOf svcCF
  let recCF2 ← LeanIn.Task.Async.ofIO (remoteCF.record? scopeA ["err", "f"])
  let cacheCF2 ← LeanIn.Task.Async.ofIO (fileHasBytes cacheCF (ByteArray.mk #[4]))
  let noTmpCF2 ← LeanIn.Task.Async.ofIO (noTmpUnder cacheFailRoot)
  let cases := cases ++
    [ checkErr "cache failure returns io" .io wCF1
    , checkEq "cache failure increments writeThroughFailures"
        (stCF0.writeThroughFailures + 1) stCF1.writeThroughFailures
    , checkEq "cache failure does not increment writeThroughs"
        stCF0.writeThroughs stCF1.writeThroughs
    , checkOptBytesEq "cache failure still wrote remote record"
        (some (ByteArray.mk #[3])) recCF1
    , checkBool "cache failure left directory in place" cacheCFIsDir s!"{cacheCF}"
    , checkBool "cache failure leaves no temp file" noTmpCF1 "temp file present"
    , checkEq "cache failure leaves model updated" (some (ByteArray.mk #[3]))
        (dataOut? rdCF1)
    , checkEq "recovered cache write succeeds"
        ((writeOut? wCF2).map (fun w => w.size)) (some (1 : UInt32))
    , checkOptBytesEq "recovered cache write updates remote"
        (some (ByteArray.mk #[4])) recCF2
    , checkBool "recovered cache write writes cache file" cacheCF2 s!"{cacheCF}"
    , checkEq "recovered cache write increments writeThroughs"
        (stCF1.writeThroughs + 1) stCF2.writeThroughs
    , checkEq "recovered cache write keeps failure count"
        (stCF0.writeThroughFailures + 1) stCF2.writeThroughFailures
    , checkBool "recovered cache write leaves no temp file" noTmpCF2 "temp file present" ]

  -- Part E: remote delete failure
  let delFailRoot := grpRoot / "delfail"
  LeanIn.Task.Async.ofIO (ensureDir delFailRoot)
  let remoteDF ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaDF ← LeanIn.Task.Async.ofIO newFakeMetadata
  let configDF : Config := { cacheRoot := delFailRoot, blockingWorkers := 2 }
  let dfBytes := ByteArray.mk #[5]
  LeanIn.Task.Async.ofIO (remoteDF.seed scopeA ["del", "f"] dfBytes)
  let cacheDF := (cachePath? configDF scopeA ["del", "f"]).getD ""
  LeanIn.Task.Async.ofIO (writeFixture cacheDF dfBytes)
  let svcDF ← newService delFailRoot remoteDF metaDF 2
  let _ ← putEntry svcDF (dirEntry ["del"] 0x1ed 1000 1000 true)
  let _ ← putShadow svcDF (virtualEntry ["del", "f"] dfBytes 0x1b6 1000 1000 true 1 .allow)
  let dfDir ← lookupNode svcDF scopeA 1 "del"
  let dfFile ← lookupNode svcDF scopeA dfDir "f"
  let _ := dfFile
  LeanIn.Task.Async.ofIO (remoteDF.setDeleteFault (some .io))
  let stDF0 ← statsOf svcDF
  let rDF ← sendReq svcDF (unlinkReq scopeA dfDir "f")
  let stDF1 ← statsOf svcDF
  let recDF ← LeanIn.Task.Async.ofIO (remoteDF.record? scopeA ["del", "f"])
  let cacheDFStill ← LeanIn.Task.Async.ofIO (fileHasBytes cacheDF dfBytes)
  let delDF ← LeanIn.Task.Async.ofIO remoteDF.deleteCalls
  let lookupDF ← sendReq svcDF (lookupReq scopeA dfDir "f")
  let cases := cases ++
    [ checkErr "remote delete failure returns io" .io rDF
    , checkEq "remote delete failure increments writeThroughFailures"
        (stDF0.writeThroughFailures + 1) stDF1.writeThroughFailures
    , checkEq "remote delete failure does not increment writeThroughs"
        stDF0.writeThroughs stDF1.writeThroughs
    , checkOptBytesEq "remote delete failure leaves remote record"
        (some dfBytes) recDF
    , checkBool "remote delete failure leaves cache file" cacheDFStill s!"{cacheDF}"
    , checkEq "remote delete failure records one delete call"
        ([{ scope := scopeA, path := ["del", "f"] }] : List DeleteCall) delDF
    , checkErr "remote delete failure leaves model removed" .noent lookupDF ]

  -- Part F: remote move failure
  let moveFailRoot := grpRoot / "movefail"
  LeanIn.Task.Async.ofIO (ensureDir moveFailRoot)
  let remoteMF ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaMF ← LeanIn.Task.Async.ofIO newFakeMetadata
  let configMF : Config := { cacheRoot := moveFailRoot, blockingWorkers := 2 }
  let mfBytes := ByteArray.mk #[6]
  LeanIn.Task.Async.ofIO (remoteMF.seed scopeA ["mv", "old"] mfBytes)
  let cacheMFOld := (cachePath? configMF scopeA ["mv", "old"]).getD ""
  let cacheMFNew := (cachePath? configMF scopeA ["mv", "new"]).getD ""
  LeanIn.Task.Async.ofIO (writeFixture cacheMFOld mfBytes)
  let svcMF ← newService moveFailRoot remoteMF metaMF 2
  let _ ← putEntry svcMF (dirEntry ["mv"] 0x1ed 1000 1000 true)
  let _ ← putShadow svcMF (virtualEntry ["mv", "old"] mfBytes 0x1b6 1000 1000 true 1 .allow)
  let mfDir ← lookupNode svcMF scopeA 1 "mv"
  let _ ← lookupNode svcMF scopeA mfDir "old"
  LeanIn.Task.Async.ofIO (remoteMF.setMoveFault (some .io))
  let stMF0 ← statsOf svcMF
  let rMF ← sendReq svcMF (renameReq scopeA mfDir mfDir "old" "new")
  let stMF1 ← statsOf svcMF
  let recMFOld ← LeanIn.Task.Async.ofIO (remoteMF.record? scopeA ["mv", "old"])
  let recMFNew ← LeanIn.Task.Async.ofIO (remoteMF.record? scopeA ["mv", "new"])
  let cacheMFOldStill ← LeanIn.Task.Async.ofIO (fileHasBytes cacheMFOld mfBytes)
  let cacheMFNewAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cacheMFNew)
  let moveMF ← LeanIn.Task.Async.ofIO remoteMF.moveCalls
  let lookupNew ← sendReq svcMF (lookupReq scopeA mfDir "new")
  let cases := cases ++
    [ checkErr "remote move failure returns io" .io rMF
    , checkEq "remote move failure increments writeThroughFailures"
        (stMF0.writeThroughFailures + 1) stMF1.writeThroughFailures
    , checkEq "remote move failure does not increment writeThroughs"
        stMF0.writeThroughs stMF1.writeThroughs
    , checkOptBytesEq "remote move failure leaves old remote record"
        (some mfBytes) recMFOld
    , checkEq "remote move failure leaves new remote record absent"
        (none : Option ByteArray) recMFNew
    , checkBool "remote move failure leaves old cache file" cacheMFOldStill s!"{cacheMFOld}"
    , checkBool "remote move failure leaves new cache absent" cacheMFNewAbsent
        s!"{cacheMFNew}"
    , checkEq "remote move failure records one move call"
        ([{ scope := scopeA, fromPath := ["mv", "old"], toPath := ["mv", "new"] }] :
          List MoveCall) moveMF
    , checkBool "remote move failure leaves model renamed"
        ((entryOut? lookupNew).isSome) (describeResult lookupNew) ]

  -- Part G: policy refusal before fetch
  let polRoot := grpRoot / "policy"
  LeanIn.Task.Async.ofIO (ensureDir polRoot)
  let remotePol ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaPol ← LeanIn.Task.Async.ofIO newFakeMetadata
  let configPol : Config := { cacheRoot := polRoot, blockingWorkers := 2 }
  LeanIn.Task.Async.ofIO (remotePol.seed scopeA ["p", "b"] (ByteArray.mk #[1, 2]))
  let svcPol ← newService polRoot remotePol metaPol 2
  let _ ← putEntry svcPol (dirEntry ["p"] 0x1ed 0 0)
  let _ ← putEntry svcPol (backingEntry ["p", "b"] 3 2 0x1b6 1000 1000 .mode)
  let polDir ← lookupNode svcPol scopeA 1 "p"
  let polFile ← lookupNode svcPol scopeA polDir "b"
  let _ ← putPolicyCall svcPol ["p", "b"] (.deny .rofs)
  let stPol0 ← statsOf svcPol
  let rPol ← sendReq svcPol (openReq scopeA polFile 0x1)
  let stPol1 ← statsOf svcPol
  let fetchPol ← LeanIn.Task.Async.ofIO remotePol.fetchCalls
  let cachePol := (cachePath? configPol scopeA ["p", "b"]).getD ""
  let cachePolAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cachePol)
  let cases := cases ++
    [ checkErr "policy refusal returns rofs" .rofs rPol
    , checkEq "policy refusal increments permissionRefusals"
        (stPol0.permissionRefusals + 1) stPol1.permissionRefusals
    , checkEq "policy refusal performs no fetch" (0 : Nat) fetchPol.length
    , checkBool "policy refusal leaves no cache file" cachePolAbsent s!"{cachePol}" ]

  -- Part H: fetch failure has no cache or remote mutation
  let ffRoot := grpRoot / "fetchfail"
  LeanIn.Task.Async.ofIO (ensureDir ffRoot)
  let remoteFF ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaFF ← LeanIn.Task.Async.ofIO newFakeMetadata
  let configFF : Config := { cacheRoot := ffRoot, blockingWorkers := 2 }
  let svcFF ← newService ffRoot remoteFF metaFF 2
  let _ ← putEntry svcFF (dirEntry ["f"] 0x1ed 0 0)
  let _ ← putEntry svcFF (backingEntry ["f", "b"] 4 3 0x1b6 1000 1000 .mode)
  LeanIn.Task.Async.ofIO (remoteFF.setFetchFault (some .io))
  let ffDir ← lookupNode svcFF scopeA 1 "f"
  let ffFile ← lookupNode svcFF scopeA ffDir "b"
  let rFF ← sendReq svcFF (openReq scopeA ffFile 0)
  let stFF ← statsOf svcFF
  let cacheFF := (cachePath? configFF scopeA ["f", "b"]).getD ""
  let cacheFFAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cacheFF)
  let putFF ← LeanIn.Task.Async.ofIO remoteFF.putCalls
  let delFF ← LeanIn.Task.Async.ofIO remoteFF.deleteCalls
  let moveFF ← LeanIn.Task.Async.ofIO remoteFF.moveCalls
  let cases := cases ++
    [ checkErr "fetch failure returns its errno" .io rFF
    , checkEq "fetch failure increments fetchFailures"
        (1 : Nat) stFF.fetchFailures
    , checkEq "fetch failure increments fetches" (1 : Nat) stFF.fetches
    , checkBool "fetch failure leaves no cache file" cacheFFAbsent s!"{cacheFF}"
    , checkBool "fetch failure performs no remote mutation"
        (putFF.isEmpty && delFF.isEmpty && moveFF.isEmpty) "remote mutation recorded" ]

  -- Part I: close idempotence and post-close refusal
  let closeRoot := grpRoot / "close"
  LeanIn.Task.Async.ofIO (ensureDir closeRoot)
  let remoteCl ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaCl ← LeanIn.Task.Async.ofIO newFakeMetadata
  let svcCl ← newService closeRoot remoteCl metaCl 2
  let _ ← putEntry svcCl (dirEntry ["c"] 0x1ed 0 0)
  let _ ← putShadow svcCl (virtualEntry ["c", "f"] (ByteArray.mk #[1])
    0x1b6 1000 1000 true 1 .allow)
  let clDir ← lookupNode svcCl scopeA 1 "c"
  let clFile ← lookupNode svcCl scopeA clDir "f"
  let oCl ← sendReq svcCl (openReq scopeA clFile 0x1)
  let fhCl := match openOut? oCl with | some o => o.fh | none => 0
  let _ ← sendReq svcCl (writeReq scopeA clFile fhCl 0 (ByteArray.mk #[2]))
  let stCl0 ← statsOf svcCl
  let putCl0 ← LeanIn.Task.Async.ofIO remoteCl.putCalls
  let filesCl0 ← LeanIn.Task.Async.ofIO (fileSet closeRoot)
  let closeOk ← LeanIn.Task.Async.ofIO do
    Service.close svcCl
    Service.close svcCl
    pure true
  let rCl1 ← sendReq svcCl (writeReq scopeA clFile fhCl 0 (ByteArray.mk #[3]))
  let rCl2 ← sendReq svcCl (unlinkReq scopeA clDir "f")
  let rCl3 ← sendReq svcCl (lookupReq scopeA 1 "c")
  let stCl1 ← statsOf svcCl
  let putCl1 ← LeanIn.Task.Async.ofIO remoteCl.putCalls
  let filesCl1 ← LeanIn.Task.Async.ofIO (fileSet closeRoot)
  let cases := cases ++
    [ checkBool "close idempotent" closeOk ""
    , checkErr "post-close WRITE returns io" .io rCl1
    , checkErr "post-close UNLINK returns io" .io rCl2
    , checkErr "post-close LOOKUP returns io" .io rCl3
    , checkEq "post-close stats unchanged" stCl0 stCl1
    , checkEq "post-close remote put calls unchanged" putCl0.length putCl1.length
    , checkEq "post-close cache files unchanged" filesCl0 filesCl1 ]
  pure cases

private def wp7Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp7Cases root
  pure { name := "WP7", cases := cases }

-- WP8 --------------------------------------------------------------------------------------

private def forbiddenLeanTokens : List String :=
  [ "IO." ++ "asTask", "Thread." ++ "create", "pthread_" ++ "create",
    "sor" ++ "ry", "native_" ++ "decide", "axi" ++ "om", "mono" ++ "MsNow",
    "mono" ++ "tonic", "IO." ++ "sleep", "System." ++ "time", "IO." ++ "monoNanosNow",
    "/dev/" ++ "fuse", "mou" ++ "nt", "net" ++ "work", "Sock" ++ "et",
    "IO." ++ "Process." ++ "spawn", "IO." ++ "Process." ++ "run",
    "IO." ++ "Process." ++ "output", "IO." ++ "Process." ++ "check",
    "IO." ++ "Process." ++ "wait", "Lean" ++ "In.Net", "IO." ++ "Ref" ]

private def forbiddenRunTokens : List String :=
  [ "sle" ++ "ep", "time" ++ "out", "fl" ++ "ock", "cu" ++ "rl", "wg" ++ "et",
    "/dev/" ++ "fuse", "sk" ++ "ip" ]

private def containsAnyToken (text : String) (tokens : List String) : Bool :=
  tokens.any (fun token => containsSubstr text token)

private def resolvePackageRoots : IO (System.FilePath × System.FilePath) := do
  let cwd ← IO.currentDir
  if ← isRegularFile (cwd / "lakefile.lean") then
    pure (cwd, cwd / ".." / "..")
  else if ← isRegularFile (cwd / "examples" / "writable-projection" / "lakefile.lean") then
    pure (cwd / "examples" / "writable-projection", cwd)
  else
    pure (cwd, cwd / ".." / "..")

private def wp8Cases (_root : System.FilePath) : IO (List CheckCase) := do
  let (pkgRoot, repoRoot) ← resolvePackageRoots
  let exampleDir := pkgRoot
  let testDir := repoRoot / "tests" / "writable-example"
  let lake := exampleDir / "lakefile.lean"
  let manifest := exampleDir / "lake-manifest.json"
  let toolchain := exampleDir / "lean-toolchain"
  let rootMod := exampleDir / "WritableProjection.lean"
  let readme := exampleDir / "README.md"
  let checkFile := testDir / "WritableProjectionCheck.lean"
  let runSh := testDir / "run.sh"
  let auditSh := testDir / "audit.sh"
  let expectedFiles : List System.FilePath :=
    [ lake, manifest, toolchain, rootMod, readme,
      exampleDir / "WritableProjection" / "Types.lean",
      exampleDir / "WritableProjection" / "Locks.lean",
      exampleDir / "WritableProjection" / "Files.lean",
      exampleDir / "WritableProjection" / "Service.lean",
      checkFile, runSh, auditSh ]
  let cases0 : List CheckCase := []
  let mut cases := cases0
  for file in expectedFiles do
    let present ← isRegularFile file
    cases := cases ++
      [ checkBool s!"package/check file present: {file.fileName.getD file.toString}"
          present s!"missing {file}" ]
  let lakeText ← (readFileText? lake).map (fun o => o.getD "")
  let manifestText ← (readFileText? manifest).map (fun o => o.getD "")
  let toolText ← (readFileText? toolchain).map (fun o => o.getD "")
  let rootText ← (readFileText? rootMod).map (fun o => o.getD "")
  let checkText ← (readFileText? checkFile).map (fun o => o.getD "")
  let runText ← (readFileText? runSh).map (fun o => o.getD "")
  let auditText ← (readFileText? auditSh).map (fun o => o.getD "")
  cases := cases ++
    [ checkBool "lakefile requires exact LeanIn v0.34.0"
        (containsSubstr lakeText
          "require leanin from git \"https://github.com/scidonia/leanin\" @ \"v0.34.0\"")
        "leanin require line absent"
    , checkBool "lakefile requires fuse from ../.."
        (containsSubstr lakeText "require fuse from \"../..\"") "fuse require line absent"
    , checkBool "lakefile defines writable-projection-check executable"
        (containsSubstr lakeText "lean_exe «writable-projection-check»" &&
          containsSubstr lakeText "srcDir := \"../../tests/writable-example\"")
        "check executable wiring absent"
    , checkBool "manifest pins LeanIn rev and inputRev"
        (containsSubstr manifestText
            "\"rev\": \"49e73fd50da0d53ab2f9dbf07b659b24ef84397d\"" &&
          containsSubstr manifestText "\"inputRev\": \"v0.34.0\"" &&
          containsSubstr manifestText "\"dir\": \"../..\"" &&
          containsSubstr manifestText "\"name\": \"«writable-projection»\"")
        "manifest pins differ"
    , checkBool "lean-toolchain pins v4.35.0"
        (containsSubstr toolText "leanprover/lean4:v4.35.0") "toolchain pin absent"
    , checkBool "root module imports all four submodules"
        (containsSubstr rootText "import WritableProjection.Types" &&
          containsSubstr rootText "import WritableProjection.Locks" &&
          containsSubstr rootText "import WritableProjection.Files" &&
          containsSubstr rootText "import WritableProjection.Service")
        "submodule imports incomplete"
    , checkBool "root module documents direct handleRequestAsync composition"
        (containsSubstr rootText "Service.handleRequestAsync") "composition doc absent"
    , checkBool "check uses Service.handleRequestAsync composition"
        (containsSubstr checkText "Service.handleRequestAsync") "check composition absent"
    , checkBool "check defines exactly one executor"
        ((checkText.splitOn ("LeanIn.Sched." ++ "Executor.new")).length == 2)
        s!"executor token occurrences: {(checkText.splitOn ("LeanIn.Sched." ++ "Executor.new")).length - 1}"
    , checkBool "run.sh wires package build, check build, temp root, and executable"
        (containsSubstr runText "pkg=\"$root/examples/writable-projection\"" &&
          containsSubstr runText "(cd \"$pkg\" && lake build)" &&
          containsSubstr runText "(cd \"$pkg\" && lake build writable-projection-check)" &&
          containsSubstr runText "mktemp -d" &&
          containsSubstr runText "export WRITABLE_PROJECTION_CACHE_ROOT=\"$cache_root\"" &&
          containsSubstr runText "lake exe writable-projection-check" &&
          containsSubstr runText "exit 1")
        "runner wiring incomplete"
    , checkBool "run.sh has no prohibited runner token"
        (!containsAnyToken runText.toLower forbiddenRunTokens) "prohibited runner token present"
    , checkBool "audit.sh has per-check and summary reporting"
        (containsSubstr auditText "ok WPA/" && containsSubstr auditText "FAIL WPA/" &&
          containsSubstr auditText "ok WPA (" && containsSubstr auditText "exit 0" &&
          containsSubstr auditText "exit 1")
        "audit reporting absent" ]
  -- Forbidden token scan with affirmative and negative detector controls.
  let badControl := String.intercalate " " forbiddenLeanTokens
  let safeControl := "ordinary source text with no prohibited markers"
  let detector := fun text => containsAnyToken text forbiddenLeanTokens
  cases := cases ++
    [ checkBool "forbidden token detector matches affirmative control" (detector badControl)
        "detector missed known-prohibited control text"
    , checkBool "forbidden token detector rejects safe control" (!detector safeControl)
        "detector matched safe control text" ]
  let leanFiles : List System.FilePath :=
    [ rootMod, exampleDir / "WritableProjection" / "Types.lean",
      exampleDir / "WritableProjection" / "Locks.lean",
      exampleDir / "WritableProjection" / "Files.lean",
      exampleDir / "WritableProjection" / "Service.lean", checkFile ]
  for file in leanFiles do
    let text ← (readFileText? file).map (fun o => o.getD "")
    let hits := forbiddenLeanTokens.filter (fun token => containsSubstr text token)
    cases := cases ++
      [ checkBool s!"no prohibited Lean token in {file.fileName.getD file.toString}"
          hits.isEmpty s!"found tokens {repr hits}" ]
  pure cases

private def wp8Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← LeanIn.Task.Async.ofIO (wp8Cases root)
  pure { name := "WP8", cases := cases }

-- WP9/WP11 request and attribute helpers ---------------------------------------------------

private def symlinkReq (scope : UserScope) (parent : UInt64) (name target : String) : Request :=
  req scope parent (.symlink (utf8Bytes name) (utf8Bytes target))

private def readlinkReq (scope : UserScope) (nodeid : UInt64) : Request :=
  req scope nodeid .readlink

private def mknodReq (scope : UserScope) (parent : UInt64) (name : String)
    (mode : UInt32) (umask : UInt32 := 0) : Request :=
  req scope parent
    (.mknod { mode := mode, rdev := 0, umask := umask, padding := 0 } (utf8Bytes name))

private def symlinkWireAttrOk (attr : Attr) (targetSize : Nat) : Bool :=
  attr.size == UInt64.ofNat targetSize &&
    attr.mode == 0xA1FF &&
    attr.nlink == 1 &&
    attr.uid == 1000 &&
    attr.gid == 1000 &&
    attr.mtime != 0 &&
    attr.atime == attr.mtime &&
    attr.ctime == attr.mtime &&
    attr.atimensec == 0 && attr.mtimensec == 0 && attr.ctimensec == 0

private def mknodWireAttrOk (attr : Attr) (expectedMode : UInt32) : Bool :=
  attr.size == 0 &&
    attr.mode == expectedMode &&
    attr.nlink == 1 &&
    attr.uid == 1000 &&
    attr.gid == 1000 &&
    attr.mtime != 0 &&
    attr.atime == attr.mtime &&
    attr.ctime == attr.mtime &&
    attr.atimensec == 0 && attr.mtimensec == 0 && attr.ctimensec == 0

private def symlinkEntryOk (res : Except Fuse.Errno Fuse.Reply) (targetSize : Nat) : Bool :=
  match entryOut? res with
  | some e => e.nodeid != 0 && symlinkWireAttrOk e.attr targetSize
  | none => false

private def mknodEntryOk (res : Except Fuse.Errno Fuse.Reply) (expectedMode : UInt32) : Bool :=
  match entryOut? res with
  | some e => e.nodeid != 0 && mknodWireAttrOk e.attr expectedMode
  | none => false

-- WP9 --------------------------------------------------------------------------------------

private def wp9Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP9"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let _ ← putEntry svc (dirEntry ["links"] 0x1ed 1000 1000 true .mode)
  let linksNode ← lookupNode svc scopeA 1 "links"
  let targetStr := "target/file"
  let targetBytes := utf8Bytes targetStr
  let cases0 : List CheckCase := []

  -- SYMLINK creates the link and writes through raw target bytes
  let rSym ← sendReq svc (symlinkReq scopeA linksNode "ln" targetStr)
  let symNode := nodeIdOrZero rSym
  let symCache := (cachePath? config scopeA ["links", "ln"]).getD ""
  let putSym ← LeanIn.Task.Async.ofIO remote.putCalls
  let recSym ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["links", "ln"])
  let symCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile symCache)
  let symCacheBytes ← LeanIn.Task.Async.ofIO (fileHasBytes symCache targetBytes)
  let noTmpSym ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stSym ← statsOf svc
  let metaCallsSym ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases0 ++
    [ checkBool "SYMLINK returns symlink entry attrs"
        (symlinkEntryOk rSym targetBytes.size) (describeResult rSym)
    , checkEq "SYMLINK performs exactly one put of target bytes"
        ([{ scope := scopeA, path := ["links", "ln"], data := targetBytes }] : List PutCall)
        putSym
    , checkOptBytesEq "SYMLINK remote record holds target bytes"
        (some targetBytes) recSym
    , checkBool "SYMLINK cache file is regular with target bytes"
        (symCacheRegular && symCacheBytes) s!"{symCache}"
    , checkBool "SYMLINK leaves no temporary cache file" noTmpSym s!"{grpRoot}"
    , checkEq "SYMLINK writeThroughs is 1" (1 : Nat) stSym.writeThroughs
    , checkEq "SYMLINK writeThroughFailures is 0" (0 : Nat) stSym.writeThroughFailures
    , checkEq "SYMLINK performs no metadata source load" (0 : Nat) metaCallsSym.length ]

  -- READLINK returns the stored target without write-through or metadata work
  let putBeforeReadlink ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeReadlink ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeReadlink ← LeanIn.Task.Async.ofIO remote.moveCalls
  let metaBeforeReadlink ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeReadlink ← statsOf svc
  let rReadlink ← sendReq svc (readlinkReq scopeA symNode)
  let putAfterReadlink ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterReadlink ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterReadlink ← LeanIn.Task.Async.ofIO remote.moveCalls
  let metaAfterReadlink ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterReadlink ← statsOf svc
  let cases := cases ++
    [ checkEq "READLINK returns raw target bytes"
        (some targetBytes) (dataOut? rReadlink)
    , checkEq "READLINK performs no remote put" putBeforeReadlink putAfterReadlink
    , checkEq "READLINK performs no remote delete" delBeforeReadlink delAfterReadlink
    , checkEq "READLINK performs no remote move" moveBeforeReadlink moveAfterReadlink
    , checkEq "READLINK performs no metadata source call" metaBeforeReadlink metaAfterReadlink
    , checkEq "READLINK leaves stats unchanged" stBeforeReadlink stAfterReadlink ]

  -- OPEN on a symlink node denies with loop for both read and write intent
  let symCacheBeforeOpen ← LeanIn.Task.Async.ofIO (readFileBytes? symCache)
  let rOpenRead ← sendReq svc (openReq scopeA symNode 0)
  let rOpenWrite ← sendReq svc (openReq scopeA symNode 0x1)
  let putAfterOpen ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterOpen ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterOpen ← LeanIn.Task.Async.ofIO remote.moveCalls
  let symCacheAfterOpen ← LeanIn.Task.Async.ofIO (readFileBytes? symCache)
  let stAfterOpen ← statsOf svc
  let cases := cases ++
    [ checkErr "read-intent OPEN on symlink returns loop" .loop rOpenRead
    , checkErr "write-intent OPEN on symlink returns loop" .loop rOpenWrite
    , checkEq "symlink OPEN performs no remote put" putAfterReadlink putAfterOpen
    , checkEq "symlink OPEN performs no remote delete" delAfterReadlink delAfterOpen
    , checkEq "symlink OPEN performs no remote move" moveAfterReadlink moveAfterOpen
    , checkOptBytesEq "symlink OPEN leaves cache file unchanged"
        symCacheBeforeOpen symCacheAfterOpen
    , checkEq "symlink OPEN leaves writeThroughs unchanged"
        stAfterReadlink.writeThroughs stAfterOpen.writeThroughs
    , checkEq "symlink OPEN leaves permissionRefusals unchanged"
        stAfterReadlink.permissionRefusals stAfterOpen.permissionRefusals ]

  -- denied SYMLINK leaves remote, cache, metadata, and write-through state untouched
  let _ ← putPolicyCall svc ["links"] (.deny .perm)
  let stBeforeDeny ← statsOf svc
  let putBeforeDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaBeforeDeny ← LeanIn.Task.Async.ofIO metaSrc.calls
  let rDeny ← sendReq svc (symlinkReq scopeA linksNode "denied" "x")
  let stAfterDeny ← statsOf svc
  let putAfterDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaAfterDeny ← LeanIn.Task.Async.ofIO metaSrc.calls
  let denyCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["links", "denied"]).getD ""))
  let cases := cases ++
    [ checkErr "denied SYMLINK returns perm" .perm rDeny
    , checkEq "denied SYMLINK increments permissionRefusals"
        (stBeforeDeny.permissionRefusals + 1) stAfterDeny.permissionRefusals
    , checkEq "denied SYMLINK performs no remote put" putBeforeDeny putAfterDeny
    , checkBool "denied SYMLINK leaves no cache file" denyCacheAbsent "cache file present"
    , checkEq "denied SYMLINK performs no metadata source load" metaBeforeDeny metaAfterDeny
    , checkEq "denied SYMLINK leaves writeThroughs unchanged"
        stBeforeDeny.writeThroughs stAfterDeny.writeThroughs ]
  let _ ← putPolicyCall svc ["links"] .mode

  -- .metadata.json SYMLINK is refused without metadata or write-through work
  let metaPathLinks := metadataStoragePath ["links"]
  let metaCacheLinks := (cachePath? config scopeA metaPathLinks).getD ""
  let stBeforeMeta ← statsOf svc
  let putBeforeMeta ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaCallsBefore ← LeanIn.Task.Async.ofIO metaSrc.calls
  let rMetaSym ← sendReq svc (symlinkReq scopeA linksNode ".metadata.json" "x")
  let stAfterMeta ← statsOf svc
  let putAfterMeta ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaCallsAfter ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheLinksAbsent ← LeanIn.Task.Async.ofIO (pathAbsent metaCacheLinks)
  let symMetaCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["links", ".metadata.json"]).getD ""))
  let cases := cases ++
    [ checkErr "SYMLINK .metadata.json returns exist" .exist rMetaSym
    , checkEq "SYMLINK .metadata.json performs no metadata source load"
        metaCallsBefore metaCallsAfter
    , checkBool "SYMLINK .metadata.json writes no metadata cache file"
        metaCacheLinksAbsent s!"{metaCacheLinks}"
    , checkEq "SYMLINK .metadata.json performs no remote put" putBeforeMeta putAfterMeta
    , checkBool "SYMLINK .metadata.json leaves no link cache file"
        symMetaCacheAbsent s!"{metaCacheLinks}"
    , checkEq "SYMLINK .metadata.json leaves stats unchanged" stBeforeMeta stAfterMeta ]

  -- symlink namespace mutations reconcile with remote move/delete and cache files
  let mvTargetBytes := utf8Bytes "t"
  let rSymMv ← sendReq svc (symlinkReq scopeA linksNode "mv" "t")
  let mvCache := (cachePath? config scopeA ["links", "mv"]).getD ""
  let renamedCache := (cachePath? config scopeA ["links", "renamed"]).getD ""
  let putMv ← LeanIn.Task.Async.ofIO remote.putCalls
  let mvCacheHas ← LeanIn.Task.Async.ofIO (fileHasBytes mvCache mvTargetBytes)
  let stMv ← statsOf svc
  let cases := cases ++
    [ checkBool "SYMLINK mv creates symlink entry"
        (symlinkEntryOk rSymMv mvTargetBytes.size) (describeResult rSymMv)
    , checkEq "SYMLINK mv performs one put of target bytes"
        ([{ scope := scopeA, path := ["links", "mv"], data := mvTargetBytes }] : List PutCall)
        (List.drop 1 putMv)
    , checkBool "SYMLINK mv cache file holds target bytes" mvCacheHas s!"{mvCache}"
    , checkEq "SYMLINK mv increments writeThroughs" (stAfterMeta.writeThroughs + 1)
        stMv.writeThroughs ]

  let stBeforeRename ← statsOf svc
  let moveBeforeRename ← LeanIn.Task.Async.ofIO remote.moveCalls
  let rRename ← sendReq svc (renameReq scopeA linksNode linksNode "mv" "renamed")
  let moveAfterRename ← LeanIn.Task.Async.ofIO remote.moveCalls
  let recMvOld ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["links", "mv"])
  let recMvNew ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["links", "renamed"])
  let mvCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent mvCache)
  let renamedCacheBytes ← LeanIn.Task.Async.ofIO (fileHasBytes renamedCache mvTargetBytes)
  let stAfterRename ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "RENAME symlink ok empty" rRename
    , checkEq "RENAME symlink records move call"
        ([{ scope := scopeA, fromPath := ["links", "mv"], toPath := ["links", "renamed"] }] :
          List MoveCall)
        (List.drop moveBeforeRename.length moveAfterRename)
    , checkEq "RENAME symlink removes old remote record" (none : Option ByteArray) recMvOld
    , checkOptBytesEq "RENAME symlink moves target bytes in remote"
        (some mvTargetBytes) recMvNew
    , checkBool "RENAME symlink removes old cache file" mvCacheAbsent s!"{mvCache}"
    , checkBool "RENAME symlink moves target bytes cache file"
        renamedCacheBytes s!"{renamedCache}"
    , checkEq "RENAME symlink increments writeThroughs"
        (stBeforeRename.writeThroughs + 1) stAfterRename.writeThroughs ]

  let stBeforeUnlink ← statsOf svc
  let delBeforeUnlink ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let putBeforeUnlink ← LeanIn.Task.Async.ofIO remote.putCalls
  let rUnlink ← sendReq svc (unlinkReq scopeA linksNode "renamed")
  let delAfterUnlink ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let putAfterUnlink ← LeanIn.Task.Async.ofIO remote.putCalls
  let recRenamedAfter ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["links", "renamed"])
  let renamedCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent renamedCache)
  let stAfterUnlink ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "UNLINK symlink ok empty" rUnlink
    , checkEq "UNLINK symlink records delete call"
        ([{ scope := scopeA, path := ["links", "renamed"] }] : List DeleteCall)
        (List.drop delBeforeUnlink.length delAfterUnlink)
    , checkEq "UNLINK symlink removes remote record" (none : Option ByteArray) recRenamedAfter
    , checkBool "UNLINK symlink removes cache file" renamedCacheAbsent s!"{renamedCache}"
    , checkEq "UNLINK symlink performs no extra remote put" putBeforeUnlink putAfterUnlink
    , checkEq "UNLINK symlink increments writeThroughs"
        (stBeforeUnlink.writeThroughs + 1) stAfterUnlink.writeThroughs ]

  -- SYMLINK refusals leave remote, cache, metadata, and counters unchanged
  let longTarget := String.ofList (List.replicate 4096 'a')
  let stBeforeRef ← statsOf svc
  let putBeforeRef ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeRef ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeRef ← LeanIn.Task.Async.ofIO remote.moveCalls
  let metaBeforeRef ← LeanIn.Task.Async.ofIO metaSrc.calls
  let lnCacheBefore ← LeanIn.Task.Async.ofIO (readFileBytes? symCache)
  let lnRecBefore ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["links", "ln"])
  let rEmpty ← sendReq svc (symlinkReq scopeA linksNode "empty" "")
  let rLong ← sendReq svc (symlinkReq scopeA linksNode "long" longTarget)
  let rDupSym ← sendReq svc (symlinkReq scopeA linksNode "ln" "x")
  let stAfterRef ← statsOf svc
  let putAfterRef ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterRef ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterRef ← LeanIn.Task.Async.ofIO remote.moveCalls
  let metaAfterRef ← LeanIn.Task.Async.ofIO metaSrc.calls
  let emptyCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["links", "empty"]).getD ""))
  let longCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["links", "long"]).getD ""))
  let lnCacheAfter ← LeanIn.Task.Async.ofIO (readFileBytes? symCache)
  let lnRecAfter ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["links", "ln"])
  let cases := cases ++
    [ checkErr "SYMLINK empty target returns inval" .inval rEmpty
    , checkErr "SYMLINK overlong target returns nametoolong" .nametoolong rLong
    , checkErr "SYMLINK duplicate name returns exist" .exist rDupSym
    , checkBool "refused SYMLINK leaves no cache files"
        (emptyCacheAbsent && longCacheAbsent) "cache file present"
    , checkEq "refused SYMLINK performs no remote put" putBeforeRef putAfterRef
    , checkEq "refused SYMLINK performs no remote delete" delBeforeRef delAfterRef
    , checkEq "refused SYMLINK performs no remote move" moveBeforeRef moveAfterRef
    , checkEq "refused SYMLINK performs no metadata source call" metaBeforeRef metaAfterRef
    , checkEq "refused SYMLINK leaves stats unchanged" stBeforeRef stAfterRef
    , checkOptBytesEq "duplicate SYMLINK leaves existing cache bytes unchanged"
        lnCacheBefore lnCacheAfter
    , checkOptBytesEq "duplicate SYMLINK leaves existing remote bytes unchanged"
        lnRecBefore lnRecAfter ]
  pure cases

private def wp9Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp9Cases root
  pure { name := "WP9", cases := cases }

-- WP11 -------------------------------------------------------------------------------------

private def wp11Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP11"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let _ ← putEntry svc (dirEntry ["nodes"] 0x1ed 1000 1000 true .mode)
  let nodesNode ← lookupNode svc scopeA 1 "nodes"
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let cases0 : List CheckCase := []

  -- MKNOD regular file writes through empty bytes and an empty cache file
  let rReg ← sendReq svc (mknodReq scopeA nodesNode "reg" 0x81a4 0)
  let regNode := nodeIdOrZero rReg
  let regCache := (cachePath? config scopeA ["nodes", "reg"]).getD ""
  let putReg ← LeanIn.Task.Async.ofIO remote.putCalls
  let recReg ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["nodes", "reg"])
  let regCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile regCache)
  let regCacheBytes ← LeanIn.Task.Async.ofIO (fileHasBytes regCache emptyBytes)
  let noTmpReg ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stReg ← statsOf svc
  let metaCallsReg ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases0 ++
    [ checkBool "MKNOD reg returns empty regular entry attrs"
        (mknodEntryOk rReg 0x81a4) (describeResult rReg)
    , checkEq "MKNOD reg performs exactly one put of empty bytes"
        ([{ scope := scopeA, path := ["nodes", "reg"], data := emptyBytes }] : List PutCall)
        putReg
    , checkOptBytesEq "MKNOD reg remote record holds empty bytes"
        (some emptyBytes) recReg
    , checkBool "MKNOD reg cache file is regular with empty bytes"
        (regCacheRegular && regCacheBytes) s!"{regCache}"
    , checkBool "MKNOD reg leaves no temporary cache file" noTmpReg s!"{grpRoot}"
    , checkEq "MKNOD reg writeThroughs is 1" (1 : Nat) stReg.writeThroughs
    , checkEq "MKNOD reg writeThroughFailures is 0" (0 : Nat) stReg.writeThroughFailures
    , checkEq "MKNOD reg performs no metadata source load" (0 : Nat) metaCallsReg.length ]

  -- MKNOD with type bits zero also creates a regular writable node
  let rReg2 ← sendReq svc (mknodReq scopeA nodesNode "reg2" 0x180 0)
  let reg2Cache := (cachePath? config scopeA ["nodes", "reg2"]).getD ""
  let putReg2 ← LeanIn.Task.Async.ofIO remote.putCalls
  let recReg2 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["nodes", "reg2"])
  let reg2CacheHas ← LeanIn.Task.Async.ofIO (fileHasBytes reg2Cache emptyBytes)
  let stReg2 ← statsOf svc
  let cases := cases ++
    [ checkBool "MKNOD reg2 type-bits-zero returns regular entry"
        (mknodEntryOk rReg2 0x8180) (describeResult rReg2)
    , checkEq "MKNOD reg2 performs second empty put"
        ([{ scope := scopeA, path := ["nodes", "reg2"], data := emptyBytes }] : List PutCall)
        (List.drop 1 putReg2)
    , checkOptBytesEq "MKNOD reg2 remote record holds empty bytes"
        (some emptyBytes) recReg2
    , checkBool "MKNOD reg2 cache file holds empty bytes" reg2CacheHas s!"{reg2Cache}"
    , checkEq "MKNOD reg2 writeThroughs is 2" (2 : Nat) stReg2.writeThroughs ]

  -- Unsupported special type modes are refused with no write-through or cache work
  let stBeforeSpec ← statsOf svc
  let putBeforeSpec ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaBeforeSpec ← LeanIn.Task.Async.ofIO metaSrc.calls
  let rFifo ← sendReq svc (mknodReq scopeA nodesNode "fifo" 0x11a4 0)
  let rChr ← sendReq svc (mknodReq scopeA nodesNode "chr" 0x21a4 0)
  let rBlk ← sendReq svc (mknodReq scopeA nodesNode "blk" 0x61a4 0)
  let rDir ← sendReq svc (mknodReq scopeA nodesNode "dir" 0x41a4 0)
  let rSym ← sendReq svc (mknodReq scopeA nodesNode "sym" 0xa1a4 0)
  let rSock ← sendReq svc (mknodReq scopeA nodesNode "sock" 0xc1a4 0)
  let stAfterSpec ← statsOf svc
  let putAfterSpec ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaAfterSpec ← LeanIn.Task.Async.ofIO metaSrc.calls
  let fifoCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["nodes", "fifo"]).getD ""))
  let chrCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["nodes", "chr"]).getD ""))
  let blkCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["nodes", "blk"]).getD ""))
  let dirCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["nodes", "dir"]).getD ""))
  let symCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["nodes", "sym"]).getD ""))
  let sockCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["nodes", "sock"]).getD ""))
  let noTmpSpec ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let cases := cases ++
    [ checkErr "MKNOD FIFO mode returns notsupp" .notsupp rFifo
    , checkErr "MKNOD character mode returns notsupp" .notsupp rChr
    , checkErr "MKNOD block mode returns notsupp" .notsupp rBlk
    , checkErr "MKNOD directory mode returns notsupp" .notsupp rDir
    , checkErr "MKNOD symlink mode returns notsupp" .notsupp rSym
    , checkErr "MKNOD sock mode returns notsupp" .notsupp rSock
    , checkBool "unsupported MKNOD leaves no cache files"
        (fifoCacheAbsent && chrCacheAbsent && blkCacheAbsent && dirCacheAbsent &&
          symCacheAbsent && sockCacheAbsent) "cache file present"
    , checkEq "unsupported MKNOD performs no remote put" putBeforeSpec putAfterSpec
    , checkEq "unsupported MKNOD performs no metadata source load"
        metaBeforeSpec metaAfterSpec
    , checkEq "unsupported MKNOD leaves stats unchanged" stBeforeSpec stAfterSpec
    , checkBool "unsupported MKNOD leaves no temporary cache file" noTmpSpec s!"{grpRoot}" ]

  -- Duplicate and synthetic metadata names are refused without metadata or put work
  let stBeforeDup ← statsOf svc
  let putBeforeDup ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaBeforeDup ← LeanIn.Task.Async.ofIO metaSrc.calls
  let rDup ← sendReq svc (mknodReq scopeA nodesNode "reg" 0x81a4 0)
  let rMeta ← sendReq svc (mknodReq scopeA nodesNode ".metadata.json" 0x81a4 0)
  let stAfterDup ← statsOf svc
  let putAfterDup ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaAfterDup ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheNodes := (cachePath? config scopeA (metadataStoragePath ["nodes"])).getD ""
  let metaCacheNodesAbsent ← LeanIn.Task.Async.ofIO (pathAbsent metaCacheNodes)
  let dupMetaCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["nodes", ".metadata.json"]).getD ""))
  let cases := cases ++
    [ checkErr "MKNOD duplicate reg returns exist" .exist rDup
    , checkErr "MKNOD .metadata.json returns exist" .exist rMeta
    , checkEq "MKNOD refusals perform no remote put" putBeforeDup putAfterDup
    , checkEq "MKNOD refusals perform no metadata source load" metaBeforeDup metaAfterDup
    , checkBool "MKNOD .metadata.json writes no metadata cache file"
        metaCacheNodesAbsent s!"{metaCacheNodes}"
    , checkBool "MKNOD .metadata.json leaves no node cache file"
        dupMetaCacheAbsent s!"{metaCacheNodes}"
    , checkEq "MKNOD refusals leave stats unchanged" stBeforeDup stAfterDup ]

  -- denied parent MKNOD increments permissionRefusals without write-through
  let _ ← putPolicyCall svc ["nodes"] (.deny .perm)
  let stBeforeDeny ← statsOf svc
  let putBeforeDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaBeforeDeny ← LeanIn.Task.Async.ofIO metaSrc.calls
  let rDeny ← sendReq svc (mknodReq scopeA nodesNode "denied" 0x81a4 0)
  let stAfterDeny ← statsOf svc
  let putAfterDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaAfterDeny ← LeanIn.Task.Async.ofIO metaSrc.calls
  let denyCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["nodes", "denied"]).getD ""))
  let cases := cases ++
    [ checkErr "denied MKNOD returns perm" .perm rDeny
    , checkEq "denied MKNOD increments permissionRefusals"
        (stBeforeDeny.permissionRefusals + 1) stAfterDeny.permissionRefusals
    , checkEq "denied MKNOD performs no remote put" putBeforeDeny putAfterDeny
    , checkBool "denied MKNOD leaves no cache file" denyCacheAbsent "cache file present"
    , checkEq "denied MKNOD performs no metadata source load" metaBeforeDeny metaAfterDeny
    , checkEq "denied MKNOD leaves writeThroughs unchanged"
        stBeforeDeny.writeThroughs stAfterDeny.writeThroughs ]
  let _ ← putPolicyCall svc ["nodes"] .mode

  -- read-side controls report the created regular node without write-through work
  let rLookupReg ← sendReq svc (lookupReq scopeA nodesNode "reg")
  let rGetattrReg ← sendReq svc (getattrReq scopeA regNode)
  let putAfterRead ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaAfterRead ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterRead ← statsOf svc
  let cases := cases ++
    [ checkBool "LOOKUP mknod node returns empty regular attrs"
        (match entryOut? rLookupReg with
          | some e => mknodWireAttrOk e.attr 0x81a4
          | none => false) (describeResult rLookupReg)
    , checkBool "GETATTR mknod node returns empty regular attrs"
        (match attrOut? rGetattrReg with
          | some a => mknodWireAttrOk a.attr 0x81a4
          | none => false) (describeResult rGetattrReg)
    , checkEq "LOOKUP/GETATTR on mknod node perform no remote put"
        putAfterDup putAfterRead
    , checkEq "LOOKUP/GETATTR on mknod node perform no metadata source load"
        metaAfterDup metaAfterRead
    , checkEq "LOOKUP/GETATTR on mknod node leave writeThroughs unchanged"
        stAfterDeny.writeThroughs stAfterRead.writeThroughs ]
  pure cases

private def wp11Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp11Cases root
  pure { name := "WP11", cases := cases }

-- WP10/WP12 request and assertion helpers --------------------------------------------------

private def linkReq (scope : UserScope) (parent : UInt64) (name : String)
    (oldnodeid : UInt64) : Request :=
  req scope parent (.link { oldnodeid := oldnodeid } (utf8Bytes name))

private def setxattrReq (scope : UserScope) (nodeid : UInt64) (name : String)
    (value : ByteArray) (flags : UInt32 := 0) (setxattrFlags : UInt32 := 0) : Request :=
  req scope nodeid
    (.setxattr
      { size := UInt32.ofNat value.size, flags := flags,
        setxattrFlags := setxattrFlags, padding := 0 }
      (utf8Bytes name) value)

private def getxattrReq (scope : UserScope) (nodeid : UInt64) (size : UInt32)
    (name : String) : Request :=
  req scope nodeid (.getxattr { size := size, padding := 0 } (utf8Bytes name))

private def listxattrReq (scope : UserScope) (nodeid : UInt64) (size : UInt32) : Request :=
  req scope nodeid (.listxattr { size := size, padding := 0 })

private def removexattrReq (scope : UserScope) (nodeid : UInt64) (name : String) : Request :=
  req scope nodeid (.removexattr (utf8Bytes name))

private def setattrTimesIn (atime mtime : UInt64) : SetattrIn :=
  { valid := fattrAtime ||| fattrMtime, padding := 0, fh := 0, size := 0, lockOwner := 0,
    atime := atime, mtime := mtime, ctime := 0, atimensec := 0, mtimensec := 0, ctimensec := 0,
    mode := 0, unused4 := 0, uid := 0, gid := 0, unused5 := 0 }

private def xattrSizeOut? : Except Fuse.Errno Fuse.Reply → Option GetxattrOut
  | .ok (.xattrSize out) => some out
  | _ => none

private def checkXattrSize (label : String) (expected : UInt32)
    (res : Except Fuse.Errno Fuse.Reply) : CheckCase :=
  match xattrSizeOut? res with
  | some out =>
    checkBool label (out.size == expected && out.padding == 0) (describeResult res)
  | none => failCase label s!"expected xattrSize {expected}, observed {describeResult res}"

private def putCount (scope : UserScope) (path : Provider.Path) (data : ByteArray)
    (calls : List PutCall) : Nat :=
  (calls.filter (fun c => c.scope == scope && c.path == path && c.data == data)).length

private def openGranted (res : Except Fuse.Errno Fuse.Reply) : Bool :=
  match openOut? res with
  | some o => o.fh != 0 && o.backingId == 0
  | none => false

-- WP10 -------------------------------------------------------------------------------------

private def wp10Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP10"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let _ ← putEntry svc (dirEntry ["hard"] 0x1ed 1000 1000 true .mode)
  let bytesA := ByteArray.mk #[10, 20, 30]
  let _ ← putEntry svc (virtualEntry ["hard", "a"] bytesA 0x1b6 1000 1000 true 1 .mode)
  let pBytes := ByteArray.mk #[7, 8, 9]
  let _ ← putEntry svc (virtualEntry ["hard", "p"] pBytes 0x1b6 1000 1000 true 1 .mode)
  let hardNode ← lookupNode svc scopeA 1 "hard"
  let aNode ← lookupNode svc scopeA hardNode "a"
  let aCache := (cachePath? config scopeA ["hard", "a"]).getD ""
  let bCache := (cachePath? config scopeA ["hard", "b"]).getD ""
  let stBase ← statsOf svc
  let putBase ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaBase ← LeanIn.Task.Async.ofIO metaSrc.calls
  let aCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent aCache)
  let cases0 : List CheckCase :=
    [ checkEq "WP10 setup performs no remote put" ([] : List PutCall) putBase
    , checkEq "WP10 setup leaves writeThroughs 0" (0 : Nat) stBase.writeThroughs
    , checkEq "WP10 setup performs no metadata source call" ([] : List MetaCall) metaBase
    , checkBool "WP10 setup leaves a cache absent" aCacheAbsent s!"{aCache}" ]

  -- LINK b shares the source node, writes through only the new link path, and skips a
  let rLink ← sendReq svc (linkReq scopeA hardNode "b" aNode)
  let bNode := nodeIdOrZero rLink
  let putLink ← LeanIn.Task.Async.ofIO remote.putCalls
  let recBLink ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "b"])
  let bCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile bCache)
  let bCacheBytes ← LeanIn.Task.Async.ofIO (fileHasBytes bCache bytesA)
  let aCacheAfterLink ← LeanIn.Task.Async.ofIO (pathAbsent aCache)
  let noTmpLink ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stLink ← statsOf svc
  let metaLink ← LeanIn.Task.Async.ofIO metaSrc.calls
  let linkNlink := match entryOut? rLink with | some e => e.attr.nlink | none => 0
  let cases := cases0 ++
    [ checkBool "LINK b returns entry with shared node id and nlink 2"
        (bNode == aNode && bNode != 0 && linkNlink == 2) (describeResult rLink)
    , checkEq "LINK b performs exactly one put of the new link path bytes"
        ([{ scope := scopeA, path := ["hard", "b"], data := bytesA }] : List PutCall)
        (List.drop putBase.length putLink)
    , checkOptBytesEq "LINK b remote record holds bytesA"
        (some bytesA) recBLink
    , checkBool "LINK b cache file is regular with bytesA"
        (bCacheRegular && bCacheBytes) s!"{bCache}"
    , checkBool "LINK b leaves no temporary cache file" noTmpLink s!"{grpRoot}"
    , checkEq "LINK b increments writeThroughs by exactly 1"
        (stBase.writeThroughs + 1) stLink.writeThroughs
    , checkEq "LINK b records no put for source path a"
        (0 : Nat) (putCount scopeA ["hard", "a"] bytesA (List.drop putBase.length putLink))
    , checkBool "LINK b creates no cache file for source path a"
        aCacheAfterLink s!"{aCache}"
    , checkEq "LINK b performs no metadata source call" metaBase metaLink ]

  -- Writes through one hard-linked path update both content paths and preserve pinned reads
  let newBytes := ByteArray.mk #[99, 20, 30]
  let rOpenOld ← sendReq svc (openReq scopeA aNode 0)
  let oldFh := match openOut? rOpenOld with | some o => o.fh | none => 0
  let rOpenWrite ← sendReq svc (openReq scopeA bNode 1)
  let writeFh := match openOut? rOpenWrite with | some o => o.fh | none => 0
  let putBeforeWrite ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBeforeWrite ← statsOf svc
  let rWrite ← sendReq svc (writeReq scopeA bNode writeFh 0 newBytes)
  let putAfterWrite ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPuts := List.drop putBeforeWrite.length putAfterWrite
  let recAWrite ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "a"])
  let recBWrite ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "b"])
  let cacheAWrite ← LeanIn.Task.Async.ofIO (fileHasBytes aCache newBytes)
  let cacheBWrite ← LeanIn.Task.Async.ofIO (fileHasBytes bCache newBytes)
  let noTmpWrite ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stWrite ← statsOf svc
  let rReadOld ← sendReq svc (readReq scopeA aNode oldFh 0 3)
  let rReadLive ← sendReq svc (readReq scopeA bNode writeFh 0 3)
  let cases := cases ++
    [ checkBool "write-intent OPEN b grants a writable handle"
        (openGranted rOpenWrite) (describeResult rOpenWrite)
    , checkEq "WRITE through b reports size 3"
        (some ({ size := 3, padding := 0 } : WriteOut)) (writeOut? rWrite)
    , checkEq "WRITE through b performs two puts"
        (2 : Nat) newPuts.length
    , checkBool "WRITE through b puts updated bytes once for a and once for b"
        (putCount scopeA ["hard", "a"] newBytes newPuts == 1 &&
          putCount scopeA ["hard", "b"] newBytes newPuts == 1)
        s!"{repr newPuts}"
    , checkOptBytesEq "WRITE remote record a holds updated bytes"
        (some newBytes) recAWrite
    , checkOptBytesEq "WRITE remote record b holds updated bytes"
        (some newBytes) recBWrite
    , checkBool "WRITE cache files a and b hold updated bytes"
        (cacheAWrite && cacheBWrite) s!"{aCache} {bCache}"
    , checkBool "WRITE leaves no temporary cache file" noTmpWrite s!"{grpRoot}"
    , checkEq "WRITE through b increments writeThroughs by 2"
        (stBeforeWrite.writeThroughs + 2) stWrite.writeThroughs
    , checkEq "pinned read handle on a keeps old bytes"
        (some bytesA) (dataOut? rReadOld)
    , checkEq "live write handle on b reads updated bytes"
        (some newBytes) (dataOut? rReadLive) ]

  -- Xattr-only changes across the link group perform no byte put or cache work
  let xattrVal := utf8Bytes "v"
  let putBeforeXattr ← LeanIn.Task.Async.ofIO remote.putCalls
  let recABeforeXattr ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "a"])
  let recBBeforeXattr ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "b"])
  let cacheABeforeXattr ← LeanIn.Task.Async.ofIO (readFileBytes? aCache)
  let cacheBBeforeXattr ← LeanIn.Task.Async.ofIO (readFileBytes? bCache)
  let stBeforeXattr ← statsOf svc
  let metaBeforeXattr ← LeanIn.Task.Async.ofIO metaSrc.calls
  let rSetXattr ← sendReq svc (setxattrReq scopeA aNode "user.k" xattrVal)
  let rGetXattrB ← sendReq svc (getxattrReq scopeA bNode 1 "user.k")
  let rRemoveXattrB ← sendReq svc (removexattrReq scopeA bNode "user.k")
  let rGetXattrA ← sendReq svc (getxattrReq scopeA aNode 1 "user.k")
  let putAfterXattr ← LeanIn.Task.Async.ofIO remote.putCalls
  let recAAfterXattr ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "a"])
  let recBAfterXattr ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "b"])
  let cacheAAfterXattr ← LeanIn.Task.Async.ofIO (readFileBytes? aCache)
  let cacheBAfterXattr ← LeanIn.Task.Async.ofIO (readFileBytes? bCache)
  let noTmpXattr ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAfterXattr ← statsOf svc
  let metaAfterXattr ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases ++
    [ checkOkEmpty "SETXATTR on a returns ok empty" rSetXattr
    , checkEq "GETXATTR through b returns the shared xattr value"
        (some xattrVal) (dataOut? rGetXattrB)
    , checkOkEmpty "REMOVEXATTR through b returns ok empty" rRemoveXattrB
    , checkErr "GETXATTR after shared removal returns nodata" .nodata rGetXattrA
    , checkEq "shared xattr-only change performs no remote put"
        putBeforeXattr putAfterXattr
    , checkOptBytesEq "shared xattr-only change leaves remote record a unchanged"
        recABeforeXattr recAAfterXattr
    , checkOptBytesEq "shared xattr-only change leaves remote record b unchanged"
        recBBeforeXattr recBAfterXattr
    , checkOptBytesEq "shared xattr-only change leaves cache a bytes unchanged"
        cacheABeforeXattr cacheAAfterXattr
    , checkOptBytesEq "shared xattr-only change leaves cache b bytes unchanged"
        cacheBBeforeXattr cacheBAfterXattr
    , checkBool "shared xattr-only change leaves no temporary cache file"
        noTmpXattr s!"{grpRoot}"
    , checkEq "shared xattr-only change leaves writeThroughs unchanged"
        stBeforeXattr.writeThroughs stAfterXattr.writeThroughs
    , checkEq "shared xattr-only change performs no metadata source call"
        metaBeforeXattr metaAfterXattr ]

  -- UNLINK b deletes only the removed link path and leaves a's content untouched
  let putBeforeUnlink ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeUnlink ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let recABeforeUnlink ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "a"])
  let cacheABeforeUnlink ← LeanIn.Task.Async.ofIO (readFileBytes? aCache)
  let stBeforeUnlink ← statsOf svc
  let rUnlinkB ← sendReq svc (unlinkReq scopeA hardNode "b")
  let delAfterUnlink ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let putAfterUnlink ← LeanIn.Task.Async.ofIO remote.putCalls
  let recBAfterUnlink ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "b"])
  let recAAfterUnlink ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "a"])
  let cacheAAfterUnlink ← LeanIn.Task.Async.ofIO (readFileBytes? aCache)
  let bCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent bCache)
  let stAfterUnlink ← statsOf svc
  let rLookupB ← sendReq svc (lookupReq scopeA hardNode "b")
  let rGetattrAUnlink ← sendReq svc (getattrReq scopeA aNode)
  let rOpenAUnlink ← sendReq svc (openReq scopeA aNode 0)
  let aUnlinkAttrOk :=
    match attrOut? rGetattrAUnlink with
    | some a => a.attr.nlink == 1 && (a.attr.mode &&& 0xF000) == 0x8000
    | none => false
  let cases := cases ++
    [ checkOkEmpty "UNLINK b returns ok empty" rUnlinkB
    , checkEq "UNLINK b records one delete call for b"
        ([{ scope := scopeA, path := ["hard", "b"] }] : List DeleteCall)
        (List.drop delBeforeUnlink.length delAfterUnlink)
    , checkEq "UNLINK b removes b remote record" (none : Option ByteArray) recBAfterUnlink
    , checkBool "UNLINK b removes b cache file" bCacheAbsent s!"{bCache}"
    , checkEq "UNLINK b performs no remote put for a nlink decrement"
        putBeforeUnlink putAfterUnlink
    , checkOptBytesEq "UNLINK b leaves a remote record bytes unchanged"
        recABeforeUnlink recAAfterUnlink
    , checkOptBytesEq "UNLINK b leaves a cache bytes unchanged"
        cacheABeforeUnlink cacheAAfterUnlink
    , checkEq "UNLINK b increments writeThroughs by 1"
        (stBeforeUnlink.writeThroughs + 1) stAfterUnlink.writeThroughs
    , checkErr "LOOKUP removed link b returns noent" .noent rLookupB
    , checkBool "surviving a remains regular with nlink 1" aUnlinkAttrOk
        (describeResult rGetattrAUnlink)
    , checkBool "surviving a remains openable" (openOut? rOpenAUnlink).isSome
        (describeResult rOpenAUnlink) ]

  -- RENAME of a link path moves its remote/cache entry without touching a
  let putBeforeLinkC ← LeanIn.Task.Async.ofIO remote.putCalls
  let rLinkC ← sendReq svc (linkReq scopeA hardNode "c" aNode)
  let cNode := nodeIdOrZero rLinkC
  let cCache := (cachePath? config scopeA ["hard", "c"]).getD ""
  let dCache := (cachePath? config scopeA ["hard", "d"]).getD ""
  let putLinkC ← LeanIn.Task.Async.ofIO remote.putCalls
  let recCLink ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "c"])
  let cCacheBytes ← LeanIn.Task.Async.ofIO (fileHasBytes cCache newBytes)
  let stLinkC ← statsOf svc
  let linkCNlink := match entryOut? rLinkC with | some e => e.attr.nlink | none => 0
  let cases := cases ++
    [ checkBool "LINK c returns shared node id with nlink 2"
        (cNode == aNode && cNode != 0 && linkCNlink == 2) (describeResult rLinkC)
    , checkEq "LINK c writes through only c with shared bytes"
        ([{ scope := scopeA, path := ["hard", "c"], data := newBytes }] : List PutCall)
        (List.drop putBeforeLinkC.length putLinkC)
    , checkOptBytesEq "LINK c remote record holds shared bytes"
        (some newBytes) recCLink
    , checkBool "LINK c cache file holds shared bytes" cCacheBytes s!"{cCache}"
    , checkEq "LINK c increments writeThroughs by 1"
        (stAfterUnlink.writeThroughs + 1) stLinkC.writeThroughs ]
  let putBeforeRename ← LeanIn.Task.Async.ofIO remote.putCalls
  let moveBeforeRename ← LeanIn.Task.Async.ofIO remote.moveCalls
  let recABeforeRename ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "a"])
  let cacheABeforeRename ← LeanIn.Task.Async.ofIO (readFileBytes? aCache)
  let stBeforeRename ← statsOf svc
  let rRenameCD ← sendReq svc (renameReq scopeA hardNode hardNode "c" "d")
  let moveAfterRename ← LeanIn.Task.Async.ofIO remote.moveCalls
  let putAfterRename ← LeanIn.Task.Async.ofIO remote.putCalls
  let recCAfterRename ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "c"])
  let recDAfterRename ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "d"])
  let cacheCAbsent ← LeanIn.Task.Async.ofIO (pathAbsent cCache)
  let dCacheBytes ← LeanIn.Task.Async.ofIO (fileHasBytes dCache newBytes)
  let recAAfterRename ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "a"])
  let cacheAAfterRename ← LeanIn.Task.Async.ofIO (readFileBytes? aCache)
  let noTmpRename ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAfterRename ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "RENAME c to d returns ok empty" rRenameCD
    , checkEq "RENAME c to d records one move call"
        ([{ scope := scopeA, fromPath := ["hard", "c"], toPath := ["hard", "d"] }] :
          List MoveCall)
        (List.drop moveBeforeRename.length moveAfterRename)
    , checkEq "RENAME c to d removes old remote record"
        (none : Option ByteArray) recCAfterRename
    , checkOptBytesEq "RENAME c to d writes new remote record with shared bytes"
        (some newBytes) recDAfterRename
    , checkBool "RENAME c to d removes old cache file" cacheCAbsent s!"{cCache}"
    , checkBool "RENAME c to d writes new cache file with shared bytes"
        dCacheBytes s!"{dCache}"
    , checkEq "RENAME c to d performs no remote put" putBeforeRename putAfterRename
    , checkOptBytesEq "RENAME c to d leaves a remote record untouched"
        recABeforeRename recAAfterRename
    , checkOptBytesEq "RENAME c to d leaves a cache untouched"
        cacheABeforeRename cacheAAfterRename
    , checkBool "RENAME c to d leaves no temporary cache file" noTmpRename s!"{grpRoot}"
    , checkEq "RENAME c to d increments writeThroughs by 1"
        (stBeforeRename.writeThroughs + 1) stAfterRename.writeThroughs ]

  -- A fresh link path with a single node binding observes per-path policy overrides
  let pNode ← lookupNode svc scopeA hardNode "p"
  let rLinkQ ← sendReq svc (linkReq scopeA hardNode "q" pNode)
  let qNode := nodeIdOrZero rLinkQ
  let qCache := (cachePath? config scopeA ["hard", "q"]).getD ""
  let rUnlinkP ← sendReq svc (unlinkReq scopeA hardNode "p")
  let cases := cases ++
    [ checkBool "LINK q from p binds shared node" (qNode == pNode && qNode != 0)
        (describeResult rLinkQ)
    , checkOkEmpty "UNLINK p leaves q as the remaining link path" rUnlinkP ]
  let _ ← putPolicyCall svc ["hard", "q"] (.deny .perm)
  let stBeforeDenyQ ← statsOf svc
  let putBeforeDenyQ ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeDenyQ ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeDenyQ ← LeanIn.Task.Async.ofIO remote.moveCalls
  let recQBeforeDeny ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "q"])
  let cacheQBeforeDeny ← LeanIn.Task.Async.ofIO (readFileBytes? qCache)
  let recABeforeDenyQ ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "a"])
  let cacheABeforeDenyQ ← LeanIn.Task.Async.ofIO (readFileBytes? aCache)
  let rOpenQDenied ← sendReq svc (openReq scopeA qNode 1)
  let stAfterDenyQ ← statsOf svc
  let rOpenAAllowed ← sendReq svc (openReq scopeA aNode 1)
  let stAfterDenyOps ← statsOf svc
  let putAfterDenyOps ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterDenyOps ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterDenyOps ← LeanIn.Task.Async.ofIO remote.moveCalls
  let recQAfterDenyOps ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "q"])
  let cacheQAfterDenyOps ← LeanIn.Task.Async.ofIO (readFileBytes? qCache)
  let recAAfterDenyOps ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["hard", "a"])
  let cacheAAfterDenyOps ← LeanIn.Task.Async.ofIO (readFileBytes? aCache)
  let _ ← putPolicyCall svc ["hard", "q"] .mode
  let rOpenQAllowed ← sendReq svc (openReq scopeA qNode 1)
  let stAfterPolicy ← statsOf svc
  let cases := cases ++
    [ checkErr "denied write-intent OPEN on link path q returns perm" .perm rOpenQDenied
    , checkEq "denied OPEN on q increments permissionRefusals"
        (stBeforeDenyQ.permissionRefusals + 1) stAfterDenyQ.permissionRefusals
    , checkBool "OPEN on a under its own policy still succeeds"
        (openGranted rOpenAAllowed) (describeResult rOpenAAllowed)
    , checkBool "OPEN on q succeeds after restoring its policy"
        (openGranted rOpenQAllowed) (describeResult rOpenQAllowed)
    , checkEq "per-path policy refusals perform no remote put"
        putBeforeDenyQ putAfterDenyOps
    , checkEq "per-path policy refusals perform no remote delete"
        delBeforeDenyQ delAfterDenyOps
    , checkEq "per-path policy refusals perform no remote move"
        moveBeforeDenyQ moveAfterDenyOps
    , checkOptBytesEq "per-path policy refusals leave q remote record intact"
        recQBeforeDeny recQAfterDenyOps
    , checkOptBytesEq "per-path policy refusals leave q cache bytes intact"
        cacheQBeforeDeny cacheQAfterDenyOps
    , checkOptBytesEq "per-path policy refusals leave a remote record intact"
        recABeforeDenyQ recAAfterDenyOps
    , checkOptBytesEq "per-path policy refusals leave a cache bytes intact"
        cacheABeforeDenyQ cacheAAfterDenyOps
    , checkEq "per-path policy refusals leave writeThroughs unchanged"
        stBeforeDenyQ.writeThroughs stAfterDenyOps.writeThroughs
    , checkEq "successful OPEN requests leave permissionRefusals at +1"
        (stBeforeDenyQ.permissionRefusals + 1) stAfterPolicy.permissionRefusals ]

  -- LINK refusals leave remote, cache, metadata, and counters untouched
  let metaBeforeRefusals ← LeanIn.Task.Async.ofIO metaSrc.calls
  let putBeforeParentDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeParentDeny ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeParentDeny ← LeanIn.Task.Async.ofIO remote.moveCalls
  let _ ← putPolicyCall svc ["hard"] (.deny .perm)
  let stBeforeParentDeny ← statsOf svc
  let rParentDeny ← sendReq svc (linkReq scopeA hardNode "denied" aNode)
  let stAfterParentDeny ← statsOf svc
  let putAfterParentDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterParentDeny ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterParentDeny ← LeanIn.Task.Async.ofIO remote.moveCalls
  let metaAfterParentDeny ← LeanIn.Task.Async.ofIO metaSrc.calls
  let deniedCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["hard", "denied"]).getD ""))
  let _ ← putPolicyCall svc ["hard"] .mode
  let cases := cases ++
    [ checkErr "denied parent LINK returns perm" .perm rParentDeny
    , checkEq "denied parent LINK increments permissionRefusals"
        (stBeforeParentDeny.permissionRefusals + 1) stAfterParentDeny.permissionRefusals
    , checkEq "denied parent LINK performs no remote put"
        putBeforeParentDeny putAfterParentDeny
    , checkEq "denied parent LINK performs no remote delete"
        delBeforeParentDeny delAfterParentDeny
    , checkEq "denied parent LINK performs no remote move"
        moveBeforeParentDeny moveAfterParentDeny
    , checkBool "denied parent LINK leaves no cache file"
        deniedCacheAbsent "cache file present"
    , checkEq "denied parent LINK performs no metadata source call"
        metaBeforeRefusals metaAfterParentDeny
    , checkEq "denied parent LINK leaves writeThroughs unchanged"
        stBeforeParentDeny.writeThroughs stAfterParentDeny.writeThroughs ]

  let stBeforeMetaLink ← statsOf svc
  let putBeforeMetaLink ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaBeforeMetaLink ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheHard := (cachePath? config scopeA (metadataStoragePath ["hard"])).getD ""
  let metaChildCache := (cachePath? config scopeA ["hard", ".metadata.json"]).getD ""
  let rMetaNameLink ← sendReq svc (linkReq scopeA hardNode ".metadata.json" aNode)
  let stAfterMetaLink ← statsOf svc
  let putAfterMetaLink ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaAfterMetaLink ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheHardAbsent ← LeanIn.Task.Async.ofIO (pathAbsent metaCacheHard)
  let metaChildCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent metaChildCache)
  let cases := cases ++
    [ checkErr "LINK .metadata.json returns exist" .exist rMetaNameLink
    , checkEq "LINK .metadata.json performs no remote put"
        putBeforeMetaLink putAfterMetaLink
    , checkEq "LINK .metadata.json performs no metadata source call"
        metaBeforeMetaLink metaAfterMetaLink
    , checkBool "LINK .metadata.json writes no metadata cache file"
        metaCacheHardAbsent s!"{metaCacheHard}"
    , checkBool "LINK .metadata.json leaves no child cache file"
        metaChildCacheAbsent s!"{metaChildCache}"
    , checkEq "LINK .metadata.json leaves stats unchanged"
        stBeforeMetaLink stAfterMetaLink ]

  let stBeforeDirSrc ← statsOf svc
  let putBeforeDirSrc ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeDirSrc ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeDirSrc ← LeanIn.Task.Async.ofIO remote.moveCalls
  let metaBeforeDirSrc ← LeanIn.Task.Async.ofIO metaSrc.calls
  let rDirSrc ← sendReq svc (linkReq scopeA hardNode "dirsrc" hardNode)
  let stAfterDirSrc ← statsOf svc
  let putAfterDirSrc ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterDirSrc ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterDirSrc ← LeanIn.Task.Async.ofIO remote.moveCalls
  let metaAfterDirSrc ← LeanIn.Task.Async.ofIO metaSrc.calls
  let dirSrcCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["hard", "dirsrc"]).getD ""))
  let cases := cases ++
    [ checkErr "LINK from a directory source returns perm" .perm rDirSrc
    , checkEq "LINK from a directory source increments permissionRefusals"
        (stBeforeDirSrc.permissionRefusals + 1) stAfterDirSrc.permissionRefusals
    , checkEq "LINK from a directory source performs no remote put"
        putBeforeDirSrc putAfterDirSrc
    , checkEq "LINK from a directory source performs no remote delete"
        delBeforeDirSrc delAfterDirSrc
    , checkEq "LINK from a directory source performs no remote move"
        moveBeforeDirSrc moveAfterDirSrc
    , checkBool "LINK from a directory source leaves no cache file"
        dirSrcCacheAbsent "cache file present"
    , checkEq "LINK from a directory source performs no metadata source call"
        metaBeforeDirSrc metaAfterDirSrc
    , checkEq "LINK from a directory source leaves writeThroughs unchanged"
        stBeforeDirSrc.writeThroughs stAfterDirSrc.writeThroughs ]

  let stBeforeDupLink ← statsOf svc
  let putBeforeDupLink ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeDupLink ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeDupLink ← LeanIn.Task.Async.ofIO remote.moveCalls
  let metaBeforeDupLink ← LeanIn.Task.Async.ofIO metaSrc.calls
  let rDupLink ← sendReq svc (linkReq scopeA hardNode "a" aNode)
  let stAfterDupLink ← statsOf svc
  let putAfterDupLink ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterDupLink ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterDupLink ← LeanIn.Task.Async.ofIO remote.moveCalls
  let metaAfterDupLink ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases ++
    [ checkErr "duplicate LINK name returns exist" .exist rDupLink
    , checkEq "duplicate LINK name leaves stats unchanged"
        stBeforeDupLink stAfterDupLink
    , checkEq "duplicate LINK name performs no remote put"
        putBeforeDupLink putAfterDupLink
    , checkEq "duplicate LINK name performs no remote delete"
        delBeforeDupLink delAfterDupLink
    , checkEq "duplicate LINK name performs no remote move"
        moveBeforeDupLink moveAfterDupLink
    , checkEq "duplicate LINK name performs no metadata source call"
        metaBeforeDupLink metaAfterDupLink
    , checkEq "LINK refusals perform no metadata source call"
        metaBeforeRefusals metaAfterDupLink ]
  pure cases

private def wp10Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp10Cases root
  pure { name := "WP10", cases := cases }

-- WP12 -------------------------------------------------------------------------------------

private def wp12Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP12"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let _ ← putEntry svc (dirEntry ["xattr"] 0x1ed 1000 1000 true .mode)
  let _ ← putEntry svc (dirEntry ["xattr", "meta"] 0x1ed 1000 1000 true .mode)
  let initialBytes := ByteArray.mk #[0, 0, 0]
  let _ ← putEntry svc
    (virtualEntry ["xattr", "f"] initialBytes 0x1a4 1000 1000 true 1 .mode)
  let roBase := virtualEntry ["xattr", "ro"] (utf8Bytes "ro") 0x180 1000 1000 true 1 .mode
  let roEntry : Provider.Entry :=
    { roBase with xattrs := [(utf8Bytes "user.k", utf8Bytes "v")] }
  let _ ← putEntry svc roEntry
  let meta1 : Provider.Metadata := { version := 1, entries := [("k", "m")] }
  let rendered1 := Provider.Metadata.renderJson meta1
  LeanIn.Task.Async.ofIO (metaSrc.putResponse scopeA ["xattr", "meta"] meta1)
  let _ ← putMetadataCall svc scopeA ["xattr", "meta"] meta1
  let xattrNode ← lookupNode svc scopeA 1 "xattr"
  let fNode ← lookupNode svc scopeA xattrNode "f"
  let roNode ← lookupNode svc scopeA xattrNode "ro"
  let fCache := (cachePath? config scopeA ["xattr", "f"]).getD ""
  let bytes123 := ByteArray.mk #[1, 2, 3]
  let cases0 : List CheckCase := []

  -- Baseline content write-through for f
  let rOpenF ← sendReq svc (openReq scopeA fNode 1)
  let writeFh := match openOut? rOpenF with | some o => o.fh | none => 0
  let rWriteF ← sendReq svc (writeReq scopeA fNode writeFh 0 bytes123)
  let putBase ← LeanIn.Task.Async.ofIO remote.putCalls
  let recFBase ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["xattr", "f"])
  let fCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile fCache)
  let fCacheBase ← LeanIn.Task.Async.ofIO (fileHasBytes fCache bytes123)
  let noTmpBase ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stBase ← statsOf svc
  let cases := cases0 ++
    [ checkBool "write-intent OPEN f grants a writable handle"
        (openGranted rOpenF) (describeResult rOpenF)
    , checkEq "baseline WRITE f reports size 3"
        (some ({ size := 3, padding := 0 } : WriteOut)) (writeOut? rWriteF)
    , checkEq "baseline WRITE f performs one put of bytes123"
        ([{ scope := scopeA, path := ["xattr", "f"], data := bytes123 }] : List PutCall)
        putBase
    , checkOptBytesEq "baseline WRITE f remote record holds bytes123"
        (some bytes123) recFBase
    , checkBool "baseline WRITE f cache file is regular with bytes123"
        (fCacheRegular && fCacheBase) s!"{fCache}"
    , checkBool "baseline WRITE f leaves no temporary cache file" noTmpBase s!"{grpRoot}"
    , checkBool "baseline WRITE f counters"
        (stBase.writeThroughs == 1 && stBase.writeThroughFailures == 0 &&
          stBase.permissionRefusals == 0 && stBase.metadataLoads == 0 &&
          stBase.metadataPersists == 0)
        s!"{repr stBase}" ]

  -- Xattr operations on writable virtual f
  let vBytes := utf8Bytes "v"
  let wBytes := utf8Bytes "w"
  let kPayload := (utf8Bytes "user.k").append (ByteArray.mk #[(0 : UInt8)])
  let rSetK ← sendReq svc (setxattrReq scopeA fNode "user.k" vBytes 0 0)
  let rGetSize ← sendReq svc (getxattrReq scopeA fNode 0 "user.k")
  let rGetVal ← sendReq svc (getxattrReq scopeA fNode 1 "user.k")
  let rSetTmp ← sendReq svc (setxattrReq scopeA fNode "user.tmp" (utf8Bytes "xy") 0 0)
  let rGetTmpRange ← sendReq svc (getxattrReq scopeA fNode 1 "user.tmp")
  let rRemTmp ← sendReq svc (removexattrReq scopeA fNode "user.tmp")
  let rGetAbsent ← sendReq svc (getxattrReq scopeA fNode 8 "user.none")
  let rListSize ← sendReq svc (listxattrReq scopeA fNode 0)
  let rListSmall ← sendReq svc (listxattrReq scopeA fNode 6)
  let rListOk ← sendReq svc (listxattrReq scopeA fNode 7)
  let rCreateExisting ← sendReq svc (setxattrReq scopeA fNode "user.k" wBytes 1 0)
  let rReplaceAbsent ← sendReq svc (setxattrReq scopeA fNode "user.none" wBytes 2 0)
  let rBadSetFlags ← sendReq svc (setxattrReq scopeA fNode "user.k" wBytes 0 1)
  let rBadFlags ← sendReq svc (setxattrReq scopeA fNode "user.k" wBytes 3 0)
  let rEmptyName ← sendReq svc (setxattrReq scopeA fNode "" wBytes 0 0)
  let longName := String.ofList (List.replicate 256 'a')
  let rLongName ← sendReq svc (setxattrReq scopeA fNode longName wBytes 0 0)
  let rRemoveK ← sendReq svc (removexattrReq scopeA fNode "user.k")
  let rGetAfterRemove ← sendReq svc (getxattrReq scopeA fNode 8 "user.k")
  let rRemoveAbsent ← sendReq svc (removexattrReq scopeA fNode "user.k")
  let putAfterXattr ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterXattr ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterXattr ← LeanIn.Task.Async.ofIO remote.moveCalls
  let recFAfterXattr ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["xattr", "f"])
  let fCacheAfterXattr ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let noTmpXattr ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAfterXattr ← statsOf svc
  let metaCallsXattr ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases ++
    [ checkOkEmpty "SETXATTR user.k returns ok empty" rSetK
    , checkXattrSize "GETXATTR user.k size 0 reports 1" 1 rGetSize
    , checkEq "GETXATTR user.k returns value v" (some vBytes) (dataOut? rGetVal)
    , checkOkEmpty "SETXATTR user.tmp returns ok empty" rSetTmp
    , checkErr "GETXATTR user.tmp with short buffer returns range" .range rGetTmpRange
    , checkOkEmpty "REMOVEXATTR user.tmp returns ok empty" rRemTmp
    , checkErr "GETXATTR absent name returns nodata" .nodata rGetAbsent
    , checkXattrSize "LISTXATTR size 0 reports user.k NUL length 7" 7 rListSize
    , checkErr "LISTXATTR with short buffer returns range" .range rListSmall
    , checkEq "LISTXATTR returns sorted NUL-terminated names"
        (some kPayload) (dataOut? rListOk)
    , checkErr "SETXATTR XATTR_CREATE on existing returns exist" .exist rCreateExisting
    , checkErr "SETXATTR XATTR_REPLACE on absent returns nodata" .nodata rReplaceAbsent
    , checkErr "SETXATTR non-zero setxattrFlags returns notsupp" .notsupp rBadSetFlags
    , checkErr "SETXATTR invalid flags returns inval" .inval rBadFlags
    , checkErr "SETXATTR empty name returns inval" .inval rEmptyName
    , checkErr "SETXATTR overlong name returns nametoolong" .nametoolong rLongName
    , checkOkEmpty "REMOVEXATTR user.k returns ok empty" rRemoveK
    , checkErr "GETXATTR removed name returns nodata" .nodata rGetAfterRemove
    , checkErr "REMOVEXATTR absent name returns nodata" .nodata rRemoveAbsent
    , checkEq "xattr-only operations perform no remote put" putBase putAfterXattr
    , checkEq "xattr-only operations perform no remote delete" ([] : List DeleteCall)
        delAfterXattr
    , checkEq "xattr-only operations perform no remote move" ([] : List MoveCall)
        moveAfterXattr
    , checkOptBytesEq "xattr-only operations leave remote record bytes unchanged"
        (some bytes123) recFAfterXattr
    , checkOptBytesEq "xattr-only operations leave cache bytes unchanged"
        (some bytes123) fCacheAfterXattr
    , checkBool "xattr-only operations leave no temporary cache file"
        noTmpXattr s!"{grpRoot}"
    , checkEq "xattr-only operations leave writeThroughs at 1"
        (1 : Nat) stAfterXattr.writeThroughs
    , checkEq "xattr-only operations leave permissionRefusals at 0"
        (0 : Nat) stAfterXattr.permissionRefusals
    , checkEq "xattr-only operations perform no metadata source call"
        ([] : List MetaCall) metaCallsXattr ]

  -- Composition red: xattr plus timestamp-only SETATTR must not rewrite content bytes
  let rSetRed ← sendReq svc (setxattrReq scopeA fNode "user.k" vBytes 0 0)
  let putBeforeTime ← LeanIn.Task.Async.ofIO remote.putCalls
  let recFBeforeTime ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["xattr", "f"])
  let fCacheBeforeTime ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let stBeforeTime ← statsOf svc
  let metaBeforeTime ← LeanIn.Task.Async.ofIO metaSrc.calls
  let atimeVal : UInt64 := 123456
  let mtimeVal : UInt64 := 234567
  let rTime ← sendReq svc
    (setattrReq scopeA fNode (setattrTimesIn atimeVal mtimeVal))
  let putAfterTime ← LeanIn.Task.Async.ofIO remote.putCalls
  let recFAfterTime ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["xattr", "f"])
  let fCacheAfterTime ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let noTmpTime ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAfterTime ← statsOf svc
  let metaAfterTime ← LeanIn.Task.Async.ofIO metaSrc.calls
  let timeAttrOk :=
    match attrOut? rTime with
    | some a => a.attr.atime == atimeVal && a.attr.mtime == mtimeVal
    | none => false
  let cases := cases ++
    [ checkOkEmpty "SETXATTR user.k before timestamp SETATTR returns ok empty" rSetRed
    , checkBool "timestamp-only SETATTR returns updated attr times"
        timeAttrOk (describeResult rTime)
    , checkEq "timestamp-only SETATTR after xattr performs no remote put"
        putBeforeTime putAfterTime
    , checkOptBytesEq "timestamp-only SETATTR leaves remote record bytes unchanged"
        recFBeforeTime recFAfterTime
    , checkOptBytesEq "timestamp-only SETATTR leaves cache bytes unchanged"
        fCacheBeforeTime fCacheAfterTime
    , checkEq "timestamp-only SETATTR leaves writeThroughs unchanged"
        stBeforeTime.writeThroughs stAfterTime.writeThroughs
    , checkBool "timestamp-only SETATTR leaves no temporary cache file"
        noTmpTime s!"{grpRoot}"
    , checkEq "timestamp-only SETATTR performs no metadata source call"
        metaBeforeTime metaAfterTime ]

  -- Hard-link xattr sharing: LINK g, then shared xattr operations without byte writes
  let rLinkG ← sendReq svc (linkReq scopeA xattrNode "g" fNode)
  let gNode := nodeIdOrZero rLinkG
  let gCache := (cachePath? config scopeA ["xattr", "g"]).getD ""
  let linkNlink := match entryOut? rLinkG with | some e => e.attr.nlink | none => 0
  let rLookupG ← sendReq svc (lookupReq scopeA xattrNode "g")
  let gLookupNode := nodeIdOrZero rLookupG
  let putAfterLink ← LeanIn.Task.Async.ofIO remote.putCalls
  let recFAfterLink ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["xattr", "f"])
  let recGAfterLink ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["xattr", "g"])
  let fCacheAfterLink ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let gCacheAfterLink ← LeanIn.Task.Async.ofIO (readFileBytes? gCache)
  let stAfterLink ← statsOf svc
  let cases := cases ++
    [ checkBool "LINK g returns shared node id and nlink 2"
        (gNode == fNode && gNode != 0 && linkNlink == 2) (describeResult rLinkG)
    , checkBool "LOOKUP g resolves to the shared f node id"
        (gLookupNode == fNode && gLookupNode != 0) (describeResult rLookupG) ]
  let hvBytes := utf8Bytes "hv"
  let hPayload :=
    ((utf8Bytes "user.h").append (ByteArray.mk #[(0 : UInt8)])).append
      ((utf8Bytes "user.k").append (ByteArray.mk #[(0 : UInt8)]))
  let delBeforeShare ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeShare ← LeanIn.Task.Async.ofIO remote.moveCalls
  let rLinkSet ← sendReq svc (setxattrReq scopeA fNode "user.h" hvBytes 0 0)
  let rLinkGetG ← sendReq svc (getxattrReq scopeA gNode 8 "user.h")
  let rLinkListG ← sendReq svc (listxattrReq scopeA gNode 32)
  let rLinkRemG ← sendReq svc (removexattrReq scopeA gNode "user.h")
  let rLinkGetF ← sendReq svc (getxattrReq scopeA fNode 8 "user.h")
  let putAfterShare ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterShare ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterShare ← LeanIn.Task.Async.ofIO remote.moveCalls
  let recFAfterShare ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["xattr", "f"])
  let recGAfterShare ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["xattr", "g"])
  let fCacheAfterShare ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let gCacheAfterShare ← LeanIn.Task.Async.ofIO (readFileBytes? gCache)
  let noTmpShare ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAfterShare ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "setxattr on f returns ok empty" rLinkSet
    , checkEq "GETXATTR via g returns shared value" (some hvBytes) (dataOut? rLinkGetG)
    , checkEq "LISTXATTR via g lists shared name" (some hPayload) (dataOut? rLinkListG)
    , checkOkEmpty "REMOVEXATTR via g returns ok empty" rLinkRemG
    , checkErr "GETXATTR via f after shared removal returns nodata" .nodata rLinkGetF
    , checkEq "shared xattr operations perform no remote put"
        putAfterLink putAfterShare
    , checkEq "shared xattr operations perform no remote delete"
        delBeforeShare delAfterShare
    , checkEq "shared xattr operations perform no remote move"
        moveBeforeShare moveAfterShare
    , checkOptBytesEq "shared xattr operations leave remote record f unchanged"
        recFAfterLink recFAfterShare
    , checkOptBytesEq "shared xattr operations leave remote record g unchanged"
        recGAfterLink recGAfterShare
    , checkOptBytesEq "shared xattr operations leave cache f bytes unchanged"
        fCacheAfterLink fCacheAfterShare
    , checkOptBytesEq "shared xattr operations leave cache g bytes unchanged"
        gCacheAfterLink gCacheAfterShare
    , checkBool "shared xattr operations leave no temporary cache file"
        noTmpShare s!"{grpRoot}"
    , checkEq "shared xattr operations leave writeThroughs unchanged"
        stAfterLink.writeThroughs stAfterShare.writeThroughs ]

  -- Permission policy composition: deny at f then mode/read-side checks
  let keepBytes := utf8Bytes "kv"
  let rSetKeep ← sendReq svc (setxattrReq scopeA fNode "user.keep" keepBytes 0 0)
  let putBeforeDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let recFBeforeDeny ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["xattr", "f"])
  let fCacheBeforeDeny ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let stBeforeDeny ← statsOf svc
  let _ ← putPolicyCall svc ["xattr", "f"] (.deny .perm)
  let rDenySet ← sendReq svc (setxattrReq scopeA fNode "user.k" (utf8Bytes "changed") 0 0)
  let rDenyRemove ← sendReq svc (removexattrReq scopeA fNode "user.keep")
  let rDenyGet ← sendReq svc (getxattrReq scopeA fNode 8 "user.keep")
  let rDenyList ← sendReq svc (listxattrReq scopeA fNode 32)
  let stAfterDeny ← statsOf svc
  let putAfterDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let recFAfterDeny ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["xattr", "f"])
  let fCacheAfterDeny ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let _ ← putPolicyCall svc ["xattr", "f"] .mode
  let rKeepAfterDeny ← sendReq svc (getxattrReq scopeA fNode 8 "user.keep")
  let rKAfterDeny ← sendReq svc (getxattrReq scopeA fNode 8 "user.k")
  let cases := cases ++
    [ checkOkEmpty "SETXATTR user.keep before deny returns ok empty" rSetKeep
    , checkErr "denied SETXATTR returns perm" .perm rDenySet
    , checkErr "denied REMOVEXATTR returns perm" .perm rDenyRemove
    , checkErr "denied GETXATTR returns perm" .perm rDenyGet
    , checkErr "denied LISTXATTR returns perm" .perm rDenyList
    , checkEq "denied xattr operations increment permissionRefusals by 4"
        (stBeforeDeny.permissionRefusals + 4) stAfterDeny.permissionRefusals
    , checkEq "denied xattr operations perform no remote put"
        putBeforeDeny putAfterDeny
    , checkOptBytesEq "denied xattr operations leave remote record unchanged"
        recFBeforeDeny recFAfterDeny
    , checkOptBytesEq "denied xattr operations leave cache bytes unchanged"
        fCacheBeforeDeny fCacheAfterDeny
    , checkEq "denied xattr operations leave writeThroughs unchanged"
        stBeforeDeny.writeThroughs stAfterDeny.writeThroughs
    , checkEq "denied REMOVEXATTR leaves user.keep intact"
        (some keepBytes) (dataOut? rKeepAfterDeny)
    , checkEq "denied SETXATTR leaves user.k intact"
        (some vBytes) (dataOut? rKAfterDeny) ]

  let stBeforeModeDeny ← statsOf svc
  let putBeforeModeDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let recFBeforeModeDeny ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["xattr", "f"])
  let fCacheBeforeModeDeny ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let rModeDeny ← sendReq svc (setxattrReq scopeOther fNode "user.n" (utf8Bytes "x") 0 0)
  let stAfterModeDeny ← statsOf svc
  let rKeepModeDeny ← sendReq svc (getxattrReq scopeA fNode 8 "user.keep")
  let rNAfterModeDeny ← sendReq svc (getxattrReq scopeA fNode 8 "user.n")
  let putAfterModeDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let recFAfterModeDeny ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["xattr", "f"])
  let fCacheAfterModeDeny ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let cases := cases ++
    [ checkErr "mode-denied SETXATTR by other scope returns acces" .acces rModeDeny
    , checkEq "mode-denied SETXATTR increments permissionRefusals"
        (stBeforeModeDeny.permissionRefusals + 1) stAfterModeDeny.permissionRefusals
    , checkEq "mode-denied SETXATTR leaves existing xattrs intact"
        (some keepBytes) (dataOut? rKeepModeDeny)
    , checkErr "mode-denied SETXATTR adds no new xattr" .nodata rNAfterModeDeny
    , checkEq "mode-denied SETXATTR performs no remote put"
        putBeforeModeDeny putAfterModeDeny
    , checkOptBytesEq "mode-denied SETXATTR leaves remote record unchanged"
        recFBeforeModeDeny recFAfterModeDeny
    , checkOptBytesEq "mode-denied SETXATTR leaves cache bytes unchanged"
        fCacheBeforeModeDeny fCacheAfterModeDeny
    , checkEq "mode-denied SETXATTR leaves writeThroughs unchanged"
        stBeforeModeDeny.writeThroughs stAfterModeDeny.writeThroughs ]

  let stBeforeReadSide ← statsOf svc
  let putBeforeReadSide ← LeanIn.Task.Async.ofIO remote.putCalls
  let rOtherReadF ← sendReq svc (getxattrReq scopeOther fNode 8 "user.keep")
  let rRoOwner ← sendReq svc (getxattrReq scopeA roNode 4 "user.k")
  let rRoOther ← sendReq svc (getxattrReq scopeOther roNode 4 "user.k")
  let stAfterReadSide ← statsOf svc
  let putAfterReadSide ← LeanIn.Task.Async.ofIO remote.putCalls
  let roCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent
    ((cachePath? config scopeA ["xattr", "ro"]).getD ""))
  let cases := cases ++
    [ checkEq "read-side GETXATTR allows other read when other bit set"
        (some keepBytes) (dataOut? rOtherReadF)
    , checkEq "read-side GETXATTR allows owner read on 0400 entry"
        (some vBytes) (dataOut? rRoOwner)
    , checkErr "read-side GETXATTR denies other read on 0400 entry" .acces rRoOther
    , checkEq "read-side permission checks increment permissionRefusals once"
        (stBeforeReadSide.permissionRefusals + 1) stAfterReadSide.permissionRefusals
    , checkEq "read-side xattr checks perform no remote put"
        putBeforeReadSide putAfterReadSide
    , checkBool "read-side xattr checks write no ro cache file"
        roCacheAbsent "cache file present"
    , checkEq "read-side xattr checks leave writeThroughs unchanged"
        stBeforeReadSide.writeThroughs stAfterReadSide.writeThroughs ]

  -- Metadata virtual-file xattrs: empty list, no attributes, and rofs refusals
  let metaNode ← lookupNode svc scopeA xattrNode "meta"
  let metaPath := metadataStoragePath ["xattr", "meta"]
  let metaCachePath := (cachePath? config scopeA metaPath).getD ""
  let rMdLookup ← sendReq svc (lookupReq scopeA metaNode ".metadata.json")
  let mdNode := nodeIdOrZero rMdLookup
  let metaCallsBase ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheBytes ← LeanIn.Task.Async.ofIO (readFileBytes? metaCachePath)
  let stMetaBase ← statsOf svc
  let cases := cases ++
    [ checkBool "LOOKUP .metadata.json binds metadata node"
        (mdNode != 0) (describeResult rMdLookup)
    , checkEq "metadata lookup calls source once"
        ([{ scope := scopeA, dir := ["xattr", "meta"] }] : List MetaCall) metaCallsBase
    , checkOptBytesEq "metadata lookup persists rendered metadata bytes"
        (some rendered1) metaCacheBytes
    , checkBool "metadata lookup counters"
        (stMetaBase.metadataLoads == 1 && stMetaBase.metadataPersists == 1)
        s!"loads {stMetaBase.metadataLoads} persists {stMetaBase.metadataPersists}" ]
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let putBeforeMeta ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeMeta ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeMeta ← LeanIn.Task.Async.ofIO remote.moveCalls
  let fCacheBeforeMeta ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let rMdGet0 ← sendReq svc (getxattrReq scopeA mdNode 0 "user.k")
  let rMdGet1 ← sendReq svc (getxattrReq scopeA mdNode 8 "user.k")
  let rMdList0 ← sendReq svc (listxattrReq scopeA mdNode 0)
  let rMdList1 ← sendReq svc (listxattrReq scopeA mdNode 32)
  let rMdSet ← sendReq svc (setxattrReq scopeA mdNode "user.k" vBytes 0 0)
  let rMdRem ← sendReq svc (removexattrReq scopeA mdNode "user.k")
  let putAfterMeta ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterMeta ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterMeta ← LeanIn.Task.Async.ofIO remote.moveCalls
  let metaCallsAfter ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheAfter ← LeanIn.Task.Async.ofIO (readFileBytes? metaCachePath)
  let fCacheAfterMeta ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let noTmpMeta ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAfterMeta ← statsOf svc
  let cases := cases ++
    [ checkErr "GETXATTR metadata node returns nodata" .nodata rMdGet0
    , checkErr "GETXATTR metadata node nonzero returns nodata" .nodata rMdGet1
    , checkXattrSize "LISTXATTR metadata node size 0 reports xattrSize 0" 0 rMdList0
    , checkEq "LISTXATTR metadata node returns empty data"
        (some emptyBytes) (dataOut? rMdList1)
    , checkErr "SETXATTR metadata node returns rofs" .rofs rMdSet
    , checkErr "REMOVEXATTR metadata node returns rofs" .rofs rMdRem
    , checkEq "metadata xattr checks perform no additional metadata source call"
        metaCallsBase metaCallsAfter
    , checkEq "metadata xattr checks leave metadataLoads unchanged"
        stMetaBase.metadataLoads stAfterMeta.metadataLoads
    , checkEq "metadata xattr checks leave metadataPersists unchanged"
        stMetaBase.metadataPersists stAfterMeta.metadataPersists
    , checkOptBytesEq "metadata xattr checks leave metadata cache bytes unchanged"
        metaCacheBytes metaCacheAfter
    , checkEq "metadata xattr checks perform no remote put" putBeforeMeta putAfterMeta
    , checkEq "metadata xattr checks perform no remote delete" delBeforeMeta delAfterMeta
    , checkEq "metadata xattr checks perform no remote move" moveBeforeMeta moveAfterMeta
    , checkOptBytesEq "metadata xattr checks leave f cache bytes unchanged"
        fCacheBeforeMeta fCacheAfterMeta
    , checkEq "metadata xattr checks leave writeThroughs unchanged"
        stMetaBase.writeThroughs stAfterMeta.writeThroughs
    , checkEq "rofs xattr refusals increment permissionRefusals by 2"
        (stMetaBase.permissionRefusals + 2) stAfterMeta.permissionRefusals
    , checkEq "metadata xattr checks leave metadataRefusals unchanged"
        stMetaBase.metadataRefusals stAfterMeta.metadataRefusals
    , checkBool "metadata xattr checks leave no temporary cache file"
        noTmpMeta s!"{grpRoot}" ]
  pure cases

private def wp12Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp12Cases root
  pure { name := "WP12", cases := cases }

-- WP13/WP14 request and assertion helpers --------------------------------------------------

private def fallocateReq (scope : UserScope) (nodeid fh : UInt64)
    (offset length : UInt64) (mode : UInt32) : Request :=
  req scope nodeid
    (.fallocate { fh := fh, offset := offset, length := length, mode := mode, padding := 0 })

private def copyFileRangeReq (scope : UserScope) (nodeidOut : UInt64)
    (fhIn : UInt64) (offIn : UInt64) (fhOut : UInt64) (offOut len flags : UInt64) : Request :=
  req scope nodeidOut
    (.copyFileRange
      { fhIn := fhIn, offIn := offIn, nodeidOut := nodeidOut, fhOut := fhOut,
        offOut := offOut, len := len, flags := flags })

private def openFhOf (res : Except Fuse.Errno Fuse.Reply) : UInt64 :=
  match openOut? res with
  | some o => o.fh
  | none => 0

private def putPathCount (scope : UserScope) (path : Provider.Path)
    (calls : List PutCall) : Nat :=
  (calls.filter (fun c => c.scope == scope && c.path == path)).length

private def checkWriteOut (label : String) (expectedSize : UInt32)
    (res : Except Fuse.Errno Fuse.Reply) : CheckCase :=
  checkEq label (some ({ size := expectedSize, padding := 0 } : WriteOut)) (writeOut? res)

-- WP13 -------------------------------------------------------------------------------------

private def wp13Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP13"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let _ ← putEntry svc (dirEntry ["falloc"] 0x1ed 1000 1000 true .mode)
  let _ ← putEntry svc (dirEntry ["falloc", "meta"] 0x1ed 1000 1000 true .mode)
  let fBytes := ByteArray.mk #[1, 2, 3, 4, 5]
  let _ ← putEntry svc (virtualEntry ["falloc", "f"] fBytes 0x1a4 1000 1000 true 1 .mode)
  let hBytes := ByteArray.mk #[10, 20, 30, 40, 50]
  let _ ← putEntry svc (virtualEntry ["falloc", "h"] hBytes 0x1a4 1000 1000 true 1 .mode)
  let pdBytes := ByteArray.mk #[1, 2, 3, 4]
  let _ ← putEntry svc (virtualEntry ["falloc", "pd"] pdBytes 0x1a4 1000 1000 true 1 .mode)
  let nwBytes := ByteArray.mk #[5, 6]
  let _ ← putEntry svc (virtualEntry ["falloc", "nw"] nwBytes 0x1a4 1000 1000 true 1 .mode)
  let bBytes := ByteArray.mk #[42]
  let _ ← putEntry svc (backingEntry ["falloc", "b"] 7 1 0x1a4 1000 1000 .mode)
  let _ ← LeanIn.Task.Async.ofIO (remote.seed scopeA ["falloc", "b"] bBytes)
  let fallocNode ← lookupNode svc scopeA 1 "falloc"
  let fNode ← lookupNode svc scopeA fallocNode "f"
  let hNode ← lookupNode svc scopeA fallocNode "h"
  let pdNode ← lookupNode svc scopeA fallocNode "pd"
  let nwNode ← lookupNode svc scopeA fallocNode "nw"
  let bNode ← lookupNode svc scopeA fallocNode "b"
  let fCache := (cachePath? config scopeA ["falloc", "f"]).getD ""
  let hCache := (cachePath? config scopeA ["falloc", "h"]).getD ""
  let gCache := (cachePath? config scopeA ["falloc", "g"]).getD ""
  let pdCache := (cachePath? config scopeA ["falloc", "pd"]).getD ""
  let nwCache := (cachePath? config scopeA ["falloc", "nw"]).getD ""
  let cases0 : List CheckCase := []

  -- Setup write-intent handle and baseline
  let rOpenF ← sendReq svc (openReq scopeA fNode 1)
  let fFh := openFhOf rOpenF
  let putBase ← LeanIn.Task.Async.ofIO remote.putCalls
  let fCacheAbsentBase ← LeanIn.Task.Async.ofIO (pathAbsent fCache)
  let stBase ← statsOf svc
  let metaBase ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases0 ++
    [ checkBool "write-intent OPEN f grants a writable handle"
        (openGranted rOpenF) (describeResult rOpenF)
    , checkEq "WP13 setup performs no remote put" ([] : List PutCall) putBase
    , checkBool "WP13 setup leaves f cache absent" fCacheAbsentBase s!"{fCache}"
    , checkEq "WP13 setup leaves writeThroughs 0" (0 : Nat) stBase.writeThroughs
    , checkEq "WP13 setup performs no metadata source call" ([] : List MetaCall) metaBase ]

  -- Composition red: first content-changing FALLOCATE allocates and writes through
  let expectedF1 := ByteArray.mk #[1, 2, 3, 4, 5, 0, 0]
  let rAlloc ← sendReq svc (fallocateReq scopeA fNode fFh 5 2 0)
  let putAlloc ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsAlloc := List.drop putBase.length putAlloc
  let recFAlloc ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "f"])
  let fCacheRegularAlloc ← LeanIn.Task.Async.ofIO (isRegularFile fCache)
  let fCacheBytesAlloc ← LeanIn.Task.Async.ofIO (fileHasBytes fCache expectedF1)
  let noTmpAlloc ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAlloc ← statsOf svc
  let metaAlloc ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases ++
    [ checkOkEmpty "allocate mode 0 at offset 5 length 2 returns ok empty" rAlloc
    , checkEq "allocate mode 0 performs one put of extended bytes for f"
        (1 : Nat) (putCount scopeA ["falloc", "f"] expectedF1 newPutsAlloc)
    , checkEq "allocate mode 0 performs exactly one new put"
        (1 : Nat) newPutsAlloc.length
    , checkOptBytesEq "allocate mode 0 leaves remote record with extended bytes"
        (some expectedF1) recFAlloc
    , checkBool "allocate mode 0 writes regular cache file with extended bytes"
        (fCacheRegularAlloc && fCacheBytesAlloc) s!"{fCache}"
    , checkBool "allocate mode 0 leaves no temporary cache file" noTmpAlloc s!"{grpRoot}"
    , checkEq "allocate mode 0 increments writeThroughs by 1"
        (stBase.writeThroughs + 1) stAlloc.writeThroughs
    , checkEq "allocate mode 0 performs no metadata source call" metaBase metaAlloc ]

  -- Keep-size mode 1 is a no-op within and past end
  let rKeepWithin ← sendReq svc (fallocateReq scopeA fNode fFh 2 3 1)
  let rKeepPast ← sendReq svc (fallocateReq scopeA fNode fFh 7 2 1)
  let putAfterKeep ← LeanIn.Task.Async.ofIO remote.putCalls
  let recFKeep ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "f"])
  let fCacheKeep ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let stKeep ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "keep-size mode 1 within file returns ok empty" rKeepWithin
    , checkOkEmpty "keep-size mode 1 past end returns ok empty" rKeepPast
    , checkEq "keep-size mode 1 performs no new put" putAlloc putAfterKeep
    , checkOptBytesEq "keep-size mode 1 leaves remote record unchanged"
        (some expectedF1) recFKeep
    , checkOptBytesEq "keep-size mode 1 leaves cache bytes unchanged"
        (some expectedF1) fCacheKeep
    , checkEq "keep-size mode 1 leaves writeThroughs unchanged"
        stAlloc.writeThroughs stKeep.writeThroughs ]

  -- Punch-hole mode 3 zeros in-range bytes and is a no-op at or past EOF
  let expectedF2 := ByteArray.mk #[1, 2, 0, 0, 0, 0, 0]
  let rPunch ← sendReq svc (fallocateReq scopeA fNode fFh 2 3 3)
  let putPunch ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsPunch := List.drop putAlloc.length putPunch
  let recFPunch ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "f"])
  let fCacheRegularPunch ← LeanIn.Task.Async.ofIO (isRegularFile fCache)
  let fCacheBytesPunch ← LeanIn.Task.Async.ofIO (fileHasBytes fCache expectedF2)
  let noTmpPunch ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stPunch ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "punch-hole mode 3 at offset 2 length 3 returns ok empty" rPunch
    , checkEq "punch-hole mode 3 performs one put of punched bytes for f"
        (1 : Nat) (putCount scopeA ["falloc", "f"] expectedF2 newPutsPunch)
    , checkEq "punch-hole mode 3 performs exactly one new put"
        (1 : Nat) newPutsPunch.length
    , checkOptBytesEq "punch-hole mode 3 leaves remote record with punched bytes"
        (some expectedF2) recFPunch
    , checkBool "punch-hole mode 3 writes regular cache file with punched bytes"
        (fCacheRegularPunch && fCacheBytesPunch) s!"{fCache}"
    , checkBool "punch-hole mode 3 leaves no temporary cache file" noTmpPunch s!"{grpRoot}"
    , checkEq "punch-hole mode 3 increments writeThroughs by 1"
        (stKeep.writeThroughs + 1) stPunch.writeThroughs ]
  let rPunchPast ← sendReq svc (fallocateReq scopeA fNode fFh 7 2 3)
  let putPunchPast ← LeanIn.Task.Async.ofIO remote.putCalls
  let recFPunchPast ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "f"])
  let fCachePunchPast ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let stPunchPast ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "punch-hole mode 3 at EOF returns ok empty" rPunchPast
    , checkEq "punch-hole mode 3 at EOF performs no new put" putPunch putPunchPast
    , checkOptBytesEq "punch-hole mode 3 at EOF leaves remote record unchanged"
        (some expectedF2) recFPunchPast
    , checkOptBytesEq "punch-hole mode 3 at EOF leaves cache bytes unchanged"
        (some expectedF2) fCachePunchPast
    , checkEq "punch-hole mode 3 at EOF leaves writeThroughs unchanged"
        stPunch.writeThroughs stPunchPast.writeThroughs ]

  -- Zero-range mode 16 zeros in-range bytes and zero-extends past EOF
  let expectedF3 := ByteArray.mk #[1, 0, 0, 0, 0, 0, 0]
  let rZero ← sendReq svc (fallocateReq scopeA fNode fFh 1 2 16)
  let putZero ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsZero := List.drop putPunch.length putZero
  let recFZero ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "f"])
  let fCacheRegularZero ← LeanIn.Task.Async.ofIO (isRegularFile fCache)
  let fCacheBytesZero ← LeanIn.Task.Async.ofIO (fileHasBytes fCache expectedF3)
  let noTmpZero ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stZero ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "zero-range mode 16 at offset 1 length 2 returns ok empty" rZero
    , checkEq "zero-range mode 16 performs one put of zeroed bytes for f"
        (1 : Nat) (putCount scopeA ["falloc", "f"] expectedF3 newPutsZero)
    , checkEq "zero-range mode 16 performs exactly one new put"
        (1 : Nat) newPutsZero.length
    , checkOptBytesEq "zero-range mode 16 leaves remote record with zeroed bytes"
        (some expectedF3) recFZero
    , checkBool "zero-range mode 16 writes regular cache file with zeroed bytes"
        (fCacheRegularZero && fCacheBytesZero) s!"{fCache}"
    , checkBool "zero-range mode 16 leaves no temporary cache file" noTmpZero s!"{grpRoot}"
    , checkEq "zero-range mode 16 increments writeThroughs by 1"
        (stPunchPast.writeThroughs + 1) stZero.writeThroughs ]
  let expectedF4 := ByteArray.mk #[1, 0, 0, 0, 0, 0, 0, 0, 0]
  let rZeroExtend ← sendReq svc (fallocateReq scopeA fNode fFh 6 3 16)
  let putZeroExtend ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsZeroExtend := List.drop putZero.length putZeroExtend
  let recFZeroExtend ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "f"])
  let fCacheRegularZeroExtend ← LeanIn.Task.Async.ofIO (isRegularFile fCache)
  let fCacheBytesZeroExtend ← LeanIn.Task.Async.ofIO (fileHasBytes fCache expectedF4)
  let noTmpZeroExtend ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stZeroExtend ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "zero-range mode 16 past end returns ok empty" rZeroExtend
    , checkEq "zero-range mode 16 past end performs one put of extended zero bytes for f"
        (1 : Nat) (putCount scopeA ["falloc", "f"] expectedF4 newPutsZeroExtend)
    , checkEq "zero-range mode 16 past end performs exactly one new put"
        (1 : Nat) newPutsZeroExtend.length
    , checkOptBytesEq "zero-range mode 16 past end leaves remote record with extended bytes"
        (some expectedF4) recFZeroExtend
    , checkBool "zero-range mode 16 past end writes regular cache file with extended bytes"
        (fCacheRegularZeroExtend && fCacheBytesZeroExtend) s!"{fCache}"
    , checkBool "zero-range mode 16 past end leaves no temporary cache file"
        noTmpZeroExtend s!"{grpRoot}"
    , checkEq "zero-range mode 16 past end increments writeThroughs by 1"
        (stZero.writeThroughs + 1) stZeroExtend.writeThroughs ]

  -- Keep-size zero-range mode 17 zeros in-range bytes and is a no-op at EOF
  let expectedF5 := ByteArray.mk #[0, 0, 0, 0, 0, 0, 0, 0, 0]
  let rZeroKeep ← sendReq svc (fallocateReq scopeA fNode fFh 0 1 17)
  let putZeroKeep ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsZeroKeep := List.drop putZeroExtend.length putZeroKeep
  let recFZeroKeep ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "f"])
  let fCacheRegularZeroKeep ← LeanIn.Task.Async.ofIO (isRegularFile fCache)
  let fCacheBytesZeroKeep ← LeanIn.Task.Async.ofIO (fileHasBytes fCache expectedF5)
  let noTmpZeroKeep ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stZeroKeep ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "zero-range keep-size mode 17 returns ok empty" rZeroKeep
    , checkEq "zero-range keep-size mode 17 performs one put for f"
        (1 : Nat) (putCount scopeA ["falloc", "f"] expectedF5 newPutsZeroKeep)
    , checkEq "zero-range keep-size mode 17 performs exactly one new put"
        (1 : Nat) newPutsZeroKeep.length
    , checkOptBytesEq "zero-range keep-size mode 17 leaves remote record with zeroed bytes"
        (some expectedF5) recFZeroKeep
    , checkBool "zero-range keep-size mode 17 writes regular cache file with zeroed bytes"
        (fCacheRegularZeroKeep && fCacheBytesZeroKeep) s!"{fCache}"
    , checkBool "zero-range keep-size mode 17 leaves no temporary cache file"
        noTmpZeroKeep s!"{grpRoot}"
    , checkEq "zero-range keep-size mode 17 increments writeThroughs by 1"
        (stZeroExtend.writeThroughs + 1) stZeroKeep.writeThroughs ]
  let rZeroKeepPast ← sendReq svc (fallocateReq scopeA fNode fFh 9 2 17)
  let putZeroKeepPast ← LeanIn.Task.Async.ofIO remote.putCalls
  let recFZeroKeepPast ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "f"])
  let fCacheZeroKeepPast ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let stZeroKeepPast ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "zero-range keep-size mode 17 at EOF returns ok empty" rZeroKeepPast
    , checkEq "zero-range keep-size mode 17 at EOF performs no new put"
        putZeroKeep putZeroKeepPast
    , checkOptBytesEq "zero-range keep-size mode 17 at EOF leaves remote record unchanged"
        (some expectedF5) recFZeroKeepPast
    , checkOptBytesEq "zero-range keep-size mode 17 at EOF leaves cache bytes unchanged"
        (some expectedF5) fCacheZeroKeepPast
    , checkEq "zero-range keep-size mode 17 at EOF leaves writeThroughs unchanged"
        stZeroKeep.writeThroughs stZeroKeepPast.writeThroughs ]
  let rLenZero ← sendReq svc (fallocateReq scopeA fNode fFh 0 0 0)
  let putLenZero ← LeanIn.Task.Async.ofIO remote.putCalls
  let recFLenZero ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "f"])
  let fCacheLenZero ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let stLenZero ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "length zero FALLOCATE returns ok empty" rLenZero
    , checkEq "length zero FALLOCATE performs no new put" putZeroKeepPast putLenZero
    , checkOptBytesEq "length zero FALLOCATE leaves remote record unchanged"
        (some expectedF5) recFLenZero
    , checkOptBytesEq "length zero FALLOCATE leaves cache bytes unchanged"
        (some expectedF5) fCacheLenZero
    , checkEq "length zero FALLOCATE leaves writeThroughs unchanged"
        stZeroKeepPast.writeThroughs stLenZero.writeThroughs ]

  -- Hard-link group: LINK g to h, then allocate through the group updates both paths
  let putBeforeLink ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBeforeLink ← statsOf svc
  let rLinkG ← sendReq svc (linkReq scopeA fallocNode "g" hNode)
  let gNode := nodeIdOrZero rLinkG
  let linkNlink := match entryOut? rLinkG with | some e => e.attr.nlink | none => 0
  let putAfterLink ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsLink := List.drop putBeforeLink.length putAfterLink
  let recGLink ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "g"])
  let gCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile gCache)
  let gCacheBytes ← LeanIn.Task.Async.ofIO (fileHasBytes gCache hBytes)
  let noTmpLink ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stLink ← statsOf svc
  let cases := cases ++
    [ checkBool "LINK g returns shared node id and nlink 2"
        (gNode == hNode && gNode != 0 && linkNlink == 2) (describeResult rLinkG)
    , checkEq "LINK g performs exactly one new put"
        (1 : Nat) newPutsLink.length
    , checkEq "LINK g puts g with h bytes"
        (1 : Nat) (putCount scopeA ["falloc", "g"] hBytes newPutsLink)
    , checkEq "LINK g performs no put for existing h path"
        (0 : Nat) (putCount scopeA ["falloc", "h"] hBytes newPutsLink)
    , checkOptBytesEq "LINK g remote record holds h bytes" (some hBytes) recGLink
    , checkBool "LINK g cache file is regular with h bytes"
        (gCacheRegular && gCacheBytes) s!"{gCache}"
    , checkBool "LINK g leaves no temporary cache file" noTmpLink s!"{grpRoot}"
    , checkEq "LINK g increments writeThroughs by 1"
        (stBeforeLink.writeThroughs + 1) stLink.writeThroughs ]
  let rOpenH ← sendReq svc (openReq scopeA hNode 1)
  let hFh := openFhOf rOpenH
  let putBeforeH ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBeforeH ← statsOf svc
  let expectedH := ByteArray.mk #[10, 20, 30, 40, 50, 0, 0]
  let rHAlloc ← sendReq svc (fallocateReq scopeA hNode hFh 5 2 0)
  let putAfterH ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsH := List.drop putBeforeH.length putAfterH
  let recH ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "h"])
  let recG ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "g"])
  let hCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile hCache)
  let hCacheBytes ← LeanIn.Task.Async.ofIO (fileHasBytes hCache expectedH)
  let gCacheRegularH ← LeanIn.Task.Async.ofIO (isRegularFile gCache)
  let gCacheBytesH ← LeanIn.Task.Async.ofIO (fileHasBytes gCache expectedH)
  let noTmpH ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stH ← statsOf svc
  let cases := cases ++
    [ checkBool "write-intent OPEN h grants a writable handle"
        (openGranted rOpenH) (describeResult rOpenH)
    , checkOkEmpty "FALLOCATE allocate through link group returns ok empty" rHAlloc
    , checkEq "FALLOCATE through link group performs exactly two new puts"
        (2 : Nat) newPutsH.length
    , checkEq "FALLOCATE through link group puts h with extended bytes"
        (1 : Nat) (putCount scopeA ["falloc", "h"] expectedH newPutsH)
    , checkEq "FALLOCATE through link group puts g with extended bytes"
        (1 : Nat) (putCount scopeA ["falloc", "g"] expectedH newPutsH)
    , checkOptBytesEq "FALLOCATE through link group remote record h holds extended bytes"
        (some expectedH) recH
    , checkOptBytesEq "FALLOCATE through link group remote record g holds extended bytes"
        (some expectedH) recG
    , checkBool "FALLOCATE through link group cache files h and g hold extended bytes"
        (hCacheRegular && hCacheBytes && gCacheRegularH && gCacheBytesH)
        s!"{hCache} {gCache}"
    , checkBool "FALLOCATE through link group leaves no temporary cache file"
        noTmpH s!"{grpRoot}"
    , checkEq "FALLOCATE through link group increments writeThroughs by 2"
        (stBeforeH.writeThroughs + 2) stH.writeThroughs ]
  let rHNoop ← sendReq svc (fallocateReq scopeA hNode hFh 7 2 3)
  let rHRefused ← sendReq svc (fallocateReq scopeA hNode hFh 0 1 2)
  let putAfterHControl ← LeanIn.Task.Async.ofIO remote.putCalls
  let recHControl ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "h"])
  let recGControl ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "g"])
  let hCacheControl ← LeanIn.Task.Async.ofIO (readFileBytes? hCache)
  let gCacheControl ← LeanIn.Task.Async.ofIO (readFileBytes? gCache)
  let stHControl ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "link-group no-op punch-hole returns ok empty" rHNoop
    , checkErr "link-group punch-without-keep returns inval" .inval rHRefused
    , checkEq "link-group no-op and refused FALLOCATE perform no new put"
        putAfterH putAfterHControl
    , checkOptBytesEq "link-group no-op and refused FALLOCATE leave h record unchanged"
        (some expectedH) recHControl
    , checkOptBytesEq "link-group no-op and refused FALLOCATE leave g record unchanged"
        (some expectedH) recGControl
    , checkOptBytesEq "link-group no-op and refused FALLOCATE leave h cache unchanged"
        (some expectedH) hCacheControl
    , checkOptBytesEq "link-group no-op and refused FALLOCATE leave g cache unchanged"
        (some expectedH) gCacheControl
    , checkEq "link-group no-op and refused FALLOCATE leave writeThroughs unchanged"
        stH.writeThroughs stHControl.writeThroughs ]

  -- Policy and mode denial on a writable handle
  let rOpenPd ← sendReq svc (openReq scopeA pdNode 1)
  let pdFh := openFhOf rOpenPd
  let putBeforeDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBeforeDeny ← statsOf svc
  let rModeDeny ← sendReq svc (fallocateReq scopeOther pdNode pdFh 4 2 0)
  let stAfterModeDeny ← statsOf svc
  let putAfterModeDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let pdRecAfterModeDeny ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "pd"])
  let pdCacheModeDeny ← LeanIn.Task.Async.ofIO (pathAbsent pdCache)
  let rReadPdAfterMode ← sendReq svc (readReq scopeA pdNode pdFh 0 16)
  let cases := cases ++
    [ checkBool "write-intent OPEN pd grants a writable handle"
        (openGranted rOpenPd) (describeResult rOpenPd)
    , checkErr "other-scope FALLOCATE on pd returns acces" .acces rModeDeny
    , checkEq "other-scope FALLOCATE increments permissionRefusals by 1"
        (stBeforeDeny.permissionRefusals + 1) stAfterModeDeny.permissionRefusals
    , checkEq "other-scope FALLOCATE performs no new put" putBeforeDeny putAfterModeDeny
    , checkOptBytesEq "other-scope FALLOCATE leaves pd remote record absent"
        none pdRecAfterModeDeny
    , checkBool "other-scope FALLOCATE leaves pd cache absent"
        pdCacheModeDeny s!"{pdCache}"
    , checkEq "other-scope FALLOCATE leaves writeThroughs unchanged"
        stBeforeDeny.writeThroughs stAfterModeDeny.writeThroughs
    , checkEq "other-scope FALLOCATE leaves pd content intact"
        (some pdBytes) (dataOut? rReadPdAfterMode) ]
  let _ ← putPolicyCall svc ["falloc", "pd"] (.deny .perm)
  let stBeforePolicyDeny ← statsOf svc
  let putBeforePolicyDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let rPolicyDeny ← sendReq svc (fallocateReq scopeA pdNode pdFh 0 2 16)
  let stAfterPolicyDeny ← statsOf svc
  let putAfterPolicyDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let pdRecAfterPolicyDeny ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "pd"])
  let pdCachePolicyDeny ← LeanIn.Task.Async.ofIO (pathAbsent pdCache)
  let rReadPdAfterPolicy ← sendReq svc (readReq scopeA pdNode pdFh 0 16)
  let _ ← putPolicyCall svc ["falloc", "pd"] .mode
  let cases := cases ++
    [ checkErr "policy-denied FALLOCATE on pd returns perm" .perm rPolicyDeny
    , checkEq "policy-denied FALLOCATE increments permissionRefusals by 1"
        (stBeforePolicyDeny.permissionRefusals + 1) stAfterPolicyDeny.permissionRefusals
    , checkEq "policy-denied FALLOCATE performs no new put"
        putBeforePolicyDeny putAfterPolicyDeny
    , checkOptBytesEq "policy-denied FALLOCATE leaves pd remote record absent"
        none pdRecAfterPolicyDeny
    , checkBool "policy-denied FALLOCATE leaves pd cache absent"
        pdCachePolicyDeny s!"{pdCache}"
    , checkEq "policy-denied FALLOCATE leaves writeThroughs unchanged"
        stBeforePolicyDeny.writeThroughs stAfterPolicyDeny.writeThroughs
    , checkEq "policy-denied FALLOCATE leaves pd content intact"
        (some pdBytes) (dataOut? rReadPdAfterPolicy) ]

  -- Validation and refusal taxonomy controls
  let putBeforeTax ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBeforeTax ← statsOf svc
  let rBadHandle ← sendReq svc (fallocateReq scopeA fNode 99999 0 1 0)
  let rOpenHRead ← sendReq svc (openReq scopeA hNode 0)
  let hReadFh := openFhOf rOpenHRead
  let rSnapshotH ← sendReq svc (fallocateReq scopeA hNode hReadFh 0 1 0)
  let rOpenB ← sendReq svc (openReq scopeA bNode 0)
  let bFh := openFhOf rOpenB
  let rPassthroughB ← sendReq svc (fallocateReq scopeA bNode bFh 0 1 0)
  let rMode2 ← sendReq svc (fallocateReq scopeA fNode fFh 0 1 2)
  let rMode4 ← sendReq svc (fallocateReq scopeA fNode fFh 0 1 4)
  let rMode8 ← sendReq svc (fallocateReq scopeA fNode fFh 0 1 8)
  let rMode32 ← sendReq svc (fallocateReq scopeA fNode fFh 0 1 32)
  let rMode19 ← sendReq svc (fallocateReq scopeA fNode fFh 0 1 19)
  let rOpenNw ← sendReq svc (openReq scopeA nwNode 1)
  let nwFh := openFhOf rOpenNw
  let _ ← putEntry svc (virtualEntry ["falloc", "nw"] nwBytes 0x1a4 1000 1000 false 1 .mode)
  let rNwRo ← sendReq svc (fallocateReq scopeA nwNode nwFh 0 1 16)
  let overflowOffset : UInt64 := UInt64.ofNat (2 ^ 64 - 1)
  let rOverflow ← sendReq svc (fallocateReq scopeA fNode fFh overflowOffset 2 0)
  let putAfterTax ← LeanIn.Task.Async.ofIO remote.putCalls
  let recFTax ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "f"])
  let recHTax ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "h"])
  let recGTax ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "g"])
  let recPdwTax ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "pd"])
  let recNwTax ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "nw"])
  let fCacheTax ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let hCacheTax ← LeanIn.Task.Async.ofIO (readFileBytes? hCache)
  let gCacheTax ← LeanIn.Task.Async.ofIO (readFileBytes? gCache)
  let pdCacheTax ← LeanIn.Task.Async.ofIO (pathAbsent pdCache)
  let nwCacheTax ← LeanIn.Task.Async.ofIO (pathAbsent nwCache)
  let stAfterTax ← statsOf svc
  let metaAfterTax ← LeanIn.Task.Async.ofIO metaSrc.calls
  let rReadFTax ← sendReq svc (readReq scopeA fNode fFh 0 16)
  let rReadHTax ← sendReq svc (readReq scopeA hNode hFh 0 16)
  let bOpenOk :=
    match openOut? rOpenB with
    | some o => o.fh != 0 && o.backingId == 7
    | none => false
  let cases := cases ++
    [ checkErr "unknown FALLOCATE handle returns badf" .badf rBadHandle
    , checkBool "read-intent OPEN h grants a snapshot handle"
        (openGranted rOpenHRead) (describeResult rOpenHRead)
    , checkErr "snapshot-handle FALLOCATE returns badf" .badf rSnapshotH
    , checkBool "read-intent OPEN b returns passthrough handle"
        bOpenOk (describeResult rOpenB)
    , checkErr "passthrough-handle FALLOCATE returns nosys" .nosys rPassthroughB
    , checkErr "punch-without-keep mode 2 returns inval" .inval rMode2
    , checkErr "unsupported mode bit 4 returns notsupp" .notsupp rMode4
    , checkErr "unsupported mode bit 8 returns notsupp" .notsupp rMode8
    , checkErr "unsupported mode bit 32 returns notsupp" .notsupp rMode32
    , checkErr "unsupported punch+zero+keep mode 19 returns notsupp" .notsupp rMode19
    , checkErr "non-writable replacement entry FALLOCATE returns rofs" .rofs rNwRo
    , checkErr "overflowing FALLOCATE offset and length returns fbig" .fbig rOverflow
    , checkEq "taxonomy controls leave permissionRefusals incremented by 1"
        (stBeforeTax.permissionRefusals + 1) stAfterTax.permissionRefusals
    , checkEq "taxonomy controls perform no new put" putBeforeTax putAfterTax
    , checkOptBytesEq "taxonomy controls leave f remote record unchanged"
        (some expectedF5) recFTax
    , checkOptBytesEq "taxonomy controls leave h remote record unchanged"
        (some expectedH) recHTax
    , checkOptBytesEq "taxonomy controls leave g remote record unchanged"
        (some expectedH) recGTax
    , checkOptBytesEq "taxonomy controls leave pd remote record absent"
        none recPdwTax
    , checkOptBytesEq "taxonomy controls leave nw remote record absent"
        none recNwTax
    , checkOptBytesEq "taxonomy controls leave f cache bytes unchanged"
        (some expectedF5) fCacheTax
    , checkOptBytesEq "taxonomy controls leave h cache bytes unchanged"
        (some expectedH) hCacheTax
    , checkOptBytesEq "taxonomy controls leave g cache bytes unchanged"
        (some expectedH) gCacheTax
    , checkBool "taxonomy controls leave pd cache absent" pdCacheTax s!"{pdCache}"
    , checkBool "taxonomy controls leave nw cache absent" nwCacheTax s!"{nwCache}"
    , checkEq "taxonomy controls leave writeThroughs unchanged"
        stBeforeTax.writeThroughs stAfterTax.writeThroughs
    , checkEq "taxonomy controls leave f content intact"
        (some expectedF5) (dataOut? rReadFTax)
    , checkEq "taxonomy controls leave h content intact"
        (some expectedH) (dataOut? rReadHTax)
    , checkEq "taxonomy controls perform no metadata source call"
        metaBase metaAfterTax ]

  -- Metadata composition isolation
  let meta1 : Provider.Metadata := { version := 1, entries := [("k", "m")] }
  let rendered1 := Provider.Metadata.renderJson meta1
  let metaDirNode ← lookupNode svc scopeA fallocNode "meta"
  LeanIn.Task.Async.ofIO (metaSrc.putResponse scopeA ["falloc", "meta"] meta1)
  let _ ← putMetadataCall svc scopeA ["falloc", "meta"] meta1
  let rMdLookup ← sendReq svc (lookupReq scopeA metaDirNode ".metadata.json")
  let mdNode := nodeIdOrZero rMdLookup
  let rMdOpen ← sendReq svc (openReq scopeA mdNode 0)
  let mdFh := openFhOf rMdOpen
  let metaPath := metadataStoragePath ["falloc", "meta"]
  let metaCachePath := (cachePath? config scopeA metaPath).getD ""
  let metaCallsBase ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheBase ← LeanIn.Task.Async.ofIO (readFileBytes? metaCachePath)
  let stMetaBase ← statsOf svc
  let cases := cases ++
    [ checkBool "LOOKUP .metadata.json binds metadata node"
        (mdNode != 0) (describeResult rMdLookup)
    , checkBool "read-intent OPEN metadata node grants snapshot handle"
        (openGranted rMdOpen) (describeResult rMdOpen)
    , checkEq "metadata LOOKUP and OPEN call source twice"
        (2 : Nat) metaCallsBase.length
    , checkOptBytesEq "metadata LOOKUP and OPEN persist rendered metadata bytes"
        (some rendered1) metaCacheBase
    , checkBool "metadata LOOKUP and OPEN counters"
        (stMetaBase.metadataLoads == 2 && stMetaBase.metadataPersists == 1)
        s!"loads {stMetaBase.metadataLoads} persists {stMetaBase.metadataPersists}" ]

  let putBeforeMetaChecks ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBeforeMetaChecks ← statsOf svc
  let metaRecallBefore ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheBefore ← LeanIn.Task.Async.ofIO (readFileBytes? metaCachePath)
  let rMdFalloc ← sendReq svc (fallocateReq scopeA mdNode mdFh 0 1 0)
  let rMetaNoop ← sendReq svc (fallocateReq scopeA fNode fFh 100 1 17)
  let rMetaRefused ← sendReq svc (fallocateReq scopeA fNode fFh 0 1 2)
  let expectedPd2 := ByteArray.mk #[1, 2, 3, 4, 0, 0]
  let rPdAfterMeta ← sendReq svc (fallocateReq scopeA pdNode pdFh 4 2 0)
  let putAfterMetaChecks ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsMeta := List.drop putBeforeMetaChecks.length putAfterMetaChecks
  let recPdMeta ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "pd"])
  let pdCacheRegularMeta ← LeanIn.Task.Async.ofIO (isRegularFile pdCache)
  let pdCacheBytesMeta ← LeanIn.Task.Async.ofIO (fileHasBytes pdCache expectedPd2)
  let recFMeta ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["falloc", "f"])
  let fCacheMeta ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let metaCallsAfter ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheAfter ← LeanIn.Task.Async.ofIO (readFileBytes? metaCachePath)
  let noTmpMeta ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAfterMetaChecks ← statsOf svc
  let metaPuts := putPathCount scopeA metaPath putAfterMetaChecks
  let cases := cases ++
    [ checkErr "metadata snapshot handle FALLOCATE returns badf" .badf rMdFalloc
    , checkOkEmpty "FALLOCATE no-op on f after metadata binding returns ok empty"
        rMetaNoop
    , checkErr "FALLOCATE invalid mode on f after metadata binding returns inval"
        .inval rMetaRefused
    , checkOkEmpty "FALLOCATE allocate on pd after metadata binding returns ok empty"
        rPdAfterMeta
    , checkEq "FALLOCATE after metadata binding performs exactly one new put"
        (1 : Nat) newPutsMeta.length
    , checkEq "FALLOCATE after metadata binding puts pd extended bytes"
        (1 : Nat) (putCount scopeA ["falloc", "pd"] expectedPd2 newPutsMeta)
    , checkOptBytesEq "FALLOCATE after metadata binding leaves pd remote record updated"
        (some expectedPd2) recPdMeta
    , checkBool "FALLOCATE after metadata binding writes regular pd cache file"
        (pdCacheRegularMeta && pdCacheBytesMeta) s!"{pdCache}"
    , checkOptBytesEq "FALLOCATE after metadata binding leaves f remote record unchanged"
        (some expectedF5) recFMeta
    , checkOptBytesEq "FALLOCATE after metadata binding leaves f cache bytes unchanged"
        (some expectedF5) fCacheMeta
    , checkEq "FALLOCATE after metadata binding performs no new metadata source call"
        metaCallsBase metaCallsAfter
    , checkOptBytesEq "FALLOCATE after metadata binding leaves metadata cache unchanged"
        (some rendered1) metaCacheAfter
    , checkEq "FALLOCATE after metadata binding leaves metadataLoads unchanged"
        stMetaBase.metadataLoads stAfterMetaChecks.metadataLoads
    , checkEq "FALLOCATE after metadata binding leaves metadataPersists unchanged"
        stMetaBase.metadataPersists stAfterMetaChecks.metadataPersists
    , checkEq "FALLOCATE after metadata binding leaves metadataRefusals unchanged"
        stMetaBase.metadataRefusals stAfterMetaChecks.metadataRefusals
    , checkEq "FALLOCATE after metadata binding leaves permissionRefusals unchanged"
        stMetaBase.permissionRefusals stAfterMetaChecks.permissionRefusals
    , checkEq "FALLOCATE after metadata binding increments writeThroughs by 1"
        (stBeforeMetaChecks.writeThroughs + 1) stAfterMetaChecks.writeThroughs
    , checkEq "metadata path receives no put call" (0 : Nat) metaPuts
    , checkBool "metadata composition checks leave no temporary cache file"
        noTmpMeta s!"{grpRoot}"
    , checkEq "metadata checks leave metadata source ledger unchanged"
        metaRecallBefore metaCallsAfter
    , checkOptBytesEq "metadata checks leave metadata cache bytes unchanged"
        metaCacheBefore metaCacheAfter ]
  pure cases

private def wp13Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp13Cases root
  pure { name := "WP13", cases := cases }

-- WP14 -------------------------------------------------------------------------------------

private def wp14Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP14"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let _ ← putEntry svc (dirEntry ["copy"] 0x1ed 1000 1000 true .mode)
  let _ ← putEntry svc (dirEntry ["copy", "meta"] 0x1ed 1000 1000 true .mode)
  let srcBytes := ByteArray.mk #[1, 2, 3, 4, 5]
  let _ ← putEntry svc (virtualEntry ["copy", "src"] srcBytes 0x1a4 1000 1000 true 1 .mode)
  let dstBytes := ByteArray.mk #[0, 0, 0]
  let _ ← putEntry svc (virtualEntry ["copy", "dst"] dstBytes 0x1a4 1000 1000 true 1 .mode)
  let roBytes := ByteArray.mk #[11, 22, 33]
  let _ ← putEntry svc (virtualEntry ["copy", "ro"] roBytes 0x1a4 1000 1000 false 1 .mode)
  let _ ← putEntry svc
    (virtualEntry ["copy", "ext"] (ByteArray.mk #[9, 9]) 0x1a4 1000 1000 true 1 .mode)
  let _ ← putEntry svc
    (virtualEntry ["copy", "live"] (ByteArray.mk #[5, 6, 7]) 0x1a4 1000 1000 true 1 .mode)
  let hdBytes := ByteArray.mk #[1, 1, 1]
  let _ ← putEntry svc (virtualEntry ["copy", "hd"] hdBytes 0x1a4 1000 1000 true 1 .mode)
  let mdstBytes := ByteArray.mk #[7, 7, 7, 7, 7, 7]
  let _ ← putEntry svc (virtualEntry ["copy", "mdst"] mdstBytes 0x1a4 1000 1000 true 1 .mode)
  let pdstBytes := ByteArray.mk #[1, 2, 3, 4]
  let _ ← putEntry svc (virtualEntry ["copy", "pdst"] pdstBytes 0x1a4 1000 1000 true 1 .mode)
  let goneBytes := ByteArray.mk #[1]
  let _ ← putEntry svc (virtualEntry ["copy", "gone"] goneBytes 0x1a4 1000 1000 true 1 .mode)
  let dwrBytes := ByteArray.mk #[2, 2]
  let _ ← putEntry svc (virtualEntry ["copy", "dwr"] dwrBytes 0x1a4 1000 1000 true 1 .mode)
  let bBytes := ByteArray.mk #[42]
  let _ ← putEntry svc (backingEntry ["copy", "b"] 5 1 0x1a4 1000 1000 .mode)
  let _ ← LeanIn.Task.Async.ofIO (remote.seed scopeA ["copy", "b"] bBytes)
  let copyNode ← lookupNode svc scopeA 1 "copy"
  let srcNode ← lookupNode svc scopeA copyNode "src"
  let dstNode ← lookupNode svc scopeA copyNode "dst"
  let roNode ← lookupNode svc scopeA copyNode "ro"
  let extNode ← lookupNode svc scopeA copyNode "ext"
  let liveNode ← lookupNode svc scopeA copyNode "live"
  let hdNode ← lookupNode svc scopeA copyNode "hd"
  let mdstNode ← lookupNode svc scopeA copyNode "mdst"
  let pdstNode ← lookupNode svc scopeA copyNode "pdst"
  let goneNode ← lookupNode svc scopeA copyNode "gone"
  let dwrNode ← lookupNode svc scopeA copyNode "dwr"
  let bNode ← lookupNode svc scopeA copyNode "b"
  let metaNode ← lookupNode svc scopeA copyNode "meta"
  let srcCache := (cachePath? config scopeA ["copy", "src"]).getD ""
  let dstCache := (cachePath? config scopeA ["copy", "dst"]).getD ""
  let extCache := (cachePath? config scopeA ["copy", "ext"]).getD ""
  let mdstCache := (cachePath? config scopeA ["copy", "mdst"]).getD ""
  let pdstCache := (cachePath? config scopeA ["copy", "pdst"]).getD ""
  let hdCache := (cachePath? config scopeA ["copy", "hd"]).getD ""
  let hd2Cache := (cachePath? config scopeA ["copy", "hd2"]).getD ""
  let dwrCache := (cachePath? config scopeA ["copy", "dwr"]).getD ""
  let goneCache := (cachePath? config scopeA ["copy", "gone"]).getD ""
  let cases0 : List CheckCase := []

  -- Setup pinned source snapshot handle and writable destination handle
  let rOpenSrc ← sendReq svc (openReq scopeA srcNode 0)
  let srcFh := openFhOf rOpenSrc
  let rOpenDst ← sendReq svc (openReq scopeA dstNode 1)
  let dstFh := openFhOf rOpenDst
  let putBase ← LeanIn.Task.Async.ofIO remote.putCalls
  let srcCacheAbsentBase ← LeanIn.Task.Async.ofIO (pathAbsent srcCache)
  let dstCacheAbsentBase ← LeanIn.Task.Async.ofIO (pathAbsent dstCache)
  let stBase ← statsOf svc
  let metaBase ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases0 ++
    [ checkBool "read-intent OPEN src grants a snapshot handle"
        (openGranted rOpenSrc) (describeResult rOpenSrc)
    , checkBool "write-intent OPEN dst grants a writable handle"
        (openGranted rOpenDst) (describeResult rOpenDst)
    , checkEq "WP14 setup performs no remote put" ([] : List PutCall) putBase
    , checkBool "WP14 setup leaves src cache absent" srcCacheAbsentBase s!"{srcCache}"
    , checkBool "WP14 setup leaves dst cache absent" dstCacheAbsentBase s!"{dstCache}"
    , checkEq "WP14 setup leaves writeThroughs 0" (0 : Nat) stBase.writeThroughs
    , checkEq "WP14 setup performs no metadata source call" ([] : List MetaCall) metaBase ]

  -- Composition red: first content-changing COPY_FILE_RANGE writes through destination
  let expectedDst1 := ByteArray.mk #[0, 2, 3, 4]
  let rCopy1 ← sendReq svc (copyFileRangeReq scopeA dstNode srcFh 1 dstFh 1 3 0)
  let putCopy1 ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsCopy1 := List.drop putBase.length putCopy1
  let recDst1 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "dst"])
  let dstCacheRegular1 ← LeanIn.Task.Async.ofIO (isRegularFile dstCache)
  let dstCacheBytes1 ← LeanIn.Task.Async.ofIO (fileHasBytes dstCache expectedDst1)
  let noTmpCopy1 ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stCopy1 ← statsOf svc
  let metaAfterCopy1 ← LeanIn.Task.Async.ofIO metaSrc.calls
  let srcRecCopy1 ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "src"])
  let srcCacheCopy1 ← LeanIn.Task.Async.ofIO (pathAbsent srcCache)
  let cases := cases ++
    [ checkWriteOut "COPY_FILE_RANGE replies write size 3" 3 rCopy1
    , checkEq "COPY_FILE_RANGE performs one put of destination bytes for dst"
        (1 : Nat) (putCount scopeA ["copy", "dst"] expectedDst1 newPutsCopy1)
    , checkEq "COPY_FILE_RANGE performs exactly one new put"
        (1 : Nat) newPutsCopy1.length
    , checkOptBytesEq "COPY destination remote record holds expected bytes"
        (some expectedDst1) recDst1
    , checkBool "COPY destination cache file is regular with expected bytes"
        (dstCacheRegular1 && dstCacheBytes1) s!"{dstCache}"
    , checkBool "COPY leaves no temporary cache file" noTmpCopy1 s!"{grpRoot}"
    , checkEq "COPY increments writeThroughs by 1"
        (stBase.writeThroughs + 1) stCopy1.writeThroughs
    , checkEq "COPY records no put for source path"
        (0 : Nat) (putPathCount scopeA ["copy", "src"] newPutsCopy1)
    , checkBool "COPY creates no source cache file" srcCacheCopy1 s!"{srcCache}"
    , checkOptBytesEq "COPY leaves source remote record absent" none srcRecCopy1
    , checkEq "COPY performs no metadata source call" metaBase metaAfterCopy1 ]

  -- Zero-byte copies leave destination untouched
  let rZeroPast ← sendReq svc (copyFileRangeReq scopeA dstNode srcFh 10 dstFh 0 3 0)
  let rZeroLen ← sendReq svc (copyFileRangeReq scopeA dstNode srcFh 0 dstFh 0 0 0)
  let putAfterZero ← LeanIn.Task.Async.ofIO remote.putCalls
  let recDstZero ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "dst"])
  let dstCacheZero ← LeanIn.Task.Async.ofIO (readFileBytes? dstCache)
  let stZero ← statsOf svc
  let cases := cases ++
    [ checkWriteOut "zero-byte COPY past source EOF replies size 0" 0 rZeroPast
    , checkWriteOut "zero-length COPY replies size 0" 0 rZeroLen
    , checkEq "zero-byte COPY performs no new put" putCopy1 putAfterZero
    , checkOptBytesEq "zero-byte COPY leaves destination remote record unchanged"
        (some expectedDst1) recDstZero
    , checkOptBytesEq "zero-byte COPY leaves destination cache bytes unchanged"
        (some expectedDst1) dstCacheZero
    , checkEq "zero-byte COPY leaves writeThroughs unchanged"
        stCopy1.writeThroughs stZero.writeThroughs ]

  -- Metadata snapshot source setup: LOOKUP and read-open pin rendered metadata bytes
  let meta1 : Provider.Metadata := { version := 1, entries := [("k", "m")] }
  let rendered1 := Provider.Metadata.renderJson meta1
  LeanIn.Task.Async.ofIO (metaSrc.putResponse scopeA ["copy", "meta"] meta1)
  let _ ← putMetadataCall svc scopeA ["copy", "meta"] meta1
  let rMdLookup ← sendReq svc (lookupReq scopeA metaNode ".metadata.json")
  let mdNode := nodeIdOrZero rMdLookup
  let rMdOpen ← sendReq svc (openReq scopeA mdNode 0)
  let mdFh := openFhOf rMdOpen
  let metaPath := metadataStoragePath ["copy", "meta"]
  let metaCachePath := (cachePath? config scopeA metaPath).getD ""
  let metaCallsBase ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheBase ← LeanIn.Task.Async.ofIO (readFileBytes? metaCachePath)
  let stMetaBase ← statsOf svc
  let cases := cases ++
    [ checkBool "LOOKUP .metadata.json binds metadata node"
        (mdNode != 0) (describeResult rMdLookup)
    , checkBool "read-intent OPEN metadata node grants snapshot handle"
        (openGranted rMdOpen) (describeResult rMdOpen)
    , checkEq "metadata LOOKUP and OPEN call source twice"
        (2 : Nat) metaCallsBase.length
    , checkOptBytesEq "metadata LOOKUP and OPEN persist rendered metadata bytes"
        (some rendered1) metaCacheBase
    , checkBool "metadata LOOKUP and OPEN counters"
        (stMetaBase.metadataLoads == 2 && stMetaBase.metadataPersists == 1)
        s!"loads {stMetaBase.metadataLoads} persists {stMetaBase.metadataPersists}" ]

  -- COPY from the metadata snapshot handle into mdst
  let rOpenMdst ← sendReq svc (openReq scopeA mdstNode 1)
  let mdstFh := openFhOf rOpenMdst
  let putBeforeMdCopy ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBeforeMdCopy ← statsOf svc
  let copiedMdNat := min 4 rendered1.size
  let chunkMd := rendered1.extract 0 copiedMdNat
  let tailMd :=
    if copiedMdNat < mdstBytes.size then mdstBytes.extract copiedMdNat mdstBytes.size
    else ByteArray.mk #[]
  let expectedMdDst := chunkMd.append tailMd
  let rMdCopy ← sendReq svc (copyFileRangeReq scopeA mdstNode mdFh 0 mdstFh 0 4 0)
  let putAfterMdCopy ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsMd := List.drop putBeforeMdCopy.length putAfterMdCopy
  let recMdst ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "mdst"])
  let mdstCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile mdstCache)
  let mdstCacheBytes ← LeanIn.Task.Async.ofIO (fileHasBytes mdstCache expectedMdDst)
  let noTmpMd ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAfterMdCopy ← statsOf svc
  let metaCallsMdCopy ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheMdCopy ← LeanIn.Task.Async.ofIO (readFileBytes? metaCachePath)
  let metaPutsMd := putPathCount scopeA metaPath putAfterMdCopy
  let cases := cases ++
    [ checkBool "write-intent OPEN mdst grants a writable handle"
        (openGranted rOpenMdst) (describeResult rOpenMdst)
    , checkWriteOut "COPY from metadata snapshot replies copied size"
        (UInt32.ofNat copiedMdNat) rMdCopy
    , checkEq "COPY from metadata snapshot performs exactly one new put"
        (1 : Nat) newPutsMd.length
    , checkEq "COPY from metadata snapshot puts mdst with prefix plus tail"
        (1 : Nat) (putCount scopeA ["copy", "mdst"] expectedMdDst newPutsMd)
    , checkOptBytesEq "COPY from metadata snapshot leaves mdst remote record with expected bytes"
        (some expectedMdDst) recMdst
    , checkBool "COPY from metadata snapshot writes regular mdst cache file"
        (mdstCacheRegular && mdstCacheBytes) s!"{mdstCache}"
    , checkBool "COPY from metadata snapshot leaves no temporary cache file"
        noTmpMd s!"{grpRoot}"
    , checkEq "COPY from metadata snapshot increments writeThroughs by 1"
        (stBeforeMdCopy.writeThroughs + 1) stAfterMdCopy.writeThroughs
    , checkEq "COPY from metadata snapshot performs no new metadata source call"
        metaCallsBase metaCallsMdCopy
    , checkOptBytesEq "COPY from metadata snapshot leaves metadata cache bytes unchanged"
        (some rendered1) metaCacheMdCopy
    , checkEq "COPY from metadata snapshot leaves metadataLoads unchanged"
        stMetaBase.metadataLoads stAfterMdCopy.metadataLoads
    , checkEq "COPY from metadata snapshot leaves metadataPersists unchanged"
        stMetaBase.metadataPersists stAfterMdCopy.metadataPersists
    , checkEq "metadata path receives no put after metadata copy"
        (0 : Nat) metaPutsMd ]
  let metaPastOff : UInt64 := UInt64.ofNat (rendered1.size + 10)
  let rMdZero ← sendReq svc
    (copyFileRangeReq scopeA mdstNode mdFh metaPastOff mdstFh 0 3 0)
  let putAfterMdZero ← LeanIn.Task.Async.ofIO remote.putCalls
  let recMdstZero ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "mdst"])
  let mdstCacheZero ← LeanIn.Task.Async.ofIO (readFileBytes? mdstCache)
  let stMdZero ← statsOf svc
  let metaCallsMdZero ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases ++
    [ checkWriteOut "zero-byte COPY past metadata EOF replies size 0" 0 rMdZero
    , checkEq "zero-byte metadata COPY performs no new put"
        putAfterMdCopy putAfterMdZero
    , checkOptBytesEq "zero-byte metadata COPY leaves mdst remote record unchanged"
        (some expectedMdDst) recMdstZero
    , checkOptBytesEq "zero-byte metadata COPY leaves mdst cache bytes unchanged"
        (some expectedMdDst) mdstCacheZero
    , checkEq "zero-byte metadata COPY leaves writeThroughs unchanged"
        stAfterMdCopy.writeThroughs stMdZero.writeThroughs
    , checkEq "zero-byte metadata COPY performs no metadata source call"
        metaCallsBase metaCallsMdZero ]

  -- Hard-link destination group: LINK hd2 to hd, then COPY into hd through the group
  let putBeforeHdLink ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBeforeHdLink ← statsOf svc
  let rHdLink ← sendReq svc (linkReq scopeA copyNode "hd2" hdNode)
  let hd2Node := nodeIdOrZero rHdLink
  let hdLinkNlink := match entryOut? rHdLink with | some e => e.attr.nlink | none => 0
  let putAfterHdLink ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsHdLink := List.drop putBeforeHdLink.length putAfterHdLink
  let recHdLink ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "hd"])
  let recHd2Link ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "hd2"])
  let hd2CacheRegularLink ← LeanIn.Task.Async.ofIO (isRegularFile hd2Cache)
  let hd2CacheBytesLink ← LeanIn.Task.Async.ofIO (fileHasBytes hd2Cache hdBytes)
  let noTmpHdLink ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stHdLink ← statsOf svc
  let cases := cases ++
    [ checkBool "LINK hd2 returns shared node id and nlink 2"
        (hd2Node == hdNode && hd2Node != 0 && hdLinkNlink == 2) (describeResult rHdLink)
    , checkEq "LINK hd2 performs exactly one new put"
        (1 : Nat) newPutsHdLink.length
    , checkEq "LINK hd2 puts hd2 with hd bytes"
        (1 : Nat) (putCount scopeA ["copy", "hd2"] hdBytes newPutsHdLink)
    , checkEq "LINK hd2 performs no put for existing hd path"
        (0 : Nat) (putCount scopeA ["copy", "hd"] hdBytes newPutsHdLink)
    , checkOptBytesEq "LINK hd2 leaves hd remote record absent"
        none recHdLink
    , checkOptBytesEq "LINK hd2 remote record holds hd bytes"
        (some hdBytes) recHd2Link
    , checkBool "LINK hd2 cache file is regular with hd bytes"
        (hd2CacheRegularLink && hd2CacheBytesLink) s!"{hd2Cache}"
    , checkBool "LINK hd2 leaves no temporary cache file" noTmpHdLink s!"{grpRoot}"
    , checkEq "LINK hd2 increments writeThroughs by 1"
        (stBeforeHdLink.writeThroughs + 1) stHdLink.writeThroughs ]
  let rOpenHd ← sendReq svc (openReq scopeA hdNode 1)
  let hdFh := openFhOf rOpenHd
  let putBeforeHdCopy ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBeforeHdCopy ← statsOf svc
  let expectedHd2 := ByteArray.mk #[1, 2, 3]
  let rHdCopy ← sendReq svc (copyFileRangeReq scopeA hdNode srcFh 0 hdFh 0 3 0)
  let putAfterHdCopy ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsHdCopy := List.drop putBeforeHdCopy.length putAfterHdCopy
  let recHdCopy ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "hd"])
  let recHd2Copy ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "hd2"])
  let hdCacheRegularCopy ← LeanIn.Task.Async.ofIO (isRegularFile hdCache)
  let hdCacheBytesCopy ← LeanIn.Task.Async.ofIO (fileHasBytes hdCache expectedHd2)
  let hd2CacheRegularCopy ← LeanIn.Task.Async.ofIO (isRegularFile hd2Cache)
  let hd2CacheBytesCopy ← LeanIn.Task.Async.ofIO (fileHasBytes hd2Cache expectedHd2)
  let noTmpHdCopy ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stHdCopy ← statsOf svc
  let metaCallsHdCopy ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheHdCopy ← LeanIn.Task.Async.ofIO (readFileBytes? metaCachePath)
  let cases := cases ++
    [ checkBool "write-intent OPEN hd grants a writable handle"
        (openGranted rOpenHd) (describeResult rOpenHd)
    , checkWriteOut "COPY into hard-link destination replies write size 3" 3 rHdCopy
    , checkEq "COPY into hard-link destination performs exactly two new puts"
        (2 : Nat) newPutsHdCopy.length
    , checkEq "COPY into hard-link destination puts hd with copied bytes"
        (1 : Nat) (putCount scopeA ["copy", "hd"] expectedHd2 newPutsHdCopy)
    , checkEq "COPY into hard-link destination puts hd2 with copied bytes"
        (1 : Nat) (putCount scopeA ["copy", "hd2"] expectedHd2 newPutsHdCopy)
    , checkOptBytesEq "COPY into hard-link destination remote record hd updated"
        (some expectedHd2) recHdCopy
    , checkOptBytesEq "COPY into hard-link destination remote record hd2 updated"
        (some expectedHd2) recHd2Copy
    , checkBool "COPY into hard-link destination cache files hd and hd2 updated"
        (hdCacheRegularCopy && hdCacheBytesCopy &&
          hd2CacheRegularCopy && hd2CacheBytesCopy) s!"{hdCache} {hd2Cache}"
    , checkBool "COPY into hard-link destination leaves no temporary cache file"
        noTmpHdCopy s!"{grpRoot}"
    , checkEq "COPY into hard-link destination increments writeThroughs by 2"
        (stBeforeHdCopy.writeThroughs + 2) stHdCopy.writeThroughs
    , checkEq "COPY into hard-link destination performs no new metadata source call"
        metaCallsBase metaCallsHdCopy
    , checkOptBytesEq "COPY into hard-link destination leaves metadata cache unchanged"
        (some rendered1) metaCacheHdCopy
    , checkEq "COPY into hard-link destination leaves metadataLoads unchanged"
        stMetaBase.metadataLoads stHdCopy.metadataLoads
    , checkEq "COPY into hard-link destination leaves metadataPersists unchanged"
        stMetaBase.metadataPersists stHdCopy.metadataPersists ]

  -- Source modes and extension: read-open non-writable snapshot and live writable handle
  let rOpenRo ← sendReq svc (openReq scopeA roNode 0)
  let roFh := openFhOf rOpenRo
  let rOpenExt ← sendReq svc (openReq scopeA extNode 1)
  let extFh := openFhOf rOpenExt
  let putBeforeExt ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBeforeExt ← statsOf svc
  let expectedExt1 := ByteArray.mk #[9, 9, 0, 0, 22, 33]
  let rRoCopy ← sendReq svc (copyFileRangeReq scopeA extNode roFh 1 extFh 4 2 0)
  let putAfterRoCopy ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsRo := List.drop putBeforeExt.length putAfterRoCopy
  let recExtRo ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "ext"])
  let extCacheRegularRo ← LeanIn.Task.Async.ofIO (isRegularFile extCache)
  let extCacheBytesRo ← LeanIn.Task.Async.ofIO (fileHasBytes extCache expectedExt1)
  let noTmpRo ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stRo ← statsOf svc
  let metaCallsRo ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases ++
    [ checkBool "read-intent OPEN ro grants a snapshot handle"
        (openGranted rOpenRo) (describeResult rOpenRo)
    , checkBool "write-intent OPEN ext grants a writable handle"
        (openGranted rOpenExt) (describeResult rOpenExt)
    , checkWriteOut "COPY from read-open non-writable ro replies write size 2" 2 rRoCopy
    , checkEq "COPY from ro performs exactly one new put"
        (1 : Nat) newPutsRo.length
    , checkEq "COPY from ro puts ext extension bytes"
        (1 : Nat) (putCount scopeA ["copy", "ext"] expectedExt1 newPutsRo)
    , checkOptBytesEq "COPY from ro leaves ext remote record with extension bytes"
        (some expectedExt1) recExtRo
    , checkBool "COPY from ro writes regular ext cache file"
        (extCacheRegularRo && extCacheBytesRo) s!"{extCache}"
    , checkBool "COPY from ro leaves no temporary cache file" noTmpRo s!"{grpRoot}"
    , checkEq "COPY from ro increments writeThroughs by 1"
        (stBeforeExt.writeThroughs + 1) stRo.writeThroughs
    , checkEq "COPY from ro performs no new metadata source call"
        metaCallsBase metaCallsRo ]
  let rOpenLive ← sendReq svc (openReq scopeA liveNode 1)
  let liveFh := openFhOf rOpenLive
  let liveWritten := ByteArray.mk #[5, 8, 9]
  let rLiveWrite ← sendReq svc (writeReq scopeA liveNode liveFh 1 (ByteArray.mk #[8, 9]))
  let putBeforeLiveCopy ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBeforeLiveCopy ← statsOf svc
  let expectedExt2 := ByteArray.mk #[5, 8, 0, 0, 22, 33]
  let rLiveCopy ← sendReq svc (copyFileRangeReq scopeA extNode liveFh 0 extFh 0 2 0)
  let putAfterLiveCopy ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsLive := List.drop putBeforeLiveCopy.length putAfterLiveCopy
  let recExtLive ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "ext"])
  let extCacheRegularLive ← LeanIn.Task.Async.ofIO (isRegularFile extCache)
  let extCacheBytesLive ← LeanIn.Task.Async.ofIO (fileHasBytes extCache expectedExt2)
  let recLive ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "live"])
  let noTmpLive ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stLive ← statsOf svc
  let metaCallsLive ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases ++
    [ checkBool "write-intent OPEN live grants a writable handle"
        (openGranted rOpenLive) (describeResult rOpenLive)
    , checkWriteOut "WRITE to live source replies size 2" 2 rLiveWrite
    , checkWriteOut "COPY from live writable handle replies write size 2" 2 rLiveCopy
    , checkEq "COPY from live source performs exactly one new put"
        (1 : Nat) newPutsLive.length
    , checkEq "COPY from live source puts ext overwritten bytes"
        (1 : Nat) (putCount scopeA ["copy", "ext"] expectedExt2 newPutsLive)
    , checkEq "COPY from live source performs no new put for live"
        (0 : Nat) (putPathCount scopeA ["copy", "live"] newPutsLive)
    , checkOptBytesEq "COPY from live source leaves ext remote record with expected bytes"
        (some expectedExt2) recExtLive
    , checkBool "COPY from live source writes regular ext cache file"
        (extCacheRegularLive && extCacheBytesLive) s!"{extCache}"
    , checkOptBytesEq "COPY from live source leaves live remote record with written bytes"
        (some liveWritten) recLive
    , checkBool "COPY from live source leaves no temporary cache file"
        noTmpLive s!"{grpRoot}"
    , checkEq "COPY from live source increments writeThroughs by 1"
        (stBeforeLiveCopy.writeThroughs + 1) stLive.writeThroughs
    , checkEq "COPY from live source performs no new metadata source call"
        metaCallsBase metaCallsLive ]

  -- Validation and refusal taxonomy controls
  let putBeforeVal ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBeforeVal ← statsOf svc
  let metaCallsValBase ← LeanIn.Task.Async.ofIO metaSrc.calls
  let rFlags ← sendReq svc (copyFileRangeReq scopeA dstNode 99999 0 99998 0 1 1)
  let rBadIn ← sendReq svc (copyFileRangeReq scopeA dstNode 99999 0 dstFh 0 1 0)
  let rOpenB ← sendReq svc (openReq scopeA bNode 0)
  let bFh := openFhOf rOpenB
  let bOpenOk :=
    match openOut? rOpenB with
    | some o => o.fh != 0 && o.backingId == 5
    | none => false
  let rPassIn ← sendReq svc (copyFileRangeReq scopeA dstNode bFh 0 dstFh 0 1 0)
  let rBadOut ← sendReq svc (copyFileRangeReq scopeA dstNode srcFh 0 99999 0 1 0)
  let rPassOut ← sendReq svc (copyFileRangeReq scopeA bNode srcFh 0 bFh 0 1 0)
  let rOpenDstRead ← sendReq svc (openReq scopeA dstNode 0)
  let dstReadFh := openFhOf rOpenDstRead
  let rSnapshotOut ← sendReq svc (copyFileRangeReq scopeA dstNode srcFh 0 dstReadFh 0 1 0)
  let rNodeMismatch ← sendReq svc (copyFileRangeReq scopeA srcNode srcFh 0 dstFh 0 1 0)
  let rOpenGone ← sendReq svc (openReq scopeA goneNode 1)
  let goneFh := openFhOf rOpenGone
  let _ ← putEntry svc
    (virtualEntry ["copy", "gone"] goneBytes 0x1a4 1000 1000 false 1 .mode)
  let rGoneSource ← sendReq svc (copyFileRangeReq scopeA dstNode goneFh 0 dstFh 0 1 0)
  let rOpenDwr ← sendReq svc (openReq scopeA dwrNode 1)
  let dwrFh := openFhOf rOpenDwr
  let _ ← putEntry svc
    (virtualEntry ["copy", "dwr"] dwrBytes 0x1a4 1000 1000 false 1 .mode)
  let rDwrDest ← sendReq svc (copyFileRangeReq scopeA dwrNode srcFh 0 dwrFh 0 1 0)
  let rOpenPdst ← sendReq svc (openReq scopeA pdstNode 1)
  let pdstFh := openFhOf rOpenPdst
  let rPdstMode ← sendReq svc (copyFileRangeReq scopeOther pdstNode srcFh 0 pdstFh 0 1 0)
  let rReadPdstMode ← sendReq svc (readReq scopeA pdstNode pdstFh 0 16)
  let _ ← putPolicyCall svc ["copy", "pdst"] (.deny .perm)
  let rPdstPolicy ← sendReq svc (copyFileRangeReq scopeA pdstNode srcFh 0 pdstFh 0 1 0)
  let rReadPdstPolicy ← sendReq svc (readReq scopeA pdstNode pdstFh 0 16)
  let _ ← putPolicyCall svc ["copy", "pdst"] .mode
  let overflowOut : UInt64 := UInt64.ofNat (2 ^ 64 - 1)
  let rOverflow ← sendReq svc
    (copyFileRangeReq scopeA dstNode srcFh 0 dstFh overflowOut 1 0)
  let rMetaWriteOpen ← sendReq svc (openReq scopeA mdNode 1)
  let rMdDest ← sendReq svc (copyFileRangeReq scopeA mdNode srcFh 0 mdFh 0 1 0)
  let rZeroVal ← sendReq svc (copyFileRangeReq scopeA dstNode srcFh 10 dstFh 0 3 0)
  let putAfterVal ← LeanIn.Task.Async.ofIO remote.putCalls
  let recDstVal ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "dst"])
  let dstCacheVal ← LeanIn.Task.Async.ofIO (readFileBytes? dstCache)
  let recPdstVal ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "pdst"])
  let pdstCacheVal ← LeanIn.Task.Async.ofIO (pathAbsent pdstCache)
  let pdstReadVal ← sendReq svc (readReq scopeA pdstNode pdstFh 0 16)
  let recGoneVal ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "gone"])
  let goneCacheVal ← LeanIn.Task.Async.ofIO (pathAbsent goneCache)
  let recDwrVal ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "dwr"])
  let dwrCacheVal ← LeanIn.Task.Async.ofIO (pathAbsent dwrCache)
  let metaCallsVal ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheVal ← LeanIn.Task.Async.ofIO (readFileBytes? metaCachePath)
  let metaPutsVal := putPathCount scopeA metaPath putAfterVal
  let noTmpVal ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAfterVal ← statsOf svc
  let srcRecVal ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["copy", "src"])
  let srcCacheVal ← LeanIn.Task.Async.ofIO (pathAbsent srcCache)
  let cases := cases ++
    [ checkErr "non-zero COPY flags returns inval before handle lookup" .inval rFlags
    , checkErr "unknown COPY source handle returns badf" .badf rBadIn
    , checkBool "read-intent OPEN b returns passthrough handle"
        bOpenOk (describeResult rOpenB)
    , checkErr "passthrough COPY source handle returns nosys" .nosys rPassIn
    , checkErr "unknown COPY destination handle returns badf" .badf rBadOut
    , checkErr "passthrough COPY destination handle returns nosys" .nosys rPassOut
    , checkBool "read-intent OPEN dst grants a snapshot handle"
        (openGranted rOpenDstRead) (describeResult rOpenDstRead)
    , checkErr "snapshot COPY destination handle returns badf" .badf rSnapshotOut
    , checkErr "COPY nodeidOut mismatch returns inval" .inval rNodeMismatch
    , checkBool "write-intent OPEN gone grants a writable handle"
        (openGranted rOpenGone) (describeResult rOpenGone)
    , checkErr "COPY from non-writable stored source entry returns badf" .badf rGoneSource
    , checkBool "write-intent OPEN dwr grants a writable handle"
        (openGranted rOpenDwr) (describeResult rOpenDwr)
    , checkErr "COPY to non-writable stored destination entry returns rofs" .rofs rDwrDest
    , checkBool "write-intent OPEN pdst grants a writable handle"
        (openGranted rOpenPdst) (describeResult rOpenPdst)
    , checkErr "other-scope COPY to pdst returns acces" .acces rPdstMode
    , checkEq "other-scope COPY leaves pdst content intact"
        (some pdstBytes) (dataOut? rReadPdstMode)
    , checkErr "policy-denied COPY to pdst returns perm" .perm rPdstPolicy
    , checkEq "policy-denied COPY leaves pdst content intact"
        (some pdstBytes) (dataOut? rReadPdstPolicy)
    , checkErr "overflowing COPY destination offset returns fbig" .fbig rOverflow
    , checkErr "write-intent OPEN metadata node returns rofs" .rofs rMetaWriteOpen
    , checkErr "metadata snapshot handle as COPY destination returns badf" .badf rMdDest
    , checkWriteOut "zero-byte validation COPY replies size 0" 0 rZeroVal
    , checkEq "validation controls perform no new put" putBeforeVal putAfterVal
    , checkOptBytesEq "validation controls leave dst remote record unchanged"
        (some expectedDst1) recDstVal
    , checkOptBytesEq "validation controls leave dst cache bytes unchanged"
        (some expectedDst1) dstCacheVal
    , checkOptBytesEq "validation controls leave pdst remote record absent"
        none recPdstVal
    , checkBool "validation controls leave pdst cache absent"
        pdstCacheVal s!"{pdstCache}"
    , checkEq "validation controls leave pdst content intact"
        (some pdstBytes) (dataOut? pdstReadVal)
    , checkOptBytesEq "validation controls leave gone remote record absent"
        none recGoneVal
    , checkBool "validation controls leave gone cache absent"
        goneCacheVal s!"{goneCache}"
    , checkOptBytesEq "validation controls leave dwr remote record absent"
        none recDwrVal
    , checkBool "validation controls leave dwr cache absent"
        dwrCacheVal s!"{dwrCache}"
    , checkEq "validation controls leave writeThroughs unchanged"
        stBeforeVal.writeThroughs stAfterVal.writeThroughs
    , checkEq "validation controls increment permissionRefusals by 3"
        (stBeforeVal.permissionRefusals + 3) stAfterVal.permissionRefusals
    , checkEq "validation controls increment metadataRefusals by 1"
        (stBeforeVal.metadataRefusals + 1) stAfterVal.metadataRefusals
    , checkEq "validation controls perform no new metadata source call"
        metaCallsValBase metaCallsVal
    , checkOptBytesEq "validation controls leave metadata cache bytes unchanged"
        (some rendered1) metaCacheVal
    , checkEq "validation controls leave metadataLoads unchanged"
        stMetaBase.metadataLoads stAfterVal.metadataLoads
    , checkEq "validation controls leave metadataPersists unchanged"
        stMetaBase.metadataPersists stAfterVal.metadataPersists
    , checkEq "metadata path receives no put after validation controls"
        (0 : Nat) metaPutsVal
    , checkOptBytesEq "validation controls leave src remote record absent"
        none srcRecVal
    , checkBool "validation controls leave src cache absent" srcCacheVal s!"{srcCache}"
    , checkBool "validation controls leave no temporary cache file"
        noTmpVal s!"{grpRoot}" ]
  pure cases

private def wp14Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp14Cases root
  pure { name := "WP14", cases := cases }

-- WP15-WP18 request and assertion helpers --------------------------------------------------

private def fsyncdirReq (scope : UserScope) (nodeid fh : UInt64) (flags : UInt32) : Request :=
  req scope nodeid (.fsyncdir { fh := fh, fsyncFlags := flags, padding := 0 })

private def readdirplusReq (scope : UserScope) (nodeid fh : UInt64) (offset : UInt64)
    (size : UInt32) : Request :=
  req scope nodeid
    (.readdirplus { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0,
                    flags := 0, padding := 0 })

private def lseekReq (scope : UserScope) (nodeid fh : UInt64) (offset : UInt64)
    (whence : UInt32) : Request :=
  req scope nodeid
    (.lseek { fh := fh, offset := offset, whence := whence, padding := 0 })

private def statxReq (scope : UserScope) (nodeid : UInt64)
    (getattrFlags : UInt32 := 0) (fh : UInt64 := 0) : Request :=
  req scope nodeid
    (.statx { getattrFlags := getattrFlags, reserved := 0, fh := fh, sxFlags := 0, sxMask := 0 })

private def dirPlusOut? : Except Fuse.Errno Fuse.Reply → Option (List DirentPlus)
  | .ok (.readdirplus entries) => some entries
  | _ => none

private def lseekOut? : Except Fuse.Errno Fuse.Reply → Option LseekOut
  | .ok (.lseek out) => some out
  | _ => none

private def statxStat? : Except Fuse.Errno Fuse.Reply → Option Statx
  | .ok (.statx out) => some out.stat
  | _ => none

private def statxOut? : Except Fuse.Errno Fuse.Reply → Option StatxOut
  | .ok (.statx out) => some out
  | _ => none

private def statxIno? (res : Except Fuse.Errno Fuse.Reply) : Option UInt64 :=
  (statxStat? res).map (fun s => s.ino)

private def direntPlusName (d : DirentPlus) : String :=
  (String.fromUTF8? d.name).getD ""

private def findPlus? (name : String) (entries : List DirentPlus) : Option DirentPlus :=
  entries.find? (fun d => direntPlusName d == name)

private def plusNames (entries : List DirentPlus) : List String :=
  entries.map direntPlusName

private def direntName (d : Dirent) : String :=
  (String.fromUTF8? d.name).getD ""

private def direntNames (entries : List Dirent) : List String :=
  entries.map direntName

private def plusAttr? (name : String) (entries : List DirentPlus) : Option Attr :=
  (findPlus? name entries).map (fun d => d.entry.attr)

private def checkLseekOffset (label : String) (expected : UInt64)
    (res : Except Fuse.Errno Fuse.Reply) : CheckCase :=
  match lseekOut? res with
  | some out => checkEq label expected out.offset
  | none => failCase label s!"expected lseek offset {expected}, observed {describeResult res}"

private def statxFieldsOk (res : Except Fuse.Errno Fuse.Reply) (size : UInt64)
    (mode : UInt32) (nlink : UInt32) (uid gid : UInt32) (mtimeSec : UInt64) : Bool :=
  match statxStat? res with
  | some s =>
    s.size == size && s.mode == UInt16.ofNat mode.toNat && s.nlink == nlink &&
      s.uid == uid && s.gid == gid && s.mtime.sec == Int64.ofUInt64 mtimeSec
  | none => false

private def statxCoreOk (res : Except Fuse.Errno Fuse.Reply) (size : UInt64)
    (mode : UInt32) (nlink : UInt32) (uid gid : UInt32) : Bool :=
  match statxStat? res with
  | some s =>
    s.size == size && s.mode == UInt16.ofNat mode.toNat && s.nlink == nlink &&
      s.uid == uid && s.gid == gid
  | none => false

private def metaCallOf (scope : UserScope) (dir : Provider.Path) : MetaCall :=
  { scope := scope, dir := dir }

-- WP15 -------------------------------------------------------------------------------------

private def wp15Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP15"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let _ ← putEntry svc (dirEntry ["dir"] 0x1c0 1000 1000 true .mode)
  let _ ← putEntry svc (dirEntry ["dir", "meta"] 0x1ed 1000 1000 true .mode)
  let dirNode ← lookupNode svc scopeA 1 "dir"
  let metaNode ← lookupNode svc scopeA dirNode "meta"
  let fCache := (cachePath? config scopeA ["dir", "f"]).getD ""
  let metadataPath := metadataStoragePath ["dir", "meta"]
  let metaCache := (cachePath? config scopeA metadataPath).getD ""
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let metadata1 : Provider.Metadata := { version := 1, entries := [("a", "1")] }
  let rendered1 := Provider.Metadata.renderJson metadata1
  LeanIn.Task.Async.ofIO (metaSrc.putResponse scopeA ["dir", "meta"] metadata1)
  let putBase ← LeanIn.Task.Async.ofIO remote.putCalls
  let fCacheAbsentBase ← LeanIn.Task.Async.ofIO (pathAbsent fCache)
  let stBase ← statsOf svc
  let metaBase ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases0 : List CheckCase := []

  -- Setup baseline
  let cases := cases0 ++
    [ checkEq "WP15 setup performs no remote put" ([] : List PutCall) putBase
    , checkBool "WP15 setup leaves f cache absent" fCacheAbsentBase s!"{fCache}"
    , checkEq "WP15 setup leaves writeThroughs 0" (0 : Nat) stBase.writeThroughs
    , checkEq "WP15 setup performs no metadata source call" ([] : List MetaCall) metaBase ]

  -- Paired MKNOD setup red assertion
  let rMknod ← sendReq svc (mknodReq scopeA dirNode "f" 0x81a4 0)
  let fNode := nodeIdOrZero rMknod
  let putAfterMknod ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsMknod := List.drop putBase.length putAfterMknod
  let recF ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["dir", "f"])
  let fCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile fCache)
  let fCacheEmpty ← LeanIn.Task.Async.ofIO (fileHasBytes fCache emptyBytes)
  let noTmpMknod ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stMknod ← statsOf svc
  let metaMknod ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases ++
    [ checkBool "MKNOD f replies nonzero entry" (fNode != 0) (describeResult rMknod)
    , checkEq "MKNOD f performs one empty-byte put" (1 : Nat)
        (putCount scopeA ["dir", "f"] emptyBytes newPutsMknod)
    , checkEq "MKNOD f performs exactly one new put" (1 : Nat) newPutsMknod.length
    , checkOptBytesEq "MKNOD f leaves empty remote record" (some emptyBytes) recF
    , checkBool "MKNOD f writes regular empty cache file"
        (fCacheRegular && fCacheEmpty) s!"{fCache}"
    , checkBool "MKNOD f leaves no temporary cache file" noTmpMknod s!"{grpRoot}"
    , checkEq "MKNOD f increments writeThroughs by 1"
        (stBase.writeThroughs + 1) stMknod.writeThroughs
    , checkEq "MKNOD f performs no metadata source call" metaBase metaMknod ]

  -- OPENDIR/READDIR/FSYNCDIR controls with no extra work
  let putBeforeReads ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeReads ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeReads ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeReads ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeReads ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeReads ← statsOf svc
  let rDirOpen ← sendReq svc (opendirReq scopeA dirNode 0)
  let dirFh := openFhOf rDirOpen
  let rReaddir ← sendReq svc (readdirReq scopeA dirNode dirFh 0 4096)
  let entries := (dirOut? rReaddir).getD []
  let rFsync0 ← sendReq svc (fsyncdirReq scopeA dirNode dirFh 0)
  let rFsync1 ← sendReq svc (fsyncdirReq scopeA dirNode dirFh 1)
  let rFsync2 ← sendReq svc (fsyncdirReq scopeA dirNode dirFh 2)
  let rFsyncUnknown ← sendReq svc (fsyncdirReq scopeA dirNode 999999 0)
  let rRelease ← sendReq svc (releasedirReq scopeA dirNode dirFh)
  let rFsyncReleased ← sendReq svc (fsyncdirReq scopeA dirNode dirFh 0)
  let putAfterReads ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterReads ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterReads ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterReads ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterReads ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterReads ← statsOf svc
  let cases := cases ++
    [ checkBool "OPENDIR dir grants directory handle backingId 0"
        (match openOut? rDirOpen with
         | some o => o.fh != 0 && o.backingId == 0 && o.openFlags == 0
         | none => false) (describeResult rDirOpen)
    , checkBool "READDIR handle includes f and .metadata.json"
        ((findDirent "f" entries).isSome && (findDirent ".metadata.json" entries).isSome)
        s!"entries {repr entries}"
    , checkOkEmpty "FSYNCDIR flags 0 returns ok empty" rFsync0
    , checkOkEmpty "FSYNCDIR flags 1 returns ok empty" rFsync1
    , checkErr "FSYNCDIR flags 2 returns inval" .inval rFsync2
    , checkErr "FSYNCDIR unknown handle returns badf" .badf rFsyncUnknown
    , checkOkEmpty "RELEASEDIR returns ok empty" rRelease
    , checkErr "FSYNCDIR after release returns badf" .badf rFsyncReleased
    , checkEq "FSYNCDIR performs no remote put" putBeforeReads putAfterReads
    , checkEq "FSYNCDIR performs no remote delete" delBeforeReads delAfterReads
    , checkEq "FSYNCDIR performs no remote move" moveBeforeReads moveAfterReads
    , checkEq "FSYNCDIR changes no cache file" filesBeforeReads filesAfterReads
    , checkEq "FSYNCDIR performs no metadata source call" metaBeforeReads metaAfterReads
    , checkEq "FSYNCDIR leaves stats unchanged" stBeforeReads stAfterReads ]

  -- Metadata state composition
  let rMdLookup ← sendReq svc (lookupReq scopeA metaNode ".metadata.json")
  let mdNode := nodeIdOrZero rMdLookup
  let metaAfterLookup ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterLookup ← statsOf svc
  let metaCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile metaCache)
  let metaCacheBytes ← LeanIn.Task.Async.ofIO (fileHasBytes metaCache rendered1)
  let cases := cases ++
    [ checkBool "LOOKUP metadata under dir/meta binds nonzero node"
        (mdNode != 0) (describeResult rMdLookup)
    , checkEq "LOOKUP metadata calls source once"
        ([metaCallOf scopeA ["dir", "meta"]] : List MetaCall) metaAfterLookup
    , checkEq "LOOKUP metadata increments metadataLoads to 1"
        (1 : Nat) stAfterLookup.metadataLoads
    , checkEq "LOOKUP metadata increments metadataPersists to 1"
        (1 : Nat) stAfterLookup.metadataPersists
    , checkBool "LOOKUP metadata writes regular cache file with rendered bytes"
        (metaCacheRegular && metaCacheBytes) s!"{metaCache}" ]
  let putBeforeMetaDir ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeMetaDir ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeMetaDir ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeMetaDir ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeMetaDir ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeMetaDir ← statsOf svc
  let rMetaOpen ← sendReq svc (opendirReq scopeA metaNode 0)
  let metaDirFh := openFhOf rMetaOpen
  let rMetaFsync ← sendReq svc (fsyncdirReq scopeA metaNode metaDirFh 0)
  let rMetaRelease ← sendReq svc (releasedirReq scopeA metaNode metaDirFh)
  let putAfterMetaDir ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterMetaDir ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterMetaDir ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterMetaDir ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterMetaDir ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterMetaDir ← statsOf svc
  let metaCacheBytesAfter ← LeanIn.Task.Async.ofIO (fileHasBytes metaCache rendered1)
  let cases := cases ++
    [ checkBool "OPENDIR metadata directory grants handle"
        (match openOut? rMetaOpen with
         | some o => o.fh != 0 && o.backingId == 0
         | none => false) (describeResult rMetaOpen)
    , checkOkEmpty "FSYNCDIR metadata directory returns ok empty" rMetaFsync
    , checkOkEmpty "RELEASEDIR metadata directory returns ok empty" rMetaRelease
    , checkEq "metadata OPENDIR/FSYNCDIR perform no remote put"
        putBeforeMetaDir putAfterMetaDir
    , checkEq "metadata OPENDIR/FSYNCDIR perform no remote delete"
        delBeforeMetaDir delAfterMetaDir
    , checkEq "metadata OPENDIR/FSYNCDIR perform no remote move"
        moveBeforeMetaDir moveAfterMetaDir
    , checkEq "metadata OPENDIR/FSYNCDIR change no cache file"
        filesBeforeMetaDir filesAfterMetaDir
    , checkEq "metadata OPENDIR/FSYNCDIR perform no metadata source call"
        metaBeforeMetaDir metaAfterMetaDir
    , checkEq "metadata OPENDIR/FSYNCDIR leave stats unchanged"
        stBeforeMetaDir stAfterMetaDir
    , checkBool "metadata cache bytes stay rendered1" metaCacheBytesAfter s!"{metaCache}" ]

  -- Denied OPENDIR under policy deny and mode denial
  let _ ← putPolicyCall svc ["dir"] (.deny .perm)
  let putBeforeDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeDeny ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeDeny ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeDeny ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeDeny ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeDeny ← statsOf svc
  let rDenyOpen ← sendReq svc (opendirReq scopeA dirNode 0)
  let putAfterDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterDeny ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterDeny ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterDeny ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterDeny ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterDeny ← statsOf svc
  let _ ← putPolicyCall svc ["dir"] .mode
  let cases := cases ++
    [ checkErr "deny policy OPENDIR returns perm" .perm rDenyOpen
    , checkEq "deny policy OPENDIR increments permissionRefusals by 1"
        (stBeforeDeny.permissionRefusals + 1) stAfterDeny.permissionRefusals
    , checkEq "deny policy OPENDIR changes only permissionRefusals"
        { stBeforeDeny with permissionRefusals := stBeforeDeny.permissionRefusals + 1 }
        stAfterDeny
    , checkEq "deny policy OPENDIR performs no remote put" putBeforeDeny putAfterDeny
    , checkEq "deny policy OPENDIR performs no remote delete" delBeforeDeny delAfterDeny
    , checkEq "deny policy OPENDIR performs no remote move" moveBeforeDeny moveAfterDeny
    , checkEq "deny policy OPENDIR changes no cache file" filesBeforeDeny filesAfterDeny
    , checkEq "deny policy OPENDIR performs no metadata source call"
        metaBeforeDeny metaAfterDeny ]

  let putBeforeModeDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeModeDeny ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeModeDeny ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeModeDeny ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeModeDeny ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeModeDeny ← statsOf svc
  let rModeDenyOpen ← sendReq svc (opendirReq scopeOther dirNode 0)
  let putAfterModeDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterModeDeny ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterModeDeny ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterModeDeny ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterModeDeny ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterModeDeny ← statsOf svc
  let cases := cases ++
    [ checkErr "mode denial OPENDIR other scope returns acces" .acces rModeDenyOpen
    , checkEq "mode denial OPENDIR increments permissionRefusals by 1"
        (stBeforeModeDeny.permissionRefusals + 1) stAfterModeDeny.permissionRefusals
    , checkEq "mode denial OPENDIR changes only permissionRefusals"
        { stBeforeModeDeny with
            permissionRefusals := stBeforeModeDeny.permissionRefusals + 1 }
        stAfterModeDeny
    , checkEq "mode denial OPENDIR performs no remote put"
        putBeforeModeDeny putAfterModeDeny
    , checkEq "mode denial OPENDIR performs no remote delete"
        delBeforeModeDeny delAfterModeDeny
    , checkEq "mode denial OPENDIR performs no remote move"
        moveBeforeModeDeny moveAfterModeDeny
    , checkEq "mode denial OPENDIR changes no cache file"
        filesBeforeModeDeny filesAfterModeDeny
    , checkEq "mode denial OPENDIR performs no metadata source call"
        metaBeforeModeDeny metaAfterModeDeny ]
  pure cases

private def wp15Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp15Cases root
  pure { name := "WP15", cases := cases }

-- WP16 -------------------------------------------------------------------------------------

private def wp16Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP16"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let _ ← putEntry svc (dirEntry ["dir"] 0x1ed 1000 1000 true .mode)
  let dirNode ← lookupNode svc scopeA 1 "dir"
  let metadata1 : Provider.Metadata := { version := 1, entries := [("a", "1")] }
  let metadata2 : Provider.Metadata := { version := 2, entries := [("b", "2"), ("c", "3")] }
  let rendered1 := Provider.Metadata.renderJson metadata1
  let rendered2 := Provider.Metadata.renderJson metadata2
  LeanIn.Task.Async.ofIO (metaSrc.putResponse scopeA ["dir"] metadata1)
  let regCache := (cachePath? config scopeA ["dir", "reg"]).getD ""
  let lnCache := (cachePath? config scopeA ["dir", "ln"]).getD ""
  let peerCache := (cachePath? config scopeA ["dir", "peer"]).getD ""
  let mdCache := (cachePath? config scopeA (metadataStoragePath ["dir"])).getD ""
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let targetBytes := utf8Bytes "t"
  let putBase ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBase ← statsOf svc
  let metaBase ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases0 : List CheckCase := []

  -- Paired setup red assertions
  let rMknod ← sendReq svc (mknodReq scopeA dirNode "reg" 0x81a4 0)
  let regNode := nodeIdOrZero rMknod
  let putAfterMknod ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsMknod := List.drop putBase.length putAfterMknod
  let recReg ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["dir", "reg"])
  let regCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile regCache)
  let regCacheEmpty ← LeanIn.Task.Async.ofIO (fileHasBytes regCache emptyBytes)
  let noTmpMknod ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAfterMknod ← statsOf svc
  let metaAfterMknod ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases0 ++
    [ checkBool "MKNOD reg replies nonzero entry" (regNode != 0) (describeResult rMknod)
    , checkEq "MKNOD reg replies mode 0x81a4"
        (some (0x81a4 : UInt32)) ((entryOut? rMknod).map (fun e => e.attr.mode))
    , checkEq "MKNOD reg performs one empty-byte put" (1 : Nat)
        (putCount scopeA ["dir", "reg"] emptyBytes newPutsMknod)
    , checkEq "MKNOD reg performs exactly one new put" (1 : Nat) newPutsMknod.length
    , checkOptBytesEq "MKNOD reg leaves empty remote record" (some emptyBytes) recReg
    , checkBool "MKNOD reg writes regular empty cache file"
        (regCacheRegular && regCacheEmpty) s!"{regCache}"
    , checkBool "MKNOD reg leaves no temporary cache file" noTmpMknod s!"{grpRoot}"
    , checkEq "MKNOD reg increments writeThroughs by 1"
        (stBase.writeThroughs + 1) stAfterMknod.writeThroughs
    , checkEq "MKNOD reg performs no metadata source call" metaBase metaAfterMknod ]

  let rSym ← sendReq svc (symlinkReq scopeA dirNode "ln" "t")
  let lnNode := nodeIdOrZero rSym
  let putAfterSym ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsSym := List.drop putAfterMknod.length putAfterSym
  let recLn ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["dir", "ln"])
  let lnCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile lnCache)
  let lnCacheBytes ← LeanIn.Task.Async.ofIO (fileHasBytes lnCache targetBytes)
  let noTmpSym ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAfterSym ← statsOf svc
  let metaAfterSym ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases ++
    [ checkBool "SYMLINK ln replies nonzero entry" (lnNode != 0) (describeResult rSym)
    , checkEq "SYMLINK ln replies mode 0xA1FF"
        (some (0xA1FF : UInt32)) ((entryOut? rSym).map (fun e => e.attr.mode))
    , checkEq "SYMLINK ln performs one target-byte put" (1 : Nat)
        (putCount scopeA ["dir", "ln"] targetBytes newPutsSym)
    , checkEq "SYMLINK ln performs exactly one new put" (1 : Nat) newPutsSym.length
    , checkOptBytesEq "SYMLINK ln leaves target-byte remote record"
        (some targetBytes) recLn
    , checkBool "SYMLINK ln writes regular target-byte cache file"
        (lnCacheRegular && lnCacheBytes) s!"{lnCache}"
    , checkBool "SYMLINK ln leaves no temporary cache file" noTmpSym s!"{grpRoot}"
    , checkEq "SYMLINK ln increments writeThroughs by 1"
        (stAfterMknod.writeThroughs + 1) stAfterSym.writeThroughs
    , checkEq "SYMLINK ln performs no metadata source call" metaAfterMknod metaAfterSym ]

  let rLink ← sendReq svc (linkReq scopeA dirNode "peer" regNode)
  let linkNode := nodeIdOrZero rLink
  let putAfterLink ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsLink := List.drop putAfterSym.length putAfterLink
  let recPeer ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["dir", "peer"])
  let peerCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile peerCache)
  let peerCacheEmpty ← LeanIn.Task.Async.ofIO (fileHasBytes peerCache emptyBytes)
  let noTmpLink ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAfterLink ← statsOf svc
  let metaAfterLink ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases ++
    [ checkBool "LINK peer replies shared reg nodeid"
        (linkNode != 0 && linkNode == regNode) (describeResult rLink)
    , checkEq "LINK peer replies nlink 2"
        (some (2 : UInt32)) ((entryOut? rLink).map (fun e => e.attr.nlink))
    , checkEq "LINK peer performs one empty-byte put for peer" (1 : Nat)
        (putCount scopeA ["dir", "peer"] emptyBytes newPutsLink)
    , checkEq "LINK peer performs no new put for reg" (0 : Nat)
        (putPathCount scopeA ["dir", "reg"] newPutsLink)
    , checkEq "LINK peer performs exactly one new put" (1 : Nat) newPutsLink.length
    , checkOptBytesEq "LINK peer leaves empty remote record" (some emptyBytes) recPeer
    , checkBool "LINK peer writes regular empty cache file"
        (peerCacheRegular && peerCacheEmpty) s!"{peerCache}"
    , checkBool "LINK peer leaves no temporary cache file" noTmpLink s!"{grpRoot}"
    , checkEq "LINK peer increments writeThroughs by 1"
        (stAfterSym.writeThroughs + 1) stAfterLink.writeThroughs
    , checkEq "LINK peer performs no metadata source call" metaAfterSym metaAfterLink ]

  -- Placeholder READDIRPLUS before metadata resolution
  let putBeforePlaceholder ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforePlaceholder ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforePlaceholder ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforePlaceholder ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforePlaceholder ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforePlaceholder ← statsOf svc
  let rOpen1 ← sendReq svc (opendirReq scopeA dirNode 0)
  let dirFh1 := openFhOf rOpen1
  let rPlus1 ← sendReq svc (readdirplusReq scopeA dirNode dirFh1 0 4096)
  let plus1 := (dirPlusOut? rPlus1).getD []
  let rRelease1 ← sendReq svc (releasedirReq scopeA dirNode dirFh1)
  let putAfterPlaceholder ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterPlaceholder ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterPlaceholder ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterPlaceholder ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterPlaceholder ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterPlaceholder ← statsOf svc
  let mdPlus? := findPlus? ".metadata.json" plus1
  let mdAttr? := plusAttr? ".metadata.json" plus1
  let lnAttr? := plusAttr? "ln" plus1
  let regAttr? := plusAttr? "reg" plus1
  let peerAttr? := plusAttr? "peer" plus1
  let regPlusNode? := (findPlus? "reg" plus1).map (fun d => d.entry.nodeid)
  let peerPlusNode? := (findPlus? "peer" plus1).map (fun d => d.entry.nodeid)
  let cases := cases ++
    [ checkBool "placeholder OPENDIR grants handle backingId 0"
        (match openOut? rOpen1 with
         | some o => o.fh != 0 && o.backingId == 0 && o.openFlags == 0
         | none => false) (describeResult rOpen1)
    , checkEq "placeholder READDIRPLUS lists four names"
        ([".metadata.json", "ln", "peer", "reg"] : List String) (plusNames plus1)
    , checkEq "placeholder READDIRPLUS metadata dirent type 8"
        (some (8 : UInt32)) (mdPlus?.map (fun d => d.direntType))
    , checkBool "placeholder READDIRPLUS metadata nodeid nonzero"
        (match mdPlus? with | some d => d.entry.nodeid != 0 | none => false)
        s!"plus {repr plus1}"
    , checkEq "placeholder READDIRPLUS metadata size 0"
        (some (0 : UInt64)) (mdAttr?.map (fun a => a.size))
    , checkEq "placeholder READDIRPLUS metadata type bits 0x8000"
        (some (0x8000 : UInt32)) (mdAttr?.map (fun a => a.mode))
    , checkEq "placeholder READDIRPLUS metadata uid 0"
        (some (0 : UInt32)) (mdAttr?.map (fun a => a.uid))
    , checkEq "placeholder READDIRPLUS metadata gid 0"
        (some (0 : UInt32)) (mdAttr?.map (fun a => a.gid))
    , checkEq "placeholder READDIRPLUS symlink dirent type 10"
        (some (10 : UInt32)) ((findPlus? "ln" plus1).map (fun d => d.direntType))
    , checkEq "placeholder READDIRPLUS symlink mode 0xA1FF"
        (some (0xA1FF : UInt32)) (lnAttr?.map (fun a => a.mode))
    , checkEq "placeholder READDIRPLUS symlink size 1"
        (some (1 : UInt64)) (lnAttr?.map (fun a => a.size))
    , checkBool "placeholder READDIRPLUS hard-link paths share nodeid"
        (match regPlusNode?, peerPlusNode? with
         | some a, some b => a != 0 && a == b
         | _, _ => false)
        s!"reg {repr regPlusNode?} peer {repr peerPlusNode?}"
    , checkEq "placeholder READDIRPLUS hard-link reg nlink 2"
        (some (2 : UInt32)) (regAttr?.map (fun a => a.nlink))
    , checkEq "placeholder READDIRPLUS hard-link peer nlink 2"
        (some (2 : UInt32)) (peerAttr?.map (fun a => a.nlink))
    , checkEq "placeholder READDIRPLUS regular reg size 0"
        (some (0 : UInt64)) (regAttr?.map (fun a => a.size))
    , checkEq "placeholder READDIRPLUS regular reg mode 0x81a4"
        (some (0x81a4 : UInt32)) (regAttr?.map (fun a => a.mode))
    , checkOkEmpty "placeholder handle releases" rRelease1
    , checkEq "placeholder OPENDIR/READDIRPLUS perform no remote put"
        putBeforePlaceholder putAfterPlaceholder
    , checkEq "placeholder OPENDIR/READDIRPLUS perform no remote delete"
        delBeforePlaceholder delAfterPlaceholder
    , checkEq "placeholder OPENDIR/READDIRPLUS perform no remote move"
        moveBeforePlaceholder moveAfterPlaceholder
    , checkEq "placeholder OPENDIR/READDIRPLUS change no cache file"
        filesBeforePlaceholder filesAfterPlaceholder
    , checkEq "placeholder OPENDIR/READDIRPLUS perform no metadata source call"
        metaBeforePlaceholder metaAfterPlaceholder
    , checkEq "placeholder OPENDIR/READDIRPLUS leave stats unchanged"
        stBeforePlaceholder stAfterPlaceholder ]

  -- Rendered metadata entry in a new listing generation
  let rMdLookup ← sendReq svc (lookupReq scopeA dirNode ".metadata.json")
  let mdNode := nodeIdOrZero rMdLookup
  let metaAfterLookup ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterLookup ← statsOf svc
  let mdCacheRegular1 ← LeanIn.Task.Async.ofIO (isRegularFile mdCache)
  let mdCacheBytes1 ← LeanIn.Task.Async.ofIO (fileHasBytes mdCache rendered1)
  let cases := cases ++
    [ checkBool "LOOKUP .metadata.json binds nonzero metadata node"
        (mdNode != 0) (describeResult rMdLookup)
    , checkEq "LOOKUP .metadata.json calls metadata source once"
        ([metaCallOf scopeA ["dir"]] : List MetaCall) metaAfterLookup
    , checkEq "LOOKUP .metadata.json sets metadataLoads 1"
        (1 : Nat) stAfterLookup.metadataLoads
    , checkEq "LOOKUP .metadata.json sets metadataPersists 1"
        (1 : Nat) stAfterLookup.metadataPersists
    , checkBool "LOOKUP .metadata.json writes rendered1 cache file"
        (mdCacheRegular1 && mdCacheBytes1) s!"{mdCache}"
    , checkEq "LOOKUP .metadata.json entry size rendered1"
        (some (UInt64.ofNat rendered1.size))
        ((entryOut? rMdLookup).map (fun e => e.attr.size))
    , checkEq "LOOKUP .metadata.json entry mode 0x8124"
        (some (0x8124 : UInt32))
        ((entryOut? rMdLookup).map (fun e => e.attr.mode))
    , checkEq "LOOKUP .metadata.json entry mtime metadata1.version"
        (some metadata1.version)
        ((entryOut? rMdLookup).map (fun e => e.attr.mtime)) ]

  let putBeforeRendered ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeRendered ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeRendered ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeRendered ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeRendered ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeRendered ← statsOf svc
  let rOpen2 ← sendReq svc (opendirReq scopeA dirNode 0)
  let dirFh2 := openFhOf rOpen2
  let rPlus2 ← sendReq svc (readdirplusReq scopeA dirNode dirFh2 0 4096)
  let plus2 := (dirPlusOut? rPlus2).getD []
  let rReaddir2 ← sendReq svc (readdirReq scopeA dirNode dirFh2 0 4096)
  let reEntries := (dirOut? rReaddir2).getD []
  let putAfterRendered ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterRendered ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterRendered ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterRendered ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterRendered ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterRendered ← statsOf svc
  let mdAttr2? := plusAttr? ".metadata.json" plus2
  let mdNodeId2? := (findPlus? ".metadata.json" plus2).map (fun d => d.entry.nodeid)
  let cases := cases ++
    [ checkBool "rendered OPENDIR grants handle backingId 0"
        (match openOut? rOpen2 with
         | some o => o.fh != 0 && o.backingId == 0 && o.openFlags == 0
         | none => false) (describeResult rOpen2)
    , checkEq "rendered READDIRPLUS lists same four names"
        ([".metadata.json", "ln", "peer", "reg"] : List String) (plusNames plus2)
    , checkBool "rendered READDIRPLUS metadata nodeid nonzero"
        (match mdNodeId2? with | some id => id != 0 | none => false)
        s!"plus {repr plus2}"
    , checkEq "rendered READDIRPLUS metadata size rendered1"
        (some (UInt64.ofNat rendered1.size)) (mdAttr2?.map (fun a => a.size))
    , checkEq "rendered READDIRPLUS metadata mode 0x8124"
        (some (0x8124 : UInt32)) (mdAttr2?.map (fun a => a.mode))
    , checkEq "rendered READDIRPLUS metadata nlink 1"
        (some (1 : UInt32)) (mdAttr2?.map (fun a => a.nlink))
    , checkEq "rendered READDIRPLUS metadata uid 1000"
        (some (1000 : UInt32)) (mdAttr2?.map (fun a => a.uid))
    , checkEq "rendered READDIRPLUS metadata gid 1000"
        (some (1000 : UInt32)) (mdAttr2?.map (fun a => a.gid))
    , checkEq "rendered READDIRPLUS metadata mtime metadata1.version"
        (some metadata1.version) (mdAttr2?.map (fun a => a.mtime))
    , checkEq "rendered READDIR lists same generation names"
        (plusNames plus2) (direntNames reEntries)
    , checkBool "rendered READDIR includes metadata dirent type 8"
        (match findDirent ".metadata.json" reEntries with
         | some d => d.direntType == 8
         | none => false) s!"entries {repr reEntries}"
    , checkEq "rendered OPENDIR/READDIR/READDIRPLUS perform no remote put"
        putBeforeRendered putAfterRendered
    , checkEq "rendered OPENDIR/READDIR/READDIRPLUS perform no remote delete"
        delBeforeRendered delAfterRendered
    , checkEq "rendered OPENDIR/READDIR/READDIRPLUS perform no remote move"
        moveBeforeRendered moveAfterRendered
    , checkEq "rendered OPENDIR/READDIR/READDIRPLUS change no cache file"
        filesBeforeRendered filesAfterRendered
    , checkEq "rendered OPENDIR/READDIR/READDIRPLUS perform no metadata source call"
        metaBeforeRendered metaAfterRendered
    , checkEq "rendered OPENDIR/READDIR/READDIRPLUS leave stats unchanged"
        stBeforeRendered stAfterRendered ]

  -- Generation pinning across putMetadata
  LeanIn.Task.Async.ofIO (metaSrc.putResponse scopeA ["dir"] metadata2)
  let _ ← putMetadataCall svc scopeA ["dir"] metadata2
  let cacheGone ← LeanIn.Task.Async.ofIO (pathAbsent mdCache)
  let putBeforePin ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforePin ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforePin ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforePin ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforePin ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforePin ← statsOf svc
  let rPlusOld ← sendReq svc (readdirplusReq scopeA dirNode dirFh2 0 4096)
  let plusOld := (dirPlusOut? rPlusOld).getD []
  let putAfterPin ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterPin ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterPin ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterPin ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterPin ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterPin ← statsOf svc
  let mdAttrOld? := plusAttr? ".metadata.json" plusOld
  let cases := cases ++
    [ checkBool "putMetadata removes metadata cache file" cacheGone s!"{mdCache}"
    , checkEq "old READDIRPLUS still lists four names"
        ([".metadata.json", "ln", "peer", "reg"] : List String) (plusNames plusOld)
    , checkEq "old READDIRPLUS pinned metadata size rendered1"
        (some (UInt64.ofNat rendered1.size)) (mdAttrOld?.map (fun a => a.size))
    , checkEq "old READDIRPLUS pinned metadata mode 0x8124"
        (some (0x8124 : UInt32)) (mdAttrOld?.map (fun a => a.mode))
    , checkEq "old READDIRPLUS pinned metadata nlink 1"
        (some (1 : UInt32)) (mdAttrOld?.map (fun a => a.nlink))
    , checkEq "old READDIRPLUS pinned metadata mtime metadata1.version"
        (some metadata1.version) (mdAttrOld?.map (fun a => a.mtime))
    , checkEq "old READDIRPLUS performs no remote put" putBeforePin putAfterPin
    , checkEq "old READDIRPLUS performs no remote delete" delBeforePin delAfterPin
    , checkEq "old READDIRPLUS performs no remote move" moveBeforePin moveAfterPin
    , checkEq "old READDIRPLUS changes no cache file" filesBeforePin filesAfterPin
    , checkEq "old READDIRPLUS performs no metadata source call" metaBeforePin metaAfterPin
    , checkEq "old READDIRPLUS leaves stats unchanged" stBeforePin stAfterPin ]

  let rReleaseOld ← sendReq svc (releasedirReq scopeA dirNode dirFh2)
  let cases := cases ++
    [ checkOkEmpty "old metadata handle releases" rReleaseOld ]

  let rOpen3 ← sendReq svc (opendirReq scopeA dirNode 0)
  let dirFh3 := openFhOf rOpen3
  let rPlusNew ← sendReq svc (readdirplusReq scopeA dirNode dirFh3 0 4096)
  let plusNew := (dirPlusOut? rPlusNew).getD []
  let metaAfterNew ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cacheStillGone ← LeanIn.Task.Async.ofIO (pathAbsent mdCache)
  let mdAttrNew? := plusAttr? ".metadata.json" plusNew
  let cases := cases ++
    [ checkBool "new OPENDIR grants handle backingId 0"
        (match openOut? rOpen3 with
         | some o => o.fh != 0 && o.backingId == 0 && o.openFlags == 0
         | none => false) (describeResult rOpen3)
    , checkEq "new READDIRPLUS lists four names"
        ([".metadata.json", "ln", "peer", "reg"] : List String) (plusNames plusNew)
    , checkEq "new READDIRPLUS metadata size rendered2"
        (some (UInt64.ofNat rendered2.size)) (mdAttrNew?.map (fun a => a.size))
    , checkEq "new READDIRPLUS metadata mode 0x8124"
        (some (0x8124 : UInt32)) (mdAttrNew?.map (fun a => a.mode))
    , checkEq "new READDIRPLUS metadata nlink 1"
        (some (1 : UInt32)) (mdAttrNew?.map (fun a => a.nlink))
    , checkEq "new READDIRPLUS metadata uid 1000"
        (some (1000 : UInt32)) (mdAttrNew?.map (fun a => a.uid))
    , checkEq "new READDIRPLUS metadata gid 1000"
        (some (1000 : UInt32)) (mdAttrNew?.map (fun a => a.gid))
    , checkEq "new READDIRPLUS metadata mtime metadata2.version"
        (some metadata2.version) (mdAttrNew?.map (fun a => a.mtime))
    , checkEq "new OPENDIR/READDIRPLUS perform no extra metadata source load"
        metaBeforePin metaAfterNew
    , checkBool "new OPENDIR/READDIRPLUS keep metadata cache absent"
        cacheStillGone s!"{mdCache}" ]

  -- Packing, errors, and read-side isolation
  let putBeforePack ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforePack ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforePack ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforePack ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforePack ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforePack ← statsOf svc
  let rTooSmall ← sendReq svc (readdirplusReq scopeA dirNode dirFh3 0 1)
  let rLarge ← sendReq svc (readdirplusReq scopeA dirNode dirFh3 0 4096)
  let largeEntries := (dirPlusOut? rLarge).getD []
  let rOffset ← sendReq svc (readdirplusReq scopeA dirNode dirFh3 1 4096)
  let offsetEntries := (dirPlusOut? rOffset).getD []
  let rUnknownFh ← sendReq svc (readdirplusReq scopeA dirNode 999999 0 4096)
  let rRelease3 ← sendReq svc (releasedirReq scopeA dirNode dirFh3)
  let rReleasedPlus ← sendReq svc (readdirplusReq scopeA dirNode dirFh3 0 4096)
  let rRelUnknown ← sendReq svc (releasedirReq scopeA dirNode 888888)
  let rOpenReg ← sendReq svc (opendirReq scopeA regNode 0)
  let putAfterPack ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterPack ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterPack ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterPack ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterPack ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterPack ← statsOf svc
  let cases := cases ++
    [ checkEq "readdirplus buffer too small replies empty list"
        (some ([] : List DirentPlus)) (dirPlusOut? rTooSmall)
    , checkEq "readdirplus large buffer lists four records in order"
        ([".metadata.json", "ln", "peer", "reg"] : List String) (plusNames largeEntries)
    , checkEq "readdirplus large buffer offsets are 1 through 4"
        ([1, 2, 3, 4] : List UInt64) (largeEntries.map (fun d => d.off))
    , checkEq "readdirplus offset 1 skips leading record"
        (["ln", "peer", "reg"] : List String) (plusNames offsetEntries)
    , checkEq "readdirplus offset 1 keeps offsets 2 through 4"
        ([2, 3, 4] : List UInt64) (offsetEntries.map (fun d => d.off))
    , checkErr "readdirplus unknown handle returns badf" .badf rUnknownFh
    , checkOkEmpty "RELEASEDIR new handle returns ok empty" rRelease3
    , checkErr "readdirplus after release returns badf" .badf rReleasedPlus
    , checkOkEmpty "RELEASEDIR unknown fh returns ok empty" rRelUnknown
    , checkErr "OPENDIR on regular file returns notdir" .notdir rOpenReg
    , checkEq "read-side packing/error controls perform no remote put"
        putBeforePack putAfterPack
    , checkEq "read-side packing/error controls perform no remote delete"
        delBeforePack delAfterPack
    , checkEq "read-side packing/error controls perform no remote move"
        moveBeforePack moveAfterPack
    , checkEq "read-side packing/error controls change no cache file"
        filesBeforePack filesAfterPack
    , checkEq "read-side packing/error controls perform no metadata source call"
        metaBeforePack metaAfterPack
    , checkEq "read-side packing/error controls leave stats unchanged"
        stBeforePack stAfterPack ]
  pure cases

private def wp16Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp16Cases root
  pure { name := "WP16", cases := cases }

-- WP17 -------------------------------------------------------------------------------------

private def wp17Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP17"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let _ ← putEntry svc (dirEntry ["ls"] 0x1ed 1000 1000 true .mode)
  let _ ← putEntry svc (dirEntry ["ls", "meta"] 0x1ed 1000 1000 true .mode)
  let fBytes := ByteArray.mk #[1, 2, 3, 4, 5]
  let srcBytes := ByteArray.mk #[1, 2, 3, 4, 5]
  let dstBytes := ByteArray.mk #[0, 0, 0]
  let _ ← putEntry svc (virtualEntry ["ls", "f"] fBytes 0x1a4 1000 1000 true 1 .mode)
  let _ ← putEntry svc (virtualEntry ["ls", "src"] srcBytes 0x1a4 1000 1000 true 1 .mode)
  let _ ← putEntry svc (virtualEntry ["ls", "dst"] dstBytes 0x1a4 1000 1000 true 1 .mode)
  let _ ← putEntry svc (backingEntry ["ls", "b"] 9 1 0x1a4 1000 1000 .mode)
  let bBytes := ByteArray.mk #[42]
  LeanIn.Task.Async.ofIO (remote.seed scopeA ["ls", "b"] bBytes)
  let lsNode ← lookupNode svc scopeA 1 "ls"
  let fNode ← lookupNode svc scopeA lsNode "f"
  let srcNode ← lookupNode svc scopeA lsNode "src"
  let dstNode ← lookupNode svc scopeA lsNode "dst"
  let metaNode ← lookupNode svc scopeA lsNode "meta"
  let bNode ← lookupNode svc scopeA lsNode "b"
  let fCache := (cachePath? config scopeA ["ls", "f"]).getD ""
  let dstCache := (cachePath? config scopeA ["ls", "dst"]).getD ""
  let srcCache := (cachePath? config scopeA ["ls", "src"]).getD ""
  let bCache := (cachePath? config scopeA ["ls", "b"]).getD ""
  let metadataPath := metadataStoragePath ["ls", "meta"]
  let metaCache := (cachePath? config scopeA metadataPath).getD ""
  let cases0 : List CheckCase := []

  -- Setup handles (read snapshots opened before mutation)
  let rOpenFRead ← sendReq svc (openReq scopeA fNode 0)
  let fReadFh := openFhOf rOpenFRead
  let rOpenFWrite ← sendReq svc (openReq scopeA fNode 1)
  let fWriteFh := openFhOf rOpenFWrite
  let rOpenDstRead ← sendReq svc (openReq scopeA dstNode 0)
  let dstReadFh := openFhOf rOpenDstRead
  let rOpenDstWrite ← sendReq svc (openReq scopeA dstNode 1)
  let dstWriteFh := openFhOf rOpenDstWrite
  let rOpenSrc ← sendReq svc (openReq scopeA srcNode 0)
  let srcFh := openFhOf rOpenSrc
  let putBase ← LeanIn.Task.Async.ofIO remote.putCalls
  let fCacheAbsentBase ← LeanIn.Task.Async.ofIO (pathAbsent fCache)
  let dstCacheAbsentBase ← LeanIn.Task.Async.ofIO (pathAbsent dstCache)
  let srcCacheAbsentBase ← LeanIn.Task.Async.ofIO (pathAbsent srcCache)
  let stBase ← statsOf svc
  let metaBase ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases0 ++
    [ checkBool "read-open f grants snapshot handle"
        (openOutMatches rOpenFRead fReadFh 0) (describeResult rOpenFRead)
    , checkBool "write-open f grants writable handle"
        (openGranted rOpenFWrite) (describeResult rOpenFWrite)
    , checkBool "read-open dst grants snapshot handle"
        (openOutMatches rOpenDstRead dstReadFh 0) (describeResult rOpenDstRead)
    , checkBool "write-open dst grants writable handle"
        (openGranted rOpenDstWrite) (describeResult rOpenDstWrite)
    , checkBool "read-open src grants snapshot handle"
        (openOutMatches rOpenSrc srcFh 0) (describeResult rOpenSrc)
    , checkEq "WP17 setup performs no remote put" ([] : List PutCall) putBase
    , checkBool "WP17 setup leaves f cache absent" fCacheAbsentBase s!"{fCache}"
    , checkBool "WP17 setup leaves dst cache absent" dstCacheAbsentBase s!"{dstCache}"
    , checkBool "WP17 setup leaves src cache absent" srcCacheAbsentBase s!"{srcCache}"
    , checkEq "WP17 setup leaves writeThroughs 0" (0 : Nat) stBase.writeThroughs
    , checkEq "WP17 setup performs no metadata source call" ([] : List MetaCall) metaBase ]

  -- Paired FALLOCATE setup red assertion
  let expectedF := ByteArray.mk #[1, 2, 3, 4, 5, 0, 0]
  let rAlloc ← sendReq svc (fallocateReq scopeA fNode fWriteFh 5 2 0)
  let putAfterAlloc ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsAlloc := List.drop putBase.length putAfterAlloc
  let recFAlloc ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["ls", "f"])
  let fCacheRegularAlloc ← LeanIn.Task.Async.ofIO (isRegularFile fCache)
  let fCacheBytesAlloc ← LeanIn.Task.Async.ofIO (fileHasBytes fCache expectedF)
  let noTmpAlloc ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAlloc ← statsOf svc
  let metaAlloc ← LeanIn.Task.Async.ofIO metaSrc.calls
  let cases := cases ++
    [ checkOkEmpty "FALLOCATE allocate extends f" rAlloc
    , checkEq "FALLOCATE performs one put of extended bytes for f" (1 : Nat)
        (putCount scopeA ["ls", "f"] expectedF newPutsAlloc)
    , checkEq "FALLOCATE performs exactly one new put" (1 : Nat) newPutsAlloc.length
    , checkOptBytesEq "FALLOCATE leaves remote record with extended bytes"
        (some expectedF) recFAlloc
    , checkBool "FALLOCATE writes regular cache file with extended bytes"
        (fCacheRegularAlloc && fCacheBytesAlloc) s!"{fCache}"
    , checkBool "FALLOCATE leaves no temporary cache file" noTmpAlloc s!"{grpRoot}"
    , checkEq "FALLOCATE increments writeThroughs by 1"
        (stBase.writeThroughs + 1) stAlloc.writeThroughs
    , checkEq "FALLOCATE performs no metadata source call" metaBase metaAlloc ]

  -- Paired COPY_FILE_RANGE setup red assertion
  let expectedDst := ByteArray.mk #[0, 2, 3, 4]
  let rCopy ← sendReq svc (copyFileRangeReq scopeA dstNode srcFh 1 dstWriteFh 1 3 0)
  let putAfterCopy ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsCopy := List.drop putAfterAlloc.length putAfterCopy
  let recDstCopy ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["ls", "dst"])
  let dstCacheRegularCopy ← LeanIn.Task.Async.ofIO (isRegularFile dstCache)
  let dstCacheBytesCopy ← LeanIn.Task.Async.ofIO (fileHasBytes dstCache expectedDst)
  let noTmpCopy ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stCopy ← statsOf svc
  let metaCopy ← LeanIn.Task.Async.ofIO metaSrc.calls
  let srcCacheAbsentCopy ← LeanIn.Task.Async.ofIO (pathAbsent srcCache)
  let recSrcCopy ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["ls", "src"])
  let cases := cases ++
    [ checkWriteOut "COPY into dst replies write size 3" 3 rCopy
    , checkEq "COPY performs one put of destination bytes for dst" (1 : Nat)
        (putCount scopeA ["ls", "dst"] expectedDst newPutsCopy)
    , checkEq "COPY performs exactly one new put" (1 : Nat) newPutsCopy.length
    , checkOptBytesEq "COPY leaves destination remote record with expected bytes"
        (some expectedDst) recDstCopy
    , checkBool "COPY destination cache file is regular with expected bytes"
        (dstCacheRegularCopy && dstCacheBytesCopy) s!"{dstCache}"
    , checkBool "COPY leaves no temporary cache file" noTmpCopy s!"{grpRoot}"
    , checkEq "COPY increments writeThroughs by 1"
        (stAlloc.writeThroughs + 1) stCopy.writeThroughs
    , checkEq "COPY records no put for source path" (0 : Nat)
        (putPathCount scopeA ["ls", "src"] newPutsCopy)
    , checkBool "COPY creates no source cache file" srcCacheAbsentCopy s!"{srcCache}"
    , checkOptBytesEq "COPY leaves source remote record absent" none recSrcCopy
    , checkEq "COPY performs no metadata source call" metaAlloc metaCopy ]

  -- Metadata snapshot setup (LOOKUP then OPEN flags 0)
  let metadata1 : Provider.Metadata := { version := 1, entries := [("k", "m")] }
  let rendered1 := Provider.Metadata.renderJson metadata1
  LeanIn.Task.Async.ofIO (metaSrc.putResponse scopeA ["ls", "meta"] metadata1)
  let rMdLookup ← sendReq svc (lookupReq scopeA metaNode ".metadata.json")
  let mdNode := nodeIdOrZero rMdLookup
  let metaCallsLookup ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stLookup ← statsOf svc
  let metaCacheRegular1 ← LeanIn.Task.Async.ofIO (isRegularFile metaCache)
  let metaCacheBytes1 ← LeanIn.Task.Async.ofIO (fileHasBytes metaCache rendered1)
  let rMdOpen ← sendReq svc (openReq scopeA mdNode 0)
  let mdFh := openFhOf rMdOpen
  let metaCallsOpen ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stOpen ← statsOf svc
  let metaCacheBytes2 ← LeanIn.Task.Async.ofIO (fileHasBytes metaCache rendered1)
  let cases := cases ++
    [ checkBool "metadata LOOKUP binds nonzero node"
        (mdNode != 0) (describeResult rMdLookup)
    , checkEq "metadata LOOKUP calls source once"
        ([metaCallOf scopeA ["ls", "meta"]] : List MetaCall) metaCallsLookup
    , checkEq "metadata LOOKUP sets metadataLoads 1"
        (1 : Nat) stLookup.metadataLoads
    , checkEq "metadata LOOKUP sets metadataPersists 1"
        (1 : Nat) stLookup.metadataPersists
    , checkBool "metadata LOOKUP writes regular cache rendered1"
        (metaCacheRegular1 && metaCacheBytes1) s!"{metaCache}"
    , checkBool "metadata OPEN grants snapshot handle backingId 0"
        (openOutMatches rMdOpen mdFh 0) (describeResult rMdOpen)
    , checkEq "metadata OPEN reloads source twice total"
        ([metaCallOf scopeA ["ls", "meta"], metaCallOf scopeA ["ls", "meta"]] : List MetaCall)
        metaCallsOpen
    , checkEq "metadata OPEN sets metadataLoads 2" (2 : Nat) stOpen.metadataLoads
    , checkEq "metadata OPEN keeps metadataPersists 1" (1 : Nat) stOpen.metadataPersists
    , checkBool "metadata OPEN keeps rendered1 cache bytes"
        metaCacheBytes2 s!"{metaCache}" ]

  -- Backing passthrough setup
  let rOpenB ← sendReq svc (openReq scopeA bNode 0)
  let bFh := openFhOf rOpenB
  let bCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile bCache)
  let bCacheBytes ← LeanIn.Task.Async.ofIO (fileHasBytes bCache bBytes)
  let cases := cases ++
    [ checkBool "backing read-open returns passthrough handle backingId 9"
        (match openOut? rOpenB with
         | some o => o.fh != 0 && o.backingId == 9 && o.openFlags == 0
         | none => false) (describeResult rOpenB)
    , checkBool "backing read-open persists cache bytes"
        (bCacheRegular && bCacheBytes) s!"{bCache}" ]

  -- LSEEK battery: live, pinned, metadata, passthrough, validation
  let minusOne : UInt64 := UInt64.ofNat ((2 : Nat) ^ 64 - 1)
  let minusTwo : UInt64 := UInt64.ofNat ((2 : Nat) ^ 64 - 2)
  let minusEight : UInt64 := UInt64.ofNat ((2 : Nat) ^ 64 - 8)
  let int64MaxU64 : UInt64 := UInt64.ofNat ((2 : Nat) ^ 63 - 1)
  let renderedSize : UInt64 := UInt64.ofNat rendered1.size
  let putBeforeLseek ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeLseek ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeLseek ← LeanIn.Task.Async.ofIO remote.moveCalls
  let fetchBeforeLseek ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let filesBeforeLseek ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeLseek ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeLseek ← statsOf svc
  let metaCacheBeforeLseek ← LeanIn.Task.Async.ofIO (readFileBytes? metaCache)
  let fCacheBeforeLseek ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let dstCacheBeforeLseek ← LeanIn.Task.Async.ofIO (readFileBytes? dstCache)
  let bCacheBeforeLseek ← LeanIn.Task.Async.ofIO (readFileBytes? bCache)
  let rSet0 ← sendReq svc (lseekReq scopeA fNode fWriteFh 0 0)
  let rCur3 ← sendReq svc (lseekReq scopeA fNode fWriteFh 3 1)
  let rEnd0 ← sendReq svc (lseekReq scopeA fNode fWriteFh 0 2)
  let rEndPlus2 ← sendReq svc (lseekReq scopeA fNode fWriteFh 2 2)
  let rEndMinus2 ← sendReq svc (lseekReq scopeA fNode fWriteFh minusTwo 2)
  let rEndNeg ← sendReq svc (lseekReq scopeA fNode fWriteFh minusEight 2)
  let rEndOverflow ← sendReq svc (lseekReq scopeA fNode fWriteFh int64MaxU64 2)
  let rData4 ← sendReq svc (lseekReq scopeA fNode fWriteFh 4 3)
  let rDataAt ← sendReq svc (lseekReq scopeA fNode fWriteFh 7 3)
  let rDataPast ← sendReq svc (lseekReq scopeA fNode fWriteFh 8 3)
  let rHole0 ← sendReq svc (lseekReq scopeA fNode fWriteFh 0 4)
  let rHole7 ← sendReq svc (lseekReq scopeA fNode fWriteFh 7 4)
  let rHolePast ← sendReq svc (lseekReq scopeA fNode fWriteFh 8 4)
  let rBadWhence ← sendReq svc (lseekReq scopeA fNode fWriteFh 0 5)
  let rNegSet ← sendReq svc (lseekReq scopeA fNode fWriteFh minusOne 0)
  let rNegCur ← sendReq svc (lseekReq scopeA fNode fWriteFh minusOne 1)
  let rNegData ← sendReq svc (lseekReq scopeA fNode fWriteFh minusOne 3)
  let rNegHole ← sendReq svc (lseekReq scopeA fNode fWriteFh minusOne 4)
  let rUnknownFh ← sendReq svc (lseekReq scopeA fNode 999999 0 0)
  let rPinnedF ← sendReq svc (lseekReq scopeA fNode fReadFh 0 2)
  let rPinnedDst ← sendReq svc (lseekReq scopeA dstNode dstReadFh 0 2)
  let rLiveDst ← sendReq svc (lseekReq scopeA dstNode dstWriteFh 0 2)
  let rMdEnd ← sendReq svc (lseekReq scopeA mdNode mdFh 0 2)
  let rMdHole ← sendReq svc (lseekReq scopeA mdNode mdFh 0 4)
  let rMdDataAt ← sendReq svc (lseekReq scopeA mdNode mdFh renderedSize 3)
  let rMdDataPast ← sendReq svc (lseekReq scopeA mdNode mdFh (renderedSize + 1) 3)
  let rMdSet4 ← sendReq svc (lseekReq scopeA mdNode mdFh 4 0)
  let rMdCur3 ← sendReq svc (lseekReq scopeA mdNode mdFh 3 1)
  let rBacking ← sendReq svc (lseekReq scopeA bNode bFh 0 2)
  let putAfterLseek ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterLseek ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterLseek ← LeanIn.Task.Async.ofIO remote.moveCalls
  let fetchAfterLseek ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let filesAfterLseek ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterLseek ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterLseek ← statsOf svc
  let metaCacheAfterLseek ← LeanIn.Task.Async.ofIO (readFileBytes? metaCache)
  let fCacheAfterLseek ← LeanIn.Task.Async.ofIO (readFileBytes? fCache)
  let dstCacheAfterLseek ← LeanIn.Task.Async.ofIO (readFileBytes? dstCache)
  let bCacheAfterLseek ← LeanIn.Task.Async.ofIO (readFileBytes? bCache)
  let cases := cases ++
    [ checkLseekOffset "SEEK_SET 0 returns 0" 0 rSet0
    , checkLseekOffset "SEEK_CUR 3 returns 3" 3 rCur3
    , checkLseekOffset "SEEK_END 0 returns live size 7" 7 rEnd0
    , checkLseekOffset "SEEK_END +2 returns 9" 9 rEndPlus2
    , checkLseekOffset "SEEK_END -2 returns 5" 5 rEndMinus2
    , checkErr "SEEK_END resulting negative returns inval" .inval rEndNeg
    , checkErr "SEEK_END overflow returns overflow" .overflow rEndOverflow
    , checkLseekOffset "SEEK_DATA before size returns offset" 4 rData4
    , checkErr "SEEK_DATA at size returns nodata" .nodata rDataAt
    , checkErr "SEEK_DATA past size returns nodata" .nodata rDataPast
    , checkLseekOffset "SEEK_HOLE 0 returns size" 7 rHole0
    , checkLseekOffset "SEEK_HOLE 7 returns size" 7 rHole7
    , checkErr "SEEK_HOLE past size returns nodata" .nodata rHolePast
    , checkErr "invalid whence returns inval" .inval rBadWhence
    , checkErr "negative SEEK_SET returns inval" .inval rNegSet
    , checkErr "negative SEEK_CUR returns inval" .inval rNegCur
    , checkErr "negative SEEK_DATA returns inval" .inval rNegData
    , checkErr "negative SEEK_HOLE returns inval" .inval rNegHole
    , checkErr "LSEEK unknown fh returns badf" .badf rUnknownFh
    , checkLseekOffset "pinned f read handle uses old size 5" 5 rPinnedF
    , checkLseekOffset "pinned dst read handle uses old size 3" 3 rPinnedDst
    , checkLseekOffset "live dst writable handle uses size 4" 4 rLiveDst
    , checkLseekOffset "metadata snapshot SEEK_END 0 returns rendered size"
        renderedSize rMdEnd
    , checkLseekOffset "metadata snapshot SEEK_HOLE 0 returns rendered size"
        renderedSize rMdHole
    , checkErr "metadata snapshot SEEK_DATA at EOF returns nodata" .nodata rMdDataAt
    , checkErr "metadata snapshot SEEK_DATA past EOF returns nodata" .nodata rMdDataPast
    , checkLseekOffset "metadata snapshot SEEK_SET 4 returns 4" 4 rMdSet4
    , checkLseekOffset "metadata snapshot SEEK_CUR 3 returns 3" 3 rMdCur3
    , checkErr "backing passthrough LSEEK returns nosys" .nosys rBacking
    , checkEq "LSEEK battery performs no remote put" putBeforeLseek putAfterLseek
    , checkEq "LSEEK battery performs no remote delete" delBeforeLseek delAfterLseek
    , checkEq "LSEEK battery performs no remote move" moveBeforeLseek moveAfterLseek
    , checkEq "LSEEK battery performs no remote fetch" fetchBeforeLseek fetchAfterLseek
    , checkEq "LSEEK battery changes no cache file" filesBeforeLseek filesAfterLseek
    , checkEq "LSEEK battery performs no metadata source call"
        metaBeforeLseek metaAfterLseek
    , checkEq "LSEEK battery leaves stats unchanged" stBeforeLseek stAfterLseek
    , checkOptBytesEq "LSEEK battery leaves metadata cache bytes unchanged"
        metaCacheBeforeLseek metaCacheAfterLseek
    , checkOptBytesEq "LSEEK battery leaves f cache bytes unchanged"
        fCacheBeforeLseek fCacheAfterLseek
    , checkOptBytesEq "LSEEK battery leaves dst cache bytes unchanged"
        dstCacheBeforeLseek dstCacheAfterLseek
    , checkOptBytesEq "LSEEK battery leaves b cache bytes unchanged"
        bCacheBeforeLseek bCacheAfterLseek ]
  pure cases

private def wp17Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp17Cases root
  pure { name := "WP17", cases := cases }

-- WP18 -------------------------------------------------------------------------------------

private def wp18Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP18"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2
  let _ ← putEntry svc (dirEntry ["st"] 0x1ed 1000 1000 true .mode)
  let _ ← putEntry svc (dirEntry ["st", "meta"] 0x1ed 1000 1000 true .mode)
  let fBytes := ByteArray.mk #[1, 2, 3, 4, 5]
  let srcBytes := ByteArray.mk #[1, 2, 3, 4, 5]
  let dstBytes := ByteArray.mk #[0, 0, 0]
  let regBytes := ByteArray.mk #[10, 20, 30, 40, 50]
  let _ ← putEntry svc (virtualEntry ["st", "f"] fBytes 0x1a4 1000 1000 true 1 .mode)
  let _ ← putEntry svc (virtualEntry ["st", "src"] srcBytes 0x1a4 1000 1000 true 1 .mode)
  let _ ← putEntry svc (virtualEntry ["st", "dst"] dstBytes 0x1a4 1000 1000 true 1 .mode)
  let _ ← putEntry svc (virtualEntry ["st", "reg"] regBytes 0x1a4 1000 1000 true 1 .mode)
  let stNode ← lookupNode svc scopeA 1 "st"
  let metaNode ← lookupNode svc scopeA stNode "meta"
  let fNode ← lookupNode svc scopeA stNode "f"
  let srcNode ← lookupNode svc scopeA stNode "src"
  let dstNode ← lookupNode svc scopeA stNode "dst"
  let regNode ← lookupNode svc scopeA stNode "reg"
  let rLinkPeer ← sendReq svc (linkReq scopeA stNode "peer" regNode)
  let peerNode := nodeIdOrZero rLinkPeer
  let rSym ← sendReq svc (symlinkReq scopeA stNode "ln" "t")
  let symNode := nodeIdOrZero rSym
  let rOpenF ← sendReq svc (openReq scopeA fNode 1)
  let fFh := openFhOf rOpenF
  let rFalloc ← sendReq svc (fallocateReq scopeA fNode fFh 5 2 0)
  let rOpenSrc ← sendReq svc (openReq scopeA srcNode 0)
  let srcFh := openFhOf rOpenSrc
  let rOpenDst ← sendReq svc (openReq scopeA dstNode 1)
  let dstFh := openFhOf rOpenDst
  let rCopy ← sendReq svc (copyFileRangeReq scopeA dstNode srcFh 1 dstFh 1 3 0)
  let metadata1 : Provider.Metadata := { version := 1, entries := [("a", "1")] }
  let metadata2 : Provider.Metadata := { version := 2, entries := [("b", "2"), ("c", "3")] }
  let rendered1 := Provider.Metadata.renderJson metadata1
  let rendered2 := Provider.Metadata.renderJson metadata2
  LeanIn.Task.Async.ofIO (metaSrc.putResponse scopeA ["st", "meta"] metadata1)
  let metadataPath := metadataStoragePath ["st", "meta"]
  let metaCache := (cachePath? config scopeA metadataPath).getD ""
  let cases0 : List CheckCase := []

  let cases := cases0 ++
    [ checkBool "LINK peer shares reg nodeid"
        (peerNode != 0 && peerNode == regNode) (describeResult rLinkPeer)
    , checkBool "SYMLINK ln binds nonzero node"
        (symNode != 0) (describeResult rSym)
    , checkOkEmpty "setup FALLOCATE extends f" rFalloc
    , checkWriteOut "setup COPY fills dst" 3 rCopy ]

  -- Metadata LOOKUP binds node and persists rendered1
  let rMdLookup ← sendReq svc (lookupReq scopeA metaNode ".metadata.json")
  let mdNode := nodeIdOrZero rMdLookup
  let metaCallsLookup ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stLookup ← statsOf svc
  let mdCacheRegular1 ← LeanIn.Task.Async.ofIO (isRegularFile metaCache)
  let mdCacheBytes1 ← LeanIn.Task.Async.ofIO (fileHasBytes metaCache rendered1)
  let cases := cases ++
    [ checkBool "metadata LOOKUP binds nonzero node"
        (mdNode != 0) (describeResult rMdLookup)
    , checkEq "metadata LOOKUP calls source once"
        ([metaCallOf scopeA ["st", "meta"]] : List MetaCall) metaCallsLookup
    , checkEq "metadata LOOKUP sets metadataLoads 1"
        (1 : Nat) stLookup.metadataLoads
    , checkEq "metadata LOOKUP sets metadataPersists 1"
        (1 : Nat) stLookup.metadataPersists
    , checkBool "metadata LOOKUP writes rendered1 regular cache file"
        (mdCacheRegular1 && mdCacheBytes1) s!"{metaCache}"
    , checkEq "metadata LOOKUP entry size rendered1"
        (some (UInt64.ofNat rendered1.size))
        ((entryOut? rMdLookup).map (fun e => e.attr.size))
    , checkEq "metadata LOOKUP entry mode 0x8124"
        (some (0x8124 : UInt32))
        ((entryOut? rMdLookup).map (fun e => e.attr.mode)) ]

  -- Composition red: STATX on metadata node reloads source and persists rendered2
  LeanIn.Task.Async.ofIO (metaSrc.putResponse scopeA ["st", "meta"] metadata2)
  let _ ← putMetadataCall svc scopeA ["st", "meta"] metadata2
  let cacheGone ← LeanIn.Task.Async.ofIO (pathAbsent metaCache)
  let putBeforeStx ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeStx ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeStx ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeStx ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaCallsBeforeStx ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeStx ← statsOf svc
  let rStx ← sendReq svc (statxReq scopeA mdNode 0 0)
  let putAfterStx ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterStx ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterStx ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterStx ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaCallsAfterStx ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterStx ← statsOf svc
  let mdCacheRegular2 ← LeanIn.Task.Async.ofIO (isRegularFile metaCache)
  let mdCacheBytes2 ← LeanIn.Task.Async.ofIO (fileHasBytes metaCache rendered2)
  let noTmpStx ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let otherFilesAfter := filesAfterStx.filter (fun s => s != metaCache.toString)
  let cases := cases ++
    [ checkBool "putMetadata removes metadata cache file" cacheGone s!"{metaCache}"
    , checkBool "STATX metadata replies ok statx"
        (statxOut? rStx).isSome (describeResult rStx)
    , checkBool "STATX metadata reports metadata2 attrs"
        (statxFieldsOk rStx (UInt64.ofNat rendered2.size) 0x8124 1 1000 1000 metadata2.version)
        s!"{describeResult rStx}"
    , checkEq "STATX metadata inode matches metadata nodeid"
        (some mdNode) (statxIno? rStx)
    , checkEq "STATX metadata reloads source once more"
        (metaCallsBeforeStx ++ [metaCallOf scopeA ["st", "meta"]]) metaCallsAfterStx
    , checkEq "STATX metadata increments metadataLoads"
        (stBeforeStx.metadataLoads + 1) stAfterStx.metadataLoads
    , checkEq "STATX metadata increments metadataPersists"
        (stBeforeStx.metadataPersists + 1) stAfterStx.metadataPersists
    , checkBool "STATX metadata rewrites regular cache file with rendered2"
        (mdCacheRegular2 && mdCacheBytes2) s!"{metaCache}"
    , checkBool "STATX metadata leaves no temporary cache file" noTmpStx s!"{grpRoot}"
    , checkEq "STATX metadata performs no remote put" putBeforeStx putAfterStx
    , checkEq "STATX metadata performs no remote delete" delBeforeStx delAfterStx
    , checkEq "STATX metadata performs no remote move" moveBeforeStx moveAfterStx
    , checkEq "STATX metadata changes no other cache file"
        filesBeforeStx otherFilesAfter ]

  -- Composition red: policy deny precheck on metadata target
  let _ ← putPolicyCall svc metadataPath (.deny .perm)
  let putBeforeDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeDeny ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeDeny ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeDeny ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeDeny ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeDeny ← statsOf svc
  let rDenyStx ← sendReq svc (statxReq scopeA mdNode 0 0)
  let putAfterDeny ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterDeny ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterDeny ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterDeny ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterDeny ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterDeny ← statsOf svc
  let mdCacheAbsentDeny ← LeanIn.Task.Async.ofIO (pathAbsent metaCache)
  let _ ← putPolicyCall svc metadataPath .mode
  let cases := cases ++
    [ checkErr "STATX under deny policy returns perm" .perm rDenyStx
    , checkEq "STATX under deny policy increments permissionRefusals"
        (stBeforeDeny.permissionRefusals + 1) stAfterDeny.permissionRefusals
    , checkEq "STATX under deny policy changes only permissionRefusals"
        { stBeforeDeny with
            permissionRefusals := stBeforeDeny.permissionRefusals + 1 }
        stAfterDeny
    , checkEq "STATX under deny policy performs no metadata source call"
        metaBeforeDeny metaAfterDeny
    , checkBool "STATX under deny policy writes no metadata cache file"
        mdCacheAbsentDeny s!"{metaCache}"
    , checkEq "STATX under deny policy performs no remote put" putBeforeDeny putAfterDeny
    , checkEq "STATX under deny policy performs no remote delete" delBeforeDeny delAfterDeny
    , checkEq "STATX under deny policy performs no remote move" moveBeforeDeny moveAfterDeny
    , checkEq "STATX under deny policy changes no cache file" filesBeforeDeny filesAfterDeny ]

  -- Unbound metadata target control
  let putBeforeUnbound ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeUnbound ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeUnbound ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeUnbound ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeUnbound ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeUnbound ← statsOf svc
  let rUnbound ← sendReq svc (statxReq scopeA 424242 0 0)
  let putAfterUnbound ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterUnbound ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterUnbound ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterUnbound ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterUnbound ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterUnbound ← statsOf svc
  let cases := cases ++
    [ checkErr "STATX unbound nodeid returns noent" .noent rUnbound
    , checkEq "STATX unbound performs no metadata source call"
        metaBeforeUnbound metaAfterUnbound
    , checkEq "STATX unbound performs no remote put" putBeforeUnbound putAfterUnbound
    , checkEq "STATX unbound performs no remote delete" delBeforeUnbound delAfterUnbound
    , checkEq "STATX unbound performs no remote move" moveBeforeUnbound moveAfterUnbound
    , checkEq "STATX unbound changes no cache file" filesBeforeUnbound filesAfterUnbound
    , checkEq "STATX unbound leaves stats unchanged" stBeforeUnbound stAfterUnbound ]

  -- Extended node attribute composition
  let putBeforeAttrs ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeAttrs ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeAttrs ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeAttrs ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeAttrs ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeAttrs ← statsOf svc
  let rStxF ← sendReq svc (statxReq scopeA fNode 0 0)
  let rStxDst ← sendReq svc (statxReq scopeA dstNode 0 0)
  let rStxReg ← sendReq svc (statxReq scopeA regNode 0 0)
  let rStxPeer ← sendReq svc (statxReq scopeA peerNode 0 0)
  let rStxSym ← sendReq svc (statxReq scopeA symNode 0 0)
  let putAfterAttrs ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterAttrs ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterAttrs ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterAttrs ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterAttrs ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterAttrs ← statsOf svc
  let cases := cases ++
    [ checkBool "STATX f reports live size 7"
        (statxCoreOk rStxF 7 0x81a4 1 1000 1000) s!"{describeResult rStxF}"
    , checkEq "STATX f inode matches f nodeid" (some fNode) (statxIno? rStxF)
    , checkBool "STATX dst reports live size 4"
        (statxCoreOk rStxDst 4 0x81a4 1 1000 1000) s!"{describeResult rStxDst}"
    , checkEq "STATX dst inode matches dst nodeid" (some dstNode) (statxIno? rStxDst)
    , checkBool "STATX reg reports hard-link nlink 2"
        (statxCoreOk rStxReg 5 0x81a4 2 1000 1000) s!"{describeResult rStxReg}"
    , checkEq "STATX reg inode matches shared nodeid"
        (some regNode) (statxIno? rStxReg)
    , checkBool "STATX peer reports hard-link nlink 2"
        (statxCoreOk rStxPeer 5 0x81a4 2 1000 1000) s!"{describeResult rStxPeer}"
    , checkEq "STATX peer inode matches shared reg nodeid"
        (some regNode) (statxIno? rStxPeer)
    , checkBool "STATX ln reports symlink mode 0xA1FF and target size 1"
        (statxCoreOk rStxSym 1 0xA1FF 1 1000 1000) s!"{describeResult rStxSym}"
    , checkEq "STATX ln inode matches symlink nodeid"
        (some symNode) (statxIno? rStxSym)
    , checkEq "STATX attribute batch performs no metadata source call"
        metaBeforeAttrs metaAfterAttrs
    , checkEq "STATX attribute batch performs no remote put"
        putBeforeAttrs putAfterAttrs
    , checkEq "STATX attribute batch performs no remote delete"
        delBeforeAttrs delAfterAttrs
    , checkEq "STATX attribute batch performs no remote move"
        moveBeforeAttrs moveAfterAttrs
    , checkEq "STATX attribute batch changes no cache file"
        filesBeforeAttrs filesAfterAttrs
    , checkEq "STATX attribute batch leaves stats unchanged"
        stBeforeAttrs stAfterAttrs ]

  -- Validation and handle identity controls
  let putBeforeValid ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeValid ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeValid ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeValid ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeValid ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeValid ← statsOf svc
  let rBadFlags ← sendReq svc (statxReq scopeA regNode 2 0)
  let rBadFh ← sendReq svc (statxReq scopeA regNode 1 999999)
  let rMismatchFh ← sendReq svc (statxReq scopeA regNode 1 fFh)
  let rMatch0 ← sendReq svc (statxReq scopeA fNode 0 0)
  let rMatch1 ← sendReq svc (statxReq scopeA fNode 1 fFh)
  let rUnknownNode ← sendReq svc (statxReq scopeA 987654 0 0)
  let putAfterValid ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterValid ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterValid ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterValid ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterValid ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterValid ← statsOf svc
  let cases := cases ++
    [ checkErr "STATX invalid getattrFlags returns inval" .inval rBadFlags
    , checkErr "STATX unknown fh returns badf" .badf rBadFh
    , checkErr "STATX fh for different node returns inval" .inval rMismatchFh
    , checkBool "STATX flags 0 on f replies ok statx"
        (statxOut? rMatch0).isSome (describeResult rMatch0)
    , checkEq "STATX matching fh returns same statx as flags 0"
        (statxOut? rMatch0) (statxOut? rMatch1)
    , checkErr "STATX unknown nodeid returns noent" .noent rUnknownNode
    , checkEq "STATX validation controls perform no metadata source call"
        metaBeforeValid metaAfterValid
    , checkEq "STATX validation controls perform no remote put"
        putBeforeValid putAfterValid
    , checkEq "STATX validation controls perform no remote delete"
        delBeforeValid delAfterValid
    , checkEq "STATX validation controls perform no remote move"
        moveBeforeValid moveAfterValid
    , checkEq "STATX validation controls change no cache file"
        filesBeforeValid filesAfterValid
    , checkEq "STATX validation controls leave stats unchanged"
        stBeforeValid stAfterValid ]
  pure cases

private def wp18Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp18Cases root
  pure { name := "WP18", cases := cases }

-- WP19 -------------------------------------------------------------------------------------

private def wp19SymlinkReq (scope : UserScope) (parent : UInt64) (name target : String) :
    Request :=
  req scope parent (.symlink (utf8Bytes name) (utf8Bytes target))

private def wp19ReadlinkReq (scope : UserScope) (nodeid : UInt64) : Request :=
  req scope nodeid .readlink

private def wp19LinkReq (scope : UserScope) (parent : UInt64) (name : String)
    (oldnodeid : UInt64) : Request :=
  req scope parent (.link { oldnodeid := oldnodeid } (utf8Bytes name))

private def wp19MknodReq (scope : UserScope) (parent : UInt64) (name : String)
    (mode : UInt32) (umask : UInt32 := 0) : Request :=
  req scope parent
    (.mknod { mode := mode, rdev := 0, umask := umask, padding := 0 } (utf8Bytes name))

private def wp19SetxattrReq (scope : UserScope) (nodeid : UInt64) (name : String)
    (value : ByteArray) (flags : UInt32 := 0) (setxattrFlags : UInt32 := 0) : Request :=
  req scope nodeid
    (.setxattr
      { size := UInt32.ofNat value.size, flags := flags,
        setxattrFlags := setxattrFlags, padding := 0 }
      (utf8Bytes name) value)

private def wp19RemovexattrReq (scope : UserScope) (nodeid : UInt64) (name : String) :
    Request :=
  req scope nodeid (.removexattr (utf8Bytes name))

private def wp19GetxattrReq (scope : UserScope) (nodeid : UInt64) (size : UInt32)
    (name : String) : Request :=
  req scope nodeid (.getxattr { size := size, padding := 0 } (utf8Bytes name))

private def wp19ListxattrReq (scope : UserScope) (nodeid : UInt64) (size : UInt32) : Request :=
  req scope nodeid (.listxattr { size := size, padding := 0 })

private def wp19FallocateReq (scope : UserScope) (nodeid fh : UInt64)
    (offset length : UInt64) (mode : UInt32) : Request :=
  req scope nodeid
    (.fallocate { fh := fh, offset := offset, length := length, mode := mode, padding := 0 })

private def wp19CopyFileRangeReq (scope : UserScope) (nodeidOut : UInt64)
    (fhIn : UInt64) (offIn : UInt64) (fhOut : UInt64) (offOut len flags : UInt64) : Request :=
  req scope nodeidOut
    (.copyFileRange
      { fhIn := fhIn, offIn := offIn, nodeidOut := nodeidOut, fhOut := fhOut,
        offOut := offOut, len := len, flags := flags })

private def wp19FsyncdirReq (scope : UserScope) (nodeid fh : UInt64) (flags : UInt32) :
    Request :=
  req scope nodeid (.fsyncdir { fh := fh, fsyncFlags := flags, padding := 0 })

private def wp19ReaddirplusReq (scope : UserScope) (nodeid fh : UInt64) (offset : UInt64)
    (size : UInt32) : Request :=
  req scope nodeid
    (.readdirplus { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0,
                    flags := 0, padding := 0 })

private def wp19LseekReq (scope : UserScope) (nodeid fh : UInt64) (offset : UInt64)
    (whence : UInt32) : Request :=
  req scope nodeid
    (.lseek { fh := fh, offset := offset, whence := whence, padding := 0 })

private def wp19StatxReq (scope : UserScope) (nodeid : UInt64)
    (getattrFlags : UInt32 := 0) (fh : UInt64 := 0) : Request :=
  req scope nodeid
    (.statx { getattrFlags := getattrFlags, reserved := 0, fh := fh, sxFlags := 0, sxMask := 0 })

private def wp19OpenOk (res : Except Fuse.Errno Fuse.Reply) (backingId : Int32) : Bool :=
  match openOut? res with
  | some o => o.fh != 0 && o.openFlags == 0 && o.backingId == backingId
  | none => false

private def wp19OpenFh (res : Except Fuse.Errno Fuse.Reply) : UInt64 :=
  match openOut? res with
  | some o => o.fh
  | none => 0

private def wp19XattrSizeOut? : Except Fuse.Errno Fuse.Reply → Option GetxattrOut
  | .ok (.xattrSize out) => some out
  | _ => none

private def wp19CheckXattrSize (label : String) (expected : UInt32)
    (res : Except Fuse.Errno Fuse.Reply) : CheckCase :=
  match wp19XattrSizeOut? res with
  | some out =>
    checkBool label (out.size == expected && out.padding == 0) (describeResult res)
  | none => failCase label s!"expected xattrSize {expected}, observed {describeResult res}"

private def wp19PutCount (scope : UserScope) (path : Provider.Path) (data : ByteArray)
    (calls : List PutCall) : Nat :=
  (calls.filter (fun c => c.scope == scope && c.path == path && c.data == data)).length

private def wp19PutPathCount (scope : UserScope) (path : Provider.Path)
    (calls : List PutCall) : Nat :=
  (calls.filter (fun c => c.scope == scope && c.path == path)).length

private def wp19Cases (root : System.FilePath) : LeanIn.Task.Async (List CheckCase) := do
  let grpRoot := root / "WP19"
  LeanIn.Task.Async.ofIO (ensureDir grpRoot)
  let remote ← LeanIn.Task.Async.ofIO newFakeRemote
  let metaSrc ← LeanIn.Task.Async.ofIO newFakeMetadata
  let config : Config := { cacheRoot := grpRoot, blockingWorkers := 2 }
  let svc ← newService grpRoot remote metaSrc 2

  let bytesProm := ByteArray.mk #[1, 2, 3, 4]
  let bytesWritten := ByteArray.mk #[9, 9, 9, 9]
  let bytesIso := ByteArray.mk #[1, 2, 3, 4]
  let bytesSrc := ByteArray.mk #[5, 6, 7]
  let vBytes := utf8Bytes "v"
  let gvBytes := utf8Bytes "gv"
  let kvBytes := utf8Bytes "kv"
  let extraBytes := utf8Bytes "x"
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let meta1 : Provider.Metadata := { version := 1, entries := [("k", "m")] }
  let rendered1 := Provider.Metadata.renderJson meta1

  -- Setup entries and fake source state
  let _ ← putEntry svc (dirEntry ["prom"] 0x1ed 1000 1000 true .mode)
  let bfileBase := backingEntry ["prom", "bfile"] 7 4 0x1a4 1000 1000 .mode
  let bfileEntry : Provider.Entry :=
    { bfileBase with xattrs := [(utf8Bytes "user.k", vBytes)], linkGroup := some 77 }
  let _ ← putEntry svc bfileEntry
  let peerBase := backingEntry ["prom", "peer"] 8 4 0x1a4 1000 1000 .mode
  let peerEntry : Provider.Entry := { peerBase with linkGroup := some 77 }
  let _ ← putEntry svc peerEntry
  let _ ← LeanIn.Task.Async.ofIO (remote.seed scopeA ["prom", "bfile"] bytesProm)
  let _ ← LeanIn.Task.Async.ofIO (remote.seed scopeA ["prom", "peer"] bytesProm)
  let _ ← putEntry svc (backingEntry ["prom", "bdeny"] 9 4 0x1a4 1000 1000 .mode)
  let _ ← LeanIn.Task.Async.ofIO (remote.seed scopeA ["prom", "bdeny"] bytesProm)
  let _ ← putEntry svc (backingEntry ["prom", "bmode"] 10 4 0x1a4 1000 1000 .mode)
  let _ ← LeanIn.Task.Async.ofIO (remote.seed scopeA ["prom", "bmode"] bytesProm)
  let _ ← putEntry svc (dirEntry ["iso"] 0x1ed 1000 1000 true .mode)
  let _ ← putEntry svc (virtualEntry ["iso", "f"] bytesIso 0x1a4 1000 1000 true 1 .mode)
  let _ ← putEntry svc (virtualEntry ["iso", "src"] bytesSrc 0x1a4 1000 1000 true 1 .mode)
  let _ ← putEntry svc (dirEntry ["iso", "meta"] 0x1ed 1000 1000 true .mode)
  let _ ← putEntry svc (dirEntry ["deny"] 0x1ed 1000 1000 true .mode)
  let _ ← putEntry svc (dirEntry ["priv"] 0x1c0 1000 1000 true .mode)
  let _ ← LeanIn.Task.Async.ofIO (metaSrc.putResponse scopeA ["iso", "meta"] meta1)

  let promNode ← lookupNode svc scopeA 1 "prom"
  let bfileNode ← lookupNode svc scopeA promNode "bfile"
  let bdenyNode ← lookupNode svc scopeA promNode "bdeny"
  let bmodeNode ← lookupNode svc scopeA promNode "bmode"
  let isoNode ← lookupNode svc scopeA 1 "iso"
  let fNode ← lookupNode svc scopeA isoNode "f"
  let srcNode ← lookupNode svc scopeA isoNode "src"
  let metaDirNode ← lookupNode svc scopeA isoNode "meta"
  let denyNode ← lookupNode svc scopeA 1 "deny"
  let privNode ← lookupNode svc scopeA 1 "priv"
  let bfileCache := (cachePath? config scopeA ["prom", "bfile"]).getD ""
  let peerCache := (cachePath? config scopeA ["prom", "peer"]).getD ""
  let bdenyCache := (cachePath? config scopeA ["prom", "bdeny"]).getD ""
  let bmodeCache := (cachePath? config scopeA ["prom", "bmode"]).getD ""
  let metaStorage := metadataStoragePath ["iso", "meta"]
  let metaCache := (cachePath? config scopeA metaStorage).getD ""

  let cases0 : List CheckCase :=
    [ checkBool "WP19 setup binds prom and bfile nodes"
        (promNode != 0 && bfileNode != 0)
        s!"{promNode} {bfileNode}"
    , checkBool "WP19 setup binds iso, f, src, meta, deny, and priv nodes"
        (isoNode != 0 && fNode != 0 && srcNode != 0 && metaDirNode != 0 &&
          denyNode != 0 && privNode != 0)
        s!"{isoNode} {fNode} {srcNode} {metaDirNode} {denyNode} {privNode}" ]

  -- Case 1: write-intent promotion preserves xattrs and link group
  let fetchBeforeProm ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putBeforeProm ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaBeforeProm ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeProm ← statsOf svc
  let rPromOpen ← sendReq svc (openReq scopeA bfileNode 1)
  let bfileFh := wp19OpenFh rPromOpen
  let fetchAfterProm ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putAfterProm ← LeanIn.Task.Async.ofIO remote.putCalls
  let metaAfterProm ← LeanIn.Task.Async.ofIO metaSrc.calls
  let bfileCacheRegular ← LeanIn.Task.Async.ofIO (isRegularFile bfileCache)
  let bfileCacheProm ← LeanIn.Task.Async.ofIO (fileHasBytes bfileCache bytesProm)
  let noTmpProm ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stProm ← statsOf svc

  let rPeerLookup ← sendReq svc (lookupReq scopeA promNode "peer")
  let peerNode := nodeIdOrZero rPeerLookup

  let fetchBeforeXattr ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putBeforeXattr ← LeanIn.Task.Async.ofIO remote.putCalls
  let filesBeforeXattr ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeXattr ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeXattr ← statsOf svc
  let rGetK ← sendReq svc (wp19GetxattrReq scopeA bfileNode 8 "user.k")
  let rSetG ← sendReq svc (wp19SetxattrReq scopeA bfileNode "user.g" gvBytes 0 0)
  let rGetPeerG ← sendReq svc (wp19GetxattrReq scopeA peerNode 8 "user.g")
  let fetchAfterXattr ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putAfterXattr ← LeanIn.Task.Async.ofIO remote.putCalls
  let filesAfterXattr ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterXattr ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterXattr ← statsOf svc

  let putBeforeWrite ← LeanIn.Task.Async.ofIO remote.putCalls
  let stBeforeWrite ← statsOf svc
  let rWrite ← sendReq svc (writeReq scopeA bfileNode bfileFh 0 bytesWritten)
  let putAfterWrite ← LeanIn.Task.Async.ofIO remote.putCalls
  let newPutsWrite := List.drop putBeforeWrite.length putAfterWrite
  let recBfileWrite ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["prom", "bfile"])
  let recPeerWrite ← LeanIn.Task.Async.ofIO (remote.record? scopeA ["prom", "peer"])
  let bfileCacheWriteRegular ← LeanIn.Task.Async.ofIO (isRegularFile bfileCache)
  let bfileCacheAfterWrite ← LeanIn.Task.Async.ofIO (fileHasBytes bfileCache bytesWritten)
  let peerCacheWriteRegular ← LeanIn.Task.Async.ofIO (isRegularFile peerCache)
  let peerCacheAfterWrite ← LeanIn.Task.Async.ofIO (fileHasBytes peerCache bytesWritten)
  let noTmpWrite ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stAfterWrite ← statsOf svc

  let cases := cases0 ++
    [ checkBool "write-intent OPEN promoted bfile grants a writable handle"
        (wp19OpenOk rPromOpen 0) (describeResult rPromOpen)
    , checkEq "promotion fetches bfile exactly once"
        ([{ scope := scopeA, path := ["prom", "bfile"], size := 4 }] : List FetchCall)
        (List.drop fetchBeforeProm.length fetchAfterProm)
    , checkEq "promotion performs no remote put" putBeforeProm putAfterProm
    , checkBool "promotion persists a regular cache file with backing bytes"
        (bfileCacheRegular && bfileCacheProm) s!"{bfileCache}"
    , checkBool "promotion leaves no temporary cache file" noTmpProm s!"{grpRoot}"
    , checkEq "promotion leaves writeThroughs unchanged"
        stBeforeProm.writeThroughs stProm.writeThroughs
    , checkEq "promotion performs no metadata source call" metaBeforeProm metaAfterProm
    , checkBool "post-promotion LOOKUP peer binds a nonzero node"
        (peerNode != 0) (describeResult rPeerLookup)
    , checkEq "promoted bfile preserves xattr user.k"
        (some vBytes) (dataOut? rGetK)
    , checkOkEmpty "SETXATTR user.g on promoted bfile returns ok empty" rSetG
    , checkEq "promoted bfile link group propagates user.g to peer"
        (some gvBytes) (dataOut? rGetPeerG)
    , checkEq "xattr operations perform no remote fetch" fetchBeforeXattr fetchAfterXattr
    , checkEq "xattr operations perform no remote put" putBeforeXattr putAfterXattr
    , checkEq "xattr operations change no cache file" filesBeforeXattr filesAfterXattr
    , checkEq "xattr operations perform no metadata source call"
        metaBeforeXattr metaAfterXattr
    , checkEq "xattr operations leave stats unchanged" stBeforeXattr stAfterXattr
    , checkEq "WRITE through promoted bfile reports size 4"
        (some ({ size := 4, padding := 0 } : WriteOut)) (writeOut? rWrite)
    , checkEq "link-group WRITE performs exactly two puts" (2 : Nat) newPutsWrite.length
    , checkBool "link-group WRITE puts written bytes once for bfile and once for peer"
        (wp19PutCount scopeA ["prom", "bfile"] bytesWritten newPutsWrite == 1 &&
          wp19PutCount scopeA ["prom", "peer"] bytesWritten newPutsWrite == 1)
        s!"{repr newPutsWrite}"
    , checkOptBytesEq "WRITE remote record bfile holds written bytes"
        (some bytesWritten) recBfileWrite
    , checkOptBytesEq "WRITE remote record peer holds written bytes"
        (some bytesWritten) recPeerWrite
    , checkBool "WRITE cache files bfile and peer are regular with written bytes"
        ((bfileCacheWriteRegular && bfileCacheAfterWrite) &&
          (peerCacheWriteRegular && peerCacheAfterWrite))
        s!"{bfileCache} {peerCache}"
    , checkBool "WRITE leaves no temporary cache file" noTmpWrite s!"{grpRoot}"
    , checkEq "link-group WRITE increments writeThroughs by 2"
        (stBeforeWrite.writeThroughs + 2) stAfterWrite.writeThroughs
    , checkEq "link-group WRITE changes only writeThroughs"
        ({ stBeforeWrite with writeThroughs := stBeforeWrite.writeThroughs + 2 })
        stAfterWrite ]

  -- Case 2: promotion policy and mode denial controls
  let _ ← putPolicyCall svc ["prom", "bdeny"] (.deny .perm)
  let fetchBeforeDenyProm ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putBeforeDenyProm ← LeanIn.Task.Async.ofIO remote.putCalls
  let filesBeforeDenyProm ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeDenyProm ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeDenyProm ← statsOf svc
  let rPromDeny ← sendReq svc (openReq scopeA bdenyNode 1)
  let rPromMode ← sendReq svc (openReq scopeOther bmodeNode 1)
  let fetchAfterDenyProm ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putAfterDenyProm ← LeanIn.Task.Async.ofIO remote.putCalls
  let filesAfterDenyProm ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterDenyProm ← LeanIn.Task.Async.ofIO metaSrc.calls
  let bdenyCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent bdenyCache)
  let bmodeCacheAbsent ← LeanIn.Task.Async.ofIO (pathAbsent bmodeCache)
  let stAfterDenyProm ← statsOf svc
  let cases := cases ++
    [ checkErr "policy-denied promotion returns perm" .perm rPromDeny
    , checkErr "mode-denied promotion returns acces" .acces rPromMode
    , checkEq "denied promotions increment permissionRefusals by 2"
        ({ stBeforeDenyProm with
            permissionRefusals := stBeforeDenyProm.permissionRefusals + 2 })
        stAfterDenyProm
    , checkEq "denied promotions perform no remote fetch"
        fetchBeforeDenyProm fetchAfterDenyProm
    , checkEq "denied promotions perform no remote put"
        putBeforeDenyProm putAfterDenyProm
    , checkEq "denied promotions change no cache file"
        filesBeforeDenyProm filesAfterDenyProm
    , checkEq "denied promotions perform no metadata source call"
        metaBeforeDenyProm metaAfterDenyProm
    , checkBool "denied promotions leave no backing cache files"
        (bdenyCacheAbsent && bmodeCacheAbsent) "cache file present" ]
  let _ ← putPolicyCall svc ["prom", "bdeny"] .mode

  -- Case 3a: parent directory policy and mode denial matrix
  let _ ← putPolicyCall svc ["deny"] (.deny .perm)
  let fetchBeforeDenyParent ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putBeforeDenyParent ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeDenyParent ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeDenyParent ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeDenyParent ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeDenyParent ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeDenyParent ← statsOf svc
  let rSymDeny ← sendReq svc (wp19SymlinkReq scopeA denyNode "sl" "t")
  let rLinkDeny ← sendReq svc (wp19LinkReq scopeA denyNode "hl" fNode)
  let rMknodDeny ← sendReq svc (wp19MknodReq scopeA denyNode "nd" 0x81a4 0)
  let rLookSl ← sendReq svc (lookupReq scopeA denyNode "sl")
  let rLookHl ← sendReq svc (lookupReq scopeA denyNode "hl")
  let rLookNd ← sendReq svc (lookupReq scopeA denyNode "nd")
  let fetchAfterDenyParent ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putAfterDenyParent ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterDenyParent ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterDenyParent ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterDenyParent ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterDenyParent ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterDenyParent ← statsOf svc
  let cases := cases ++
    [ checkErr "policy-denied parent SYMLINK returns perm" .perm rSymDeny
    , checkErr "policy-denied parent LINK returns perm" .perm rLinkDeny
    , checkErr "policy-denied parent MKNOD returns perm" .perm rMknodDeny
    , checkErr "policy-denied parent creates no symlink entry" .noent rLookSl
    , checkErr "policy-denied parent creates no link entry" .noent rLookHl
    , checkErr "policy-denied parent creates no node entry" .noent rLookNd
    , checkEq "policy-denied parent increments permissionRefusals by 3"
        ({ stBeforeDenyParent with
            permissionRefusals := stBeforeDenyParent.permissionRefusals + 3 })
        stAfterDenyParent
    , checkEq "policy-denied parent performs no remote fetch"
        fetchBeforeDenyParent fetchAfterDenyParent
    , checkEq "policy-denied parent performs no remote put"
        putBeforeDenyParent putAfterDenyParent
    , checkEq "policy-denied parent performs no remote delete"
        delBeforeDenyParent delAfterDenyParent
    , checkEq "policy-denied parent performs no remote move"
        moveBeforeDenyParent moveAfterDenyParent
    , checkEq "policy-denied parent changes no cache file"
        filesBeforeDenyParent filesAfterDenyParent
    , checkEq "policy-denied parent performs no metadata source call"
        metaBeforeDenyParent metaAfterDenyParent ]
  let _ ← putPolicyCall svc ["deny"] .mode

  let fetchBeforeModeParent ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putBeforeModeParent ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeModeParent ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeModeParent ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeModeParent ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeModeParent ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeModeParent ← statsOf svc
  let rSymModeParent ← sendReq svc (wp19SymlinkReq scopeOther privNode "slo" "t")
  let rLinkModeParent ← sendReq svc (wp19LinkReq scopeOther privNode "hlo" fNode)
  let rMknodModeParent ← sendReq svc (wp19MknodReq scopeOther privNode "ndo" 0x81a4 0)
  let rLookSlo ← sendReq svc (lookupReq scopeA privNode "slo")
  let rLookHlo ← sendReq svc (lookupReq scopeA privNode "hlo")
  let rLookNdo ← sendReq svc (lookupReq scopeA privNode "ndo")
  let fetchAfterModeParent ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putAfterModeParent ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterModeParent ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterModeParent ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterModeParent ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterModeParent ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterModeParent ← statsOf svc
  let cases := cases ++
    [ checkErr "mode-denied parent SYMLINK returns acces" .acces rSymModeParent
    , checkErr "mode-denied parent LINK returns acces" .acces rLinkModeParent
    , checkErr "mode-denied parent MKNOD returns acces" .acces rMknodModeParent
    , checkErr "mode-denied parent creates no symlink entry" .noent rLookSlo
    , checkErr "mode-denied parent creates no link entry" .noent rLookHlo
    , checkErr "mode-denied parent creates no node entry" .noent rLookNdo
    , checkEq "mode-denied parent increments permissionRefusals by 3"
        ({ stBeforeModeParent with
            permissionRefusals := stBeforeModeParent.permissionRefusals + 3 })
        stAfterModeParent
    , checkEq "mode-denied parent performs no remote fetch"
        fetchBeforeModeParent fetchAfterModeParent
    , checkEq "mode-denied parent performs no remote put"
        putBeforeModeParent putAfterModeParent
    , checkEq "mode-denied parent performs no remote delete"
        delBeforeModeParent delAfterModeParent
    , checkEq "mode-denied parent performs no remote move"
        moveBeforeModeParent moveAfterModeParent
    , checkEq "mode-denied parent changes no cache file"
        filesBeforeModeParent filesAfterModeParent
    , checkEq "mode-denied parent performs no metadata source call"
        metaBeforeModeParent metaAfterModeParent ]

  -- Case 3b: target file policy and mode denial matrix
  let rOpenFWrite ← sendReq svc (openReq scopeA fNode 1)
  let fFh := wp19OpenFh rOpenFWrite
  let rOpenSrc ← sendReq svc (openReq scopeA srcNode 0)
  let srcFh := wp19OpenFh rOpenSrc
  let cases := cases ++
    [ checkBool "write-intent OPEN iso f grants a writable handle"
        (wp19OpenOk rOpenFWrite 0) (describeResult rOpenFWrite)
    , checkBool "read-intent OPEN iso src grants a snapshot handle"
        (wp19OpenOk rOpenSrc 0) (describeResult rOpenSrc) ]

  let fetchBeforeSetKeep ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putBeforeSetKeep ← LeanIn.Task.Async.ofIO remote.putCalls
  let filesBeforeSetKeep ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeSetKeep ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeSetKeep ← statsOf svc
  let rSetKeep ← sendReq svc (wp19SetxattrReq scopeA fNode "user.keep" kvBytes 0 0)
  let fetchAfterSetKeep ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putAfterSetKeep ← LeanIn.Task.Async.ofIO remote.putCalls
  let filesAfterSetKeep ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterSetKeep ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterSetKeep ← statsOf svc
  let cases := cases ++
    [ checkOkEmpty "successful SETXATTR user.keep returns ok empty" rSetKeep
    , checkEq "successful SETXATTR leaves stats unchanged"
        stBeforeSetKeep stAfterSetKeep
    , checkEq "successful SETXATTR performs no remote fetch"
        fetchBeforeSetKeep fetchAfterSetKeep
    , checkEq "successful SETXATTR performs no remote put"
        putBeforeSetKeep putAfterSetKeep
    , checkEq "successful SETXATTR changes no cache file"
        filesBeforeSetKeep filesAfterSetKeep
    , checkEq "successful SETXATTR performs no metadata source call"
        metaBeforeSetKeep metaAfterSetKeep ]

  let _ ← putPolicyCall svc ["iso", "f"] (.deny .perm)
  let rReadFBeforeDeny ← sendReq svc (readReq scopeA fNode fFh 0 16)
  let fetchBeforeDenyTarget ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putBeforeDenyTarget ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeDenyTarget ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeDenyTarget ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeDenyTarget ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeDenyTarget ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeDenyTarget ← statsOf svc
  let rSetDeny ← sendReq svc (wp19SetxattrReq scopeA fNode "user.extra" extraBytes 0 0)
  let rRemDeny ← sendReq svc (wp19RemovexattrReq scopeA fNode "user.keep")
  let rFallDeny ← sendReq svc (wp19FallocateReq scopeA fNode fFh 0 2 0)
  let rCopyDeny ← sendReq svc (wp19CopyFileRangeReq scopeA fNode srcFh 0 fFh 0 2 0)
  let rReadFAfterDeny ← sendReq svc (readReq scopeA fNode fFh 0 16)
  let fetchAfterDenyTarget ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putAfterDenyTarget ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterDenyTarget ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterDenyTarget ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterDenyTarget ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterDenyTarget ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterDenyTarget ← statsOf svc
  let cases := cases ++
    [ checkErr "policy-denied SETXATTR returns perm" .perm rSetDeny
    , checkErr "policy-denied REMOVEXATTR returns perm" .perm rRemDeny
    , checkErr "policy-denied FALLOCATE returns perm" .perm rFallDeny
    , checkErr "policy-denied COPY destination returns perm" .perm rCopyDeny
    , checkEq "policy-denied target increments permissionRefusals by 4"
        ({ stBeforeDenyTarget with
            permissionRefusals := stBeforeDenyTarget.permissionRefusals + 4 })
        stAfterDenyTarget
    , checkEq "policy-denied target performs no remote fetch"
        fetchBeforeDenyTarget fetchAfterDenyTarget
    , checkEq "policy-denied target performs no remote put"
        putBeforeDenyTarget putAfterDenyTarget
    , checkEq "policy-denied target performs no remote delete"
        delBeforeDenyTarget delAfterDenyTarget
    , checkEq "policy-denied target performs no remote move"
        moveBeforeDenyTarget moveAfterDenyTarget
    , checkEq "policy-denied target changes no cache file"
        filesBeforeDenyTarget filesAfterDenyTarget
    , checkEq "policy-denied target performs no metadata source call"
        metaBeforeDenyTarget metaAfterDenyTarget
    , checkEq "policy-denied target leaves content unchanged"
        (some bytesIso) (dataOut? rReadFBeforeDeny)
    , checkEq "policy-denied target leaves content unchanged after attempts"
        (some bytesIso) (dataOut? rReadFAfterDeny) ]
  let _ ← putPolicyCall svc ["iso", "f"] .mode

  let stBeforeXattrCheck ← statsOf svc
  let rGetKeep ← sendReq svc (wp19GetxattrReq scopeA fNode 8 "user.keep")
  let rGetExtra ← sendReq svc (wp19GetxattrReq scopeA fNode 8 "user.extra")
  let stAfterXattrCheck ← statsOf svc
  let cases := cases ++
    [ checkEq "denied SETXATTR leaves user.keep intact"
        (some kvBytes) (dataOut? rGetKeep)
    , checkErr "denied SETXATTR adds no user.extra attribute" .nodata rGetExtra
    , checkEq "post-denial GETXATTR checks leave stats unchanged"
        stBeforeXattrCheck stAfterXattrCheck ]

  let fetchBeforeModeTarget ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putBeforeModeTarget ← LeanIn.Task.Async.ofIO remote.putCalls
  let delBeforeModeTarget ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveBeforeModeTarget ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesBeforeModeTarget ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaBeforeModeTarget ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stBeforeModeTarget ← statsOf svc
  let rSetMode ← sendReq svc (wp19SetxattrReq scopeOther fNode "user.extra" extraBytes 0 0)
  let rRemMode ← sendReq svc (wp19RemovexattrReq scopeOther fNode "user.keep")
  let rFallMode ← sendReq svc (wp19FallocateReq scopeOther fNode fFh 0 2 0)
  let rCopyMode ← sendReq svc
    (wp19CopyFileRangeReq scopeOther fNode srcFh 0 fFh 0 2 0)
  let rReadFAfterMode ← sendReq svc (readReq scopeA fNode fFh 0 16)
  let fetchAfterModeTarget ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putAfterModeTarget ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterModeTarget ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterModeTarget ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterModeTarget ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let metaAfterModeTarget ← LeanIn.Task.Async.ofIO metaSrc.calls
  let stAfterModeTarget ← statsOf svc
  let cases := cases ++
    [ checkErr "mode-denied SETXATTR returns acces" .acces rSetMode
    , checkErr "mode-denied REMOVEXATTR returns acces" .acces rRemMode
    , checkErr "mode-denied FALLOCATE returns acces" .acces rFallMode
    , checkErr "mode-denied COPY destination returns acces" .acces rCopyMode
    , checkEq "mode-denied target increments permissionRefusals by 4"
        ({ stBeforeModeTarget with
            permissionRefusals := stBeforeModeTarget.permissionRefusals + 4 })
        stAfterModeTarget
    , checkEq "mode-denied target performs no remote fetch"
        fetchBeforeModeTarget fetchAfterModeTarget
    , checkEq "mode-denied target performs no remote put"
        putBeforeModeTarget putAfterModeTarget
    , checkEq "mode-denied target performs no remote delete"
        delBeforeModeTarget delAfterModeTarget
    , checkEq "mode-denied target performs no remote move"
        moveBeforeModeTarget moveAfterModeTarget
    , checkEq "mode-denied target changes no cache file"
        filesBeforeModeTarget filesAfterModeTarget
    , checkEq "mode-denied target performs no metadata source call"
        metaBeforeModeTarget metaAfterModeTarget
    , checkEq "mode-denied target leaves content unchanged"
        (some bytesIso) (dataOut? rReadFAfterMode) ]

  -- Case 4: metadata virtual-file refusal matrix
  let stBeforeMetaLookup ← statsOf svc
  let metaCallsBeforeLookup ← LeanIn.Task.Async.ofIO metaSrc.calls
  let rMdLookup ← sendReq svc (lookupReq scopeA metaDirNode ".metadata.json")
  let mdNode := nodeIdOrZero rMdLookup
  let metaCallsAfterLookup ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheAfterLookup ← LeanIn.Task.Async.ofIO (readFileBytes? metaCache)
  let metaCacheIsRegular ← LeanIn.Task.Async.ofIO (isRegularFile metaCache)
  let stAfterMetaLookup ← statsOf svc
  let cases := cases ++
    [ checkBool "LOOKUP .metadata.json binds a metadata node"
        (mdNode != 0) (describeResult rMdLookup)
    , checkEq "metadata LOOKUP calls source once"
        ([{ scope := scopeA, dir := ["iso", "meta"] }] : List MetaCall)
        (List.drop metaCallsBeforeLookup.length metaCallsAfterLookup)
    , checkEq "metadata LOOKUP increments metadataLoads and metadataPersists by 1"
        ({ stBeforeMetaLookup with
            metadataLoads := stBeforeMetaLookup.metadataLoads + 1,
            metadataPersists := stBeforeMetaLookup.metadataPersists + 1 })
        stAfterMetaLookup
    , checkBool "metadata LOOKUP cache file is regular" metaCacheIsRegular s!"{metaCache}"
    , checkOptBytesEq "metadata LOOKUP persists rendered metadata bytes"
        (some rendered1) metaCacheAfterLookup ]

  let metaCallsBeforeMdOpen ← LeanIn.Task.Async.ofIO metaSrc.calls
  let rMdOpen ← sendReq svc (openReq scopeA mdNode 0)
  let mdFh := wp19OpenFh rMdOpen
  let metaCallsAfterMdOpen ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheAfterMdOpen ← LeanIn.Task.Async.ofIO (readFileBytes? metaCache)
  let stAfterMdOpen ← statsOf svc
  let cases := cases ++
    [ checkBool "read-intent OPEN metadata node grants a snapshot handle"
        (wp19OpenOk rMdOpen 0) (describeResult rMdOpen)
    , checkEq "metadata snapshot OPEN reloads source once"
        ([{ scope := scopeA, dir := ["iso", "meta"] }] : List MetaCall)
        (List.drop metaCallsBeforeMdOpen.length metaCallsAfterMdOpen)
    , checkEq "metadata snapshot OPEN increments only metadataLoads"
        ({ stAfterMetaLookup with metadataLoads := stAfterMetaLookup.metadataLoads + 1 })
        stAfterMdOpen
    , checkOptBytesEq "metadata snapshot OPEN leaves metadata cache bytes unchanged"
        (some rendered1) metaCacheAfterMdOpen ]

  let metaCallsBase ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheBase ← LeanIn.Task.Async.ofIO (readFileBytes? metaCache)
  let filesBeforeMetaRefuse ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let stMetaBase ← statsOf svc
  let rMdWriteOpen ← sendReq svc (openReq scopeA mdNode 1)
  let metaCallsAfterWriteOpen ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheAfterWriteOpen ← LeanIn.Task.Async.ofIO (readFileBytes? metaCache)
  let filesAfterWriteOpen ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let stAfterMdWriteOpen ← statsOf svc
  let cases := cases ++
    [ checkErr "write-intent OPEN metadata node returns rofs" .rofs rMdWriteOpen
    , checkEq "write-intent metadata OPEN increments metadataRefusals by 1"
        ({ stMetaBase with metadataRefusals := stMetaBase.metadataRefusals + 1 })
        stAfterMdWriteOpen
    , checkEq "write-intent metadata OPEN performs no source call"
        metaCallsBase metaCallsAfterWriteOpen
    , checkOptBytesEq "write-intent metadata OPEN leaves metadata cache unchanged"
        metaCacheBase metaCacheAfterWriteOpen
    , checkEq "write-intent metadata OPEN changes no cache file"
        filesBeforeMetaRefuse filesAfterWriteOpen ]

  let metaCallsStage2 ← LeanIn.Task.Async.ofIO metaSrc.calls
  let filesStage2 ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let fetchStage2 ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putStage2 ← LeanIn.Task.Async.ofIO remote.putCalls
  let delStage2 ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveStage2 ← LeanIn.Task.Async.ofIO remote.moveCalls
  let stStage2 ← statsOf svc
  let rMdSet ← sendReq svc (wp19SetxattrReq scopeA mdNode "user.k" vBytes 0 0)
  let rMdRem ← sendReq svc (wp19RemovexattrReq scopeA mdNode "user.k")
  let rMdSym ← sendReq svc (wp19SymlinkReq scopeA isoNode ".metadata.json" "t")
  let rMdLink ← sendReq svc (wp19LinkReq scopeA isoNode ".metadata.json" fNode)
  let rMdMknod ← sendReq svc (wp19MknodReq scopeA isoNode ".metadata.json" 0x81a4 0)
  let rMdUnlink ← sendReq svc (unlinkReq scopeA metaDirNode ".metadata.json")
  let rMdRmdir ← sendReq svc (rmdirReq scopeA metaDirNode ".metadata.json")
  let rMdRename ← sendReq svc (renameReq scopeA metaDirNode metaDirNode
    ".metadata.json" "renamed")
  let rMdGet ← sendReq svc (wp19GetxattrReq scopeA mdNode 8 "user.k")
  let rMdList0 ← sendReq svc (wp19ListxattrReq scopeA mdNode 0)
  let rMdList1 ← sendReq svc (wp19ListxattrReq scopeA mdNode 32)
  let rMdReadlink ← sendReq svc (wp19ReadlinkReq scopeA mdNode)
  let rMdFall ← sendReq svc (wp19FallocateReq scopeA mdNode mdFh 0 1 0)
  let rMdCopy ← sendReq svc (wp19CopyFileRangeReq scopeA mdNode srcFh 0 mdFh 0 1 0)
  let metaCallsAfterRefuse ← LeanIn.Task.Async.ofIO metaSrc.calls
  let metaCacheAfterRefuse ← LeanIn.Task.Async.ofIO (readFileBytes? metaCache)
  let fetchAfterMetaRefuse ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let putAfterMetaRefuse ← LeanIn.Task.Async.ofIO remote.putCalls
  let delAfterMetaRefuse ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let moveAfterMetaRefuse ← LeanIn.Task.Async.ofIO remote.moveCalls
  let filesAfterMetaRefuse ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let stAfterMetaRefuse ← statsOf svc
  let cases := cases ++
    [ checkErr "SETXATTR metadata node returns rofs" .rofs rMdSet
    , checkErr "REMOVEXATTR metadata node returns rofs" .rofs rMdRem
    , checkErr "SYMLINK .metadata.json returns exist" .exist rMdSym
    , checkErr "LINK .metadata.json returns exist" .exist rMdLink
    , checkErr "MKNOD .metadata.json returns exist" .exist rMdMknod
    , checkErr "UNLINK .metadata.json returns rofs" .rofs rMdUnlink
    , checkErr "RMDIR .metadata.json returns rofs" .rofs rMdRmdir
    , checkErr "RENAME .metadata.json returns rofs" .rofs rMdRename
    , checkErr "GETXATTR metadata node returns nodata" .nodata rMdGet
    , wp19CheckXattrSize "LISTXATTR metadata node size 0 reports xattrSize 0" 0 rMdList0
    , checkEq "LISTXATTR metadata node returns empty data"
        (some emptyBytes) (dataOut? rMdList1)
    , checkErr "READLINK metadata node returns inval" .inval rMdReadlink
    , checkErr "FALLOCATE on metadata snapshot handle returns badf" .badf rMdFall
    , checkErr "COPY to metadata snapshot handle returns badf" .badf rMdCopy
    , checkEq "metadata refusal matrix increments permissionRefusals by 5"
        ({ stStage2 with permissionRefusals := stStage2.permissionRefusals + 5 })
        stAfterMetaRefuse
    , checkEq "metadata refusal matrix leaves metadataLoads at baseline"
        stStage2.metadataLoads stAfterMetaRefuse.metadataLoads
    , checkEq "metadata refusal matrix leaves metadataPersists at baseline"
        stStage2.metadataPersists stAfterMetaRefuse.metadataPersists
    , checkEq "metadata refusal matrix performs no metadata source call"
        metaCallsStage2 metaCallsAfterRefuse
    , checkOptBytesEq "metadata refusal matrix leaves metadata cache bytes unchanged"
        metaCacheBase metaCacheAfterRefuse
    , checkEq "metadata refusal matrix performs no remote fetch"
        fetchStage2 fetchAfterMetaRefuse
    , checkEq "metadata refusal matrix performs no remote put"
        putStage2 putAfterMetaRefuse
    , checkEq "metadata refusal matrix performs no remote delete"
        delStage2 delAfterMetaRefuse
    , checkEq "metadata refusal matrix performs no remote move"
        moveStage2 moveAfterMetaRefuse
    , checkEq "metadata refusal matrix changes no cache file"
        filesStage2 filesAfterMetaRefuse ]

  -- Case 5: closed gate composition control
  let closedRoot := grpRoot / "closed"
  LeanIn.Task.Async.ofIO (ensureDir closedRoot)
  let closedRemote ← LeanIn.Task.Async.ofIO newFakeRemote
  let closedMeta ← LeanIn.Task.Async.ofIO newFakeMetadata
  let closedSvc ← newService closedRoot closedRemote closedMeta 2
  LeanIn.Task.Async.ofIO (Service.close closedSvc)
  let rClosedSym ← sendReq closedSvc (wp19SymlinkReq scopeA 1 "sl" "t")
  let rClosedLink ← sendReq closedSvc (wp19LinkReq scopeA 1 "hl" 42)
  let rClosedMknod ← sendReq closedSvc (wp19MknodReq scopeA 1 "nd" 0x81a4 0)
  let rClosedSet ← sendReq closedSvc (wp19SetxattrReq scopeA 1 "user.k" vBytes 0 0)
  let rClosedRem ← sendReq closedSvc (wp19RemovexattrReq scopeA 1 "user.k")
  let rClosedFall ← sendReq closedSvc (wp19FallocateReq scopeA 1 1 0 1 0)
  let rClosedCopy ← sendReq closedSvc (wp19CopyFileRangeReq scopeA 1 1 0 1 0 1 0)
  let rClosedSync ← sendReq closedSvc (wp19FsyncdirReq scopeA 1 1 0)
  let rClosedPlus ← sendReq closedSvc (wp19ReaddirplusReq scopeA 1 1 0 4096)
  let rClosedLseek ← sendReq closedSvc (wp19LseekReq scopeA 1 1 0 0)
  let rClosedStatx ← sendReq closedSvc (wp19StatxReq scopeA 1 0 0)
  let closedFetch ← LeanIn.Task.Async.ofIO closedRemote.fetchCalls
  let closedPut ← LeanIn.Task.Async.ofIO closedRemote.putCalls
  let closedDel ← LeanIn.Task.Async.ofIO closedRemote.deleteCalls
  let closedMove ← LeanIn.Task.Async.ofIO closedRemote.moveCalls
  let closedMetaCalls ← LeanIn.Task.Async.ofIO closedMeta.calls
  let closedFiles ← LeanIn.Task.Async.ofIO (fileSet closedRoot)
  let stClosed ← statsOf closedSvc
  let cases := cases ++
    [ checkErr "closed-gate SYMLINK returns io" .io rClosedSym
    , checkErr "closed-gate LINK returns io" .io rClosedLink
    , checkErr "closed-gate MKNOD returns io" .io rClosedMknod
    , checkErr "closed-gate SETXATTR returns io" .io rClosedSet
    , checkErr "closed-gate REMOVEXATTR returns io" .io rClosedRem
    , checkErr "closed-gate FALLOCATE returns io" .io rClosedFall
    , checkErr "closed-gate COPY_FILE_RANGE returns io" .io rClosedCopy
    , checkErr "closed-gate FSYNCDIR returns io" .io rClosedSync
    , checkErr "closed-gate READDIRPLUS returns io" .io rClosedPlus
    , checkErr "closed-gate LSEEK returns io" .io rClosedLseek
    , checkErr "closed-gate STATX returns io" .io rClosedStatx
    , checkEq "closed gate performs no remote fetch" ([] : List FetchCall) closedFetch
    , checkEq "closed gate performs no remote put" ([] : List PutCall) closedPut
    , checkEq "closed gate performs no remote delete" ([] : List DeleteCall) closedDel
    , checkEq "closed gate performs no remote move" ([] : List MoveCall) closedMove
    , checkEq "closed gate performs no metadata source call" ([] : List MetaCall)
        closedMetaCalls
    , checkEq "closed gate creates no cache file" ([] : List String) closedFiles
    , checkBool "closed gate leaves all Stats fields zero" (stClosed == ({} : Stats))
        s!"{repr stClosed}" ]

  -- Case 6: final stats and cache hygiene
  let finalFetch ← LeanIn.Task.Async.ofIO remote.fetchCalls
  let finalPut ← LeanIn.Task.Async.ofIO remote.putCalls
  let finalDel ← LeanIn.Task.Async.ofIO remote.deleteCalls
  let finalMove ← LeanIn.Task.Async.ofIO remote.moveCalls
  let finalMetaCalls ← LeanIn.Task.Async.ofIO metaSrc.calls
  let finalFiles ← LeanIn.Task.Async.ofIO (fileSet grpRoot)
  let noTmpFinal ← LeanIn.Task.Async.ofIO (noTmpUnder grpRoot)
  let stFinal ← statsOf svc
  let cases := cases ++
    [ checkBool "WP19 leaves no temporary cache file" noTmpFinal s!"{grpRoot}"
    , checkEq "WP19 final fetches is 1" (1 : Nat) stFinal.fetches
    , checkEq "WP19 final cacheHits is 0" (0 : Nat) stFinal.cacheHits
    , checkEq "WP19 final fetchFailures is 0" (0 : Nat) stFinal.fetchFailures
    , checkEq "WP19 final writeThroughs is 2" (2 : Nat) stFinal.writeThroughs
    , checkEq "WP19 final writeThroughFailures is 0"
        (0 : Nat) stFinal.writeThroughFailures
    , checkEq "WP19 final metadataLoads is 2" (2 : Nat) stFinal.metadataLoads
    , checkEq "WP19 final metadataPersists is 1" (1 : Nat) stFinal.metadataPersists
    , checkEq "WP19 final invalidations is 3" (3 : Nat) stFinal.invalidations
    , checkEq "WP19 final permissionRefusals is 21"
        (21 : Nat) stFinal.permissionRefusals
    , checkEq "WP19 final metadataRefusals is 1"
        (1 : Nat) stFinal.metadataRefusals
    , checkEq "WP19 final remote fetch calls are exactly the promotion fetch"
        ([{ scope := scopeA, path := ["prom", "bfile"], size := 4 }] : List FetchCall)
        finalFetch
    , checkEq "WP19 final remote put call count is 2" (2 : Nat) finalPut.length
    , checkBool "WP19 final remote puts target bfile and peer once each"
        (wp19PutPathCount scopeA ["prom", "bfile"] finalPut == 1 &&
          wp19PutPathCount scopeA ["prom", "peer"] finalPut == 1)
        s!"{repr finalPut}"
    , checkEq "WP19 final remote delete calls are empty" ([] : List DeleteCall) finalDel
    , checkEq "WP19 final remote move calls are empty" ([] : List MoveCall) finalMove
    , checkEq "WP19 final metadata source calls are the lookup and snapshot open"
        ([{ scope := scopeA, dir := ["iso", "meta"] },
          { scope := scopeA, dir := ["iso", "meta"] }] : List MetaCall)
        finalMetaCalls
    , checkEq "WP19 final cache file set is exactly bfile, peer, and metadata caches"
        (sortStrings [bfileCache.toString, peerCache.toString, metaCache.toString]) finalFiles ]
  pure cases

private def wp19Group (root : System.FilePath)
    (_push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async CheckGroup := do
  let cases ← wp19Cases root
  pure { name := "WP19", cases := cases }

-- Main -------------------------------------------------------------------------------------

private def groupBuilders :
    List (String × (System.FilePath → (LeanIn.Task.Item → BaseIO Unit) →
      LeanIn.Task.Async CheckGroup)) :=
  [ ("WP1", wp1Group), ("WP2", wp2Group), ("WP3", wp3Group), ("WP4", wp4Group),
    ("WP5", wp5Group), ("WP6", wp6Group), ("WP7", wp7Group), ("WP8", wp8Group),
    ("WP9", wp9Group), ("WP10", wp10Group), ("WP11", wp11Group), ("WP12", wp12Group),
    ("WP13", wp13Group), ("WP14", wp14Group), ("WP15", wp15Group), ("WP16", wp16Group),
    ("WP17", wp17Group), ("WP18", wp18Group), ("WP19", wp19Group) ]

def main : IO UInt32 := do
  let root? ← IO.getEnv "WRITABLE_PROJECTION_CACHE_ROOT"
  match root? with
  | none =>
    IO.println "FAIL WP1: WRITABLE_PROJECTION_CACHE_ROOT is required and must name an absolute existing directory"
    pure 1
  | some root =>
    if root.isEmpty || !strStartsWith root "/" || !(← isDirectory root) then
      IO.println s!"FAIL WP1: WRITABLE_PROJECTION_CACHE_ROOT must name an absolute existing directory (got {root})"
      pure 1
    else
      let rootPath : System.FilePath := System.FilePath.mk root
      let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
      let push := LeanIn.Runtime.sharedPush executor
      let program : LeanIn.Task.Async (Nat × Nat) := do
        let mut total := 0
        let mut failures := 0
        for (_name, build) in groupBuilders do
          let group ← build rootPath push
          let (count, groupFailures) ← LeanIn.Task.Async.ofIO (emitGroup group)
          total := total + count
          failures := failures + groupFailures
        pure (total, failures)
      try
        let (_, (total, failures)) ← LeanIn.Runtime.runCarriersWait executor 3 program
        if failures == 0 then
          IO.println s!"all checks passed ({total} cases)"
        else
          IO.println s!"{failures} of {total} checks failed"
        (← IO.getStdout).flush
        IO.Process.exit (if failures == 0 then (0 : UInt8) else 1)
      catch err =>
        IO.println s!"FAIL check execution: {err}"
        (← IO.getStdout).flush
        pure 1

end WritableProjectionCheck

def main : IO UInt32 := WritableProjectionCheck.main
