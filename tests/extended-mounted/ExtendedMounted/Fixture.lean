import Std
import Fuse.Mem
import Fuse.Provider
import Fuse.Projection
import LeanInFuseDevice.Backing
import WritableProjection

/-!
# `ExtendedMounted.Fixture`

Deterministic extended-operation fixture trees, file-backed `RemoteStorage`, and file-backed
`MetadataSource` for the mounted servers. Everything is registered through the public
`WritableProjection.Service.putBaseEntry` setup operation, `Fuse.Mem.putBaseEntry`, and public
pure `Fuse` types; no network or clock is read.

Projection fixture entries:

* writable root `/`, mode `0o755`, owner root;
* `ext/` writable directory, mode `0o755`, owner root, with `ext/mutable.txt` (writable `0o644`),
  `ext/readonly.txt` (non-writable `0o444`), `ext/perm-0444.txt` (writable model entry, mode
  `0o444`), `ext/dir-0555/` (writable directory, mode `0o555`), and `ext/deny.txt` (writable
  `0o666`, `.deny .perm` policy);
* `data/` directory with `data/backing.bin`, logical backing id `1`, declared size `262144` bytes,
  mode `0o666`, owner root;
* `cred/` directory, mode `0o755`, owner `1000:100`, with `cred/owned.txt` (`0o644`),
  `cred/policy.txt` (`0o666`, `.deny .perm`), and `cred/dir/` (`0o755`), all owned `1000:100`.

Passthrough fixture entries:

* writable root `/`, mode `0o755`, owner root;
* `backing.txt`, writable backing entry, logical backing id `1`, declared size equal to the host
  backing file size, mode `0o666`, owner root;
* the same `ext/` and `cred/` entries as projection mode, plus `sub/` (writable directory, mode
  `0o755`, owner root).

File-backed storage layout under the server's state root:

* remote records live at `<state-root>/remote/<uid>/<gid>/<encoded storage path>`;
* metadata records live at `<state-root>/metadata/<uid>/<gid>/<encoded directory path>/.metadata.json`.

Storage path components are encoded with `WritableProjection.percentEncodeComponent`. A metadata
record file holds one decimal version token; a directory whose record is absent loads as `none`.
-/

namespace ExtendedMounted

open Fuse
open Fuse.Provider
open Fuse.Projection

namespace Fixture

/-- Initial bytes of the writable fixture `ext/mutable.txt`. -/
def mutableBytes : ByteArray := "extended mutable initial\n".toUTF8

/-- Bytes of the read-only fixture `ext/readonly.txt`. -/
def readonlyBytes : ByteArray := "extended readonly initial\n".toUTF8

/-- Bytes of the writable model entry with mode `0o444`: `ext/perm-0444.txt`. -/
def perm0444Bytes : ByteArray := "extended permission 0444\n".toUTF8

/-- Bytes of the policy-denied fixture `ext/deny.txt`. -/
def denyBytes : ByteArray := "extended policy deny entry\n".toUTF8

/-- Bytes of the credential-owned fixture `cred/owned.txt`. -/
def credOwnedBytes : ByteArray := "extended credential owner\n".toUTF8

/-- Bytes of the credential-policy fixture `cred/policy.txt`. -/
def credPolicyBytes : ByteArray := "extended credential policy\n".toUTF8

/-- Path of the data directory `data`. -/
def dataDir : Provider.Path := ["data"]

/-- Path of the backing fixture `data/backing.bin`. -/
def backingPath : Provider.Path := ["data", "backing.bin"]

/-- Logical backing id of `data/backing.bin`. -/
def backingLogicalId : Int32 := 1

/-- Declared size of `data/backing.bin` in bytes (256 KiB). -/
def backingSize : UInt64 := 262144

/-- Resolve a model logical backing id key (encoded through `Backing.logicalIdKey`) to its fixture
storage path. Returns `none` for an unknown key. -/
def storagePathForKey? (key : UInt64) : Option Provider.Path :=
  if key == LeanInFuseDevice.Backing.logicalIdKey backingLogicalId then
    some backingPath
  else
    none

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
    (uid : UInt32) (gid : UInt32) (writable : Bool) (openPolicy : OpenPolicy) :
    Provider.Entry :=
  { path := path
    kind := .virtual { version := 1, data := bytes }
    attr := fileAttr (UInt64.ofNat bytes.size) mode uid gid
    openPolicy := openPolicy
    writable := writable }

private def backingEntryOf (path : Provider.Path) (logicalId : Int32) (size : UInt64)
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

/-- Writable directory entry for `ext`, mode `0o755`, owner root. -/
def extEntry : Provider.Entry :=
  directoryEntry ["ext"] 493 0 0 true

/-- Writable virtual entry for `ext/mutable.txt`, mode `0o644`, owner root. -/
def mutableEntry : Provider.Entry :=
  virtualEntryOf ["ext", "mutable.txt"] mutableBytes 420 0 0 true .mode

/-- Non-writable virtual entry for `ext/readonly.txt`, mode `0o444`, owner root. -/
def readonlyEntry : Provider.Entry :=
  virtualEntryOf ["ext", "readonly.txt"] readonlyBytes 292 0 0 false .mode

/-- Writable virtual entry for `ext/perm-0444.txt` with mode `0o444`, owner root. -/
def perm0444Entry : Provider.Entry :=
  virtualEntryOf ["ext", "perm-0444.txt"] perm0444Bytes 292 0 0 true .mode

