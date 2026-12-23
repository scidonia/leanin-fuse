import CachedProjection
import Fuse.Mem
import Fuse.Provider
import Fuse.Projection
import LeanInFuseDevice.Backing

/-!
# `MountedProjection.Fixture`

Deterministic fixture tree, logical-to-storage binding table, and injected fetcher / metadata
source for the mounted cached-projection server. Everything is built through the public
`CachedProjection.Service` setup operations and the public pure `Fuse` types; no network and no
host backing files are required.

Stable fixture constants:

* `backing.bin` — backing entry, logical id `1`, declared size `262144` bytes (a sizeable backing
  file for later throughput measurements).
* `small.bin` — backing entry, logical id `2`, declared size `64` bytes.
* `fail-fetch.bin` — backing entry, logical id `3`, declared size `64` bytes; the fetcher returns
  the typed error `.io` for this storage path.
* `shadowed.txt` — base backing entry logical id `4` (declared size `128` bytes), overridden by a
  shadow virtual entry with bytes `shadowed virtual content\n`.
* `virtual.txt` — virtual file with bytes `mounted projection virtual file\n`, mode `0444`.
* `docs` — directory; `docs/readme.txt` is a virtual file with bytes
  `mounted projection docs readme\n`. Every directory has a per-user-scope synthetic
  `.metadata.json` rendered from `MetadataSource` at version `1`.
* `broken-metadata` — directory whose metadata source returns the typed error `.io`.
* `perm.txt` — virtual file with bytes `permission controlled virtual content\n`, base attributes
  mode `0o400` (`256`), uid `1000`, gid `100`. Control commands can install shadow attributes for
  presets `a` (same as base) and `b` (mode `0o444` = `292`, uid `2000`, gid `200`), or arbitrary
  mode/uid/gid, changing the effective permission between opens.
* `alias` — remap rule `alias -> docs`: logical paths under `alias` resolve to the storage paths
  under `docs` (so `alias/readme.txt` and `alias/.metadata.json` are the `docs` virtual entries).
  A directory base entry also names `alias` at the root so directory listings show the remapped
  entry even though resolution rewrites it to `docs`.
* `fail-fetch.bin` and `broken-metadata` are the deterministic error fixtures named above.

Fetched backing bytes are a deterministic function of the request scope `(uid, gid)`, storage
path, and declared size: byte `i` is `(seed + 17 * i + 1) % 251`, where the seed folds the scope and
the storage path label. Metadata content is the compact JSON of `Metadata` with entries
`directory`, `generated-for` (`uid=<uid>,gid=<gid>`), and `metadata-version` (`<version>`).
-/

namespace MountedProjection

open Fuse
open Fuse.Provider
open Fuse.Projection
open LeanInFuseDevice

namespace Fixture

/-- Logical backing id of the sizeable backing fixture `backing.bin`. -/
def backingLargeId : Int32 := 1

/-- Storage/logical path of the sizeable backing fixture. -/
def backingLargePath : Provider.Path := ["backing.bin"]

/-- Declared size of `backing.bin` in bytes. -/
def backingLargeSize : UInt64 := 262144

/-- Logical backing id of the small backing fixture `small.bin`. -/
def backingSmallId : Int32 := 2

/-- Storage/logical path of the small backing fixture. -/
def backingSmallPath : Provider.Path := ["small.bin"]

/-- Declared size of `small.bin` in bytes. -/
def backingSmallSize : UInt64 := 64

/-- Logical backing id of the deterministic fetch-failure fixture `fail-fetch.bin`. -/
def fetchFailureId : Int32 := 3

/-- Storage/logical path of the fetch-failure fixture. -/
def fetchFailurePath : Provider.Path := ["fail-fetch.bin"]

/-- Declared size of `fail-fetch.bin` in bytes. -/
def fetchFailureSize : UInt64 := 64

/-- Typed error returned by the fetcher for `fail-fetch.bin`. -/
def fetchFailureErrno : Fuse.Errno := .io

/-- Logical backing id of the base entry at `shadowed.txt` overridden by a virtual shadow entry. -/
def shadowBaseId : Int32 := 4

/-- Path of the shadowed entry: base is backing, effective entry is virtual. -/
def shadowPath : Provider.Path := ["shadowed.txt"]

/-- Declared size of the base backing entry at `shadowed.txt`. -/
def shadowBaseSize : UInt64 := 128

/-- Effective virtual bytes of the shadow entry at `shadowed.txt`. -/
def shadowVirtualBytes : ByteArray := "shadowed virtual content\n".toUTF8

/-- Path of the top-level virtual file `virtual.txt`. -/
def virtualPath : Provider.Path := ["virtual.txt"]

/-- Bytes of `virtual.txt`. -/
def virtualBytes : ByteArray := "mounted projection virtual file\n".toUTF8

/-- Storage/logical directory whose synthetic `.metadata.json` is exercised. -/
def docsDir : Provider.Path := ["docs"]

/-- Path of the virtual file inside `docs`. -/
def docsReadmePath : Provider.Path := ["docs", "readme.txt"]

