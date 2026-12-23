import Fuse
import Fuse.Provider
import Std

/-!
# `fuse-dynamic-check`

Deterministic in-process checks for the public immutable `Fuse.Provider` snapshot surface:
indexed lookup, resolution, listing, and content-version queries against the static provider
model, deterministic metadata shadowing, and bounded per-directory work on a large state. Each
check group is named by its requirement ID; states, snapshots, scopes, entries, metadata, remaps,
policies, and cache records are constructed as plain values, and every observed result is
compared relationally against the constructed source values or the static operation.
-/

namespace FuseDynamicCheck

open Fuse
open Fuse.Projection
open Fuse.Provider

structure CheckCase where
  label : String
  passed : Bool
  detail : String

structure CheckGroup where
  name : String
  cases : List CheckCase

def checkBool (label : String) (condition : Bool) : CheckCase :=
  { label, passed := condition, detail := if condition then "" else "expected true, observed false" }

def checkEq [BEq α] [Repr α] (label : String) (expected observed : α) : CheckCase :=
  if expected == observed then
    { label, passed := true, detail := "" }
  else
    { label, passed := false
      detail := s!"expected {repr expected}, observed {repr observed}" }

def failCase (label : String) (detail : String) : CheckCase :=
  { label, passed := false, detail }

def runGroups (groups : List CheckGroup) : IO Bool := do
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
    if groupFailures == 0 then
      IO.println s!"ok   {group.name} ({count} cases)"
    else
      IO.println s!"FAIL {group.name} ({groupFailures}/{count} cases failed)"
  if failures == 0 then
    IO.println s!"all checks passed ({total} cases)"
    pure true
  else
    IO.println s!"{failures} of {total} checks failed"
    pure false

def bytesOf (xs : List Nat) : ByteArray :=
  ByteArray.mk (xs.map (fun n => UInt8.ofNat n)).toArray

def dirAttr (ino mtime : UInt64) : NodeAttr :=
  { ino := ino, size := 0, mode := 0x1ed, nlink := 2, uid := 0, gid := 0,
    mtime := mtime, mtimeNsec := 0 }

def backingAttr (ino size mtime : UInt64) : NodeAttr :=
  { ino := ino, size := size, mode := 0x124, nlink := 1, uid := 1000, gid := 2000,
    mtime := mtime, mtimeNsec := 0 }

def strictlyAscending : List DirEntry → Bool
  | [] => true
  | [_] => true
  | a :: b :: rest =>
    match String.compare a.name b.name with
    | .lt => strictlyAscending (b :: rest)
    | _ => false

def metadataEntry : DirEntry := { name := metadataFileName, kind := EntryKind.virtual }

def metadataCount (entries : List DirEntry) : Nat :=
  (entries.filter (fun entry => entry.name == metadataFileName)).length

def checkListResultEq (label : String) (expected observed : Except Errno (List DirEntry)) :
    CheckCase :=
  match expected, observed with
  | .ok expectedEntries, .ok observedEntries => checkEq label expectedEntries observedEntries
  | .error expectedErrno, .error observedErrno => checkEq label expectedErrno observedErrno
  | _, _ => failCase label s!"expected {repr expected}, observed {repr observed}"

-- DYN3 ------------------------------------------------------------------------------------------

