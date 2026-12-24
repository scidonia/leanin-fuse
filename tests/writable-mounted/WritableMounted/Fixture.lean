import Std
import Fuse.Mem
import Fuse.Provider
import Fuse.Projection
import LeanInFuseDevice.Backing
import WritableProjection

/-!
# `WritableMounted.Fixture`

Deterministic fixture tree, file-backed `RemoteStorage`, file-backed `MetadataSource`, and
injectable operation faults for the mounted writable-projection server. Everything is registered
through the public `WritableProjection.Service` setup operations and the public pure `Fuse` types;
no network or clock is read.

Fixture entries:

* the writable root directory `/`, mode `0o755`, owner root;
* `notes.txt` — writable virtual file with initial bytes `writable notes initial\n`, mode `0o644`,
  owner root;
* `virtual.txt` — read-only virtual file with bytes
  `mounted writable projection virtual file\n`, mode `0o444`, owner root;
* `docs/` — writable directory with `docs/readme.txt` read-only virtual file bytes
  `mounted writable projection docs readme\n`, mode `0o444`, owner root;
* `data/` — directory with `data/blob` backing entry, logical id `1`, declared size `64` bytes,
  mode `0o666`, owner root;
* `missing-fetch.bin` — backing entry, logical id `2`, declared size `16` bytes, mode `0o644`,
  owner root; no remote record is seeded, so its fetch fails with `ENOENT`;
* `perm.txt` — writable virtual file with bytes
  `permission controlled writable file\n`, base mode `0o644`, owner root;
* `faultable.txt` — writable virtual file with bytes `faultable initial\n`, mode `0o644`, owner
  root;
* `cachefault.txt` — writable virtual file with bytes `cache fault initial\n`, mode `0o644`, owner
  root.

File-backed storage layout under the server's state root:

* remote records live at `<state-root>/remote/<uid>/<gid>/<encoded storage path>`;
* metadata records live at `<state-root>/metadata/<uid>/<gid>/<encoded directory path>/.metadata.json`.

Storage path components are encoded with `WritableProjection.percentEncodeComponent`. A metadata
record file holds one decimal version token; a directory whose record is absent loads as `none`.
`metadataFor` derives deterministic metadata entries `directory`, `generated-for`, and
`metadata-version` from the scope, directory, and version. Injectable faults for `fetch`, `put`,
`delete`, `move`, and `metadata` are held behind one `Std.Mutex` and return a typed `Fuse.Errno`
before any file operation.
-/

namespace WritableMounted

open Fuse
open Fuse.Provider
open Fuse.Projection

namespace Fixture

/-- Path of the writable fixture file `notes.txt`. -/
def notesPath : Provider.Path := ["notes.txt"]

/-- Initial bytes of the writable fixture `notes.txt`. -/
def notesInitialBytes : ByteArray := "writable notes initial\n".toUTF8

/-- Path of the read-only virtual fixture `virtual.txt`. -/
def virtualPath : Provider.Path := ["virtual.txt"]

/-- Bytes of the read-only virtual fixture `virtual.txt`. -/
def virtualBytes : ByteArray := "mounted writable projection virtual file\n".toUTF8

/-- Path of the document directory `docs`. -/
def docsDir : Provider.Path := ["docs"]

/-- Path of the document fixture `docs/readme.txt`. -/
def docsReadmePath : Provider.Path := ["docs", "readme.txt"]

/-- Bytes of the read-only virtual fixture `docs/readme.txt`. -/
def docsReadmeBytes : ByteArray := "mounted writable projection docs readme\n".toUTF8

/-- Path of the data directory `data`. -/
def dataDir : Provider.Path := ["data"]

/-- Path of the backing fixture `data/blob`. -/
def blobPath : Provider.Path := ["data", "blob"]

/-- Logical backing id of `data/blob`. -/
def blobBackingId : Int32 := 1

/-- Declared size of `data/blob` in bytes. -/
def blobSize : UInt64 := 64