/-- Bytes of `docs/readme.txt`. -/
def docsReadmeBytes : ByteArray := "mounted projection docs readme\n".toUTF8

/-- Directory whose metadata source returns the typed error `.io`. -/
def metadataFailureDir : Provider.Path := ["broken-metadata"]

/-- Typed error returned by the metadata source for `broken-metadata`. -/
def metadataFailureErrno : Fuse.Errno := .io

/-- Path of the permission-changing virtual fixture `perm.txt`. -/
def permPath : Provider.Path := ["perm.txt"]

/-- Bytes of `perm.txt`. -/
def permVirtualBytes : ByteArray := "permission controlled virtual content\n".toUTF8

/-- Base mode of `perm.txt` (octal `0400`: owner read only). -/
def permBaseMode : UInt32 := 256

/-- Base owner uid of `perm.txt`. -/
def permBaseUid : UInt32 := 1000

/-- Base group gid of `perm.txt`. -/
def permBaseGid : UInt32 := 100

/-- Control shadow-perm preset `b` mode (octal `0444`: read-only for everyone). -/
def permPresetBMode : UInt32 := 292

/-- Control shadow-perm preset `b` owner uid. -/
def permPresetBUid : UInt32 := 2000

/-- Control shadow-perm preset `b` group gid. -/
def permPresetBGid : UInt32 := 200

/-- Prefix remap source for the alias directory. -/
def remapSource : Provider.Path := ["alias"]

/-- Prefix remap target; `alias/...` resolves to `docs/...`. -/
def remapTarget : Provider.Path := ["docs"]

/-- Logical backing id to storage path bindings used by each user scope's `openBacking`. -/
def backingBindings : List (Int32 × Provider.Path) :=
  [ (backingLargeId, backingLargePath)
  , (backingSmallId, backingSmallPath)
  , (fetchFailureId, fetchFailurePath)
  , (shadowBaseId, shadowPath) ]

/-- Resolve the unsigned key handed to `Backing.Platform.openBacking` back to the fixture's
storage path. -/
def storagePathForKey? (key : UInt64) : Option Provider.Path :=
  match backingBindings.find? (fun binding =>
      Backing.logicalIdKey binding.1 == key) with
  | some binding => some binding.2
  | none => none

/-- The virtual bytes known for a fixture virtual path, used when a control command installs a
shadow entry with changed permission attributes. -/
def virtualContentFor? : Provider.Path → Option ByteArray
  | path =>
    if path == virtualPath then some virtualBytes
    else if path == docsReadmePath then some docsReadmeBytes
    else if path == shadowPath then some shadowVirtualBytes
    else if path == permPath then some permVirtualBytes
    else none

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

/-- A read-only regular virtual entry with explicit attributes and default mode policy. -/
def virtualEntry (path : Provider.Path) (bytes : ByteArray) (mode : UInt32)
    (uid : UInt32) (gid : UInt32) : Provider.Entry :=
  { path := path
    kind := .virtual { version := 1, data := bytes }
    attr := fileAttr (UInt64.ofNat bytes.size) mode uid gid
    openPolicy := .mode }

private def virtualEntryDefault (path : Provider.Path) (bytes : ByteArray) : Provider.Entry :=
  virtualEntry path bytes 292 0 0 -- 0o444, owned by root

private def backingEntry (path : Provider.Path) (logicalId : Int32) (size : UInt64) :
    Provider.Entry :=
  { path := path
    kind := .backing logicalId
    attr := fileAttr size 292 0 0 -- 0o444, owned by root
    openPolicy := .mode }

private def directoryEntry (path : Provider.Path) : Provider.Entry :=
  { path := path
    kind := .directory
    attr := dirAttr 493 0 0 -- 0o755
    openPolicy := .mode }

private def baseEntries : List Provider.Entry :=
  [ directoryEntry docsDir
  , directoryEntry remapSource
  , virtualEntryDefault docsReadmePath docsReadmeBytes
  , virtualEntryDefault virtualPath virtualBytes
  , backingEntry backingLargePath backingLargeId backingLargeSize
  , backingEntry backingSmallPath backingSmallId backingSmallSize
  , backingEntry fetchFailurePath fetchFailureId fetchFailureSize
  , backingEntry shadowPath shadowBaseId shadowBaseSize
  , directoryEntry metadataFailureDir
  , virtualEntry permPath permVirtualBytes permBaseMode permBaseUid permBaseGid ]

private def shadowEntries : List Provider.Entry :=
  [ virtualEntryDefault shadowPath shadowVirtualBytes ]

private def remapRules : List Provider.RemapRule :=
  [ { source := remapSource, target := remapTarget } ]

/-- A stable human-readable label for a storage directory in metadata content. -/
def pathLabel (path : Provider.Path) : String :=
  if path.isEmpty then "/"
  else String.intercalate "/" path