def dyn3Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let scopeB : UserScope := { uid := 1001, gid := 2001 }
  let rootEntry : Entry :=
    { path := [], kind := .directory, attr := dirAttr 1 1 }
  let storeEntry : Entry :=
    { path := ["store"], kind := .directory, attr := dirAttr 10 2 }
  let aBaseAttr := backingAttr 11 500 10
  let aBaseEntry : Entry :=
    { path := ["store", "a-base"], kind := .backing 7, attr := aBaseAttr,
      contentVersion := 7 }
  let bShadowBaseEntry : Entry :=
    { path := ["store", "b-shadow"], kind := .backing 80, attr := backingAttr 12 100 11,
      contentVersion := 8 }
  let bShadowAttr := backingAttr 22 90 21
  let bShadowEntry : Entry :=
    { path := ["store", "b-shadow"], kind := .backing 88, attr := bShadowAttr,
      contentVersion := 9 }
  let subEntry : Entry :=
    { path := ["store", "sub"], kind := .directory, attr := dirAttr 13 3 }
  let deepAttr := backingAttr 14 200 12
  let deepEntry : Entry :=
    { path := ["store", "sub", "deep"], kind := .backing 9, attr := deepAttr,
      contentVersion := 11 }
  let virtualDefaultContent : VirtualContent := { version := 5, data := bytesOf [1, 2, 3] }
  let virtualDefaultAttr := backingAttr 15 3 13
  let virtualDefaultEntry : Entry :=
    { path := ["store", "virtual-default"], kind := .virtual virtualDefaultContent,
      attr := virtualDefaultAttr }
  let virtualExplicitContent : VirtualContent := { version := 5, data := bytesOf [4, 5] }
  let virtualExplicitAttr := backingAttr 16 2 14
  let virtualExplicitEntry : Entry :=
    { path := ["store", "virtual-explicit"], kind := .virtual virtualExplicitContent,
      attr := virtualExplicitAttr, contentVersion := 13 }
  let storedMetaEntry : Entry :=
    { path := ["store", metadataFileName], kind := .backing 20, attr := backingAttr 17 60 15,
      contentVersion := 20 }
  let otherEntry : Entry :=
    { path := ["other"], kind := .directory, attr := dirAttr 18 4 }
  let otherChildEntry : Entry :=
    { path := ["other", "x"], kind := .backing 21, attr := backingAttr 19 10 16,
      contentVersion := 3 }
  let metaA : Metadata :=
    { version := 4, entries := [("alpha", "first"), ("zeta", "last")] }
  let metaB : Metadata :=
    { version := 9, entries := [("alpha", "second")] }
  let s0 := putBaseEntry ({} : State) rootEntry
  let s1 := putBaseEntry s0 storeEntry
  let s2 := putBaseEntry s1 aBaseEntry
  let s3 := putBaseEntry s2 bShadowBaseEntry
  let s4 := putBaseEntry s3 subEntry
  let s5 := putBaseEntry s4 deepEntry
  let s6 := putBaseEntry s5 virtualDefaultEntry
  let s7 := putBaseEntry s6 virtualExplicitEntry
  let s8 := putBaseEntry s7 storedMetaEntry
  let s9 := putBaseEntry s8 otherEntry
  let s10 := putBaseEntry s9 otherChildEntry
  let s11 := putShadowEntry s10 bShadowEntry
  let s12 := addRemap s11 { source := ["view"], target := ["store"] }
  let s13 := putMetadata s12 scopeA ["store"] metaA
  let s14 := putMetadata s13 scopeB ["store"] metaB
  let s15 := putPolicy s14 ["store", "a-base"] (.deny .perm)
  let stateCore := markCached s15 scopeA ["store", "a-base"] 7
  let stateCachedMeta := markCached stateCore scopeA ["store", metadataFileName] 4
  let stateMismatchedMeta := markCached stateCore scopeA ["store", metadataFileName] 3
  let snapA := Snapshot.ofState stateCore scopeA 5
  let snapB := Snapshot.ofState stateCore scopeB 5
  let snapACached := Snapshot.ofState stateCachedMeta scopeA 7
  let snapAMismatch := Snapshot.ofState stateMismatchedMeta scopeA 7
  let (lookupEntry?, lookupStats) := Snapshot.lookup snapA ["store", "a-base"]
  let (lookupShadow?, _) := Snapshot.lookup snapA ["store", "b-shadow"]
  let (lookupRemapped?, _) := Snapshot.lookup snapA ["view", "a-base"]
  let (lookupStoredMeta?, _) := Snapshot.lookup snapA ["store", metadataFileName]
  let (lookupMissing?, _) := Snapshot.lookup snapA ["store", "missing"]
  let (lookupNonNormal?, _) := Snapshot.lookup snapA ["store", "..", "a-base"]
  let (lookupDir?, _) := Snapshot.lookup snapA ["store"]
  let resolveABaseStatic := resolve stateCore scopeA ["store", "a-base"]
  let resolveABaseSnap := (Snapshot.resolve snapA ["store", "a-base"]).1
  let resolveABaseExpected : Resolution :=
    .found
      { kind := .backing 7, attr := aBaseAttr, openPolicy := .deny .perm }
      .none
  let resolveShadowStatic := resolve stateCore scopeA ["store", "b-shadow"]
  let resolveShadowSnap := (Snapshot.resolve snapA ["store", "b-shadow"]).1
  let resolveRemappedStatic := resolve stateCore scopeA ["view", "a-base"]
  let resolveRemappedSnap := (Snapshot.resolve snapA ["view", "a-base"]).1
  let resolveDeepStatic := resolve stateCore scopeA ["store", "sub", "deep"]
  let resolveDeepSnap := (Snapshot.resolve snapA ["store", "sub", "deep"]).1
  let resolveDeepExpected : Resolution :=
    .found
      { kind := .backing 9, attr := deepAttr, openPolicy := .mode }
      (.fetchBacking ["store", "sub", "deep"] 9 200)
  let resolveMetaStatic := resolve stateCore scopeA ["store", metadataFileName]
  let resolveMetaSnap := (Snapshot.resolve snapA ["store", metadataFileName]).1
  let metaAContent : VirtualContent :=
    { version := 4, data := Metadata.renderJson metaA }
  let metaAAttr : NodeAttr :=
    { ino := 0, size := metaAContent.size, mode := 0x124, nlink := 1,
      uid := scopeA.uid, gid := scopeA.gid, mtime := 4, mtimeNsec := 0 }
  let resolveMetaExpected : Resolution :=
    .found
      { kind := .virtual metaAContent, attr := metaAAttr, openPolicy := .mode }
      (.generateMetadata scopeA ["store"])
  let resolveMetaPendingStatic := resolve stateCore scopeA ["other", metadataFileName]
  let resolveMetaPendingSnap := (Snapshot.resolve snapA ["other", metadataFileName]).1
  let resolveMetaPendingExpected : Resolution :=
    .pending (.generateMetadata scopeA ["other"])
  let resolveVirtualDefaultStatic := resolve stateCore scopeA ["store", "virtual-default"]
  let resolveVirtualDefaultSnap := (Snapshot.resolve snapA ["store", "virtual-default"]).1
  let resolveVirtualExplicitStatic := resolve stateCore scopeA ["store", "virtual-explicit"]
  let resolveVirtualExplicitSnap := (Snapshot.resolve snapA ["store", "virtual-explicit"]).1
  let resolveStoreStatic := resolve stateCore scopeA ["store"]
  let resolveStoreSnap := (Snapshot.resolve snapA ["store"]).1
  let resolveOtherStatic := resolve stateCore scopeA ["other"]
  let resolveOtherSnap := (Snapshot.resolve snapA ["other"]).1
  let resolveNonNormalStatic := resolve stateCore scopeA ["store", "..", "a-base"]
  let resolveNonNormalSnap := (Snapshot.resolve snapA ["store", "..", "a-base"]).1
  let resolveDotStatic := resolve stateCore scopeA ["."]
  let resolveDotSnap := (Snapshot.resolve snapA ["."]).1
  let resolveEmptyCompStatic := resolve stateCore scopeA [""]
  let resolveEmptyCompSnap := (Snapshot.resolve snapA [""]).1
  let resolveMissingStatic := resolve stateCore scopeA ["store", "missing"]
  let resolveMissingSnap := (Snapshot.resolve snapA ["store", "missing"]).1
  let resolveCachedMetaStatic := resolve stateCachedMeta scopeA ["store", metadataFileName]
  let resolveCachedMetaSnap := (Snapshot.resolve snapACached ["store", metadataFileName]).1
  let resolveCachedMetaExpected : Resolution :=
    .found
      { kind := .virtual metaAContent, attr := metaAAttr, openPolicy := .mode }
      .none
  let resolveMismatchMetaStatic := resolve stateMismatchedMeta scopeA ["store", metadataFileName]
  let resolveMismatchMetaSnap := (Snapshot.resolve snapAMismatch ["store", metadataFileName]).1
  let resolveScopeBMetaStatic := resolve stateCore scopeB ["store", metadataFileName]
  let resolveScopeBMetaSnap := (Snapshot.resolve snapB ["store", metadataFileName]).1
  let metaBContent : VirtualContent :=
    { version := 9, data := Metadata.renderJson metaB }
  let metaBAttr : NodeAttr :=
    { ino := 0, size := metaBContent.size, mode := 0x124, nlink := 1,
      uid := scopeB.uid, gid := scopeB.gid, mtime := 9, mtimeNsec := 0 }
  let resolveScopeBMetaExpected : Resolution :=
    .found
      { kind := .virtual metaBContent, attr := metaBAttr, openPolicy := .mode }
      (.generateMetadata scopeB ["store"])
  let listRootStatic := list stateCore []
  let listRootSnap := (Snapshot.list snapA []).1
  let listStoreStatic := list stateCore ["store"]
  let listStoreSnap := (Snapshot.list snapA ["store"]).1
  let storeEntries : List DirEntry :=
    [ { name := metadataFileName, kind := .virtual }
    , { name := "a-base", kind := .backing }
    , { name := "b-shadow", kind := .backing }
    , { name := "sub", kind := .directory }
    , { name := "virtual-default", kind := .virtual }
    , { name := "virtual-explicit", kind := .virtual } ]
  let listSubStatic := list stateCore ["store", "sub"]
  let listSubSnap := (Snapshot.list snapA ["store", "sub"]).1
  let listViewStatic := list stateCore ["view"]
  let listViewSnap := (Snapshot.list snapA ["view"]).1
  let listMissingStatic := list stateCore ["missing"]
  let listMissingSnap := (Snapshot.list snapA ["missing"]).1
  let listNonDirStatic := list stateCore ["store", "a-base"]
  let listNonDirSnap := (Snapshot.list snapA ["store", "a-base"]).1
  let listNonNormalStatic := list stateCore ["store", ".."]
  let listNonNormalSnap := (Snapshot.list snapA ["store", ".."]).1
  let listEmptyCompStatic := list stateCore [""]
  let listEmptyCompSnap := (Snapshot.list snapA [""]).1
  let (cvBacking?, _) := Snapshot.contentVersion? snapA ["store", "a-base"]
  let (cvVirtualDefault?, _) := Snapshot.contentVersion? snapA ["store", "virtual-default"]
  let (cvVirtualExplicit?, _) := Snapshot.contentVersion? snapA ["store", "virtual-explicit"]
  let (cvMeta?, _) := Snapshot.contentVersion? snapA ["store", metadataFileName]
  let (cvRemappedMeta?, _) := Snapshot.contentVersion? snapA ["view", metadataFileName]
  let (cvAbsentMeta?, _) := Snapshot.contentVersion? snapA ["other", metadataFileName]
  let (cvMissing?, _) := Snapshot.contentVersion? snapA ["store", "missing"]
  let (cvNonNormal?, _) := Snapshot.contentVersion? snapA ["store", "..", "a-base"]
  let (cvScopeBMeta?, _) := Snapshot.contentVersion? snapB ["store", metadataFileName]
  let cases : List CheckCase :=
    [ checkEq "snapshot scope binds supplied scope" scopeA snapA.scope
    , checkEq "snapshot generation binds supplied generation" (5 : UInt64) snapA.generation
    , checkEq "scope B snapshot scope binds supplied scope" scopeB snapB.scope
    , checkEq "cached snapshot generation binds supplied generation" (7 : UInt64)
        snapACached.generation
    , checkEq "lookup effective entry binds base entry" (some aBaseEntry) lookupEntry?
    , checkEq "lookup shadow entry overrides base" (some bShadowEntry) lookupShadow?
    , checkEq "lookup remapped path binds storage entry" (some aBaseEntry) lookupRemapped?
    , checkEq "lookup stored metadata child binds stored entry" (some storedMetaEntry)
        lookupStoredMeta?
    , checkEq "lookup directory binds directory entry" (some storeEntry) lookupDir?
    , checkEq "lookup missing path returns none" (none : Option Entry) lookupMissing?
    , checkEq "lookup non-normal path returns none" (none : Option Entry) lookupNonNormal?
    , checkEq "found lookup directoriesVisited binds component count" (2 : Nat)
        lookupStats.directoriesVisited
    , checkBool "found lookup entriesExamined observes at least one probe"
        (lookupStats.entriesExamined >= 1)
    , checkEq "resolve cached backing equals static resolve" resolveABaseStatic
        resolveABaseSnap
    , checkEq "resolve cached backing binds exact resolution" resolveABaseExpected
        resolveABaseSnap
    , checkEq "resolve shadow equals static resolve" resolveShadowStatic resolveShadowSnap
    , checkEq "resolve remapped cached backing equals static resolve" resolveRemappedStatic
        resolveRemappedSnap
    , checkEq "resolve uncached backing equals static resolve" resolveDeepStatic
        resolveDeepSnap
    , checkEq "resolve uncached backing binds exact resolution" resolveDeepExpected
        resolveDeepSnap
    , checkEq "resolve metadata equals static resolve" resolveMetaStatic resolveMetaSnap
    , checkEq "resolve metadata binds exact resolution" resolveMetaExpected resolveMetaSnap
    , checkEq "resolve absent-directory metadata equals static resolve" resolveMetaPendingStatic
        resolveMetaPendingSnap
    , checkEq "resolve absent-directory metadata binds pending" resolveMetaPendingExpected
        resolveMetaPendingSnap
    , checkEq "resolve virtual default equals static resolve" resolveVirtualDefaultStatic
        resolveVirtualDefaultSnap
    , checkEq "resolve virtual explicit equals static resolve" resolveVirtualExplicitStatic
        resolveVirtualExplicitSnap
    , checkEq "resolve directory equals static resolve" resolveStoreStatic resolveStoreSnap
    , checkEq "resolve other directory equals static resolve" resolveOtherStatic
        resolveOtherSnap
    , checkEq "resolve non-normal path equals static resolve" resolveNonNormalStatic
        resolveNonNormalSnap
    , checkEq "resolve dot path equals static resolve" resolveDotStatic resolveDotSnap
    , checkEq "resolve empty-component path equals static resolve" resolveEmptyCompStatic
        resolveEmptyCompSnap
    , checkEq "resolve missing path equals static resolve" resolveMissingStatic
        resolveMissingSnap
    , checkEq "resolve cached metadata equals static resolve" resolveCachedMetaStatic
        resolveCachedMetaSnap
    , checkEq "resolve cached metadata binds none miss" resolveCachedMetaExpected
        resolveCachedMetaSnap
    , checkEq "resolve mismatched metadata cache equals static resolve" resolveMismatchMetaStatic
        resolveMismatchMetaSnap
    , checkEq "resolve scope B metadata equals static resolve" resolveScopeBMetaStatic
        resolveScopeBMetaSnap
    , checkEq "resolve scope B metadata binds scope B version" resolveScopeBMetaExpected
        resolveScopeBMetaSnap
    , checkListResultEq "list root equals static list" listRootStatic listRootSnap
    , checkListResultEq "list store equals static list" listStoreStatic listStoreSnap
    , checkListResultEq "list store binds exact sorted entries" (.ok storeEntries)
        listStoreSnap
    , checkListResultEq "list sub equals static list" listSubStatic listSubSnap
    , checkListResultEq "list remapped view equals static list" listViewStatic listViewSnap
    , checkListResultEq "list remapped view equals store listing" listStoreSnap listViewSnap
    , checkListResultEq "list missing equals static list" listMissingStatic listMissingSnap
    , checkListResultEq "list non-directory equals static list" listNonDirStatic listNonDirSnap
    , checkListResultEq "list non-normal equals static list" listNonNormalStatic listNonNormalSnap
    , checkListResultEq "list empty-component equals static list" listEmptyCompStatic
        listEmptyCompSnap
    , checkBool "store listing strictly ascending by name"
        (match listStoreSnap with
         | .ok entries => strictlyAscending entries
         | .error _ => false)
    , checkBool "store listing has exactly one metadata entry"
        (match listStoreSnap with
         | .ok entries => metadataCount entries == 1
         | .error _ => false)
    , checkBool "store listing metadata entry is virtual"
        (match listStoreSnap with
         | .ok entries =>
           (entries.find? (fun entry => entry.name == metadataFileName)) == some metadataEntry
         | .error _ => false)
    , checkEq "contentVersion backing explicit" (some (7 : UInt64)) cvBacking?
    , checkEq "contentVersion virtual default uses content version" (some (5 : UInt64))
        cvVirtualDefault?
    , checkEq "contentVersion virtual explicit uses entry version" (some (13 : UInt64))
        cvVirtualExplicit?
    , checkEq "contentVersion metadata reports metadata version" (some (4 : UInt64)) cvMeta?
    , checkEq "contentVersion remapped metadata reports metadata version" (some (4 : UInt64))
        cvRemappedMeta?
    , checkEq "contentVersion absent metadata returns none" (none : Option UInt64)
        cvAbsentMeta?
    , checkEq "contentVersion missing returns none" (none : Option UInt64) cvMissing?
    , checkEq "contentVersion non-normal returns none" (none : Option UInt64) cvNonNormal?
    , checkEq "contentVersion scope B metadata reports scope B version"
        (some (9 : UInt64)) cvScopeBMeta?
    ]
  { name := "DYN3", cases := cases }