/-- Path of the backing fixture whose remote record is absent. -/
def missingFetchPath : Provider.Path := ["missing-fetch.bin"]

/-- Logical backing id of `missing-fetch.bin`. -/
def missingFetchBackingId : Int32 := 2

/-- Declared size of `missing-fetch.bin` in bytes. -/
def missingFetchSize : UInt64 := 16

/-- Resolve a model logical backing id key (encoded through `Backing.logicalIdKey`) to its fixture
storage path. Returns `none` for an unknown key. -/
def storagePathForKey? (key : UInt64) : Option Provider.Path :=
  if key == LeanInFuseDevice.Backing.logicalIdKey blobBackingId then
    some blobPath
  else if key == LeanInFuseDevice.Backing.logicalIdKey missingFetchBackingId then
    some missingFetchPath
  else
    none

/-- Path of the permission-controlled writable virtual fixture `perm.txt`. -/
def permPath : Provider.Path := ["perm.txt"]

/-- Bytes of `perm.txt`. -/
def permBytes : ByteArray := "permission controlled writable file\n".toUTF8

/-- Base mode of `perm.txt` (octal `0644`). -/
def permBaseMode : UInt32 := 420

/-- Path of the writable virtual fixture `faultable.txt`. -/
def faultablePath : Provider.Path := ["faultable.txt"]

/-- Bytes of `faultable.txt`. -/
def faultableBytes : ByteArray := "faultable initial\n".toUTF8

/-- Path of the writable virtual fixture `cachefault.txt`. -/
def cacheFaultPath : Provider.Path := ["cachefault.txt"]

/-- Bytes of `cachefault.txt`. -/
def cacheFaultBytes : ByteArray := "cache fault initial\n".toUTF8

private def fileAttr (size : UInt64) (mode : UInt32) (uid : UInt32) (gid : UInt32) :
    NodeAttr :=
  { ino := 0
    size := size
    mode := mode
    nlink := 1
    uid := uid
    gid := gid
    mtime := 0
    mtimeNsec := 0 }

private def dirAttr (mode : UInt32) (uid : UInt32) (gid : UInt32) : NodeAttr :=
  { ino := 0
    size := 0
    mode := mode
    nlink := 2
    uid := uid
    gid := gid
    mtime := 0
    mtimeNsec := 0 }

private def virtualEntryOf (path : Provider.Path) (bytes : ByteArray) (mode : UInt32)
    (uid : UInt32) (gid : UInt32) (writable : Bool) : Provider.Entry :=
  { path := path
    kind := .virtual { version := 1, data := bytes }
    attr := fileAttr (UInt64.ofNat bytes.size) mode uid gid
    openPolicy := .mode
    writable := writable }

private def backingEntry (path : Provider.Path) (logicalId : Int32) (size : UInt64)
    (mode : UInt32) (uid : UInt32) (gid : UInt32) : Provider.Entry :=
  { path := path
    kind := .backing logicalId
    attr := fileAttr size mode uid gid
    openPolicy := .mode }

private def directoryEntry (path : Provider.Path) (mode : UInt32) (uid : UInt32)
    (gid : UInt32) (writable : Bool) : Provider.Entry :=
  { path := path
    kind := .directory
    attr := dirAttr mode uid gid
    openPolicy := .mode
    writable := writable }

/-- The writable root directory entry `/`, mode `0o755`, owner root. -/
def rootEntry : Provider.Entry :=
  directoryEntry [] 493 0 0 true

/-- Writable virtual entry for `notes.txt`. -/
def notesEntry : Provider.Entry :=
  virtualEntryOf notesPath notesInitialBytes 420 0 0 true

/-- Read-only virtual entry for `virtual.txt`. -/
def virtualEntry : Provider.Entry :=
  virtualEntryOf virtualPath virtualBytes 292 0 0 false

/-- Writable directory entry for `docs`. -/
def docsEntry : Provider.Entry :=
  directoryEntry docsDir 493 0 0 true