/-- Writable directory entry for `ext/dir-0555` with mode `0o555`, owner root. -/
def dir0555Entry : Provider.Entry :=
  directoryEntry ["ext", "dir-0555"] 365 0 0 true

/-- Writable virtual entry for `ext/deny.txt`, mode `0o666`, `.deny .perm` policy. -/
def denyEntry : Provider.Entry :=
  virtualEntryOf ["ext", "deny.txt"] denyBytes 438 0 0 true (.deny .perm)

/-- Writable directory entry for `data`, mode `0o755`, owner root. -/
def dataEntry : Provider.Entry :=
  directoryEntry dataDir 493 0 0 true

/-- Backing entry for `data/backing.bin`, logical id 1, declared size 256 KiB, mode `0o666`. -/
def backingEntry : Provider.Entry :=
  backingEntryOf backingPath backingLogicalId backingSize 438 0 0

/-- Writable directory entry for `cred`, mode `0o755`, owner `1000:100`. -/
def credEntry : Provider.Entry :=
  directoryEntry ["cred"] 493 1000 100 true

/-- Writable virtual entry for `cred/owned.txt`, mode `0o644`, owner `1000:100`. -/
def credOwnedEntry : Provider.Entry :=
  virtualEntryOf ["cred", "owned.txt"] credOwnedBytes 420 1000 100 true .mode

/-- Writable virtual entry for `cred/policy.txt`, mode `0o666`, owner `1000:100`, `.deny .perm`
policy. -/
def credPolicyEntry : Provider.Entry :=
  virtualEntryOf ["cred", "policy.txt"] credPolicyBytes 438 1000 100 true (.deny .perm)

/-- Writable directory entry for `cred/dir`, mode `0o755`, owner `1000:100`. -/
def credDirEntry : Provider.Entry :=
  directoryEntry ["cred", "dir"] 493 1000 100 true

/-- The complete base fixture tree in registration order. -/
def baseEntries : List Provider.Entry :=
  [ rootEntry
  , extEntry
  , mutableEntry
  , readonlyEntry
  , perm0444Entry
  , dir0555Entry
  , denyEntry
  , dataEntry
  , backingEntry
  , credEntry
  , credOwnedEntry
  , credPolicyEntry
  , credDirEntry ]

/-- Path of the passthrough backing fixture `backing.txt`. -/
def backingPassthroughPath : Provider.Path := ["backing.txt"]

/-- Writable directory entry for `sub`, mode `0o755`, owner root. -/
def subEntry : Provider.Entry :=
  directoryEntry ["sub"] 493 0 0 true

/-- Writable backing entry for `backing.txt`, logical id `1`, declared size `size`, mode `0o666`,
owner root. -/
def passthroughBackingEntry (size : UInt64) : Provider.Entry :=
  { path := backingPassthroughPath
    kind := .backing backingLogicalId
    attr := fileAttr size 438 0 0
    openPolicy := .mode
    writable := true }

/-- The passthrough fixture tree in registration order: the writable root, the writable backing
entry `backing.txt` with the supplied declared size, the extended-operation `ext/` entries, the
`cred/` entries, and `sub/`. -/
def passthroughEntries (backingSize : UInt64) : List Provider.Entry :=
  [ rootEntry
  , passthroughBackingEntry backingSize
  , extEntry
  , mutableEntry
  , readonlyEntry
  , perm0444Entry
  , dir0555Entry
  , denyEntry
  , credEntry
  , credOwnedEntry
  , credPolicyEntry
  , credDirEntry
  , subEntry ]

/-- Build the in-memory `Fuse.Mem` state for the passthrough mixed tree. -/
def passthroughState (backingSize : UInt64) : Fuse.Mem.State :=
  (passthroughEntries backingSize).foldl Fuse.Mem.putBaseEntry Fuse.Mem.empty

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

/-- Fixture state: the state root for file-backed records. -/
structure Store where
  stateRoot : System.FilePath

namespace Store

/-- Create a fixture store rooted at `stateRoot`. -/
def new (stateRoot : System.FilePath) : IO Store :=
  pure { stateRoot := stateRoot }

end Store

/-- File-backed `RemoteStorage` rooted at `<state-root>/remote`. `fetch` refuses a record whose
size differs from the declared size, and every operation maps a missing record to `ENOENT`
(except `delete`, which is idempotent). -/
def remote (store : Store) : WritableProjection.RemoteStorage :=
  { fetch := fun scope path size => do
      match ← readFileMaybe (remotePathFor store.stateRoot scope path) with
      | .error errno => pure (.error errno)
      | .ok bytes =>
        if UInt64.ofNat bytes.size != size then
          pure (.error .io)
        else
          pure (.ok bytes)
    put := fun scope path bytes => writeFile (remotePathFor store.stateRoot scope path) bytes
    delete := fun scope path => deleteFile (remotePathFor store.stateRoot scope path)
    move := fun scope oldPath newPath =>
      moveFile (remotePathFor store.stateRoot scope oldPath)
        (remotePathFor store.stateRoot scope newPath) }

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

/-- File-backed `MetadataSource` rooted at `<state-root>/metadata`. A missing record loads as
`none`; a record holds one decimal version token. -/
def metadataSource (store : Store) : WritableProjection.MetadataSource :=
  { load := fun scope dir => do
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

end ExtendedMounted