/-- Deterministic metadata for one `(scope, directory, version)`: entries `directory`,
`generated-for`, and `metadata-version`, sorted by the provider's JSON renderer. -/
def metadataFor (scope : UserScope) (dir : Provider.Path) (version : UInt64) :
    Provider.Metadata :=
  { version := version
    entries :=
      [ ("directory", pathLabel dir)
      , ("generated-for", s!"uid={scope.uid},gid={scope.gid}")
      , ("metadata-version", toString version) ] }

private def pathSeed (scope : UserScope) (path : Provider.Path) : Nat :=
  let label := String.intercalate "/" path
  let start := (scope.uid.toNat * 131 + scope.gid.toNat * 17 + 7) % 251
  label.toList.foldl (fun acc c => (acc * 33 + c.toNat) % 251) start

/-- Deterministic fetched bytes for one scope, storage path, and declared size. -/
def fetchBytes (scope : UserScope) (path : Provider.Path) (size : UInt64) : ByteArray :=
  let seed := pathSeed scope path
  let n := size.toNat
  ByteArray.mk (Array.ofFn (n := n) fun i => UInt8.ofNat ((seed + i.val * 17 + 1) % 251))

/-- Deterministic cache-miss fetcher: `fail-fetch.bin` returns the typed error; every other
storage path returns exact-size bytes derived from the scope, path, and declared size. -/
def fetcher : CachedProjection.Fetcher :=
  { fetch := fun scope storagePath size => do
      if storagePath == fetchFailurePath then
        pure (.error fetchFailureErrno)
      else
        pure (.ok (fetchBytes scope storagePath size)) }

/-- Per-`(scope, directory)` metadata version overrides installed by the control channel. A
directory without an override defaults to version `1`. -/
structure MetadataStore where
  private overrides : Std.Mutex (List ((UserScope × Provider.Path) × UInt64))

namespace MetadataStore

/-- Create an empty metadata version store (every directory defaults to version 1). -/
def new : IO MetadataStore := do
  let overrides ← Std.Mutex.new ([] : List ((UserScope × Provider.Path) × UInt64))
  pure { overrides }

/-- The current metadata version for `(scope, dir)`, defaulting to `1`. -/
def versionFor (store : MetadataStore) (scope : UserScope) (dir : Provider.Path) :
    IO UInt64 :=
  store.overrides.atomically do
    let current ← get
    let found :=
      current.find? (fun entry => entry.1.1 == scope && entry.1.2 == dir)
    pure ((found.map (fun entry => entry.2)).getD 1)

/-- Set the metadata version for `(scope, dir)` so subsequent metadata-source loads return the
updated deterministic record. -/
def setVersion (store : MetadataStore) (scope : UserScope) (dir : Provider.Path)
    (version : UInt64) : IO Unit :=
  store.overrides.atomically do
    let current ← get
    let filtered :=
      current.filter (fun entry => !(entry.1.1 == scope && entry.1.2 == dir))
    set (filtered ++ [((scope, dir), version)])

end MetadataStore

/-- Deterministic metadata source: `broken-metadata` returns the typed error; every other storage
directory returns per-scope metadata derived from the scope, directory, and the store's current
version (default `1`, updated by control `metadata` commands). -/
def metadataSource (store : MetadataStore) : CachedProjection.MetadataSource :=
  { load := fun scope dir => do
      if dir == metadataFailureDir then
        pure (.error metadataFailureErrno)
      else
        let version ← MetadataStore.versionFor store scope dir
        pure (.ok (some (metadataFor scope dir version))) }

private partial def applyBaseEntries (service : CachedProjection.Service) :
    List Provider.Entry → LeanIn.Task.Async (Except Fuse.Errno Unit)
  | [] => pure (.ok ())
  | entry :: rest => do
    match ← CachedProjection.Service.putBaseEntry service entry with
    | .error errno => pure (.error errno)
    | .ok () => applyBaseEntries service rest

private partial def applyShadowEntries (service : CachedProjection.Service) :
    List Provider.Entry → LeanIn.Task.Async (Except Fuse.Errno Unit)
  | [] => pure (.ok ())
  | entry :: rest => do
    match ← CachedProjection.Service.putShadowEntry service entry with
    | .error errno => pure (.error errno)
    | .ok () => applyShadowEntries service rest

private partial def applyRemapRules (service : CachedProjection.Service) :
    List Provider.RemapRule → LeanIn.Task.Async (Except Fuse.Errno Unit)
  | [] => pure (.ok ())
  | rule :: rest => do
    match ← CachedProjection.Service.putRemap service rule with
    | .error errno => pure (.error errno)
    | .ok () => applyRemapRules service rest

/-- Register the complete fixture tree through public `CachedProjection.Service` setup
operations: base entries, the virtual shadow at `shadowed.txt`, and the `alias -> docs` remap
rule. Stops at the first typed setup error. -/
def setup (service : CachedProjection.Service) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  match ← applyBaseEntries service baseEntries with
  | .error errno => pure (.error errno)
  | .ok () =>
    match ← applyShadowEntries service shadowEntries with
    | .error errno => pure (.error errno)
    | .ok () => applyRemapRules service remapRules

end Fixture

end MountedProjection