/-- Read-only virtual entry for `docs/readme.txt`. -/
def docsReadmeEntry : Provider.Entry :=
  virtualEntryOf docsReadmePath docsReadmeBytes 292 0 0 false

/-- Writable directory entry for `data`. -/
def dataEntry : Provider.Entry :=
  directoryEntry dataDir 493 0 0 true

/-- Backing entry for `data/blob`, writable (`0o666`) so write-intent opens promote it. -/
def blobEntry : Provider.Entry :=
  backingEntry blobPath blobBackingId blobSize 438 0 0

/-- Backing entry for `missing-fetch.bin`. -/
def missingFetchEntry : Provider.Entry :=
  backingEntry missingFetchPath missingFetchBackingId missingFetchSize 420 0 0

/-- Writable virtual entry for `perm.txt`. -/
def permEntry : Provider.Entry :=
  virtualEntryOf permPath permBytes permBaseMode 0 0 true

/-- Writable virtual entry for `faultable.txt`. -/
def faultableEntry : Provider.Entry :=
  virtualEntryOf faultablePath faultableBytes 420 0 0 true

/-- Writable virtual entry for `cachefault.txt`. -/
def cacheFaultEntry : Provider.Entry :=
  virtualEntryOf cacheFaultPath cacheFaultBytes 420 0 0 true

/-- The complete base fixture tree in registration order. -/
def baseEntries : List Provider.Entry :=
  [ rootEntry
  , notesEntry
  , virtualEntry
  , docsEntry
  , docsReadmeEntry
  , dataEntry
  , blobEntry
  , missingFetchEntry
  , permEntry
  , faultableEntry
  , cacheFaultEntry ]

/-- Replace the mode and owner of the fixture entry at `path` while preserving its kind,
content, size, policy, and writability. Returns `none` when the path is not a fixture entry. -/
def entryWithPerm? (path : Provider.Path) (mode uid gid : UInt32) :
    Option Provider.Entry :=
  (baseEntries.find? (fun entry => entry.path == path)).map fun entry =>
    { entry with attr := { entry.attr with mode := mode, uid := uid, gid := gid } }

/-- A stable human-readable label for a storage directory in metadata content. -/
def pathLabel (path : Provider.Path) : String :=
  if path.isEmpty then "/"
  else String.intercalate "/" path

/-- Deterministic metadata for one `(scope, directory, version)`: entries `directory`,
`generated-for`, and `metadata-version`. -/
def metadataFor (scope : UserScope) (dir : Provider.Path) (version : UInt64) :
    Provider.Metadata :=
  { version := version
    entries :=
      [ ("directory", pathLabel dir)
      , ("generated-for", s!"uid={scope.uid},gid={scope.gid}")
      , ("metadata-version", toString version) ] }

/-- The file path for one `(scope, storage path)` under a scoped root directory. -/
private def scopedPath (root : System.FilePath) (scope : UserScope)
    (path : Provider.Path) : System.FilePath :=
  (path.map WritableProjection.percentEncodeComponent).foldl
    (fun dir component => System.FilePath.join dir (System.FilePath.mk component))
    (root / toString scope.uid / toString scope.gid)

/-- Remote record path for one `(scope, storage path)`. -/
def remotePathFor (stateRoot : System.FilePath) (scope : UserScope)
    (path : Provider.Path) : System.FilePath :=
  scopedPath (stateRoot / "remote") scope path

/-- Metadata record path for one `(scope, directory)`: the encoded directory components followed
by `.metadata.json`. -/
def metadataRecordPathFor (stateRoot : System.FilePath) (scope : UserScope)
    (dir : Provider.Path) : System.FilePath :=
  scopedPath (stateRoot / "metadata") scope (dir ++ [Provider.metadataFileName])

private def ioToErrno (err : IO.Error) : Fuse.Errno :=
  match err with
  | .noFileOrDirectory .. => .noent
  | _ => .io

private def readFileMaybe (file : System.FilePath) :
    IO (Except Fuse.Errno ByteArray) := do
  try
    pure (.ok (← IO.FS.readBinFile file))
  catch err =>
    pure (.error (ioToErrno err))

