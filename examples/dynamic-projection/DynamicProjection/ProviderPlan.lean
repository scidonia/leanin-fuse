import DynamicProjection.Types

/-!
# `DynamicProjection.ProviderPlan`

Pure conversion of a `Layout` into a per-scope `Fuse.Provider.State`: the root directory entry,
one base entry per `DirSpec` and `BackingSpec`, layout remap rules, and scope-keyed metadata
records from `MetadataSpec`s. No `.metadata.json` path is ever emitted as a stored entry; the
synthetic metadata paths are provided by `Layout.metadataPaths` and resolved by the provider's
virtual metadata semantics.
-/

namespace DynamicProjection

open Fuse
open Fuse.Projection
open Fuse.Provider

namespace ProviderPlan

/-- The root directory entry: inode 1, mode `0o755`, link count 2, owner root, mode-based open
policy. -/
def rootEntry : Provider.Entry :=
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

private def isMetadataPath (path : Provider.Path) : Bool :=
  match path.reverse with
  | name :: _ => name == Provider.metadataFileName
  | [] => false

private def dirEntry (scope : UserScope) (spec : DirSpec) : Provider.Entry :=
  { path := spec.path
    kind := .directory
    attr :=
      { ino := 0
        size := 0
        mode := spec.mode
        nlink := 2
        uid := scope.uid
        gid := scope.gid
        mtime := 0
        mtimeNsec := 0 }
    openPolicy := spec.openPolicy }

private def backingEntry (scope : UserScope) (spec : BackingSpec) : Provider.Entry :=
  { path := spec.path
    kind := .backing spec.backingId
    attr :=
      { ino := 0
        size := spec.size
        mode := spec.mode
        nlink := 1
        uid := scope.uid
        gid := scope.gid
        mtime := 0
        mtimeNsec := 0 }
    openPolicy := spec.openPolicy
    contentVersion := spec.version }

private def metadataRecordOf (scope : UserScope) (spec : MetadataSpec) :
    Provider.MetadataRecord :=
  { scope := scope
    path := spec.dir
    metadata :=
      { version := spec.version
        entries := spec.fields } }

/-- Convert `layout` into a provider state scoped to `scope`. The root entry is always present;
stored directory and backing specs are added as base entries (empty-path specs and metadata paths
are skipped), remap rules are carried over, and each metadata spec becomes one scope-keyed
metadata record. No stored `.metadata.json` entries and no cache entries are emitted. -/
def ofLayout (layout : Layout) (scope : UserScope) : Provider.State :=
  let withDirs :=
    layout.dirs.foldl
      (fun state spec =>
        if spec.path.isEmpty || isMetadataPath spec.path then state
        else Provider.putBaseEntry state (dirEntry scope spec))
      ({ baseEntries := [rootEntry] } : Provider.State)
  let withBackings :=
    layout.backings.foldl
      (fun state spec =>
        if spec.path.isEmpty || isMetadataPath spec.path then state
        else Provider.putBaseEntry state (backingEntry scope spec))
      withDirs
  { withBackings with
      remaps := layout.remaps
      metadata := layout.metadata.map (metadataRecordOf scope)
      cache := [] }

end ProviderPlan

end DynamicProjection