-- DYN4 ------------------------------------------------------------------------------------------

def dyn4Scope : UserScope := { uid := 1000, gid := 2000 }

def leafEntry (i j : Nat) : Entry :=
  { path := [s!"d{i}", s!"e{j}"]
    kind := .backing (Int32.ofNat (i * 64 + j + 1))
    attr := backingAttr (UInt64.ofNat (1000 + i * 64 + j)) (UInt64.ofNat (j + 1))
      (UInt64.ofNat (i + j))
    contentVersion := UInt64.ofNat (j + 1) }

def dirEntry (i : Nat) : Entry :=
  { path := [s!"d{i}"], kind := .directory,
    attr := dirAttr (UInt64.ofNat (100 + i)) (UInt64.ofNat i) }

def dyn4State : State :=
  let dirs := (List.range 16).map dirEntry
  let leaves := (List.range 16).flatMap fun i =>
    (List.range 64).map (fun j => leafEntry i j)
  { baseEntries := dirs ++ leaves }

def dyn4Group : CheckGroup :=
  let state := dyn4State
  let totalEntries := state.baseEntries.length
  let expectedTotal := 16 * (1 + 64)
  let snap := Snapshot.ofState state dyn4Scope 7
  let existingPath : Path := ["d7", "e33"]
  let missingPath : Path := ["d7", "missing"]
  let expectedLeaf := leafEntry 7 33
  let (existingLookup?, existingLookupStats) := Snapshot.lookup snap existingPath
  let (missingLookup?, missingLookupStats) := Snapshot.lookup snap missingPath
  let resolveExpected : Resolution :=
    .found
      { kind := .backing 482, attr := expectedLeaf.attr, openPolicy := .mode }
      (.fetchBacking existingPath 482 34)
  let (existingResolve, existingResolveStats) := Snapshot.resolve snap existingPath
  let listStatic := list state ["d7"]
  let (listSnap, listStats) := Snapshot.list snap ["d7"]
  let listEntries :=
    match listSnap with
    | .ok entries => entries
    | .error _ => []
  let listMetaEntries := listEntries.filter (fun entry => entry.name == metadataFileName)
  let listChildEntries := listEntries.filter (fun entry => entry.name != metadataFileName)
  let cases : List CheckCase :=
    [ checkEq "state entry count binds 16*(1+64)" expectedTotal totalEntries
    , checkEq "existing lookup binds leaf entry" (some expectedLeaf) existingLookup?
    , checkEq "existing lookup directoriesVisited binds path length" (2 : Nat)
        existingLookupStats.directoriesVisited
    , checkBool "existing lookup entriesExamined bounded by two searches"
        (existingLookupStats.entriesExamined <= 16)
    , checkBool "existing lookup work far below total entries"
        (existingLookupStats.entriesExamined * 16 < totalEntries)
    , checkEq "missing lookup returns none" (none : Option Entry) missingLookup?
    , checkEq "missing lookup directoriesVisited binds path length" (2 : Nat)
        missingLookupStats.directoriesVisited
    , checkBool "missing lookup entriesExamined bounded by two searches"
        (missingLookupStats.entriesExamined <= 16)
    , checkBool "missing lookup work far below total entries"
        (missingLookupStats.entriesExamined * 16 < totalEntries)
    , checkEq "existing resolve binds exact resolution" resolveExpected existingResolve
    , checkEq "existing resolve directoriesVisited binds path length" (2 : Nat)
        existingResolveStats.directoriesVisited
    , checkBool "existing resolve entriesExamined bounded by two searches"
        (existingResolveStats.entriesExamined <= 16)
    , checkBool "existing resolve work far below total entries"
        (existingResolveStats.entriesExamined * 16 < totalEntries)
    , checkListResultEq "list equals static list" listStatic listSnap
    , checkEq "list returns 65 entries" (65 : Nat) listEntries.length
    , checkBool "list listing strictly ascending by name" (strictlyAscending listEntries)
    , checkEq "list contains one metadata entry" (1 : Nat) listMetaEntries.length
    , checkEq "list metadata entry is virtual" (some metadataEntry) listMetaEntries.head?
    , checkEq "list children count binds 64" (64 : Nat) listChildEntries.length
    , checkBool "list children all backing"
        (listChildEntries.all (fun entry => entry.kind == EntryKind.backing))
    , checkBool "list children names bind expected directory set"
        ((List.range 64).all fun j =>
          listChildEntries.any (fun entry => entry.name == s!"e{j}"))
    , checkEq "list directoriesVisited binds one directory" (1 : Nat)
        listStats.directoriesVisited
    , checkBool "list entriesExamined reads direct children"
        (listStats.entriesExamined >= 64)
    , checkBool "list entriesExamined bounded by directory probes"
        (listStats.entriesExamined <= 70)
    , checkBool "list work below total entries"
        (listStats.entriesExamined < totalEntries)
    ]
  { name := "DYN4", cases := cases }

def main : IO Unit := do
  let groups := [dyn3Group, dyn4Group]
  let ok ← runGroups groups
  if !ok then IO.Process.exit 1

end FuseDynamicCheck

def main : IO Unit := FuseDynamicCheck.main