private def writeFile (file : System.FilePath) (bytes : ByteArray) :
    IO (Except Fuse.Errno Unit) := do
  try
    match file.parent with
    | some dir => IO.FS.createDirAll dir
    | none => pure ()
    IO.FS.writeBinFile file bytes
    pure (.ok ())
  catch _ =>
    pure (.error .io)

private def deleteFile (file : System.FilePath) : IO (Except Fuse.Errno Unit) := do
  try
    IO.FS.removeFile file
    pure (.ok ())
  catch err =>
    match err with
    | .noFileOrDirectory .. => pure (.ok ())
    | _ => pure (.error .io)

private def moveFile (oldFile newFile : System.FilePath) :
    IO (Except Fuse.Errno Unit) := do
  try
    match newFile.parent with
    | some dir => IO.FS.createDirAll dir
    | none => pure ()
    IO.FS.rename oldFile newFile
    pure (.ok ())
  catch err =>
    pure (.error (ioToErrno err))

/-- An injectable remote or metadata fault operation. -/
inductive FaultOp where
  | fetchOp
  | putOp
  | deleteOp
  | moveOp
  | metadataOp
  deriving Repr, BEq, Inhabited

namespace FaultOp

/-- The single-token operation name used by the control channel. -/
def name : FaultOp → String
  | .fetchOp => "fetch"
  | .putOp => "put"
  | .deleteOp => "delete"
  | .moveOp => "move"
  | .metadataOp => "metadata"

end FaultOp

private structure FaultState where
  fetchErr : Option Fuse.Errno := none
  putErr : Option Fuse.Errno := none
  deleteErr : Option Fuse.Errno := none
  moveErr : Option Fuse.Errno := none
  metadataErr : Option Fuse.Errno := none

/-- Fixture state: the state root for file-backed records and the mutex-protected fault table. -/
structure Store where
  stateRoot : System.FilePath
  private faults : Std.Mutex FaultState

namespace Store

/-- Create a fixture store rooted at `stateRoot` with no active faults. -/
def new (stateRoot : System.FilePath) : IO Store := do
  let faults ← Std.Mutex.new ({} : FaultState)
  pure { stateRoot := stateRoot, faults := faults }

/-- Set the typed fault returned by one operation until cleared. -/
def setFault (store : Store) (op : FaultOp) (errno : Fuse.Errno) : IO Unit :=
  store.faults.atomically do
    let state ← get
    let state' :=
      match op with
      | .fetchOp => { state with fetchErr := some errno }
      | .putOp => { state with putErr := some errno }
      | .deleteOp => { state with deleteErr := some errno }
      | .moveOp => { state with moveErr := some errno }
      | .metadataOp => { state with metadataErr := some errno }
    set state'

/-- Clear the fault for one operation. -/
def clearFault (store : Store) (op : FaultOp) : IO Unit :=
  store.faults.atomically do
    let state ← get
    let state' :=
      match op with
      | .fetchOp => { state with fetchErr := none }
      | .putOp => { state with putErr := none }
      | .deleteOp => { state with deleteErr := none }
      | .moveOp => { state with moveErr := none }
      | .metadataOp => { state with metadataErr := none }
    set state'

/-- Read the active fault for one operation. -/
def faultFor (store : Store) (op : FaultOp) : IO (Option Fuse.Errno) :=
  store.faults.atomically do
    let state ← get
    pure
      (match op with
      | .fetchOp => state.fetchErr
      | .putOp => state.putErr
      | .deleteOp => state.deleteErr
      | .moveOp => state.moveErr
      | .metadataOp => state.metadataErr)

end Store

/-- Read the current remote record bytes for one `(scope, path)`, or `none` when the record is
absent. A blocking read error other than a missing record is returned as its typed errno. -/
def readRemoteRecord? (store : Store) (scope : UserScope) (path : Provider.Path) :
    IO (Except Fuse.Errno (Option ByteArray)) := do
  match ← readFileMaybe (remotePathFor store.stateRoot scope path) with
  | .ok bytes => pure (.ok (some bytes))
  | .error .noent => pure (.ok none)
  | .error errno => pure (.error errno)

