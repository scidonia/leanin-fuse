import Fuse.Mem
import Fuse.Provider

/-!
# `DynamicMounted.Fixture`

Deterministic mounted fixture provider profiles over `Fuse.Mem` with virtual files and per-scope
metadata. The base profile has root directory `dir` containing `keep.txt`, `change.txt` (v1) and
`remove.txt`, with root metadata v1 for both scopes and `dir` metadata v1. The changed profile
adds root `added.txt`, keeps `dir/keep.txt`, changes `dir/change.txt` to v2, removes
`dir/remove.txt`, and updates only the primary scope's `dir` metadata to version 2 while the
secondary scope keeps v1. Entry invalidations for the changed/removed paths target the `dir`
directory inode, leaving concurrent root listings independent of the refresh notification write.
-/

namespace DynamicMounted

open Fuse
open Fuse.Provider
open Fuse.Projection

/-- The primary mounted-request scope used for refresh and cache control. -/
def primaryScope : UserScope := { uid := 0, gid := 0 }

/-- A secondary observation scope whose metadata stays at version 1 across primary refreshes. -/
def secondaryScope : UserScope := { uid := 1000, gid := 2000 }

def keepBytes : ByteArray := "keep-v1\n".toUTF8
def changeV1Bytes : ByteArray := "change-v1\n".toUTF8
def changeV2Bytes : ByteArray := "change-v2-extended\n".toUTF8
def removeV1Bytes : ByteArray := "remove-v1\n".toUTF8
def addedV1Bytes : ByteArray := "added-v1\n".toUTF8

private def rootEntry : Entry :=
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

private def dirEntry (path : Path) : Entry :=
  { path := path
    kind := .directory
    attr :=
      { ino := 0
        size := 0
        mode := 0x1ed
        nlink := 2
        uid := 0
        gid := 0
        mtime := 0
        mtimeNsec := 0 }
    openPolicy := .mode }

private def virtualEntry (path : Path) (version : UInt64) (data : ByteArray) : Entry :=
  { path := path
    kind := .virtual { version := version, data := data }
    attr :=
      { ino := 0
        size := UInt64.ofNat data.size
        mode := 0x1a4
        nlink := 1
        uid := 0
        gid := 0
        mtime := 0
        mtimeNsec := 0 }
    openPolicy := .mode }

private def keepEntry : Entry := virtualEntry ["dir", "keep.txt"] 1 keepBytes
private def changeV1Entry : Entry := virtualEntry ["dir", "change.txt"] 1 changeV1Bytes
private def changeV2Entry : Entry := virtualEntry ["dir", "change.txt"] 2 changeV2Bytes
private def removeEntry : Entry := virtualEntry ["dir", "remove.txt"] 1 removeV1Bytes
private def addedEntry : Entry := virtualEntry ["added.txt"] 1 addedV1Bytes
private def dirEntryPath : Entry := dirEntry ["dir"]

private def metaRootBase : Metadata :=
  { version := 1, entries := [("directory", "/"), ("state", "base")] }

private def metaDirBase : Metadata :=
  { version := 1, entries := [("directory", "dir"), ("state", "base")] }

private def metaDirChanged : Metadata :=
  { version := 2, entries := [("directory", "dir"), ("state", "changed")] }

private def metaRootSecondary : Metadata :=
  { version := 1, entries := [("directory", "/"), ("scope", "secondary")] }

private def metaDirSecondary : Metadata :=
  { version := 1, entries := [("directory", "dir"), ("scope", "secondary")] }

private def metadataRecord (scope : UserScope) (path : Path) (metadata : Metadata) :
    MetadataRecord :=
  { scope := scope, path := path, metadata := metadata }

/-- The base provider profile before any refresh. -/
def baseProvider : Provider.State :=
  { baseEntries := [rootEntry, dirEntryPath, keepEntry, changeV1Entry, removeEntry]
    metadata :=
      [ metadataRecord primaryScope [] metaRootBase
      , metadataRecord primaryScope ["dir"] metaDirBase
      , metadataRecord secondaryScope [] metaRootSecondary
      , metadataRecord secondaryScope ["dir"] metaDirSecondary ] }

/-- The changed provider profile installed by one refresh: root `added.txt` present,
`dir/change.txt` v2, `dir/remove.txt` absent, and only the primary `dir` metadata advanced to
version 2. -/
def changedProvider : Provider.State :=
  { baseEntries := [rootEntry, dirEntryPath, keepEntry, changeV2Entry, addedEntry]
    metadata :=
      [ metadataRecord primaryScope [] metaRootBase
      , metadataRecord primaryScope ["dir"] metaDirChanged
      , metadataRecord secondaryScope [] metaRootSecondary
      , metadataRecord secondaryScope ["dir"] metaDirSecondary ] }

/-- Build the initial `Fuse.Mem.State` with snapshots installed for both the primary and
secondary scopes at generation 0. -/
def initialState : Fuse.Mem.State :=
  let state0 : Fuse.Mem.State := { Fuse.Mem.empty with provider := baseProvider }
  let state1 :=
    Fuse.Mem.installSnapshot state0
      (Provider.Snapshot.ofState baseProvider primaryScope 0)
  Fuse.Mem.installSnapshot state1
    (Provider.Snapshot.ofState baseProvider secondaryScope 0)

end DynamicMounted
