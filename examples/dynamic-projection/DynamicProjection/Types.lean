import Fuse.Provider

/-!
# `DynamicProjection.Types`

Configuration, layout specs, injected dependencies, observable records, and the deterministic
per-scope content-cache path layout.

The cache root contains a `users` directory; each user scope owns
`<cacheRoot>/users/<uid>/<gid>/content/`. A storage path's components are percent-encoded with
uppercase `%XX` for every UTF-8 byte outside `[A-Za-z0-9._-]`. The last component carries a `~v`
version suffix; `~` is never produced by the component encoding, so a versioned file name cannot
collide with a directory component of another path. Different scopes, paths, and versions
therefore map to distinct cache files.
-/

namespace DynamicProjection

open Fuse
open Fuse.Projection
open Fuse.Provider

/-- Projector configuration: the cache root and the width of the blocking pool. -/
structure Config where
  /-- Root directory holding the per-scope cache trees. Must be non-empty. -/
  cacheRoot : System.FilePath
  /-- Number of blocking pool workers used for refreshes. Must be positive. -/
  blockingWorkers : Nat := 2
  deriving Repr, BEq, Inhabited

/-- Whether the configuration has a positive blocking width and a non-empty cache root. -/
def Config.valid (config : Config) : Bool :=
  config.blockingWorkers > 0 && !config.cacheRoot.toString.isEmpty

/-- The directory under the cache root holding every user scope tree. -/
def Config.usersDir (config : Config) : System.FilePath :=
  config.cacheRoot / "users"

/-- The persistent cache directory for one user scope:
`<cacheRoot>/users/<decimal uid>/<decimal gid>/`. -/
def Config.scopeDir (config : Config) (scope : UserScope) : System.FilePath :=
  config.usersDir / toString scope.uid / toString scope.gid

/-- Percent-encode every UTF-8 byte of a path component outside `[A-Za-z0-9._-]` as `%XX` with
uppercase hexadecimal digits. Safe bytes are copied literally, so the mapping is injective and no
component can contain a path separator. -/
def percentEncodeComponent (component : String) : String :=
  let hexDigit (n : Nat) : Char :=
    if n < 10 then Char.ofNat (48 + n) else Char.ofNat (55 + n)
  String.ofList (component.toUTF8.toList.flatMap fun byte =>
    let n := byte.toNat
    let safe :=
      (n >= 0x41 && n <= 0x5A) ||
      (n >= 0x61 && n <= 0x7A) ||
      (n >= 0x30 && n <= 0x39) ||
      n == 0x2E || n == 0x5F || n == 0x2D
    if safe then
      [Char.ofNat n]
    else
      ['%', hexDigit (n / 16), hexDigit (n % 16)])

/-- The cache path components below a scope's cache directory for a storage path and content
version: `content/<encoded parent components...>/<encoded leaf>~v<version>`. Non-normal and root
paths have no cache file. -/
def contentCacheParts? (path : Provider.Path) (version : UInt64) :
    Option (List String) :=
  if !Provider.Path.isNormal path || path.isEmpty then
    none
  else
    match (path.map percentEncodeComponent).reverse with
    | [] => none
    | last :: restRev =>
      let dirs := restRev.reverse
      some ("content" :: dirs ++ [s!"{last}~v{version}"])

/-- The content-cache file path for a scope, storage path, and content version. A non-normal or
root path yields `none`. -/
def contentCachePath? (config : Config) (scope : UserScope)
    (path : Provider.Path) (version : UInt64) : Option System.FilePath :=
  match contentCacheParts? path version with
  | none => none
  | some parts =>
    some (parts.foldl
      (fun dir part => dir / System.FilePath.mk part) (config.scopeDir scope))

/-- A projected directory in a layout. -/
structure DirSpec where
  path : Provider.Path
  mode : UInt32 := 0o755
  openPolicy : OpenPolicy := .allow
  deriving Repr, BEq, Inhabited

/-- A projected backing file in a layout: its kernel backing id, declared size, content version,
attributes, and open policy. -/
structure BackingSpec where
  path : Provider.Path
  backingId : Int32
  size : UInt64
  version : UInt64 := 1
  mode : UInt32 := 0o444
  openPolicy : OpenPolicy := .allow
  deriving Repr, BEq, Inhabited

/-- Versioned metadata for a directory in a layout. -/
structure MetadataSpec where
  dir : Provider.Path
  version : UInt64
  fields : List (String × String)
  deriving Repr, BEq, Inhabited