/-- File-backed `RemoteStorage` rooted at `<state-root>/remote` with injectable faults. `fetch`
refuses a record whose size differs from the declared size, and every operation maps a missing
record to `ENOENT` (except `delete`, which is idempotent). -/
def remote (store : Store) : WritableProjection.RemoteStorage :=
  { fetch := fun scope path size => do
      match ← store.faultFor .fetchOp with
      | some errno => pure (.error errno)
      | none =>
        match ← readFileMaybe (remotePathFor store.stateRoot scope path) with
        | .error errno => pure (.error errno)
        | .ok bytes =>
          if UInt64.ofNat bytes.size != size then
            pure (.error .io)
          else
            pure (.ok bytes)
    put := fun scope path bytes => do
      match ← store.faultFor .putOp with
      | some errno => pure (.error errno)
      | none => writeFile (remotePathFor store.stateRoot scope path) bytes
    delete := fun scope path => do
      match ← store.faultFor .deleteOp with
      | some errno => pure (.error errno)
      | none => deleteFile (remotePathFor store.stateRoot scope path)
    move := fun scope oldPath newPath => do
      match ← store.faultFor .moveOp with
      | some errno => pure (.error errno)
      | none =>
        moveFile (remotePathFor store.stateRoot scope oldPath)
          (remotePathFor store.stateRoot scope newPath) }

/-- Write the decimal metadata version record for one `(scope, directory)`. -/
def writeMetadataVersion (store : Store) (scope : UserScope) (dir : Provider.Path)
    (version : UInt64) : IO (Except Fuse.Errno Unit) :=
  writeFile (metadataRecordPathFor store.stateRoot scope dir)
    (toString version ++ "\n").toUTF8

private def trimToken (s : String) : String :=
  let isSpace (c : Char) : Bool := c == ' ' || c == '\n' || c == '\r' || c == '\t'
  let cs := s.toList.dropWhile isSpace
  let cs := cs.reverse.dropWhile isSpace |>.reverse
  String.ofList cs

private def parseU64Token (s : String) : Option UInt64 :=
  if s.isEmpty then
    none
  else if s.toList.all (fun c => c >= '0' && c <= '9') then
    let n := s.toList.foldl (fun acc c => acc * 10 + (c.toNat - 48)) 0
    if n < 18446744073709551616 then some (UInt64.ofNat n) else none
  else
    none

/-- File-backed `MetadataSource` rooted at `<state-root>/metadata` with injectable faults. A
missing record loads as `none`; a record holds one decimal version token. -/
def metadataSource (store : Store) : WritableProjection.MetadataSource :=
  { load := fun scope dir => do
      match ← store.faultFor .metadataOp with
      | some errno => pure (.error errno)
      | none =>
        match ← readFileMaybe (metadataRecordPathFor store.stateRoot scope dir) with
        | .error .noent => pure (.ok none)
        | .error errno => pure (.error errno)
        | .ok bytes =>
          match String.fromUTF8? bytes with
          | none => pure (.error .io)
          | some text =>
            match parseU64Token (trimToken text) with
            | none => pure (.error .io)
            | some version => pure (.ok (some (metadataFor scope dir version))) }

private partial def applyEntries (service : WritableProjection.Service) :
    List Provider.Entry → LeanIn.Task.Async (Except Fuse.Errno Unit)
  | [] => pure (.ok ())
  | entry :: rest => do
    match ← WritableProjection.Service.putBaseEntry service entry with
    | .error errno => pure (.error errno)
    | .ok () => applyEntries service rest

/-- Register the fixture entries through the public `WritableProjection.Service.putBaseEntry`
setup operation. Stops at the first typed setup error. -/
def setup (service : WritableProjection.Service) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  applyEntries service baseEntries

end Fixture

end WritableMounted