/-- A complete layout of projected directories, backing files, per-directory metadata, and prefix
remaps. -/
structure Layout where
  dirs : List DirSpec := []
  backings : List BackingSpec := []
  metadata : List MetadataSpec := []
  remaps : List RemapRule := []
  deriving Repr, BEq, Inhabited

/-- The synthetic `.metadata.json` path of every directory in the layout. -/
def Layout.metadataPaths (layout : Layout) : List Provider.Path :=
  layout.dirs.map (fun dir => dir.path ++ [Provider.metadataFileName])

/-- The metadata spec for a directory, if one is declared. -/
def Layout.metadataSpec? (layout : Layout) (dir : Provider.Path) :
    Option MetadataSpec :=
  layout.metadata.find? (fun spec => spec.dir == dir)

/-- The directory spec for a path, if one is declared. -/
def Layout.dirSpec? (layout : Layout) (path : Provider.Path) : Option DirSpec :=
  layout.dirs.find? (fun spec => spec.path == path)

/-- The backing spec for a path, if one is declared. -/
def Layout.backingSpec? (layout : Layout) (path : Provider.Path) :
    Option BackingSpec :=
  layout.backings.find? (fun spec => spec.path == path)

/-- A backing content source: maps a scope, storage path, and declared size to bytes or a typed
error. -/
structure Fetcher where
  fetch : UserScope → Provider.Path → UInt64 → IO (Except Fuse.Errno ByteArray)

/-- A metadata source: loads the metadata record for a storage directory in a scope. `none`
leaves the installed metadata unchanged. -/
structure MetadataSource where
  load : UserScope → Provider.Path → IO (Except Fuse.Errno (Option Provider.Metadata))

/-- External backing resources: `acquire` mints a resource handle for an opened backing file, and
`retire` releases it exactly once. -/
structure BackingResources where
  acquire : UserScope → Provider.Path → Int32 → UInt64 → IO Nat
  retire : Nat → IO Unit

/-- Typed projector setup and lifecycle failures. -/
inductive ProjectorError where
  | invalidConfig (detail : String)
  | closed
  deriving Repr, BEq, Inhabited

/-- Human-readable description of a projector error. -/
def ProjectorError.message : ProjectorError → String
  | .invalidConfig detail => s!"invalid configuration: {detail}"
  | .closed => "projector is closed"

/-- Convert a projector error into the typed `IO.Error` thrown by projector entry points. -/
def ProjectorError.toIOError (error : ProjectorError) : IO.Error :=
  IO.userError s!"DynamicProjection: {error.message}"

/-- Observable projector counters. -/
structure Stats where
  fetches : Nat := 0
  cacheHits : Nat := 0
  cacheWrites : Nat := 0
  staleFills : Nat := 0
  metadataLoads : Nat := 0
  retiredHandles : Nat := 0
  retiredBackings : Nat := 0
  refreshes : Nat := 0
  opens : Nat := 0
  releases : Nat := 0
  deriving Repr, BEq, Inhabited

/-- One granted open: its file handle, logical node identifier, logical and storage paths, opened
content version, optional backing id and acquired external resource, and retirement markers. -/
structure OpenRecord where
  scope : UserScope
  fh : UInt64
  nodeId : NodeId
  path : Provider.Path
  storagePath : Provider.Path
  version : UInt64 := 0
  backingId : Option Int32 := none
  resource : Option Nat := none
  resourceRetired : Bool := false
  retired : Bool := false
  deriving Repr, BEq, Inhabited

/-- The external effects of one refresh: the report's changed/removed/invalidated paths mapped onto
layout backing specs, metadata specs, content-cache keys, pending fill targets, retired open
handles, and retired backing resources. -/
structure RefreshEffects where
  generation : UInt64 := 0
  changed : List Provider.Path := []
  removed : List Provider.Path := []
  invalidatedCache : List Provider.Path := []
  invalidatedCacheKeys : List (Provider.Path × UInt64) := []
  changedBackings : List BackingSpec := []
  removedBackings : List BackingSpec := []
  metadataChanged : List Provider.Path := []
  metadataUpdated : List MetadataSpec := []
  metadataRemoved : List Provider.Path := []
  pendingFills : List (Provider.Path × UInt64) := []
  pendingFillGeneration : UInt64 := 0
  retiredHandles : List UInt64 := []
  retiredBackings : List Nat := []
  deriving Repr, BEq, Inhabited

/-- The result of a generation-checked cache fill: whether it was accepted, the snapshot
generation observed, and the cache-file write outcome. -/
structure FillResult where
  accepted : Bool := false
  generation : UInt64 := 0
  written : Bool := false
  cachePath : Option System.FilePath := none
  deriving Repr, BEq, Inhabited

end DynamicProjection
